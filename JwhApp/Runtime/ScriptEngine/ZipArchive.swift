import Compression
import Foundation

/// 脚本包解包（方案 §7.2：zip ≤ 2 MB、文件数 ≤ 50、禁止符号链接与 `..` 路径）。
///
/// 只实现脚本包实际会用到的子集：单卷、store(0) / deflate(8)、不支持加密与 ZIP64。
/// 体积、文件数与路径安全校验全部在这里做，调用方拿到的条目可以直接落盘。
struct ZipArchive {
    struct Entry {
        var path: String
        var data: Data
    }

    enum UnzipError: Error, Equatable {
        case notZip
        case unsupportedMethod(Int)
        case tooManyFiles(Int)
        case tooLarge(Int)
        case unsafePath(String)
        case corrupt
    }

    /// 单个脚本包解压后总大小上限（方案 §7.2）。
    static let maxTotalBytes = 2 * 1024 * 1024

    /// 单个脚本包文件数上限（方案 §7.2）。
    static let maxFileCount = 50

    /// 是否像 zip（PK\x03\x04 本地头 / PK\x05\x06 空包 / PK\x07\x08 分卷）。
    static func isZip(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(4))
        return bytes[0] == 0x50 && bytes[1] == 0x4B && (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07)
    }

    /// 解包为条目列表（目录条目已丢弃，路径已校验）。
    static func unzip(_ data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw UnzipError.notZip }

        guard let eocd = findEndOfCentralDirectory(bytes) else { throw UnzipError.notZip }
        let total = u16(bytes, eocd + 10)
        let directorySize = u32(bytes, eocd + 12)
        let directoryOffset = u32(bytes, eocd + 16)

        if total == 0 {
            return []
        }
        guard total <= maxFileCount else { throw UnzipError.tooManyFiles(total) }
        guard directoryOffset >= 0, directorySize >= 0, directoryOffset + directorySize <= bytes.count else {
            throw UnzipError.corrupt
        }

        var entries: [Entry] = []
        var totalBytes = 0
        var offset = directoryOffset

        for _ in 0..<total {
            guard offset + 46 <= bytes.count, u32(bytes, offset) == 0x0201_4B50 else {
                throw UnzipError.corrupt
            }

            let method = u16(bytes, offset + 10)
            let compressedSize = u32(bytes, offset + 20)
            let uncompressedSize = u32(bytes, offset + 24)
            let nameLength = u16(bytes, offset + 28)
            let extraLength = u16(bytes, offset + 30)
            let commentLength = u16(bytes, offset + 32)
            let externalAttributes = u32(bytes, offset + 38)
            let localOffset = u32(bytes, offset + 42)

            let nameStart = offset + 46
            guard nameStart + nameLength <= bytes.count else { throw UnzipError.corrupt }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            offset = nameStart + nameLength + extraLength + commentLength

            // 目录条目只校验路径，不落盘。
            let isDirectory = name.hasSuffix("/") || name.hasSuffix("\\")
            try validate(path: name)

            // 符号链接：external attributes 高 16 位是 Unix mode，0xA000 即 S_IFLNK。
            let mode = (externalAttributes >> 16) & 0xF000
            if mode == 0xA000 {
                throw UnzipError.unsafePath(name)
            }
            if isDirectory {
                continue
            }

            guard localOffset >= 0, localOffset + 30 <= bytes.count, u32(bytes, localOffset) == 0x0403_4B50 else {
                throw UnzipError.corrupt
            }
            let localNameLength = u16(bytes, localOffset + 26)
            let localExtraLength = u16(bytes, localOffset + 28)
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= bytes.count else { throw UnzipError.corrupt }

            let raw = Data(bytes[dataStart..<(dataStart + compressedSize)])
            let payload: Data
            switch method {
            case 0:
                payload = raw
            case 8:
                payload = try inflate(raw, expectedSize: uncompressedSize)
            default:
                throw UnzipError.unsupportedMethod(method)
            }

            totalBytes += payload.count
            guard totalBytes <= maxTotalBytes else { throw UnzipError.tooLarge(totalBytes) }
            entries.append(Entry(path: name, data: payload))
        }

        guard !entries.isEmpty else { throw UnzipError.notZip }
        return entries
    }

    // MARK: - 内部

    private static func findEndOfCentralDirectory(_ bytes: [UInt8]) -> Int? {
        // EOCD 至少 22 字节，注释最长 65535 字节。
        let lowerBound = Swift.max(0, bytes.count - 22 - 65535)
        var index = bytes.count - 22
        while index >= lowerBound {
            if u32(bytes, index) == 0x0605_4B50 {
                return index
            }
            index -= 1
        }
        return nil
    }

    private static func validate(path: String) throws {
        guard !path.isEmpty else { throw UnzipError.unsafePath(path) }
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":") else {
            throw UnzipError.unsafePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for component in components where component == ".." {
            throw UnzipError.unsafePath(path)
        }
    }

    private static func inflate(_ data: Data, expectedSize: Int) throws -> Data {
        guard expectedSize > 0 else { return Data() }
        guard expectedSize <= maxTotalBytes else { throw UnzipError.tooLarge(expectedSize) }

        var output = Data(count: expectedSize)
        let decoded = output.withUnsafeMutableBytes { destination -> Int in
            guard let destinationBase = destination.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return data.withUnsafeBytes { source -> Int in
                guard let sourceBase = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    destinationBase,
                    expectedSize,
                    sourceBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        guard decoded == expectedSize else { throw UnzipError.corrupt }
        return output
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> Int {
        guard offset + 2 <= bytes.count else { return -1 }
        return Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> Int {
        guard offset + 4 <= bytes.count else { return -1 }
        return Int(bytes[offset])
            | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16)
            | (Int(bytes[offset + 3]) << 24)
    }
}
