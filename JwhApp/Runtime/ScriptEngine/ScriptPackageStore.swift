import Foundation

/// 本地脚本缓存（方案 §5.3、§7.3、§7.5 第 1 步、§8.1）。
///
/// 约定目录：`Documents/Scripts/<scriptVersionId>/`，入口默认 `main.js`；
/// 旁证：`package.sha256`（安装时写入的整包 SHA256，用来核对 `TASK_ASSIGN.packageSha256`）、
/// `meta.json`（`scriptCode` / `taskType` / `entry` / 安装时间）。
///
/// **按任务类型只保留一个版本**（方案 §7.3、§8「UpdateGuard：旧版覆盖、长期保留」）：
/// `index.json` 维护「脚本类型 → 当前版本」索引，新版本安装后删除同类型的旧版本目录。
/// 脚本类型优先取 `scriptCode`，其次 `taskType`；两者都缺失时按版本单列（避免误删其他类型）。
///
/// 脚本包正文支持两种形态（方案 §7.2）：
/// - **zip 包**：`manifest.json` + 入口（`entry`，缺省 `main.js`）+ `lib/*.js` 等；解包后保留整目录，
///   求值时「库文件在前、入口最后」按路径顺序执行（同一 JSContext 共享全局）；
/// - **单文件文本**（历史联调口径）：按 UTF-8 `main.js` 落盘。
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

    /// 一次执行需要的脚本正文，按求值顺序排列（入口在最后）。
    struct ScriptBundle: Equatable {
        var scripts: [String]

        static func single(_ text: String) -> ScriptBundle {
            ScriptBundle(scripts: [text])
        }

        var isEmpty: Bool {
            scripts.isEmpty
        }

        var entrySource: String {
            scripts.last ?? ""
        }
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
        var entry: String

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

    /// `index.json` 的单条记录（`entry` 为后加字段，老索引没有时按 `main.js` 处理）。
    private struct IndexEntry: Codable {
        var scriptVersionId: Int64
        var scriptCode: String
        var taskType: Int
        var sha256: String
        var installedAt: Int64
        var entry: String?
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
    func lookup(versionId: Int64, expectedSha256: String?) -> Result<ScriptBundle, LookupError> {
        if let override = devOverride() {
            return .success(.single(override))
        }
        return cached(versionId: versionId, expectedSha256: expectedSha256)
    }

    /// 只查真实缓存，不走 `dev-override.js`（`SCRIPT_SYNC` 回执必须反映真实安装状态）。
    func cached(versionId: Int64, expectedSha256: String?) -> Result<ScriptBundle, LookupError> {
        let directory = root.appendingPathComponent(String(versionId), isDirectory: true)
        let entry = installedEntryName(versionId: versionId)
        let entryURL = directory.appendingPathComponent(entry)

        guard let data = try? Data(contentsOf: entryURL), let entrySource = String(data: data, encoding: .utf8) else {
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

        return .success(ScriptBundle(scripts: libraries(in: directory, entry: entry) + [entrySource]))
    }

    /// 已安装脚本清单（`HELLO.scripts`、`SCRIPT_ACK.localScripts`）。
    func installed() -> [InstalledScript] {
        let entries = loadIndex()
        return entries.compactMap { entry -> InstalledScript? in
            let name = (entry.entry?.isEmpty == false ? entry.entry : nil) ?? "main.js"
            let entryURL = root
                .appendingPathComponent(String(entry.scriptVersionId), isDirectory: true)
                .appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: entryURL.path) else { return nil }
            return InstalledScript(
                versionId: entry.scriptVersionId,
                scriptCode: entry.scriptCode,
                taskType: entry.taskType,
                sha256: entry.sha256,
                installedAt: entry.installedAt,
                entry: name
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

        // 非 zip（历史单文件口径）必须是 UTF-8 正文；zip 是二进制，不能在这里做文本校验。
        let isZip = ZipArchive.isZip(payload)
        if !isZip {
            guard let text = String(data: payload, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidPayload)
            }
        }

        let actual = SHA256.hexDigest([UInt8](payload))
        if let expected = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           expected.lowercased() != actual {
            logger.error("脚本包哈希不符：期望 \(expected)，实际 \(actual)", tag: "Script")
            return .failure(.hashMismatch(expected: expected, actual: actual))
        }

        let entry: String
        if isZip {
            switch installZip(payload: payload, versionId: versionId) {
            case .failure(let error):
                return .failure(error)
            case .success(let name):
                entry = name
            }
        } else {
            switch writeSingleFile(payload: payload, versionId: versionId) {
            case .failure(let error):
                return .failure(error)
            case .success(let name):
                entry = name
            }
        }

        let installedAt = Envelope.nowMilliseconds()
        let indexEntry = IndexEntry(
            scriptVersionId: versionId,
            scriptCode: scriptCode,
            taskType: taskType,
            sha256: actual,
            installedAt: installedAt,
            entry: entry
        )
        let staleVersions = updateIndex(with: indexEntry)
        removeStale(versions: staleVersions, keeping: versionId)

        logger.info(
            "脚本安装完成 versionId=\(versionId) entry=\(entry) scriptCode=\(scriptCode.isEmpty ? "-" : scriptCode) taskType=\(taskType)",
            tag: "Script"
        )
        return .success(InstalledScript(
            versionId: versionId,
            scriptCode: scriptCode,
            taskType: taskType,
            sha256: actual,
            installedAt: installedAt,
            entry: entry
        ))
    }

    /// 单文件口径：正文即 `main.js`。
    private func writeSingleFile(payload: Data, versionId: Int64) -> Result<String, InstallError> {
        let fileManager = FileManager.default
        let directory = root.appendingPathComponent(String(versionId), isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try payload.write(to: directory.appendingPathComponent("main.js"), options: .atomic)
            try writeSidecars(payload: payload, directory: directory, entry: "main.js", versionId: versionId)
        } catch {
            logger.error("脚本落盘失败：\(error.localizedDescription)", tag: "Script")
            return .failure(.writeFailed)
        }
        return .success("main.js")
    }

    /// zip 口径：先解到临时目录，全部校验通过后再整体替换正式目录（避免半包覆盖旧版）。
    private func installZip(payload: Data, versionId: Int64) -> Result<String, InstallError> {
        let entries: [ZipArchive.Entry]
        do {
            let raw = try ZipArchive.unzip(payload)
            // 跳过 macOS 打包产物里的资源叉（`__MACOSX/`、`._*`），否则会被当成脚本求值。
            entries = raw.filter { item in
                guard !item.path.hasPrefix("__MACOSX/") else { return false }
                let name = (item.path as NSString).lastPathComponent
                return !name.hasPrefix(".")
            }
            guard !entries.isEmpty else { throw ZipArchive.UnzipError.notZip }
        } catch {
            logger.error("脚本包解包失败：\(ScriptPackageStore.describe(unzip: error))", tag: "Script")
            return .failure(.invalidPayload)
        }

        guard let manifest = manifestEntry(in: entries) else {
            logger.error("脚本包缺少 manifest.json", tag: "Script")
            return .failure(.invalidPayload)
        }
        guard let manifestValue = JSONValue.parse(manifest.data) else {
            logger.error("脚本包 manifest.json 无法解析", tag: "Script")
            return .failure(.invalidPayload)
        }

        let platform = manifestValue["platform"]?.stringValue ?? ""
        if !platform.isEmpty && platform.lowercased() != "ios" {
            logger.error("脚本包 platform=\(platform)，不是 ios，拒绝安装", tag: "Script")
            return .failure(.invalidPayload)
        }

        let minAppVersion = manifestValue["minAppVersion"]?.stringValue ?? ""
        if !minAppVersion.isEmpty && ScriptPackageStore.compareVersion(AppConfig.appVersionShort, minAppVersion) < 0 {
            logger.error(
                "脚本包要求 App ≥ \(minAppVersion)，当前 \(AppConfig.appVersionShort)，拒绝安装",
                tag: "Script"
            )
            return .failure(.invalidPayload)
        }

        var entry = manifestValue["entry"]?.stringValue ?? "main.js"
        // 包可能有一层根目录（`pkg/manifest.json` + `pkg/main.js`），entry 按同层解析。
        if !entries.contains(where: { $0.path == entry }) {
            let base = (manifest.path as NSString).deletingLastPathComponent
            if !base.isEmpty {
                let nested = base + "/" + entry
                if entries.contains(where: { $0.path == nested }) {
                    entry = nested
                }
            }
        }
        guard entries.contains(where: { $0.path == entry }) else {
            logger.error("脚本包入口 \(entry) 不在包内", tag: "Script")
            return .failure(.invalidPayload)
        }

        let fileManager = FileManager.default
        let directory = root.appendingPathComponent(String(versionId), isDirectory: true)
        let staging = root.appendingPathComponent(".staging-\(versionId)-\(UUID().uuidString)", isDirectory: true)

        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            for item in entries {
                let destination = staging.appendingPathComponent(item.path)
                let normalizedRoot = staging.standardizedFileURL.path
                guard destination.standardizedFileURL.path.hasPrefix(normalizedRoot + "/") else {
                    throw ZipArchive.UnzipError.unsafePath(item.path)
                }
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try item.data.write(to: destination, options: .atomic)
            }

            try writeSidecars(payload: payload, directory: staging, entry: entry, versionId: versionId)

            try? fileManager.removeItem(at: directory)
            try fileManager.moveItem(at: staging, to: directory)
        } catch {
            try? fileManager.removeItem(at: staging)
            logger.error("脚本包落盘失败：\(error.localizedDescription)", tag: "Script")
            return .failure(.writeFailed)
        }

        logger.info("脚本包已解包 versionId=\(versionId) 文件数=\(entries.count) entry=\(entry)", tag: "Script")
        return .success(entry)
    }

    private func writeSidecars(payload: Data, directory: URL, entry: String, versionId: Int64) throws {
        let actual = SHA256.hexDigest([UInt8](payload))
        if let shaData = actual.data(using: .utf8) {
            try shaData.write(to: directory.appendingPathComponent("package.sha256"), options: .atomic)
        }
        let meta = JSONValue.object([
            "scriptVersionId": .int(versionId),
            "entry": .string(entry),
            "packageSha256": .string(actual),
            "installedAt": .int(Envelope.nowMilliseconds())
        ])
        try meta.canonicalJSONData.write(to: directory.appendingPathComponent("meta.json"), options: .atomic)
    }

    private func manifestEntry(in entries: [ZipArchive.Entry]) -> ZipArchive.Entry? {
        if let rootManifest = entries.first(where: { $0.path == "manifest.json" }) {
            return rootManifest
        }
        return entries.first { $0.path.hasSuffix("/manifest.json") }
    }

    private func installedEntryName(versionId: Int64) -> String {
        let url = root.appendingPathComponent(String(versionId), isDirectory: true)
            .appendingPathComponent("meta.json")
        if let data = try? Data(contentsOf: url),
           let value = JSONValue.parse(data),
           let entry = value["entry"]?.stringValue,
           !entry.isEmpty {
            return entry
        }
        return "main.js"
    }

    /// 包内其余 `.js`（库文件）按路径顺序返回，入口文件由调用方追加。
    private func libraries(in directory: URL, entry: String) -> [String] {
        let entryURL = directory.appendingPathComponent(entry).standardizedFileURL
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var urls: [URL] = []
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "js" {
            if url.path.contains("/__MACOSX/") { continue }
            if url.standardizedFileURL == entryURL { continue }
            urls.append(url)
        }
        urls.sort { $0.path < $1.path }

        var scripts: [String] = []
        for url in urls {
            guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { continue }
            scripts.append(text)
        }
        return scripts
    }

    static func describe(unzip error: Error) -> String {
        guard let error = error as? ZipArchive.UnzipError else { return "\(error)" }
        switch error {
        case .notZip:
            return "不是合法 zip"
        case .unsupportedMethod(let method):
            return "不支持的压缩方式 \(method)（仅 store/deflate）"
        case .tooManyFiles(let count):
            return "文件数 \(count) 超过上限 \(ZipArchive.maxFileCount)"
        case .tooLarge(let bytes):
            return "解压后 \(bytes) 字节超过上限 \(ZipArchive.maxTotalBytes)"
        case .unsafePath(let path):
            return "包内路径不安全：\(path)"
        case .corrupt:
            return "zip 结构损坏"
        }
    }

    /// 语义化版本比较：`1.2.3` / `1.2.3(4)` 均可，返回 -1/0/1。
    static func compareVersion(_ left: String, _ right: String) -> Int {
        func numbers(_ text: String) -> [Int] {
            let head = text.split(separator: "(").first.map(String.init) ?? text
            return head.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        }

        let lhs = numbers(left)
        let rhs = numbers(right)
        let count = Swift.max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        return 0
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
