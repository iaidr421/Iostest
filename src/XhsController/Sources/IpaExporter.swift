import Foundation
import Network

/// 从设备导出已安装应用的 IPA（TrollStore root 权限）
final class IpaExporter {
    private var listener: NWListener?
    private(set) var exportedURL: URL?
    private(set) var serverPort: UInt16 = 8890

    // MARK: - 导出 IPA

    /// 找到 .app 并打包为 IPA，返回文件路径
    func exportIpa(bundleId: String, log: @escaping (String) -> Void) throws -> URL {
        let appURL = try findAppPath(bundleId: bundleId)
        log("找到应用: \(appURL.path)")

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let ipaURL = docs.appendingPathComponent("\(bundleId).ipa")
        try? FileManager.default.removeItem(at: ipaURL)

        log("正在打包 ZIP...")
        try zipApp(appURL, to: ipaURL)

        let size = (try? FileManager.default.attributesOfItem(atPath: ipaURL.path)[.size] as? Int) ?? 0
        log("打包完成: \(size / 1024 / 1024) MB")
        exportedURL = ipaURL
        return ipaURL
    }

    /// 启动 HTTP 服务器供电脑下载
    func startServer(log: @escaping (String) -> Void) throws {
        guard let ipaURL = exportedURL else { return }
        let fileData = try Data(contentsOf: ipaURL)
        log("IPA 大小: \(fileData.count / 1024 / 1024) MB")

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: serverPort)!)

        listener?.newConnectionHandler = { connection in
            connection.start(queue: DispatchQueue(label: "http-conn"))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                guard let req = data.flatMap({ String(data: $0, encoding: .utf8) }) else {
                    connection.cancel()
                    return
                }
                // 只响应 GET 请求
                guard req.hasPrefix("GET") else { connection.cancel(); return }

                let header = "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: application/octet-stream\r\n" +
                    "Content-Length: \(fileData.count)\r\n" +
                    "Content-Disposition: attachment; filename=\"\(ipaURL.lastPathComponent)\"\r\n" +
                    "Connection: close\r\n\r\n"
                var response = header.data(using: .utf8)!
                response.append(fileData)
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener?.start(queue: DispatchQueue(label: "http-server"))
        log("HTTP 服务已启动，端口 \(serverPort)")
    }

    func stopServer() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - 查找 .app

    private func findAppPath(bundleId: String) throws -> URL {
        let bundleDir = "/var/containers/Bundle/Application"
        let fm = FileManager.default
        let dirs = try fm.contentsOfDirectory(atPath: bundleDir)
        for dir in dirs {
            let appDir = "\(bundleDir)/\(dir)"
            guard let apps = try? fm.contentsOfDirectory(atPath: appDir) else { continue }
            for app in apps where app.hasSuffix(".app") {
                let infoPath = "\(appDir)/\(app)/Info.plist"
                if let info = NSDictionary(contentsOfFile: infoPath),
                   let bid = info["CFBundleIdentifier"] as? String,
                   bid == bundleId {
                    return URL(fileURLWithPath: "\(appDir)/\(app)")
                }
            }
        }
        throw ExportError.appNotFound(bundleId)
    }

    // MARK: - ZIP 打包（存储模式，不压缩）

    private func zipApp(_ appURL: URL, to destURL: URL) throws {
        let fm = FileManager.default
        let appName = appURL.lastPathComponent
        let zipPrefix = "Payload/\(appName)"

        // 收集所有文件
        var entries: [(path: String, data: Data)] = []

        // 添加目录条目
        entries.append(("Payload/", Data()))
        entries.append((zipPrefix + "/", Data()))

        if let enumerator = fm.enumerator(at: appURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                let rel = fileURL.path.replacingOccurrences(of: appURL.path + "/", with: "")
                let zipPath = zipPrefix + "/" + rel

                let isFile = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                if isFile {
                    if let data = try? Data(contentsOf: fileURL) {
                        entries.append((zipPath, data))
                    }
                } else {
                    // 目录条目
                    entries.append((zipPath + "/", Data()))
                }
            }
        }

        // 写入 ZIP
        var zipData = Data()
        var centralEntries: [(name: String, crc: UInt32, size: UInt32, offset: UInt32)] = []

        for entry in entries {
            let offset = UInt32(zipData.count)
            let nameData = entry.path.data(using: .utf8)!
            let crc = entry.data.isEmpty ? UInt32(0) : crc32(entry.data)
            let size = UInt32(entry.data.count)

            // Local File Header
            zipData.append(contentsOf: [0x50, 0x4B, 0x03, 0x04]) // PK\x03\x04
            zipData.appendUInt16(20)      // version needed
            zipData.appendUInt16(0x0800)  // flags: UTF-8
            zipData.appendUInt16(0)       // compression: stored
            zipData.appendUInt16(0)       // mod time
            zipData.appendUInt16(0x21)    // mod date
            zipData.appendUInt32(crc)
            zipData.appendUInt32(size)    // compressed size
            zipData.appendUInt32(size)    // uncompressed size
            zipData.appendUInt16(UInt16(nameData.count))
            zipData.appendUInt16(0)       // extra field length
            zipData.append(nameData)
            zipData.append(entry.data)

            centralEntries.append((entry.path, crc, size, offset))
        }

        // Central Directory
        let cdOffset = UInt32(zipData.count)
        for ce in centralEntries {
            let nameData = ce.name.data(using: .utf8)!
            zipData.append(contentsOf: [0x50, 0x4B, 0x01, 0x02]) // PK\x01\x02
            zipData.appendUInt16(0x0314)  // version made by (Unix)
            zipData.appendUInt16(20)      // version needed
            zipData.appendUInt16(0x0800)  // flags: UTF-8
            zipData.appendUInt16(0)       // compression
            zipData.appendUInt16(0)       // mod time
            zipData.appendUInt16(0x21)    // mod date
            zipData.appendUInt32(ce.crc)
            zipData.appendUInt32(ce.size)
            zipData.appendUInt32(ce.size)
            zipData.appendUInt16(UInt16(nameData.count))
            zipData.appendUInt16(0)       // extra
            zipData.appendUInt16(0)       // comment
            zipData.appendUInt16(0)       // disk number
            zipData.appendUInt16(0)       // internal attrs
            zipData.appendUInt32(ce.name.hasSuffix("/") ? 0x41ED0010 : 0x81A40000) // external attrs
            zipData.appendUInt32(ce.offset)
            zipData.append(nameData)
        }

        // End of Central Directory
        let cdSize = UInt32(zipData.count) - cdOffset
        zipData.append(contentsOf: [0x50, 0x4B, 0x05, 0x06]) // PK\x05\x06
        zipData.appendUInt16(0)       // disk number
        zipData.appendUInt16(0)       // cd disk
        zipData.appendUInt16(UInt16(centralEntries.count))
        zipData.appendUInt16(UInt16(centralEntries.count))
        zipData.appendUInt32(cdSize)
        zipData.appendUInt32(cdOffset)
        zipData.appendUInt16(0)       // comment length

        try zipData.write(to: destURL)
    }

    // MARK: - CRC32

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = IpaExporter.crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}

enum ExportError: LocalizedError {
    case appNotFound(String)

    var errorDescription: String? {
        switch self {
        case .appNotFound(let id):
            return "未找到应用: \(id)"
        }
    }
}

// MARK: - Data 辅助

private extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        var v = value.littleEndian
        append(Data(bytes: &v, count: 2))
    }
    mutating func appendUInt32(_ value: UInt32) {
        var v = value.littleEndian
        append(Data(bytes: &v, count: 4))
    }
}
