import Foundation
import zlib

/// 轻量原生 PDF 对象模型：保留原始对象（含压缩流、对象流、OCG 字典、表单字段与批注），
/// 用于页面编辑时的对象级克隆与重建，避免 PDFKit 重写时剥离目录级图层或压平页面标记内容。
indirect enum RawPDFValue: Equatable {
    case null
    case boolean(Bool)
    case number(String)
    case name(String)
    case string(Data)
    case array([RawPDFValue])
    case dictionary([String: RawPDFValue])
    case stream(dictionary: [String: RawPDFValue], data: Data)
    case reference(Int)

    var dictionaryValue: [String: RawPDFValue]? {
        switch self {
        case .dictionary(let dict): return dict
        case .stream(let dict, _): return dict
        default: return nil
        }
    }

    var integerValue: Int? {
        guard case .number(let raw) = self else { return nil }
        return Int(raw)
    }

    var nameValue: String? {
        guard case .name(let name) = self else { return nil }
        return name
    }

    var referenceValue: Int? {
        guard case .reference(let number) = self else { return nil }
        return number
    }

    var arrayValue: [RawPDFValue]? {
        guard case .array(let items) = self else { return nil }
        return items
    }
}

enum RawPDFError: LocalizedError {
    case encrypted
    case malformed(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .encrypted: return "PDF 已加密，无法进行对象级编辑。"
        case .malformed(let reason): return "PDF 结构解析失败：\(reason)"
        case .unsupported(let reason): return "PDF 使用了暂不支持的压缩/结构：\(reason)"
        }
    }
}

/// 原始 PDF 解析器：支持传统 xref 表与 PDF 1.5 交叉引用流、对象流（FlateDecode + PNG/TIFF 预测）。
final class RawPDFSource {
    let data: Data
    private let bytes: [UInt8]
    private enum XRefEntry {
        case offset(Int)
        case compressed(stream: Int, index: Int)
    }
    private var entries: [Int: XRefEntry] = [:]
    private var cache: [Int: RawPDFValue] = [:]
    private var objectStreamCache: [Int: [Int: RawPDFValue]] = [:]
    private(set) var trailer: [String: RawPDFValue] = [:]

    init(data: Data) throws {
        guard data.count >= 16 else { throw RawPDFError.malformed("文件过短") }
        self.data = data
        self.bytes = [UInt8](data)
        guard String(decoding: bytes.prefix(5), as: UTF8.self) == "%PDF-" else {
            throw RawPDFError.malformed("缺少 PDF 文件头")
        }
        guard let startxref = Self.lastStartXRef(in: bytes) else { throw RawPDFError.malformed("缺少 startxref") }
        var visited = Set<Int>()
        try loadXRef(at: startxref, visited: &visited)
        if trailer["Encrypt"] != nil { throw RawPDFError.encrypted }
        guard let rootRef = trailer["Root"]?.referenceValue else { throw RawPDFError.malformed("缺少根目录引用") }
        let catalog = try object(rootRef)
        guard catalog.dictionaryValue?["Type"]?.nameValue == "Catalog" else {
            throw RawPDFError.malformed("根对象不是 Catalog")
        }
    }

    var catalogID: Int {
        get throws {
            guard let id = trailer["Root"]?.referenceValue else { throw RawPDFError.malformed("缺少根目录引用") }
            return id
        }
    }

    var catalog: [String: RawPDFValue] {
        get throws {
            guard let dict = try object(catalogID).dictionaryValue else { throw RawPDFError.malformed("Catalog 非字典") }
            return dict
        }
    }

    func dictionary(_ value: RawPDFValue?) throws -> [String: RawPDFValue]? {
        guard let value else { return nil }
        switch value {
        case .reference(let id): return try object(id).dictionaryValue
        case .dictionary, .stream: return value.dictionaryValue
        default: return nil
        }
    }

    func object(_ number: Int) throws -> RawPDFValue {
        if let cached = cache[number] { return cached }
        guard let entry = entries[number] else { throw RawPDFError.malformed("缺少对象 \(number)") }
        let value: RawPDFValue
        switch entry {
        case .offset(let offset):
            value = try parseIndirect(at: offset, expected: number)
        case .compressed(let streamNumber, _):
            let table = try loadObjectStream(streamNumber)
            guard let found = table[number] else { throw RawPDFError.malformed("对象流 \(streamNumber) 中缺少对象 \(number)") }
            value = found
        }
        cache[number] = value
        return value
    }

    // MARK: xref / trailer

    private static func lastStartXRef(in bytes: [UInt8]) -> Int? {
        guard bytes.count > 9 else { return nil }
        let needle = Array("startxref".utf8)
        var index = bytes.count - needle.count
        while index >= 0 {
            if Array(bytes[index..<(index + needle.count)]) == needle {
                var p = index + needle.count
                skipWhitespace(bytes, &p)
                // 解析失败必须回退继续向前扫描，否则同一位置重复匹配导致死循环。
                guard let number = parseUnsigned(bytes, &p) else { index -= 1; continue }
                return number
            }
            index -= 1
        }
        return nil
    }

    private static func skipWhitespace(_ bytes: [UInt8], _ p: inout Int) {
        while p < bytes.count {
            let b = bytes[p]
            if b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20 { p += 1; continue }
            if b == 0x25 { // comment
                while p < bytes.count && bytes[p] != 0x0A && bytes[p] != 0x0D { p += 1 }
                continue
            }
            break
        }
    }

    /// 对象号/偏移的合理上限，防止 xref 子段与 Index 的加法溢出。
    static let maxObjectNumber = 1 << 28

    private static func parseUnsigned(_ bytes: [UInt8], _ p: inout Int) -> Int? {
        var value = 0
        var digits = 0
        while p < bytes.count, bytes[p] >= 0x30, bytes[p] <= 0x39 {
            let digit = Int(bytes[p] - 0x30)
            guard value <= (Int.max - digit) / 10 else { return nil }
            value = value * 10 + digit
            p += 1; digits += 1
        }
        return digits > 0 ? value : nil
    }

    private func loadXRef(at offset: Int, visited: inout Set<Int>) throws {
        guard offset >= 0, offset < bytes.count, visited.insert(offset).inserted else { return }
        var p = offset
        Self.skipWhitespace(bytes, &p)
        guard p + 4 <= bytes.count else { throw RawPDFError.malformed("xref 偏移越界") }
        if Array(bytes[p..<(p + 4)]) == Array("xref".utf8) {
            p += 4
            Self.skipWhitespace(bytes, &p)
            while p + 7 <= bytes.count, Array(bytes[p..<(p + 7)]) != Array("trailer".utf8) {
                guard let start = Self.parseUnsigned(bytes, &p) else { throw RawPDFError.malformed("xref 子段无效") }
                Self.skipWhitespace(bytes, &p)
                guard let count = Self.parseUnsigned(bytes, &p) else { throw RawPDFError.malformed("xref 条目数无效") }
                guard start < Self.maxObjectNumber, count < Self.maxObjectNumber,
                      start + count < Self.maxObjectNumber else {
                    throw RawPDFError.malformed("xref 子段范围越界")
                }
                for index in 0..<count {
                    Self.skipWhitespace(bytes, &p)
                    let tokenStart = p
                    while p < bytes.count, !Self.isWhitespace(bytes[p]) { p += 1 }
                    let offsetToken = String(decoding: bytes[tokenStart..<p], as: UTF8.self)
                    Self.skipWhitespace(bytes, &p)
                    _ = Self.parseUnsigned(bytes, &p) // generation
                    Self.skipWhitespace(bytes, &p)
                    guard p < bytes.count else { throw RawPDFError.malformed("xref 条目不完整") }
                    let kind = bytes[p]; p += 1
                    if kind == UInt8(ascii: "n"), let entryOffset = Int(offsetToken),
                       entryOffset >= 0, entryOffset <= bytes.count {
                        entries[start + index] = entries[start + index] ?? .offset(entryOffset)
                    }
                }
                Self.skipWhitespace(bytes, &p)
            }
            guard p + 7 <= bytes.count, Array(bytes[p..<(p + 7)]) == Array("trailer".utf8) else {
                throw RawPDFError.malformed("缺少 trailer")
            }
            p += 7
            Self.skipWhitespace(bytes, &p)
            var parser = RawPDFSyntaxParser(bytes: bytes, position: p)
            let trailerValue = try parser.parseValue()
            guard let trailerDict = trailerValue.dictionaryValue else { throw RawPDFError.malformed("trailer 非字典") }
            mergeTrailer(trailerDict)
            if let xrefStm = trailerDict["XRefStm"]?.integerValue {
                try loadXRef(at: xrefStm, visited: &visited)
            }
            if let prev = trailerDict["Prev"]?.integerValue {
                try loadXRef(at: prev, visited: &visited)
            }
        } else {
            // 交叉引用流本身就是间接对象。
            guard let parsedStream = try? parseIndirect(at: offset, expected: nil) else {
                throw RawPDFError.malformed("无法解析交叉引用流 @\(offset)")
            }
            guard case .stream(let dict, let raw) = parsedStream else {
                throw RawPDFError.malformed("交叉引用流不是流对象 @\(offset)")
            }
            mergeTrailer(dict)
            guard let decoded = try decodeStream(dict: dict, raw: raw) else {
                throw RawPDFError.malformed("交叉引用流未编码")
            }
            try parseXRefStream(dict: dict, decoded: decoded)
            if let prev = dict["Prev"]?.integerValue {
                try loadXRef(at: prev, visited: &visited)
            }
        }
    }

    private func mergeTrailer(_ dict: [String: RawPDFValue]) {
        for (key, value) in dict where trailer[key] == nil { trailer[key] = value }
    }

    private func parseXRefStream(dict: [String: RawPDFValue], decoded: Data) throws {
        let bytes = [UInt8](decoded)
        guard let widthsArray = try resolvedArray(dict["W"])?.compactMap({ $0.integerValue }),
              widthsArray.count == 3 else { throw RawPDFError.malformed("交叉引用流缺少 /W") }
        // 单字段宽度上限 7：8 字节移位在 Int 内溢出会崩溃，且合法交叉引用流远小于此。
        guard widthsArray.allSatisfy({ (0...7).contains($0) }) else {
            throw RawPDFError.malformed("交叉引用流 /W 宽度越界")
        }
        let widths = widthsArray
        let rowLength = widths.reduce(0, +)
        guard rowLength > 0 else { throw RawPDFError.malformed("交叉引用流 /W 无效") }
        let size = dict["Size"]?.integerValue ?? 0
        guard size >= 0, size < Self.maxObjectNumber else { throw RawPDFError.malformed("交叉引用流 /Size 越界") }
        let indexPairs: [Int]
        if let indexArray = dict["Index"]?.arrayValue {
            indexPairs = indexArray.compactMap(\.integerValue)
        } else {
            indexPairs = [0, size]
        }
        guard indexPairs.count % 2 == 0 else { throw RawPDFError.malformed("交叉引用流 /Index 无效") }
        var cursor = 0
        for pair in stride(from: 0, to: indexPairs.count, by: 2) {
            let start = indexPairs[pair], count = indexPairs[pair + 1]
            guard start >= 0, count >= 0, start < Self.maxObjectNumber, count < Self.maxObjectNumber,
                  start + count < Self.maxObjectNumber else {
                throw RawPDFError.malformed("交叉引用流 /Index 范围越界")
            }
            for i in 0..<count {
                guard cursor + rowLength <= bytes.count else { throw RawPDFError.malformed("交叉引用流数据不完整") }
                // 每个字段必须从前一字段之后读取；全部从 cursor 起读会错位解析。
                func field(_ width: Int, at offset: Int) -> Int {
                    var value = 0
                    for j in 0..<width { value = (value << 8) | Int(bytes[cursor + offset + j]) }
                    return value
                }
                let type = widths[0] == 0 ? 1 : field(widths[0], at: 0)
                let f2 = field(widths[1], at: widths[0])
                let f3 = field(widths[2], at: widths[0] + widths[1])
                cursor += rowLength
                let number = start + i
                if type == 1, entries[number] == nil {
                    entries[number] = .offset(f2)
                } else if type == 2, entries[number] == nil {
                    entries[number] = .compressed(stream: f2, index: f3)
                }
            }
        }
    }

    private func loadObjectStream(_ number: Int) throws -> [Int: RawPDFValue] {
        if let cached = objectStreamCache[number] { return cached }
        let container = try object(number)
        guard case .stream(let dict, let raw) = container,
              let decoded = try decodeStream(dict: dict, raw: raw) else {
            throw RawPDFError.malformed("对象流 \(number) 无效")
        }
        let count = dict["N"]?.integerValue ?? 0
        let first = dict["First"]?.integerValue ?? 0
        let streamBytes = [UInt8](decoded)
        guard count >= 0, first >= 0, first <= streamBytes.count else {
            throw RawPDFError.malformed("对象流 \(number) /N 或 /First 越界")
        }
        var header = RawPDFSyntaxParser(bytes: streamBytes, position: 0)
        var pairs: [(Int, Int)] = []
        for _ in 0..<count {
            guard let objNumber = header.parseIntegerToken(), let offset = header.parseIntegerToken(),
                  objNumber > 0 else {
                throw RawPDFError.malformed("对象流 \(number) 头部无效")
            }
            // offset 相对 /First；越界或溢出（first + offset）都拒绝。
            guard offset >= 0, offset <= streamBytes.count - first else {
                throw RawPDFError.malformed("对象流 \(number) 对象偏移越界")
            }
            pairs.append((objNumber, offset))
        }
        var parsed: [Int: RawPDFValue] = [:]
        for (objNumber, offset) in pairs {
            var parser = RawPDFSyntaxParser(bytes: streamBytes, position: first + offset)
            parsed[objNumber] = try parser.parseValue()
        }
        objectStreamCache[number] = parsed
        // 同时把物化后的对象放入缓存，引用统一指向新的顶层对象。
        for (objNumber, value) in parsed { cache[objNumber] = value }
        return parsed
    }

    // MARK: 间接对象与流解码

    private func parseIndirect(at offset: Int, expected: Int?) throws -> RawPDFValue {
        guard offset >= 0, offset < bytes.count else { throw RawPDFError.malformed("对象偏移越界 @\(offset)") }
        var p = offset
        Self.skipWhitespace(bytes, &p)
        guard let number = Self.parseUnsigned(bytes, &p) else { throw RawPDFError.malformed("对象偏移无效 @\(offset)") }
        Self.skipWhitespace(bytes, &p)
        guard Self.parseUnsigned(bytes, &p) != nil else { throw RawPDFError.malformed("对象代次无效") }
        Self.skipWhitespace(bytes, &p)
        guard p + 3 <= bytes.count, Array(bytes[p..<(p + 3)]) == Array("obj".utf8) else {
            throw RawPDFError.malformed("缺少 obj 关键字 @\(offset)")
        }
        p += 3
        Self.skipWhitespace(bytes, &p)
        var parser = RawPDFSyntaxParser(bytes: bytes, position: p)
        let value = try parser.parseValue()
        if expected != nil, number != expected { throw RawPDFError.malformed("xref 指向对象 \(number)，期望 \(expected!)") }
        Self.skipWhitespace(bytes, &parser.position)
        if case .dictionary(let dict) = value,
           parser.position + 6 <= bytes.count,
           Array(bytes[parser.position..<(parser.position + 6)]) == Array("stream".utf8) {
            var q = parser.position + 6
            if q < bytes.count, bytes[q] == 0x0D { q += 1 }
            if q < bytes.count, bytes[q] == 0x0A { q += 1 }
            let length: Int?
            if let direct = dict["Length"]?.integerValue {
                length = direct
            } else if let ref = dict["Length"]?.referenceValue {
                length = try object(ref).integerValue
            } else {
                length = nil
            }
            var raw: Data
            // Length 必须落在剩余文件长度内（q + length 直接相加会在超大 Length 时溢出）。
            if let length, length >= 0, length <= bytes.count - q {
                raw = Data(bytes[q..<(q + length)])
            } else {
                // 回退：查找 endstream。
                let needle = Array("endstream".utf8)
                guard let end = Self.find(needle, in: bytes, from: q) else { throw RawPDFError.malformed("流缺少 endstream") }
                var endTrimmed = end
                if endTrimmed > q, bytes[endTrimmed - 1] == 0x0A { endTrimmed -= 1 }
                if endTrimmed > q, bytes[endTrimmed - 1] == 0x0D { endTrimmed -= 1 }
                raw = Data(bytes[q..<endTrimmed])
            }
            return .stream(dictionary: dict, data: raw)
        }
        return value
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, haystack.count >= needle.count else { return nil }
        var i = start
        let limit = haystack.count - needle.count
        while i <= limit {
            var match = true
            for j in 0..<needle.count where haystack[i + j] != needle[j] { match = false; break }
            if match { return i }
            i += 1
        }
        return nil
    }

    private func decodeStream(dict: [String: RawPDFValue], raw: Data) throws -> Data? {
        let filterNames: [String]
        if let name = dict["Filter"]?.nameValue { filterNames = [name] }
        else if let array = dict["Filter"]?.arrayValue { filterNames = array.compactMap(\.nameValue) }
        else { return raw }
        guard !filterNames.isEmpty else { return raw }
        var result = raw
        for (index, filter) in filterNames.enumerated() {
            switch filter {
            case "FlateDecode", "Fl":
                result = try Self.inflateZlib(result)
                var parameters: [String: RawPDFValue]?
                if let p = try dictionary(dict["DecodeParms"]) { parameters = p }
                else if let array = try resolvedArray(dict["DecodeParms"]), index < array.count {
                    parameters = try dictionary(array[index])
                }
                if let parameters, let predictor = parameters["Predictor"]?.integerValue, predictor >= 10 {
                    let columns = parameters["Columns"]?.integerValue ?? 1
                    let colors = parameters["Colors"]?.integerValue ?? 1
                    let bits = parameters["BitsPerComponent"]?.integerValue ?? 8
                    // 参数越界会让 rowBytes = columns * bytesPerPixel 溢出崩溃。
                    guard columns > 0, columns <= 65_535, colors > 0, colors <= 4, bits > 0, bits <= 32 else {
                        throw RawPDFError.unsupported("PNG 预测器参数越界")
                    }
                    let bpp = max(1, (colors * bits + 7) / 8)
                    result = try Self.removePNGPredictor(result, columns: columns, bytesPerPixel: bpp)
                }
            case "ASCIIHexDecode", "AHx":
                result = Self.decodeASCIIHex(result)
            default:
                throw RawPDFError.unsupported("流过滤器 \(filter)")
            }
        }
        return result
    }

    private func resolvedArray(_ value: RawPDFValue?) throws -> [RawPDFValue]? {
        guard let value else { return nil }
        if case .reference(let id) = value { return try object(id).arrayValue }
        return value.arrayValue
    }

    private static func decodeASCIIHex(_ data: Data) -> Data {
        let hex = data.prefix { $0 != UInt8(ascii: ">") }.filter { !isWhitespace($0) }
        var output = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(after: i)
            var value = hexValue(hex[i]) << 4
            if next < hex.endIndex { value |= hexValue(hex[next]); i = hex.index(after: next) } else { i = next }
            output.append(UInt8(value))
        }
        return output
    }

    private static func hexValue(_ c: UInt8) -> UInt8 {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x41 + 10
        case 0x61...0x66: return c - 0x61 + 10
        default: return 0
        }
    }

    /// 单个流解压输出上限，防御 zlib 炸弹耗尽内存。
    static let maxDecompressedBytes = 64 * 1024 * 1024

    static func inflateZlib(_ data: Data) throws -> Data {
        let input = [UInt8](data)
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw RawPDFError.unsupported("zlib 初始化失败")
        }
        defer { inflateEnd(&stream) }
        var output = Data()
        var limitExceeded = false
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let status: Int32 = input.withUnsafeBufferPointer { source in
            chunk.withUnsafeMutableBufferPointer { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.baseAddress)
                stream.avail_in = uInt(source.count)
                var result: Int32 = Z_OK
                while true {
                    stream.next_out = destination.baseAddress
                    stream.avail_out = uInt(destination.count)
                    result = zlib.inflate(&stream, Z_NO_FLUSH)
                    let produced = destination.count - Int(stream.avail_out)
                    if produced > 0 {
                        guard output.count + produced <= maxDecompressedBytes else {
                            limitExceeded = true
                            return Z_DATA_ERROR
                        }
                        output.append(destination.baseAddress!, count: produced)
                    }
                    if result == Z_STREAM_END { return Z_STREAM_END }
                    if result != Z_OK && result != Z_BUF_ERROR { return result }
                    if stream.avail_in == 0 && produced == 0 { return Z_DATA_ERROR }
                }
            }
        }
        if limitExceeded { throw RawPDFError.unsupported("解压后数据超过 \(maxDecompressedBytes) 字节上限") }
        guard status == Z_STREAM_END else { throw RawPDFError.unsupported("FlateDecode 数据损坏") }
        return output
    }

    private static func removePNGPredictor(_ data: Data, columns: Int, bytesPerPixel: Int) throws -> Data {
        guard columns > 0, columns <= 65_535, bytesPerPixel > 0, bytesPerPixel <= 32 else {
            throw RawPDFError.unsupported("PNG 预测器参数越界")
        }
        let rowBytes = columns * bytesPerPixel
        guard rowBytes > 0 else { return data }
        let bytes = [UInt8](data)
        let rowStride = rowBytes + 1
        guard bytes.count % rowStride == 0 else { throw RawPDFError.unsupported("PNG 预测行长度不匹配") }
        var previous = [UInt8](repeating: 0, count: rowBytes)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count / rowStride * rowBytes)
        for rowStart in Swift.stride(from: 0, to: bytes.count, by: rowStride) {
            let filter = bytes[rowStart]
            var current = [UInt8](bytes[(rowStart + 1)..<(rowStart + 1 + rowBytes)])
            for i in 0..<rowBytes {
                let left = i >= bytesPerPixel ? current[i - bytesPerPixel] : 0
                let up = previous[i]
                let upLeft = i >= bytesPerPixel ? previous[i - bytesPerPixel] : 0
                let base = Int(current[i])
                var addend = 0
                switch filter {
                case 0: break
                case 1: addend = Int(left)
                case 2: addend = Int(up)
                case 3: addend = (Int(left) + Int(up)) / 2
                case 4:
                    let p = Int(left) + Int(up) - Int(upLeft)
                    let pa = abs(p - Int(left)), pb = abs(p - Int(up)), pc = abs(p - Int(upLeft))
                    addend = pa <= pb && pa <= pc ? Int(left) : (pb <= pc ? Int(up) : Int(upLeft))
                default: throw RawPDFError.unsupported("PNG 预测器 \(filter)")
                }
                current[i] = UInt8((base + addend) & 0xFF)
            }
            output.append(contentsOf: current)
            previous = current
        }
        return Data(output)
    }

    private static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20
    }
}

/// PDF 值语法解析器。
fileprivate struct RawPDFSyntaxParser {
    /// 嵌套深度上限：深层嵌套的数组/字典会线性消耗栈，必须显式拒绝。
    static let maxDepth = 64

    let bytes: [UInt8]
    var position: Int
    private var depth = 0

    fileprivate init(bytes: [UInt8], position: Int) {
        self.bytes = bytes
        self.position = position
    }

    mutating func skipWhitespace() {
        while position < bytes.count {
            let b = bytes[position]
            if b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20 { position += 1; continue }
            if b == 0x25 {
                while position < bytes.count, bytes[position] != 0x0A, bytes[position] != 0x0D { position += 1 }
                continue
            }
            break
        }
    }

    mutating func parseIntegerToken() -> Int? {
        skipWhitespace()
        let start = position
        guard position < bytes.count else { return nil }
        if bytes[position] == 0x2B || bytes[position] == 0x2D { position += 1 }
        let digitStart = position
        while position < bytes.count, bytes[position] >= 0x30, bytes[position] <= 0x39 { position += 1 }
        guard position > digitStart else { return nil }
        return Int(String(decoding: bytes[start..<position], as: UTF8.self))
    }

    mutating func parseValue() throws -> RawPDFValue {
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else { throw RawPDFError.malformed("值嵌套深度超过上限") }
        skipWhitespace()
        guard position < bytes.count else { throw RawPDFError.malformed("意外的值结尾") }
        let b = bytes[position]
        switch b {
        case UInt8(ascii: "/"):
            position += 1
            return .name(parseName())
        case UInt8(ascii: "("):
            position += 1
            return .string(parseLiteralString())
        case UInt8(ascii: "<"):
            if position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: "<") {
                position += 2
                var dict: [String: RawPDFValue] = [:]
                while true {
                    skipWhitespace()
                    guard position < bytes.count else { throw RawPDFError.malformed("字典未闭合") }
                    if bytes[position] == UInt8(ascii: ">"), position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: ">") {
                        position += 2
                        return .dictionary(dict)
                    }
                    guard bytes[position] == UInt8(ascii: "/") else { throw RawPDFError.malformed("字典键不是名称") }
                    position += 1
                    let key = parseName()
                    let value = try parseValue()
                    dict[key] = value
                }
            }
            position += 1
            return .string(parseHexString())
        case UInt8(ascii: "["):
            position += 1
            var items: [RawPDFValue] = []
            while true {
                skipWhitespace()
                guard position < bytes.count else { throw RawPDFError.malformed("数组未闭合") }
                if bytes[position] == UInt8(ascii: "]") { position += 1; return .array(items) }
                items.append(try parseValue())
            }
        case UInt8(ascii: "]"):
            throw RawPDFError.malformed("意外的 ]")
        case UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."), 0x30...0x39:
            let start = position
            let raw = parseNumberToken()
            // 尝试识别间接引用 n g R（仅无小数/指数的整数）。
            if Int(raw) != nil {
                let afterFirst = position
                skipWhitespace()
                let genStart = position
                while position < bytes.count, bytes[position] >= 0x30, bytes[position] <= 0x39 { position += 1 }
                if position > genStart {
                    skipWhitespace()
                    if position < bytes.count, bytes[position] == UInt8(ascii: "R"),
                       position + 1 >= bytes.count || RawPDFSyntaxParser.isDelimiterOrWhitespace(bytes[position + 1]),
                       let objectNumber = Int(raw) {
                        position += 1
                        return .reference(objectNumber)
                    }
                }
                position = afterFirst
            }
            _ = start
            return .number(raw)
        default:
            let tokenStart = position
            while position < bytes.count, !Self.isDelimiterOrWhitespace(bytes[position]) { position += 1 }
            guard position > tokenStart else { throw RawPDFError.malformed("无法识别的字节 \(b) @\(position)") }
            let token = String(decoding: bytes[tokenStart..<position], as: UTF8.self)
            switch token {
            case "true": return .boolean(true)
            case "false": return .boolean(false)
            case "null": return .null
            default: throw RawPDFError.malformed("未知关键字 \(token)")
            }
        }
    }

    private mutating func parseNumberToken() -> String {
        let start = position
        while position < bytes.count, !Self.isDelimiterOrWhitespace(bytes[position]) { position += 1 }
        return String(decoding: bytes[start..<position], as: UTF8.self)
    }

    private mutating func parseName() -> String {
        var rawBytes: [UInt8] = []
        while position < bytes.count, !Self.isDelimiterOrWhitespace(bytes[position]) {
            let b = bytes[position]
            if b == UInt8(ascii: "#"), position + 2 < bytes.count,
               let hi = Self.hexNibble(bytes[position + 1]), let lo = Self.hexNibble(bytes[position + 2]) {
                rawBytes.append(hi << 4 | lo)
                position += 3
            } else {
                rawBytes.append(b); position += 1
            }
        }
        var scalars = String.UnicodeScalarView()
        for byte in rawBytes { scalars.append(UnicodeScalar(byte)) }
        return String(scalars)
    }

    private mutating func parseLiteralString() -> Data {
        var output = Data()
        var depth = 1
        while position < bytes.count {
            let b = bytes[position]; position += 1
            if b == UInt8(ascii: "\\") {
                guard position < bytes.count else { break }
                let escaped = bytes[position]; position += 1
                switch escaped {
                case 0x6E: output.append(0x0A)
                case 0x72: output.append(0x0D)
                case 0x74: output.append(0x09)
                case 0x62: output.append(0x08)
                case 0x66: output.append(0x0C)
                case 0x0A: break
                case 0x0D:
                    if position < bytes.count, bytes[position] == 0x0A { position += 1 }
                case 0x30...0x37:
                    var value = Int(escaped - 0x30)
                    for _ in 0..<2 where position < bytes.count && bytes[position] >= 0x30 && bytes[position] <= 0x37 {
                        value = value * 8 + Int(bytes[position] - 0x30); position += 1
                    }
                    output.append(UInt8(value & 0xFF))
                default: output.append(escaped)
                }
            } else if b == UInt8(ascii: "(") {
                depth += 1; output.append(b)
            } else if b == UInt8(ascii: ")") {
                depth -= 1
                if depth == 0 { return output }
                output.append(b)
            } else {
                output.append(b)
            }
        }
        return output
    }

    private mutating func parseHexString() -> Data {
        var output = Data()
        var high: UInt8?
        while position < bytes.count {
            let b = bytes[position]; position += 1
            if b == UInt8(ascii: ">") { break }
            guard let nibble = Self.hexNibble(b) else { continue }
            if let existing = high {
                output.append(existing << 4 | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        if let high { output.append(high << 4) }
        return output
    }

    private static func hexNibble(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }

    private static func isDelimiterOrWhitespace(_ b: UInt8) -> Bool {
        switch b {
        case 0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20,
             0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25:
            return true
        default:
            return false
        }
    }
}

/// 面向页面编辑的原生对象克隆/汇编器。
struct RawPDFPageInfo {
    let objectNumber: Int
    let dictionary: [String: RawPDFValue]
    /// 自页树祖先继承的属性（Resources/MediaBox/CropBox/Rotate）。
    let inherited: [String: RawPDFValue]
}

final class RawPDFAssembler {
    private enum Key: Hashable { case source(ObjectIdentifier, Int) }
    private let objectsLock = NSLock()

    private var source: RawPDFSource? // 主数据源（用于测试/调试）
    private var sources: [ObjectIdentifier: RawPDFSource] = [:]
    private var mapping: [Key: Int] = [:]
    private var objects: [Int: RawPDFValue] = [:]
    /// 每个来源文档克隆出的顶层对象号，用于仅重写来源链接而不影响目标文档。
    private var ownedObjectIDs: [ObjectIdentifier: Set<Int>] = [:]
    private var nextID = 1
    private var pagesRootID = 0
    private var baseCatalogSource: RawPDFSource?
    private var baseCatalogID = 0

    /// 页对象回调：在克隆前可修改页面字典（注入继承属性、Parent、旋转/裁剪覆盖、过滤失效链接）。
    private var pageMutators: [ObjectIdentifier: [Int: (inout [String: RawPDFValue]) throws -> Void]] = [:]
    private var selectedPages: [ObjectIdentifier: [Int]] = [:]

    init(mainSource: RawPDFSource? = nil) {
        self.source = mainSource
        if let mainSource { sources[ObjectIdentifier(mainSource)] = mainSource }
    }

    private func register(_ source: RawPDFSource) {
        sources[ObjectIdentifier(source)] = source
    }

    private func reserve(_ value: RawPDFValue = .null) -> Int {
        let id = nextID; nextID += 1
        objects[id] = value
        return id
    }

    private func key(_ source: RawPDFSource, _ number: Int) -> Key {
        .source(ObjectIdentifier(source), number)
    }

    // MARK: 页面树读取

    static func pages(in source: RawPDFSource) throws -> [RawPDFPageInfo] {
        let catalog = try source.catalog
        guard let pagesRef = catalog["Pages"]?.referenceValue else { throw RawPDFError.malformed("Catalog 缺少 /Pages") }
        var result: [RawPDFPageInfo] = []
        var seen = Set<Int>()
        try walkPages(source, node: pagesRef, inherited: [:], result: &result, seen: &seen)
        return result
    }

    /// 页树递归深度上限：每层还要解析子对象，协作线程栈较小，上限须保守。
    static let maxPageTreeDepth = 64

    private static func walkPages(
        _ source: RawPDFSource, node: Int, inherited: [String: RawPDFValue],
        result: inout [RawPDFPageInfo], seen: inout Set<Int>, depth: Int = 0
    ) throws {
        guard depth < maxPageTreeDepth else { throw RawPDFError.malformed("页树嵌套深度超过上限") }
        guard seen.insert(node).inserted else { throw RawPDFError.malformed("页树存在循环") }
        guard let dict = try source.dictionary(.reference(node)) else { throw RawPDFError.malformed("页树节点 \(node) 非字典") }
        let inheritedKeys = ["Resources", "MediaBox", "CropBox", "Rotate"]
        var effectiveInherited = inherited
        if dict["Type"]?.nameValue == "Pages" || dict["Kids"] != nil {
            for key in inheritedKeys { if let value = dict[key] { effectiveInherited[key] = value } }
            guard let kids = dict["Kids"]?.arrayValue else { throw RawPDFError.malformed("Pages 缺少 /Kids") }
            for kid in kids {
                guard let ref = kid.referenceValue else { throw RawPDFError.malformed("Kids 含非引用项") }
                try walkPages(source, node: ref, inherited: effectiveInherited, result: &result, seen: &seen, depth: depth + 1)
            }
        } else {
            var pageInherited: [String: RawPDFValue] = [:]
            for key in inheritedKeys where dict[key] == nil {
                if let value = inherited[key] { pageInherited[key] = value }
            }
            result.append(RawPDFPageInfo(objectNumber: node, dictionary: dict, inherited: pageInherited))
        }
    }

    // MARK: 文档构建接口

    /// 以某个已有文档的 Catalog 为基础新建页树（合并、删除、移动、旋转、裁剪）。
    func begin(
        baseCatalogOf base: RawPDFSource,
        selectedPages pages: [RawPDFPageInfo],
        mutators: [ObjectIdentifier: [Int: (inout [String: RawPDFValue]) throws -> Void]] = [:],
        selectedNumbers: [ObjectIdentifier: [Int]] = [:]
    ) throws -> Int {
        register(base)
        baseCatalogSource = base
        baseCatalogID = try base.catalogID
        self.pageMutators = mutators
        self.selectedPages = selectedNumbers
        let catalogNewID = reserve()
        precondition(catalogNewID == 1)
        mapping[key(base, try base.catalogID)] = catalogNewID
        pagesRootID = reserve()
        if let oldPages = try base.catalog["Pages"]?.referenceValue {
            mapping[key(base, oldPages)] = pagesRootID
        }
        // 先为选中页预留新对象号，Catalog 的 Outlines/Names 等若引用页面将复用同一映射。
        try preparePageMappings(pages, from: base)
        var clonedCatalog: [String: RawPDFValue] = [:]
        let sourceCatalog = try base.catalog
        for (k, v) in sourceCatalog where k != "Pages" {
            clonedCatalog[k] = try cloneValue(v, from: base)
        }
        clonedCatalog["Pages"] = .reference(pagesRootID)
        objects[catalogNewID] = .dictionary(clonedCatalog)
        try populatePages(pages, from: base)
        objects[pagesRootID] = .dictionary([
            "Type": .name("Pages"),
            "Kids": .array(pages.map { page in .reference(mapping[key(base, page.objectNumber)]!) }),
            "Count": .number(String(pages.count))
        ])
        return catalogNewID
    }

    /// 以最小 Catalog 提取页面（保留 OCProperties 与 AcroForm）。
    func beginExtract(from source: RawPDFSource, selectedPages pages: [RawPDFPageInfo]) throws -> Int {
        register(source)
        self.source = source
        let sourceCatalog = try source.catalog
        let catalogNewID = reserve()
        pagesRootID = reserve()
        mapping[key(source, sourceCatalog["Pages"]?.referenceValue ?? -1)] = pagesRootID
        self.selectedPages[ObjectIdentifier(source)] = pages.map(\.objectNumber)
        try preparePageMappings(pages, from: source)
        var catalog: [String: RawPDFValue] = [
            "Type": .name("Catalog"),
            "Pages": .reference(pagesRootID)
        ]
        // Catalog 级保真对象：图层定义、表单、书签大纲、命名目的地等。
        // 页面内的批注/字段通过引用共享同一映射；旧 Pages 根指向新页树根。
        for key in ["OCProperties", "AcroForm", "Outlines", "Names", "Dests", "Lang", "ViewerPreferences", "MarkInfo", "OutputIntents"] {
            if let value = sourceCatalog[key] {
                catalog[key] = try cloneValue(value, from: source)
            }
        }
        objects[catalogNewID] = .dictionary(catalog)
        try populatePages(pages, from: source)
        objects[pagesRootID] = .dictionary([
            "Type": .name("Pages"),
            "Kids": .array(pages.map { page in .reference(mapping[key(source, page.objectNumber)]!) }),
            "Count": .number(String(pages.count))
        ])
        return catalogNewID
    }

    /// 合并时追加另一来源文档的页对象到现有新页树。
    func appendPages(_ pages: [RawPDFPageInfo], from source: RawPDFSource) throws {
        register(source)
        selectedPages[ObjectIdentifier(source)] = pages.map(\.objectNumber)
        try preparePageMappings(pages, from: source)
        try populatePages(pages, from: source)
        guard var root = objects[pagesRootID]?.dictionaryValue else { throw RawPDFError.malformed("页树根缺失") }
        var kids = root["Kids"]?.arrayValue ?? []
        kids.append(contentsOf: pages.map { page in .reference(mapping[key(source, page.objectNumber)]!) })
        root["Kids"] = .array(kids)
        root["Count"] = .number(String(kids.count))
        objects[pagesRootID] = .dictionary(root)
    }

    private func preparePageMappings(_ pages: [RawPDFPageInfo], from source: RawPDFSource) throws {
        for page in pages {
            let k = key(source, page.objectNumber)
            if mapping[k] == nil { mapping[k] = reserve(.null) }
        }
    }

    private func populatePages(_ pages: [RawPDFPageInfo], from source: RawPDFSource) throws {
        for page in pages {
            let sourceKey = key(source, page.objectNumber)
            guard let newID = mapping[sourceKey] else { throw RawPDFError.malformed("页面未预留映射") }
            var rawDict = page.dictionary
            rawDict.removeValue(forKey: "Parent")
            for (k, v) in page.inherited where rawDict[k] == nil { rawDict[k] = v }
            if let mutator = pageMutators[ObjectIdentifier(source)]?[page.objectNumber] {
                try mutator(&rawDict)
            }
            // 过滤指向未包含页面的显式 GoTo 链接（提取/删除）。
            if let selected = selectedPages[ObjectIdentifier(source)],
               let annots = rawDict["Annots"]?.arrayValue {
                let allowed = Set(selected)
                var kept: [RawPDFValue] = []
                for annot in annots {
                    if try Self.isLinkTargetingOmittedPage(annot, source: source, allowed: allowed) { continue }
                    kept.append(annot)
                }
                if kept.isEmpty { rawDict.removeValue(forKey: "Annots") } else { rawDict["Annots"] = .array(kept) }
            }
            // 仅克隆原始值中的旧引用；Parent 在克隆完成后写入新页树根引用。
            var cloned = try cloneValue(.dictionary(rawDict), from: source)
            if var dict = cloned.dictionaryValue {
                dict["Parent"] = .reference(pagesRootID)
                cloned = .dictionary(dict)
            }
            objects[newID] = cloned
        }
    }

    private static func isLinkTargetingOmittedPage(_ annot: RawPDFValue, source: RawPDFSource, allowed: Set<Int>) throws -> Bool {
        guard let dict = try source.dictionary(annot), dict["Subtype"]?.nameValue == "Link" else { return false }
        var destinations: [RawPDFValue] = []
        if let dest = dict["Dest"] { destinations.append(dest) }
        if let actionDict = try source.dictionary(dict["A"]), actionDict["S"]?.nameValue == "GoTo", let d = actionDict["D"] {
            destinations.append(d)
        }
        for dest in destinations {
            let resolved: RawPDFValue
            if case .reference(let id) = dest { resolved = try source.object(id) } else { resolved = dest }
            if let array = resolved.arrayValue, case .reference(let pageRef)? = array.first, !allowed.contains(pageRef) {
                return true
            }
        }
        return false
    }

    // MARK: 跨文档资源合并

    /// 把另一文档的 OCProperties、AcroForm 合并进当前 Catalog。
    func mergeDocumentLevelResources(from source: RawPDFSource, catalogID: Int = 1) throws {
        register(source)
        guard var catalog = objects[catalogID]?.dictionaryValue else { throw RawPDFError.malformed("目标 Catalog 缺失") }
        let sourceCatalog = try source.catalog

        if let sourceOC = sourceCatalog["OCProperties"] {
            let sourceCloned = try cloneValue(sourceOC, from: source)
            let sourceDict = try resolvedDictionary(sourceCloned)
            if let targetOCValue = catalog["OCProperties"] {
                let targetDict = try resolvedDictionary(targetOCValue)
                let merged = Self.mergeOCProperties(target: targetDict, source: sourceDict)
                let newID = reserve(.dictionary(merged))
                catalog["OCProperties"] = .reference(newID)
            } else {
                let newID = reserve(.dictionary(sourceDict))
                catalog["OCProperties"] = .reference(newID)
            }
        }

        if let sourceFormValue = sourceCatalog["AcroForm"] {
            let sourceForm = try cloneValue(sourceFormValue, from: source)
            let sourceDict = try resolvedDictionary(sourceForm)
            if let targetFormValue = catalog["AcroForm"] {
                var targetForm = try resolvedDictionary(targetFormValue)
                let targetFields = targetForm["Fields"]?.arrayValue ?? []
                let sourceFields = sourceDict["Fields"]?.arrayValue ?? []
                var seenFields = Set(targetFields.compactMap(\.referenceValue))
                var existingNames = Set<String>()
                for field in targetFields {
                    for name in try Self.qualifiedFieldNames(field, parentPrefix: "", in: self) {
                        existingNames.insert(Self.normalizedFieldName(name))
                    }
                }
                var mergedFields = targetFields
                for field in sourceFields {
                    if let ref = field.referenceValue, seenFields.contains(ref) { continue }
                    if let ref = field.referenceValue { seenFields.insert(ref) }
                    // 以完整限定名为准：子树只要与目标任意深层字段重名，就重命名来源分支最上层 /T，
                    // 使所有后代路径（如 form.user.name → form_2.user.name）一致避开冲突。
                    try Self.disambiguateFieldTree(field, parentPrefix: "", usedNames: &existingNames, in: self)
                    mergedFields.append(field)
                }
                targetForm["Fields"] = .array(mergedFields)
                if targetForm["DR"] == nil, let dr = sourceDict["DR"] { targetForm["DR"] = dr }
                if targetForm["DA"] == nil, let da = sourceDict["DA"] { targetForm["DA"] = da }
                let newID = reserve(.dictionary(targetForm))
                catalog["AcroForm"] = .reference(newID)
            } else {
                let newID = reserve(.dictionary(sourceDict))
                catalog["AcroForm"] = .reference(newID)
            }
        }

        // 合并命名目的地（/Names/Dests、/Names/Destinations、顶层 /Dests）。
        // 解析目标已有树时异常必须上抛：吞掉异常会把目标命名目的地静默覆盖为合并结果。
        if let sourceNames = sourceCatalog["Names"] {
            let cloned = try cloneValue(sourceNames, from: source)
            let sourceDict = try resolvedDictionary(cloned)
            var targetNames = try catalog["Names"].flatMap { try resolvedDictionary($0) } ?? [:]
            var destRenames: [String: String] = [:]
            for treeKey in ["Dests", "Destinations"] {
                if let sourceTree = sourceDict[treeKey] {
                    let sourceEntries = try Self.nameTreeEntries(sourceTree, in: self)
                    var targetEntries: [(key: String, value: RawPDFValue)] = []
                    if let targetTree = targetNames[treeKey] {
                        targetEntries = try Self.nameTreeEntries(targetTree, in: self)
                    }
                    var occupied = Set(targetEntries.map(\.key))
                    var renamed: [(key: String, value: RawPDFValue)] = []
                    for entry in sourceEntries {
                        var key = entry.key
                        if occupied.contains(key) || destRenames[key] != nil && destRenames[key] != key {
                            if let existing = destRenames[key], occupied.contains(existing) == false, existing != key {
                                key = existing
                            } else {
                                var suffix = 2
                                var candidate = "\(entry.key)_\(suffix)"
                                while occupied.contains(candidate) || destRenames.values.contains(candidate) {
                                    suffix += 1
                                    candidate = "\(entry.key)_\(suffix)"
                                }
                                key = candidate
                            }
                            destRenames[entry.key] = key
                        }
                        occupied.insert(key)
                        renamed.append((key, entry.value))
                    }
                    // 不冲突时保留来源条目；冲突项采用稳定后缀并重写来源内命名目标引用。
                    let merged = targetEntries + renamed.filter { entry in !targetEntries.contains { $0.key == entry.key } }
                    let ordered = merged.sorted { $0.key < $1.key }
                    let newID = reserve(.dictionary(["Names": .array(ordered.flatMap { [.string(Data($0.key.utf8)), $0.value] })]))
                    targetNames[treeKey] = .reference(newID)
                }
            }
            let newID = reserve(.dictionary(targetNames))
            catalog["Names"] = .reference(newID)
            if !destRenames.isEmpty {
                rewriteOwnedDestinations(in: source, renames: destRenames)
            }
        }
        if let sourceDests = sourceCatalog["Dests"] {
            let cloned = try cloneValue(sourceDests, from: source)
            let sourceDict = try resolvedDictionary(cloned)
            var targetDests = try catalog["Dests"].flatMap { try resolvedDictionary($0) } ?? [:]
            var renames: [String: String] = [:]
            for name in sourceDict.keys.sorted() {
                var key = name
                if targetDests[key] != nil {
                    var suffix = 2
                    key = "\(name)_\(suffix)"
                    while targetDests[key] != nil {
                        suffix += 1
                        key = "\(name)_\(suffix)"
                    }
                    renames[name] = key
                }
                targetDests[key] = sourceDict[name]
            }
            let newID = reserve(.dictionary(targetDests))
            catalog["Dests"] = .reference(newID)
            if !renames.isEmpty { rewriteOwnedDestinations(in: source, renames: renames) }
        }
        objects[catalogID] = .dictionary(catalog)
    }

    private static func normalizedFieldName(_ name: String) -> String {
        name.lowercased()
    }

    /// 字段树递归深度上限：Kids 循环引用会无限递归。
    static let maxFieldTreeDepth = 256

    /// 递归收集字段树中每个具有 /T 的节点完整限定名（含中间节点与终端字段）。
    private static func qualifiedFieldNames(_ field: RawPDFValue, parentPrefix: String, in assembler: RawPDFAssembler, depth: Int = 0) throws -> [String] {
        guard depth < maxFieldTreeDepth else { throw RawPDFError.malformed("字段树嵌套深度超过上限") }
        let dict = try assembler.resolvedDictionary(field)
        let own = dict["T"].flatMap { assembler.textValue($0) } ?? ""
        let current = own.isEmpty ? parentPrefix : (parentPrefix.isEmpty ? own : parentPrefix + "." + own)
        var result: [String] = []
        if !own.isEmpty { result.append(current) }
        for kid in dict["Kids"]?.arrayValue ?? [] {
            result.append(contentsOf: try qualifiedFieldNames(kid, parentPrefix: current, in: assembler, depth: depth + 1))
        }
        return result
    }

    /// 对来源字段分支进行冲突重命名：若本节点或其任意后代完整限定名冲突且本节点有 /T，
    /// 为本节点选择不冲突后缀，使整棵子树路径一起改名；无 /T 的容器则递归处理各子分支。
    private static func disambiguateFieldTree(
        _ field: RawPDFValue, parentPrefix: String, usedNames: inout Set<String>, in assembler: RawPDFAssembler, depth: Int = 0
    ) throws {
        guard depth < maxFieldTreeDepth else { throw RawPDFError.malformed("字段树嵌套深度超过上限") }
        guard let objectID = field.referenceValue,
              var dict = try? assembler.resolvedDictionary(field) else { return }
        let own = dict["T"].flatMap { assembler.textValue($0) } ?? ""
        if own.isEmpty {
            for kid in dict["Kids"]?.arrayValue ?? [] {
                try disambiguateFieldTree(kid, parentPrefix: parentPrefix, usedNames: &usedNames, in: assembler, depth: depth + 1)
            }
            return
        }
        func candidateNames(_ candidate: String) throws -> [String] {
            // 计算候选根名下的全部完整路径，而不修改真实对象。
            let probePrefix = parentPrefix.isEmpty ? candidate : parentPrefix + "." + candidate
            var names = [probePrefix]
            for kid in dict["Kids"]?.arrayValue ?? [] {
                names.append(contentsOf: try qualifiedFieldNames(kid, parentPrefix: probePrefix, in: assembler, depth: depth + 1))
            }
            return names
        }
        var candidate = own
        var names = try candidateNames(candidate)
        if names.contains(where: { usedNames.contains(normalizedFieldName($0)) }) {
            var suffix = 2
            repeat {
                candidate = "\(own)_\(suffix)"
                names = try candidateNames(candidate)
                suffix += 1
            } while names.contains(where: { usedNames.contains(normalizedFieldName($0)) })
            dict["T"] = .string(Data(candidate.utf8))
            assembler.objects[objectID] = .dictionary(dict)
        }
        for name in names { usedNames.insert(normalizedFieldName(name)) }
        // 已为整个子树选择不冲突根名并登记所有后代，不能把刚登记的后代当作冲突再次改名。
    }

    /// 仅重写来源文档克隆对象里的命名目的地引用：注释 `/Dest (name)`、GoTo action `/D (name)`。
    private func rewriteOwnedDestinations(in source: RawPDFSource, renames: [String: String]) {
        guard let ids = ownedObjectIDs[ObjectIdentifier(source)] else { return }
        for id in ids {
            guard let value = objects[id] else { continue }
            objects[id] = rewriteNamedDestinationReferences(value, renames: renames)
        }
    }

    private func rewriteNamedDestinationReferences(_ value: RawPDFValue, renames: [String: String]) -> RawPDFValue {
        switch value {
        case .array(let items):
            return .array(items.map { rewriteNamedDestinationReferences($0, renames: renames) })
        case .dictionary(let dict):
            let isGoTo = dict["S"]?.nameValue == "GoTo"
            var result = dict
            for (key, item) in dict {
                let isDestinationValue = key == "Dest" || (isGoTo && key == "D")
                if isDestinationValue, let name = textValue(item), let renamed = renames[name] {
                    result[key] = .string(Data(renamed.utf8))
                } else {
                    result[key] = rewriteNamedDestinationReferences(item, renames: renames)
                }
            }
            return .dictionary(result)
        case .stream(let dict, let raw):
            return .stream(dictionary: rewriteNamedDestinationReferences(.dictionary(dict), renames: renames).dictionaryValue ?? dict, data: raw)
        default:
            return value
        }
    }

    /// 扁平收集 PDF 名称树（/Names 数组与 /Kids 子树）的键值对。
    /// 树无法解析为字典或嵌套超限时上抛，绝不静默返回空结果覆盖已有条目。
    static let maxNameTreeDepth = 128

    static func nameTreeEntries(_ tree: RawPDFValue, in assembler: RawPDFAssembler, depth: Int = 0) throws -> [(key: String, value: RawPDFValue)] {
        guard depth < maxNameTreeDepth else { throw RawPDFError.malformed("名称树嵌套深度超过上限") }
        let dict = try assembler.resolvedDictionary(tree)
        var result: [(key: String, value: RawPDFValue)] = []
        if let pairs = dict["Names"]?.arrayValue {
            var index = pairs.startIndex
            while index + 1 < pairs.endIndex {
                if let key = assembler.textValue(pairs[index]), !key.isEmpty {
                    result.append((key, pairs[index + 1]))
                }
                index += 2
            }
        }
        if let kids = dict["Kids"]?.arrayValue {
            for kid in kids { result.append(contentsOf: try nameTreeEntries(kid, in: assembler, depth: depth + 1)) }
        }
        return result
    }

    func textValue(_ value: RawPDFValue) -> String? {
        guard case .string(let data) = value else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func resolvedDictionary(_ value: RawPDFValue) throws -> [String: RawPDFValue] {
        if case .reference(let id) = value {
            guard let dict = objects[id]?.dictionaryValue else { throw RawPDFError.malformed("克隆后引用 \(id) 缺失") }
            return dict
        }
        guard let dict = value.dictionaryValue else { throw RawPDFError.malformed("期望字典") }
        return dict
    }

    private static func mergeOCProperties(target: [String: RawPDFValue], source: [String: RawPDFValue]) -> [String: RawPDFValue] {
        func dedupeAppend(_ lhs: [RawPDFValue], _ rhs: [RawPDFValue]) -> [RawPDFValue] {
            var result = lhs
            var seen = Set(lhs.compactMap { refKey($0) })
            for item in rhs {
                let key = refKey(item)
                if let key, seen.contains(key) { continue }
                if let key { seen.insert(key) }
                result.append(item)
            }
            return result
        }
        var merged = target
        merged["OCGs"] = .array(dedupeAppend(target["OCGs"]?.arrayValue ?? [], source["OCGs"]?.arrayValue ?? []))
        var targetD = target["D"]?.dictionaryValue ?? [:]
        let sourceD = source["D"]?.dictionaryValue ?? [:]
        for key in ["Order", "ON", "OFF", "Locked"] {
            targetD[key] = .array(dedupeAppend(targetD[key]?.arrayValue ?? [], sourceD[key]?.arrayValue ?? []))
        }
        if targetD["AS"] != nil || sourceD["AS"] != nil {
            targetD["AS"] = .array(dedupeAppend(targetD["AS"]?.arrayValue ?? [], sourceD["AS"]?.arrayValue ?? []))
        }
        if targetD["BaseState"] == nil, let base = sourceD["BaseState"] { targetD["BaseState"] = base }
        if targetD["ListMode"] == nil, let mode = sourceD["ListMode"] { targetD["ListMode"] = mode }
        if targetD["Name"] == nil { targetD["Name"] = .string(Data("Default".utf8)) }
        merged["D"] = .dictionary(targetD)
        if merged["Name"] == nil { merged["Name"] = .string(Data("Default".utf8)) }
        return merged
    }

    private static func refKey(_ value: RawPDFValue) -> Int? {
        if case .reference(let id) = value { return id }
        return nil
    }

    // MARK: 克隆

    /// 克隆递归深度上限：嵌套值与引用链都会线性消耗栈（每层还可能触发对象解析）。
    static let maxCloneDepth = 128

    private func cloneValue(_ value: RawPDFValue, from source: RawPDFSource, depth: Int = 0) throws -> RawPDFValue {
        guard depth < Self.maxCloneDepth else { throw RawPDFError.malformed("对象嵌套深度超过上限") }
        switch value {
        case .null, .boolean, .number, .name, .string:
            return value
        case .reference(let number):
            let newID = try cloneReference(number, from: source, depth: depth + 1)
            return .reference(newID)
        case .array(let items):
            return .array(try items.map { try cloneValue($0, from: source, depth: depth + 1) })
        case .dictionary(let dict):
            var result: [String: RawPDFValue] = [:]
            for (k, v) in dict { result[k] = try cloneValue(v, from: source, depth: depth + 1) }
            return .dictionary(result)
        case .stream(let dict, let raw):
            var clonedDict: [String: RawPDFValue] = [:]
            for (k, v) in dict where k != "Length" { clonedDict[k] = try cloneValue(v, from: source, depth: depth + 1) }
            clonedDict["Length"] = .number(String(raw.count))
            return .stream(dictionary: clonedDict, data: raw)
        }
    }

    private func cloneReference(_ number: Int, from source: RawPDFSource, depth: Int = 0) throws -> Int {
        register(source)
        let k = key(source, number)
        if let existing = mapping[k] { return existing }
        let newID = reserve()
        mapping[k] = newID
        ownedObjectIDs[ObjectIdentifier(source), default: []].insert(newID)
        let original = try source.object(number)
        let cloned = try cloneValue(original, from: source, depth: depth + 1)
        objects[newID] = cloned
        return newID
    }

    // MARK: 序列化

    func serialize() throws -> Data {
        guard objects[1] != nil else { throw RawPDFError.malformed("未初始化 Catalog") }
        var output = Data("%PDF-1.7\n".utf8)
        output.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])
        let maxID = objects.keys.max() ?? 0
        var offsets = [Int](repeating: 0, count: maxID + 1)
        for id in 1...maxID {
            offsets[id] = output.count
            output.append(Data("\(id) 0 obj\n".utf8))
            if let value = objects[id] {
                Self.serializeValue(value, into: &output)
            } else {
                output.append(Data("null".utf8))
            }
            output.append(Data("\nendobj\n".utf8))
        }
        let xrefOffset = output.count
        output.append(Data("xref\n0 \(maxID + 1)\n0000000000 65535 f \n".utf8))
        for id in 1...maxID {
            output.append(Data(String(format: "%010d 00000 n \n", offsets[id]).utf8))
        }
        output.append(Data("trailer\n<< /Size \(maxID + 1) /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    private static func serializeValue(_ value: RawPDFValue, into output: inout Data) {
        switch value {
        case .null: output.append(Data("null".utf8))
        case .boolean(let flag): output.append(Data((flag ? "true" : "false").utf8))
        case .number(let raw): output.append(Data(raw.utf8))
        case .reference(let id): output.append(Data("\(id) 0 R".utf8))
        case .name(let name):
            appendEscapedName(name, into: &output)
        case .string(let data):
            output.append(UInt8(ascii: "<"))
            let hex = data.map { String(format: "%02X", $0) }.joined()
            output.append(Data(hex.utf8))
            output.append(UInt8(ascii: ">"))
        case .array(let items):
            output.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if index > 0 { output.append(UInt8(ascii: " ")) }
                serializeValue(item, into: &output)
            }
            output.append(UInt8(ascii: "]"))
        case .dictionary(let dict):
            output.append(Data("<<".utf8))
            for key in dict.keys.sorted() {
                // 键必须按名称转义：包含分隔符/空格/非 ASCII 的原始字节键若直接写出会破坏字典语法。
                appendEscapedName(key, into: &output)
                output.append(UInt8(ascii: " "))
                serializeValue(dict[key]!, into: &output)
                output.append(UInt8(ascii: " "))
            }
            output.append(Data(">>".utf8))
        case .stream(let dict, let raw):
            var adjusted = dict
            adjusted["Length"] = .number(String(raw.count))
            serializeValue(.dictionary(adjusted), into: &output)
            output.append(Data("\nstream\n".utf8))
            output.append(raw)
            output.append(Data("\nendstream".utf8))
        }
    }

    private static func isRegularNameByte(_ b: UInt8) -> Bool {
        if b <= 0x20 || b >= 0x7F { return false }
        switch b {
        case 0x23, 0x25, 0x28, 0x29, 0x2F, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D:
            return false
        default:
            return true
        }
    }

    /// 按原始字节写出名称：解析时每个字节 1:1 映射为一个 ≤0xFF 标量，
    /// 写出时对非常规字节做 #XX 转义，保证字节级可逆。
    private static func appendEscapedName(_ name: String, into output: inout Data) {
        output.append(UInt8(ascii: "/"))
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if value < 256 {
                appendNameByte(UInt8(value), into: &output)
            } else {
                for byte in String(scalar).utf8 { appendNameByte(byte, into: &output) }
            }
        }
    }

    private static func appendNameByte(_ byte: UInt8, into output: inout Data) {
        if isRegularNameByte(byte) {
            output.append(byte)
        } else {
            output.append(Data(String(format: "#%02X", byte).utf8))
        }
    }
}
