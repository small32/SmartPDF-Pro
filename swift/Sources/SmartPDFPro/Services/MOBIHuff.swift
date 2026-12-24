import Foundation

final class MOBIHuff {
    private struct Phrase {
        let range: Range<Int>
        let literal: Bool
    }
    private let bytes: [UInt8]
    private var prefixes: [Int] = []
    private var bounds: [(Int, Int)] = [(0, 0)]
    private var phrases: [Phrase] = []
    private var active = Set<Int>()
    private var budget = MOBIReader.maxTextBytes * 2
    private static let invalid = MOBIError.corrupt("HUFF/CDIC 字典或压缩正文无效。")

    init(bytes: [UInt8], records: [Range<Int>]) throws {
        self.bytes = bytes
        func word(_ index: Int) -> Int { Int(bytes[index]) << 8 | Int(bytes[index + 1]) }
        func long(_ index: Int) -> Int { word(index) << 16 | word(index + 2) }
        guard let huff = records.first, huff.count >= 24, bytes[huff].starts(with: "HUFF".utf8),
              long(huff.lowerBound + 4) == 24 else { throw Self.invalid }
        let first = huff.lowerBound + long(huff.lowerBound + 8)
        let second = huff.lowerBound + long(huff.lowerBound + 12)
        guard first + 1024 <= huff.upperBound, second + 256 <= huff.upperBound else { throw Self.invalid }
        for i in 0..<256 { prefixes.append(long(first + i * 4)) }
        for i in 0..<32 { bounds.append((long(second + i * 8), long(second + i * 8 + 4))) }
        var total = 0
        for record in records.dropFirst() {
            let base = record.lowerBound
            guard record.count >= 16, bytes[record].starts(with: "CDIC".utf8), long(base + 4) == 16 else { throw Self.invalid }
            let count = long(base + 8), bits = long(base + 12)
            guard count > phrases.count, count <= 1_048_576, bits <= 20, total == 0 || total == count else { throw Self.invalid }
            total = count
            let entries = min(count - phrases.count, 1 << bits)
            let table = base + 16
            guard table + entries * 2 <= record.upperBound else { throw Self.invalid }
            for i in 0..<entries {
                let start = table + word(table + i * 2)
                guard start >= table + entries * 2, start + 2 <= record.upperBound else { throw Self.invalid }
                let header = word(start), end = start + 2 + (header & 0x7fff)
                guard end > start + 2, end <= record.upperBound else { throw Self.invalid }
                phrases.append(Phrase(range: start + 2..<end, literal: header & 0x8000 != 0))
            }
        }
        guard total > 0, phrases.count == total else { throw Self.invalid }
    }

    func decode(_ payload: [UInt8], limit: Int) throws -> [UInt8] {
        var output: [UInt8] = []
        try expand(payload[...], into: &output, limit: limit)
        return output
    }

    private func expand(_ input: ArraySlice<UInt8>, into output: inout [UInt8], limit: Int) throws {
        var bits = 0, buffer = 0, index = input.startIndex
        while bits > 0 || index < input.endIndex {
            guard budget > 0 else { throw MOBIError.limitExceeded("HUFF 解码工作量超过限制。") }
            budget -= 1
            while bits < 32 && index < input.endIndex {
                buffer = (buffer << 8) | Int(input[index]); bits += 8; index += 1
            }
            // 末尾不足一个码字的填充位不产生字典索引。
            let window = (bits < 32 ? buffer << (32 - bits) : buffer >> (bits - 32)) & 0xffff_ffff
            let entry = prefixes[window >> 24]
            var length = entry & 31, maximum = entry >> 8
            guard length > 0 else { throw Self.invalid }
            if entry & 0x80 == 0 {
                while length <= 32 && window >> (32 - length) < bounds[length].0 { length += 1 }
                guard length <= 32 else { throw Self.invalid }
                maximum = bounds[length].1
            }
            if length > bits { break }
            let id = maximum - (window >> (32 - length))
            guard phrases.indices.contains(id) else { throw Self.invalid }
            bits -= length
            let phrase = phrases[id]
            if phrase.literal {
                guard phrase.range.count <= limit - output.count else { throw MOBIError.limitExceeded("HUFF 正文超过限制。") }
                output.append(contentsOf: bytes[phrase.range])
            } else {
                guard active.count < 32, active.insert(id).inserted else { throw Self.invalid }
                defer { active.remove(id) }
                try expand(bytes[phrase.range], into: &output, limit: limit)
            }
        }
    }
}
