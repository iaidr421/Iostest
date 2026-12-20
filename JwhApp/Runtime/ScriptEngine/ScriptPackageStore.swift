import Foundation

/// 本地脚本缓存（方案 §5.3、§7.3、§7.5 第 1 步、§8.1）。
///
/// 约定目录：`Documents/Scripts/<scriptVersionId>/main.js`，旁证：
/// - `package.sha256`：安装时写入的整包 SHA256（用来核对 `TASK_ASSIGN.packageSha256`）；
/// - `meta.json`：`scriptCode` / `taskType` / 安装时间。
///
/// **按任务类型只保留一个版本**（方案 §7.3、§8「UpdateGuard：旧版覆盖、长期保留」）：
/// `index.json` 维护「脚本类型 → 当前版本」索引，新版本安装后删除同类型的旧版本目录。
/// 脚本类型优先取 `scriptCode`，其次 `taskType`；两者都缺失时按版本单列（避免误删其他类型）。
///
/// 脚本包正文按 **UTF-8 的 `main.js` 文本**处理（服务端下发 zip 时需要先解包，
/// 本工程未引入解包依赖，见 README「待确认」）。
final class ScriptPackageStore {
    enum LookupError: Error, Equatable {
        case missing
        case hashMismatch(String)
        case unreadable
    }

    enum InstallError: Error, Equatable {
        case invalidVersion
        case invalidPayload
        case hashMismatch(expected: String, actual: String)
        case writeFailed
    }

    /// `InstallError` 是否为哈希不符（用于选 `SCRIPT_HASH_MISMATCH` / `SCRIPT_MISSING`）。
    static func isHashMismatch(_ error: InstallError) -> Bool {
        if case .hashMismatch = error {
            return true
        }
        return false
    }

    struct InstalledScript: Equatable {
        var versionId: Int64
        var scriptCode: String
        var taskType: Int
        var sha256: String
        var installedAt: Int64

        var jsonValue: JSONValue {
            .object([
                "scriptVersionId": .int(versionId),
                "scriptCode": .string(scriptCode),
                "taskType": .int(Int64(taskType)),
                "packageSha256": .string(sha256),
                "installedAt": .int(installedAt)
            ])
        }
    }

    /// `index.json` 的单条记录。
    private struct IndexEntry: Codable {
        var scriptVersionId: Int64
        var scriptCode: String
        var taskType: Int
        var sha256: String
        var installedAt: Int64
    }

    private struct Index: Codable {
        var scripts: [IndexEntry]
    }

    private let root: URL
    private let logger: ClientLogger
    private let lock = NSLock()

    init(logger: ClientLogger, root: URL? = nil) {
        self.logger = logger
        if let root = root {
            self.root = root
        } else {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.root = documents.appendingPathComponent("Scripts", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    var rootPath: String {
        root.path
    }

    // MARK: - 读取

    /// 按版本号取脚本正文（含开发旁路）。
    func lookup(versionId: Int64, expectedSha256: String?) -> Result<String, LookupError> {
        if let override = devOverride() {
            return .success(override)
        }
        return cached(versionId: versionId, expectedSha256: expectedSha256)
    }

    /// 只查真实缓存，不走 `dev-override.js`（`SCRIPT_SYNC` 回执必须反映真实安装状态）。
    func cached(versionId: Int64, expectedSha256: String?) -> Result<String, LookupError> {
        let directory = root.appendingPathComponent(String(versionId), isDirectory: true)
        let scriptURL = directory.appendingPathComponent("main.js")

        guard let data = try? Data(contentsOf: scriptURL), let script = String(data: data, encoding: .utf8) else {
            return .failure(.missing)
        }

        // 安装时把「实际落盘字节」的 SHA256 写进 `package.sha256`，因此这里能直接比对
        // `TASK_ASSIGN.packageSha256`；老缓存没有该旁证时只告警、不阻塞（见 README「待确认」）。
        if let expected = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
            let sidecarURL = directory.appendingPathComponent("package.sha256")
            if let sidecar = try? String(contentsOf: sidecarURL, encoding: .utf8) {
                let actual = sidecar.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard actual == expected.lowercased() else {
                    return .failure(.hashMismatch(expected))
                }
            } else {
                logger.warn("脚本 \(versionId) 缺少 package.sha256，跳过包哈希校验", tag: "Script")
            }
        }

        return .success(script)
    }

    /// 已安装脚本清单（`HELLO.scripts`、`SCRIPT_ACK.localScripts`）。
    func installed() -> [InstalledScript] {
        let entries = loadIndex()
        return entries.compactMap { entry -> InstalledScript? in
            let mainURL = root
                .appendingPathComponent(String(entry.scriptVersionId), isDirectory: true)
                .appendingPathComponent("main.js")
            guard FileManager.default.fileExists(atPath: mainURL.path) else { return nil }
            return InstalledScript(
                versionId: entry.scriptVersionId,
                scriptCode: entry.scriptCode,
                taskType: entry.taskType,
                sha256: entry.sha256,
                installedAt: entry.installedAt
            )
        }
    }

    func installedJson() -> JSONValue {
        .array(installed().map { $0.jsonValue })
    }

    /// 开发旁路：`Documents/Scripts/dev-override.js`（仅本地联调，正式安装包不预置该文件）。
    func devOverride() -> String? {
        let url = root.appendingPathComponent("dev-override.js")
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        logger.warn("使用开发覆盖脚本 dev-override.js（仅本地联调）", tag: "Script")
        return text
    }

    // MARK: - 安装

    /// 安装脚本包：校验哈希 → 落 `Documents/Scripts/<versionId>/` → 更新索引并删除同类型旧版本。
    @discardableResult
    func install(
        payload: Data,
        versionId: Int64,
        scriptCode: String,
        taskType: Int,
        expectedSha256: String?
    ) -> Result<InstalledScript, InstallError> {
        guard versionId > 0 else { return .failure(.invalidVersion) }
        guard let text = String(data: payload, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalidPayload)
        }

        let actual = SHA256.hexDigest([UInt8](payload))
        if let expected = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           expected.lowercased() != actual {
            logger.error("脚本包哈希不符：期望 \(expected)，实际 \(actual)", tag: "Script")
            return .failure(.hashMismatch(expected: expected, actual: actual))
        }

        let fileManager = FileManager.default
        let directory = root.appendingPathComponent(String(versionId), isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try payload.write(to: directory.appendingPathComponent("main.js"), options: .atomic)
            if let shaData = actual.data(using: .utf8) {
                try shaData.write(to: directory.appendingPathComponent("package.sha256"), options: .atomic)
            }
            let meta = JSONValue.object([
                "scriptVersionId": .int(versionId),
                "scriptCode": .string(scriptCode),
                "taskType": .int(Int64(taskType)),
                "packageSha256": .string(actual),
                "installedAt": .int(Envelope.nowMilliseconds())
            ])
            try meta.canonicalJSONData.write(to: directory.appendingPathComponent("meta.json"), options: .atomic)
        } catch {
            logger.error("脚本落盘失败：\(error.localizedDescription)", tag: "Script")
            return .failure(.writeFailed)
        }

        let entry = IndexEntry(
            scriptVersionId: versionId,
            scriptCode: scriptCode,
            taskType: taskType,
            sha256: actual,
            installedAt: Envelope.nowMilliseconds()
        )
        let staleVersions = updateIndex(with: entry)
        removeStale(versions: staleVersions, keeping: versionId)

        logger.info(
            "脚本安装完成 versionId=\(versionId) scriptCode=\(scriptCode.isEmpty ? "-" : scriptCode) taskType=\(taskType)",
            tag: "Script"
        )
        return .success(InstalledScript(
            versionId: versionId,
            scriptCode: scriptCode,
            taskType: taskType,
            sha256: actual,
            installedAt: entry.installedAt
        ))
    }

    // MARK: - 索引

    private func updateIndex(with entry: IndexEntry) -> [Int64] {
        lock.lock()
        defer { lock.unlock() }

        var entries = loadIndexUnlocked()
        let key = indexKey(scriptCode: entry.scriptCode, taskType: entry.taskType, versionId: entry.scriptVersionId)
        let stale = entries
            .filter {
                indexKey(scriptCode: $0.scriptCode, taskType: $0.taskType, versionId: $0.scriptVersionId) == key
                    && $0.scriptVersionId != entry.scriptVersionId
            }
            .map { $0.scriptVersionId }

        var updated = entries.filter {
            indexKey(scriptCode: $0.scriptCode, taskType: $0.taskType, versionId: $0.scriptVersionId) != key
        }
        updated.removeAll { $0.scriptVersionId == entry.scriptVersionId }
        updated.append(entry)
        entries = updated
        saveIndexUnlocked(entries)
        return stale
    }

    private func loadIndex() -> [IndexEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadIndexUnlocked()
    }

    private func loadIndexUnlocked() -> [IndexEntry] {
        let url = root.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(Index.self, from: data) else {
            return []
        }
        return index.scripts
    }

    private func saveIndexUnlocked(_ entries: [IndexEntry]) {
        let index = Index(scripts: entries)
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? data.write(to: root.appendingPathComponent("index.json"), options: .atomic)
    }

    private func indexKey(scriptCode: String, taskType: Int, versionId: Int64) -> String {
        if !scriptCode.isEmpty {
            return "code:\(scriptCode)"
        }
        if taskType > 0 {
            return "type:\(taskType)"
        }
        // 服务端未给脚本类型时按版本单列，避免误删其他类型的脚本（宁可多留，不可误删）。
        return "version:\(versionId)"
    }

    /// 删除同类型的旧版本目录；被其他索引项引用的版本保留。
    private func removeStale(versions: [Int64], keeping currentVersion: Int64) {
        guard !versions.isEmpty else { return }
        let referenced = Set(loadIndex().map { $0.scriptVersionId })

        for version in versions where version != currentVersion && !referenced.contains(version) {
            let directory = root.appendingPathComponent(String(version), isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            logger.info("已删除同类型旧脚本 versionId=\(version)", tag: "Script")
        }
    }
}
