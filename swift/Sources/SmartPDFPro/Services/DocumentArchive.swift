import Foundation
import zlib

enum DocumentArchive {
    enum Failure: LocalizedError {
        case invalid, unsafe, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: return "压缩文档损坏、已加密或使用了不支持的压缩方式。"
            case .unsafe: return "压缩文档包含不安全或重复的路径。"
            case .tooLarge: return "压缩文档的文件数量或大小超过阅读限制。"
            }
        }
    }

    static func extract(_ url: URL) throws -> URL {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 512 * 1024 * 1024
        guard try file.seekToEnd() <= limit else { throw Failure.tooLarge }
        try file.seek(toOffset: 0)
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit, bytes.count >= 22 else { throw Failure.invalid }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SmartPDFPro-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try unpack(bytes, into: root)
            return root
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    private static func unpack(_ data: Data, into root: URL) throws {
        func word(_ i: Int) -> Int { Int(data[i]) | Int(data[i + 1]) << 8 }
        func long(_ i: Int) -> Int { word(i) | word(i + 2) << 16 }
        let candidates = stride(from: data.count - 22, through: max(0, data.count - 65557), by: -1)
        guard let end = candidates.first(where: { long($0) == 0x06054b50 && $0 + 22 + word($0 + 20) == data.count }),
              long(end + 4) == 0, word(end + 8) == word(end + 10), long(end + 16) + long(end + 12) == end else { throw Failure.invalid }
        let count = word(end + 10)
        guard count <= 20000 else { throw Failure.tooLarge }
        let directory = long(end + 16)
        var cursor = directory
        var remaining = 1024 * 1024 * 1024
        var seen = Set<String>()
        for _ in 0..<count {
            guard cursor + 46 <= end, long(cursor) == 0x02014b50 else { throw Failure.invalid }
            let nameLength = word(cursor + 28)
            let next = cursor + 46 + nameLength + word(cursor + 30) + word(cursor + 32)
            let mode = word(cursor + 40) & 0xf000
            let method = word(cursor + 10)
            let packed = long(cursor + 20), size = long(cursor + 24), local = long(cursor + 42)
            guard next <= end, word(cursor + 8) & 1 == 0, method == 0 || method == 8,
                  local + 30 <= directory, long(local) == 0x04034b50, word(local + 8) == method,
                  word(local + 26) == nameLength else { throw Failure.invalid }
            let start = local + 30 + nameLength + word(local + 28)
            let nameBytes = data[(cursor + 46)..<(cursor + 46 + nameLength)]
            guard start + packed <= directory, data[(local + 30)..<(local + 30 + nameLength)] == nameBytes,
                  let name = String(data: nameBytes, encoding: .utf8) else { throw Failure.invalid }
            let path = name.hasSuffix("/") ? String(name.dropLast()) : name
            let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
            guard [0, 0x4000, 0x8000].contains(mode), !path.contains("\\"), !path.contains(":"), !path.contains("\0"),
                  pieces.count <= 64, pieces.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  seen.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw Failure.unsafe }
            guard size <= 128 * 1024 * 1024, size <= remaining else { throw Failure.tooLarge }
            remaining -= size
            let target = root.appendingPathComponent(path, isDirectory: false)
            let isDirectory = name.hasSuffix("/")
            try FileManager.default.createDirectory(at: isDirectory ? target : target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !isDirectory {
                let payload = try decode(data[start..<(start + packed)], method: method, size: size)
                let checksum = payload.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(size)) }
                guard checksum == long(cursor + 16) else { throw Failure.invalid }
                try payload.write(to: target, options: .withoutOverwriting)
            }
            cursor = next
        }
        guard cursor == end else { throw Failure.invalid }
    }

    private static func decode(_ input: Data, method: Int, size: Int) throws -> Data {
        if method == 0 {
            guard input.count == size else { throw Failure.invalid }
            return input
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Failure.invalid }
        defer { inflateEnd(&stream) }
        var result = Data(count: size + 1)
        let status = input.withUnsafeBytes { source in
            result.withUnsafeMutableBytes { output in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = output.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(output.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.total_in == input.count else { throw Failure.invalid }
        result.removeLast()
        return result
    }
}
