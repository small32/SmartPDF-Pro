import Foundation

enum MOBIError: Error, LocalizedError {
    case drm(String)
    case corrupt(String)
    case unsupported(String)
    case limitExceeded(String)

    var errorDescription: String? {
        switch self {
        case .drm(let detail):
            return "该 MOBI 文件受 DRM 保护，无法解析正文；本软件不会尝试绕过 DRM。\(detail)"
        case .corrupt(let detail):
            return "MOBI 文件损坏或不是受支持的 MOBI/PalmDOC 文件：\(detail)"
        case .unsupported(let detail):
            return detail
        case .limitExceeded(let detail):
            return "MOBI 解析超出安全限制：\(detail)"
        }
    }
}

/// 无 DRM 的 MOBI/AZW（MOBI6/7、PalmDOC 压缩、KF8 组合文件中的旧版回退）解析器。
/// 输出单文件离线 HTML：全部内容转义或清理，附 CSP，不加载任何网络资源。
enum MOBIReader {
    static let maxInputBytes = 256 * 1024 * 1024
    static let maxTextBytes = 64 * 1024 * 1024
    static let maxInlineImages = 400
    static let maxInlineImageBytes = 12 * 1024 * 1024
    static let maxInlinedImageTotalBytes = 48 * 1024 * 1024

    static func parse(data: Data) throws -> (html: String, warnings: [String]) {
        guard data.count <= maxInputBytes else {
            throw MOBIError.limitExceeded("文件 \(data.count) 字节，超过上限 \(maxInputBytes) 字节。")
        }
        let parser = MOBIBookParser(data: data)
        return try parser.parse()
    }

    /// PalmDOC（LZ77 变体）单条记录解压。返回解压结果与是否提前截断/遇到非法引用。
    /// 编码规则（与 KindleUnpack/社区文档一致）：
    /// - 0 与 9...127：单字节字面量
    /// - 1...8：跟随 c 字节字面量串
    /// - 0x80...0xBF：双字节回溯引用，11 位距离 + 3 位长度（长度 = 值 + 3）
    /// - 0xC0...0xFF：输出空格 + (c ^ 0x80)
    static func decompressPalmDoc(_ input: [UInt8], maxOutput: Int = maxTextBytes) -> (bytes: [UInt8], truncated: Bool) {
        var out: [UInt8] = []
        out.reserveCapacity(min(input.count * 3, maxOutput))
        var i = 0
        var truncated = false
        while i < input.count {
            guard out.count < maxOutput else { truncated = true; break }
            let c = input[i]
            i += 1
            if c == 0 || (9...127).contains(c) {
                out.append(c)
            } else if c <= 8 {
                let run = Int(c)
                let available = min(run, input.count - i, maxOutput - out.count)
                out.append(contentsOf: input[i..<i + available])
                i += available
                if available < run { truncated = true; break }
            } else if c <= 0xBF {
                guard i < input.count else { truncated = true; break }
                let c2 = input[i]
                i += 1
                let combined = ((Int(c) << 8) | Int(c2)) & 0x3FFF
                let distance = combined >> 3
                let length = (combined & 7) + 3
                guard distance > 0, distance <= out.count else { truncated = true; break }
                for _ in 0..<length {
                    guard out.count < maxOutput else { truncated = true; break }
                    out.append(out[out.count - distance])
                }
            } else {
                guard out.count + 2 <= maxOutput else { truncated = true; break }
                out.append(0x20)
                out.append(c ^ 0x80)
            }
        }
        return (out, truncated)
    }
}

final class MOBIBookParser {
    let bytes: [UInt8]
    var warnings: [String] = []

    init(data: Data) {
        bytes = [UInt8](data)
    }

    struct PDB {
        let recordCount: Int
        let recordOffsets: [Int]
        let fileEnd: Int

        func recordRange(_ index: Int) -> Range<Int>? {
            guard recordOffsets.indices.contains(index) else { return nil }
            let start = recordOffsets[index]
            let end: Int
            if index + 1 < recordOffsets.count {
                end = min(recordOffsets[index + 1], fileEnd)
            } else {
                end = fileEnd
            }
            guard start >= 0, start <= end else { return nil }
            return start..<end
        }
    }

    struct EXTHField {
        let id: UInt32
        let bytes: [UInt8]
    }

    struct Metadata {
        var author: String?
        var publisher: String?
        var published: String?
        var description: String?
        var language: String?
    }

    func parse() throws -> (html: String, warnings: [String]) {
        let pdb = try parsePDB(base: 0)
        let (html, _) = try parseBook(pdb, recordShift: 0, allowEmbeddedFallback: true)
        return (html, warnings)
    }

    // MARK: - PDB

    func parsePDB(base: Int) throws -> PDB {
        guard base + 78 <= count else {
            throw MOBIError.corrupt("PalmDB 头部不完整（文件不足 78 字节）。")
        }
        let recordCount = Int(readU16(base + 76))
        guard recordCount >= 1 else {
            throw MOBIError.corrupt("PalmDB 记录数为 0。")
        }
        let listEnd = base + 78 + recordCount * 8
        guard listEnd <= count else {
            throw MOBIError.corrupt("PalmDB 记录表超出文件末尾（记录数 \(recordCount)）。")
        }
        var offsets: [Int] = []
        offsets.reserveCapacity(recordCount)
        for i in 0..<recordCount {
            offsets.append(Int(readU32(base + 78 + i * 8)))
        }
        guard offsets.allSatisfy({ $0 >= base && $0 <= count }) else {
            throw MOBIError.corrupt("PalmDB 记录偏移超出文件范围。")
        }
        return PDB(recordCount: recordCount, recordOffsets: offsets, fileEnd: count)
    }

    // MARK: - Book

    /// recordShift：共享记录表组合文件中，旧版 MOBI 部分从第 recordShift 条记录开始。
    func parseBook(_ pdb: PDB, recordShift: Int, allowEmbeddedFallback: Bool) throws -> (html: String, warnings: [String]) {
        guard let rec0 = pdb.recordRange(recordShift) else {
            throw MOBIError.corrupt("找不到第 \(recordShift) 条记录（PalmDOC/MOBI 头所在记录）。")
        }
        let compression = Int(readU16(rec0.lowerBound))
        let textRecords = Int(readU16(rec0.lowerBound + 8))
        let cryptoType = Int(readU16(rec0.lowerBound + 12))
        if cryptoType != 0 {
            throw MOBIError.drm("PalmDOC 加密字段为 \(cryptoType)。")
        }
        guard rec0.count >= 20, fourCC(rec0.lowerBound + 16) == "MOBI" else {
            throw MOBIError.corrupt("记录 0 缺少 MOBI 头签名。")
        }
        let mobiBase = rec0.lowerBound + 16
        let headerLength = Int(readU32(mobiBase + 4))
        guard headerLength >= 24, mobiBase + headerLength <= rec0.upperBound else {
            throw MOBIError.corrupt("MOBI 头长度字段异常（\(headerLength)）。")
        }

        // 相对 "MOBI" 签名的字段，仅当声明的头长度覆盖时才读取。
        func fieldU32(_ rel: Int) -> Int? {
            guard rel + 4 <= headerLength else { return nil }
            return Int(readU32(mobiBase + rel))
        }
        let encoding = fieldU32(12) ?? 1252
        let minVersion = fieldU32(88) ?? 0
        let firstImageIndex = fieldU32(92)
        let exthFlags = fieldU32(112) ?? 0
        if let drmCount = fieldU32(156), drmCount != 0xFFFF_FFFF, drmCount > 0 {
            throw MOBIError.drm("MOBI 头声明了 \(drmCount) 条 DRM 记录。")
        }

        let exth = (exthFlags & 0x40) != 0
            ? parseEXTH(record0: rec0, mobiBase: mobiBase, headerLength: headerLength)
            : []
        for field in exth where [1, 2, 3].contains(field.id) && !field.bytes.isEmpty {
            throw MOBIError.drm("EXTH 含 DRM 标识记录（类型 \(field.id)）。")
        }

        var huff: MOBIHuff?
        if compression == 0x4448, let start = fieldU32(96), let count = fieldU32(100),
           start > textRecords, count >= 2, count <= 1024, recordShift + start + count <= pdb.recordCount {
            let ranges = (0..<count).compactMap { pdb.recordRange(recordShift + start + $0) }
            guard ranges.count == count else { throw MOBIError.corrupt("HUFF 字典记录缺失。") }
            huff = try MOBIHuff(bytes: bytes, records: ranges)
        }
        if compression == 0x4448 && huff == nil {
            if !allowEmbeddedFallback {
                throw MOBIError.unsupported("回退部分的 HUFF/CDIC 字典索引也无效。")
            }
            if let fallback = try findFallbackBook(pdb) {
                warnings.insert("该文件同时包含 KF8 与旧版 MOBI 内容，已使用其中无 DRM 的旧版 MOBI 部分渲染。", at: 0)
                return fallback
            }
            throw MOBIError.unsupported("MOBI/KF8 的 HUFF/CDIC 字典索引缺失或无效，未找到可用的无 DRM 回退正文。")
        }
        if fieldU32(20) == 8 {
            warnings.append("KF8 按正文记录顺序显示，未重组分片、样式及导航。")
        }
        guard compression == 1 || compression == 2 || huff != nil else {
            throw MOBIError.corrupt("不支持的压缩类型 \(compression)。")
        }

        guard textRecords > 0 else {
            throw MOBIError.unsupported("文件未包含任何文本记录。")
        }
        guard recordShift + textRecords < pdb.recordCount else {
            throw MOBIError.corrupt("文本记录数 \(textRecords) 超出 PalmDB 记录范围。")
        }

        var extraDataFlags: UInt16 = 0
        if headerLength >= 0xE4, minVersion >= 5, rec0.lowerBound + 0xF4 <= rec0.upperBound {
            extraDataFlags = readU16(rec0.lowerBound + 0xF2)
        }

        var textBytes: [UInt8] = []
        textBytes.reserveCapacity(min(max(textRecords, 1) * 4096, MOBIReader.maxTextBytes))
        var truncatedRecords = 0
        for recordIndex in (recordShift + 1)...(recordShift + textRecords) {
            guard let range = pdb.recordRange(recordIndex) else {
                throw MOBIError.corrupt("文本记录 \(recordIndex) 偏移越界。")
            }
            var payload = Array(bytes[range])
            if extraDataFlags != 0 {
                payload = try stripTrailingDataEntries(payload, flags: extraDataFlags, recordIndex: recordIndex)
            }
            let decompressed: [UInt8]
            if let huff {
                decompressed = try huff.decode(payload, limit: MOBIReader.maxTextBytes - textBytes.count)
            } else if compression == 1 {
                decompressed = payload
            } else {
                let result = MOBIReader.decompressPalmDoc(payload)
                if result.truncated {
                    truncatedRecords += 1
                }
                decompressed = result.bytes
            }
            textBytes.append(contentsOf: decompressed)
            guard textBytes.count <= MOBIReader.maxTextBytes else {
                throw MOBIError.limitExceeded("解压后的正文超过 \(MOBIReader.maxTextBytes) 字节上限。")
            }
        }
        if truncatedRecords > 0 {
            warnings.append("有 \(truncatedRecords) 条文本记录数据不完整或含非法回溯引用，已按可用数据解析。")
        }

        let (decodedText, encodingWarning) = Self.decodeText(textBytes, encoding: UInt32(encoding))
        if let encodingWarning { warnings.append(encodingWarning) }

        let title = resolveTitle(rec0: rec0, exth: exth, encoding: UInt32(encoding))
        let metadata = resolveMetadata(exth: exth, encoding: UInt32(encoding))
        let images = collectImages(pdb: pdb, firstImageIndex: firstImageIndex)
        let (contentHTML, contentWarnings) = renderContent(decodedText, images: images, recordShift: recordShift)
        warnings.append(contentsOf: contentWarnings)

        let html = Self.assembleHTML(title: title, author: metadata.author, publisher: metadata.publisher,
                                published: metadata.published, description: metadata.description,
                                language: metadata.language, bodyHTML: contentHTML,
                                notices: warnings)
        return (html, warnings)
    }

    // MARK: - 组合文件回退

    static let maxFallbackCandidates = 8
    static let maxFallbackTextBytes = 16 * 1024 * 1024

    struct FallbackCandidate {
        let textBytes: Int
        let encrypted: Bool
    }

    struct FallbackBudget {
        var candidates = 0
        var textBytes = 0
        var exhausted = false

        mutating func allow(_ candidateTextBytes: Int) -> Bool {
            guard !exhausted, candidates < MOBIBookParser.maxFallbackCandidates,
                  candidateTextBytes <= MOBIBookParser.maxFallbackTextBytes - textBytes else {
                exhausted = true
                return false
            }
            candidates += 1
            textBytes += candidateTextBytes
            return true
        }
    }

    /// 回退候选的低成本检查：只读 MOBI 签名、头长度与文本记录偏移，不展开正文、EXTH 或图片。
    func fallbackCandidate(_ pdb: PDB, recordShift: Int) -> FallbackCandidate? {
        guard let rec0 = pdb.recordRange(recordShift), rec0.count >= 20,
              fourCC(rec0.lowerBound + 16) == "MOBI" else { return nil }
        let compression = Int(readU16(rec0.lowerBound))
        guard compression == 1 || compression == 2 else { return nil }
        if Int(readU16(rec0.lowerBound + 12)) != 0 {
            return FallbackCandidate(textBytes: 0, encrypted: true)
        }
        let textRecords = Int(readU16(rec0.lowerBound + 8))
        guard textRecords > 0, recordShift + textRecords < pdb.recordCount else { return nil }
        let mobiBase = rec0.lowerBound + 16
        guard mobiBase + 24 <= rec0.upperBound else { return nil }
        let headerLength = Int(readU32(mobiBase + 4))
        guard headerLength >= 24, mobiBase + headerLength <= rec0.upperBound else { return nil }
        var textBytes = 0
        for recordIndex in (recordShift + 1)...(recordShift + textRecords) {
            guard let range = pdb.recordRange(recordIndex) else { return nil }
            textBytes += range.count
            guard textBytes <= MOBIReader.maxInputBytes else { return nil }
        }
        return FallbackCandidate(textBytes: textBytes, encrypted: false)
    }

    /// KF8 文件中寻找旧版 MOBI 回退：
    /// 1) 共享记录表中出现的第二个 MOBI 头（KindleGen/Amazon 组合布局，KF8 头在记录 0）；
    /// 2) 文件后部拼接的第二个 PalmDB。DRM 一律向上传播，绝不静默跳过。
    func findFallbackBook(_ pdb: PDB) throws -> (html: String, warnings: [String])? {
        var budget = FallbackBudget()
        for recordIndex in 1..<min(pdb.recordCount, 4096) {
            guard let candidate = fallbackCandidate(pdb, recordShift: recordIndex) else { continue }
            guard budget.allow(candidate.textBytes) else { break }
            do {
                return try parseBook(pdb, recordShift: recordIndex, allowEmbeddedFallback: false)
            } catch {
                if case MOBIError.drm = error { throw error }
                continue
            }
        }
        guard let rec0 = pdb.recordRange(0) else { return nil }
        let scanStart = max(rec0.upperBound, 78)
        let scanEnd = min(count, scanStart + 64 * 1024)
        var candidate = scanStart
        while candidate < scanEnd, !budget.exhausted {
            if let embedded = tryEmbeddedPDB(at: candidate),
               let header = fallbackCandidate(embedded, recordShift: 0),
               budget.allow(header.textBytes) {
                do {
                    return try parseBook(embedded, recordShift: 0, allowEmbeddedFallback: false)
                } catch {
                    if case MOBIError.drm = error { throw error }
                    continue
                }
            }
            candidate += 1
        }
        if budget.exhausted {
            warnings.append("回退候选过多，已按解析预算停止尝试，部分回退内容可能未显示。")
        }
        return nil
    }

    func tryEmbeddedPDB(at base: Int) -> PDB? {
        guard base >= 16, base + 78 <= count else { return nil }
        let firstOffset = Int(readU32(base + 78))
        guard (firstOffset >= base && firstOffset <= count)
                || (firstOffset < base && base + firstOffset <= count) else { return nil }
        let recordCount = Int(readU16(base + 76))
        guard recordCount >= 1 else { return nil }
        let listEnd = base + 78 + recordCount * 8
        guard listEnd <= count else { return nil }
        var offsets: [Int] = []
        offsets.reserveCapacity(recordCount)
        for i in 0..<recordCount {
            offsets.append(Int(readU32(base + 78 + i * 8)))
        }
        // 兼容两种偏移语义：文件绝对偏移，或相对第二个 PDB 起始。
        let absolute = offsets.allSatisfy({ $0 >= base && $0 <= count })
        let relative = offsets.allSatisfy({ $0 < base && base + $0 <= count })
        guard absolute || relative else { return nil }
        if relative {
            for i in offsets.indices { offsets[i] += base }
        }
        let pdb = PDB(recordCount: recordCount, recordOffsets: offsets, fileEnd: count)
        guard let rec0 = pdb.recordRange(0), rec0.count >= 20, fourCC(rec0.lowerBound + 16) == "MOBI" else {
            return nil
        }
        // 头部字段必须可解析，否则视为误报继续扫描。
        let headerLength = Int(readU32(rec0.lowerBound + 16 + 4))
        guard headerLength >= 24, rec0.lowerBound + 16 + headerLength <= rec0.upperBound else {
            return nil
        }
        return pdb
    }

    // MARK: - EXTH

    func parseEXTH(record0: Range<Int>, mobiBase: Int, headerLength: Int) -> [EXTHField] {
        let exthBase = mobiBase + headerLength
        guard exthBase + 12 <= record0.upperBound, fourCC(exthBase) == "EXTH" else {
            warnings.append("MOBI 头声明了 EXTH 元数据，但数据不完整，已跳过。")
            return []
        }
        let declaredLength = Int(readU32(exthBase + 4))
        let padded = ((declaredLength + 3) >> 2) << 2
        guard declaredLength >= 12, padded <= record0.upperBound - exthBase else {
            warnings.append("EXTH 头长度字段异常，已跳过元数据。")
            return []
        }
        let recordNumber = Int(readU32(exthBase + 8))
        guard recordNumber <= 4096 else {
            warnings.append("EXTH 记录数异常（\(recordNumber)），已跳过元数据。")
            return []
        }
        var fields: [EXTHField] = []
        var pos = 12
        var remaining = recordNumber
        while remaining > 0, pos + 8 <= padded {
            let id = readU32(exthBase + pos)
            let size = Int(readU32(exthBase + pos + 4))
            guard size >= 8, pos + size <= padded else { break }
            let start = exthBase + pos + 8
            let end = exthBase + pos + size
            if size - 8 <= 4 * 1024 * 1024 {
                fields.append(EXTHField(id: id, bytes: Array(bytes[start..<end])))
            }
            pos += size
            remaining -= 1
        }
        return fields
    }

    // MARK: - 尾部数据剥离

    func stripTrailingDataEntries(_ record: [UInt8], flags: UInt16, recordIndex: Int) throws -> [UInt8] {
        // 记录范围可能包含写入器的 4 字节对齐补零；尾部条目从跳过补零后的逻辑末尾读取。
        var end = record.count
        while end > 0, record[end - 1] == 0 { end -= 1 }
        var test = Int(flags) >> 1
        while test != 0 {
            if test & 1 != 0 {
                let size = Self.sizeOfTrailingEntry(record, at: end)
                guard size > 0, size <= end else {
                    throw MOBIError.corrupt("第 \(recordIndex) 条记录的尾部数据长度异常。")
                }
                end -= size
            }
            test >>= 1
        }
        if flags & 1 != 0 {
            guard end >= 1 else {
                throw MOBIError.corrupt("第 \(recordIndex) 条记录的多字节重叠指示越界。")
            }
            end -= Int(record[end - 1] & 3) + 1
            guard end >= 0 else {
                throw MOBIError.corrupt("第 \(recordIndex) 条记录的多字节重叠指示越界。")
            }
        }
        return Array(record[0..<end])
    }

    /// 从 record 末尾向前读一个 7 位变长整数（最高位字节为结束标记），返回其值（含自身编码字节）。
    static func sizeOfTrailingEntry(_ record: [UInt8], at end: Int) -> Int {
        var bitPosition = 0
        var value = 0
        var pos = end
        while pos > 0 {
            let v = record[pos - 1]
            value |= Int(v & 0x7F) << bitPosition
            bitPosition += 7
            pos -= 1
            if v & 0x80 != 0 || bitPosition >= 28 { break }
        }
        return value
    }

    // MARK: - 文本解码

    static func decodeText(_ data: [UInt8], encoding: UInt32) -> (String, String?) {
        switch encoding {
        case 65001:
            return (String(decoding: data, as: UTF8.self), nil)
        case 1252:
            return (String(decoding: data.map(cp1252Scalar), as: Unicode.UTF32.self), nil)
        default:
            return (String(decoding: data, as: UTF8.self), "文本编码字段为 \(encoding)，已按 UTF-8 容错解码。")
        }
    }

    static let cp1252HighTable: [UInt32?] = [
        0x20AC, nil, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, nil, 0x017D, nil,
        nil, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, nil, 0x017E, 0x0178,
    ]

    static func cp1252Scalar(_ byte: UInt8) -> UInt32 {
        if byte >= 0x80, byte <= 0x9F {
            return cp1252HighTable[Int(byte) - 0x80] ?? 0xFFFD
        }
        return UInt32(byte)
    }

    // MARK: - 元数据

    func resolveTitle(rec0: Range<Int>, exth: [EXTHField], encoding: UInt32) -> String {
        func decode(_ bytes: [UInt8]) -> String {
            if encoding == 1252 {
                return String(decoding: bytes.map(Self.cp1252Scalar), as: Unicode.UTF32.self)
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        if let updated = exth.first(where: { $0.id == 503 }) {
            let text = decode(updated.bytes).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        let mobiBase = rec0.lowerBound + 16
        let headerLength = Int(readU32(mobiBase + 4))
        func fieldU32(_ rel: Int) -> Int? {
            guard rel + 4 <= headerLength else { return nil }
            return Int(readU32(mobiBase + rel))
        }
        if let offset = fieldU32(68), let length = fieldU32(72), length > 0, length <= 4096 {
            let start = rec0.lowerBound + offset
            let end = start + length
            if start >= rec0.lowerBound, end <= rec0.upperBound {
                let text = decode(Array(bytes[start..<end])).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        return "未命名书籍"
    }

    func resolveMetadata(exth: [EXTHField], encoding: UInt32) -> Metadata {
        var metadata = Metadata()
        func stringField(_ id: UInt32) -> String? {
            guard let field = exth.first(where: { $0.id == id }) else { return nil }
            let text: String
            if encoding == 1252 {
                text = String(decoding: field.bytes.map(Self.cp1252Scalar), as: Unicode.UTF32.self)
            } else {
                text = String(decoding: field.bytes, as: UTF8.self)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        metadata.author = stringField(100)
        metadata.publisher = stringField(101)
        metadata.published = stringField(106)
        metadata.description = stringField(103)
        metadata.language = stringField(524)
        return metadata
    }

    // MARK: - 图片

    /// 收集可内联的图片记录：从 firstImageIndex 起向后扫描图片魔数。
    func collectImages(pdb: PDB, firstImageIndex: Int?) -> [Int: (mime: String, data: [UInt8])] {
        guard let firstImageIndex, firstImageIndex != 0xFFFF_FFFF else { return [:] }
        guard firstImageIndex < pdb.recordCount else { return [:] }
        var images: [Int: (mime: String, data: [UInt8])] = [:]
        var index = firstImageIndex
        var scanned = 0
        while index < pdb.recordCount, images.count < MOBIReader.maxInlineImages, scanned < 128 {
            scanned += 1
            guard let range = pdb.recordRange(index), let image = imageData(in: range) else {
                // 图片记录通常连续；连续多处找不到图片即停止。
                if !images.isEmpty || index > firstImageIndex + 8 { break }
                index += 1
                continue
            }
            if image.data.count <= MOBIReader.maxInlineImageBytes {
                images[index] = image
            }
            index += 1
        }
        return images
    }

    func imageData(in range: Range<Int>) -> (mime: String, data: [UInt8])? {
        let scanLimit = min(range.count, 64)
        let candidates: [(String, [UInt8])] = [
            ("image/jpeg", [0xFF, 0xD8, 0xFF]),
            ("image/png", [0x89, 0x50, 0x4E, 0x47]),
            ("image/gif", [0x47, 0x49, 0x46, 0x38]),
            ("image/bmp", [0x42, 0x4D]),
        ]
        for offset in 0..<scanLimit {
            for (mime, prefix) in candidates {
                guard offset + prefix.count <= scanLimit else { continue }
                var matched = true
                for (n, byte) in prefix.enumerated() where bytes[range.lowerBound + offset + n] != byte {
                    matched = false
                    break
                }
                if matched {
                    return (mime, Array(bytes[(range.lowerBound + offset)..<range.upperBound]))
                }
            }
        }
        return nil
    }

    // MARK: - 正文渲染

    func renderContent(_ text: String, images: [Int: (mime: String, data: [UInt8])], recordShift: Int) -> (String, [String]) {
        var contentWarnings: [String] = []
        let body = Self.extractBody(from: text)
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ("<p>（正文为空）</p>", ["正文内容为空。"])
        }
        if !trimmed.contains("<") {
            // 纯文本 PalmDOC：转义后按行分段。
            let paragraphs = trimmed.components(separatedBy: .newlines)
                .map { line -> String in
                    let escaped = Self.escapeHTML(line)
                    return escaped.isEmpty ? "" : "<p>\(escaped)</p>"
                }
                .filter { !$0.isEmpty }
            contentWarnings.append("该文件正文为纯文本，已按段落展示。")
            return (paragraphs.joined(separator: "\n"), contentWarnings)
        }
        let (sanitized, changed) = Self.sanitizeHTML(trimmed)
        if changed {
            contentWarnings.append("正文包含脚本或事件属性等不安全内容，已清理。")
        }
        let (withImages, imageWarnings) = inlineImages(sanitized, images: images, recordShift: recordShift)
        contentWarnings.append(contentsOf: imageWarnings)
        return (withImages, contentWarnings)
    }

    static func extractBody(from html: String) -> String {
        guard let bodyStart = html.range(of: "<body", options: [.caseInsensitive]) else {
            return html
        }
        guard let tagEnd = html[bodyStart.upperBound...].firstIndex(of: ">") else {
            return html
        }
        let contentStart = html.index(after: tagEnd)
        guard let bodyEnd = html.range(of: "</body>", options: [.caseInsensitive], range: contentStart..<html.endIndex)?.lowerBound else {
            return String(html[contentStart...])
        }
        return String(html[contentStart..<bodyEnd])
    }

    /// 清理不安全内容。查看器本身已禁用 JavaScript，这里做纵深防御。
    static func sanitizeHTML(_ html: String) -> (String, Bool) {
        var text = html
        var changed = false
        let patterns: [(String, String)] = [
            // script/iframe/object 块（成对删除；重复一轮消除嵌套拆分残留）
            ("(?is)<script\\b[^>]*>.*?(</script\\b[^>]*>|\\z)", ""),
            ("(?is)<iframe\\b[^>]*>.*?(</iframe\\b[^>]*>|\\z)", ""),
            ("(?is)<object\\b[^>]*>.*?(</object\\b[^>]*>|\\z)", ""),
            // 仅开始/自闭合的危险标签
            ("(?i)<(script|iframe|object|embed|form|base|meta|link|frame|frameset|applet)\\b[^>]*/?>", ""),
            // 事件属性
            ("(?i)\\son[a-zA-Z]+\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s\">]+)", ""),
            // javascript: 协议
            ("(?i)javascript\\s*:", "#"),
            // 兜底：确保不残留 "<script" 字面量
            ("(?i)<script", "&lt;script"),
        ]
        for (pattern, template) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            let replaced = regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
            if replaced != text {
                changed = true
                text = replaced
            }
        }
        return (text, changed)
    }

    func inlineImages(_ html: String, images: [Int: (mime: String, data: [UInt8])], recordShift: Int) -> (String, [String]) {
        guard let imgRegex = try? NSRegularExpression(pattern: "(?i)<img\\b[^>]*>") else {
            return (html, ["图片处理不可用，已按原文保留。"])
        }
        let matches = imgRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var replacements: [(Range<String.Index>, String)] = []
        var inlined = 0
        var inlinedBytes = 0
        var dropped = 0
        var limitHit = false
        for match in matches {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            guard let srcValue = Self.matchAttribute(tag, named: "src"), !srcValue.isEmpty else { continue }
            guard let recordIndex = Self.imageRecordIndex(fromReference: srcValue),
                  let image = images[recordIndex + recordShift] else {
                dropped += 1
                replacements.append((tagRange, Self.tagRemovingSrc(tag)))
                continue
            }
            guard inlined < MOBIReader.maxInlineImages,
                  inlinedBytes + image.data.count <= MOBIReader.maxInlinedImageTotalBytes else {
                limitHit = true
                replacements.append((tagRange, Self.tagRemovingSrc(tag)))
                continue
            }
            inlined += 1
            inlinedBytes += image.data.count
            let dataURI = "data:\(image.mime);base64," + Data(image.data).base64EncodedString()
            replacements.append((tagRange, Self.tagReplacingSrc(tag, with: dataURI)))
        }
        guard !replacements.isEmpty else {
            var warnings: [String] = []
            if inlined > 0 { warnings.append("已内联 \(inlined) 张图片。") }
            return (html, warnings)
        }
        var output = ""
        output.reserveCapacity(html.count + inlinedBytes / 2)
        var cursor = html.startIndex
        for (range, replacement) in replacements {
            output += html[cursor..<range.lowerBound]
            output += replacement
            cursor = range.upperBound
        }
        output += html[cursor...]
        var warnings: [String] = []
        if inlined > 0 {
            warnings.append("已内联 \(inlined) 张图片。")
        }
        if dropped > 0 {
            warnings.append("正文中 \(dropped) 处图片无法在文件内定位（多为按文件名引用的资源），已移除其地址。")
        }
        if limitHit {
            warnings.append("图片数量或体积超过内联上限，部分图片未内联。")
        }
        return (output, warnings)
    }

    static func matchAttribute(_ tag: String, named name: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "(?i)\\b\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)'|([^\\s\">]+))") else {
            return nil
        }
        guard let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else {
            return nil
        }
        for group in 2...3 where match.range(at: group).location != NSNotFound {
            if let range = Range(match.range(at: group), in: tag) { return String(tag[range]) }
        }
        if match.range(at: 4).location != NSNotFound, let range = Range(match.range(at: 4), in: tag) {
            return String(tag[range])
        }
        return nil
    }

    static func imageRecordIndex(fromReference reference: String) -> Int? {
        var name = reference
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if let dot = name.lastIndex(of: ".") { name = String(name[..<dot]) }
        guard !name.isEmpty else { return nil }
        let digits: Substring
        if let lastNonDigit = name.lastIndex(where: { !$0.isNumber }) {
            guard lastNonDigit != name.index(before: name.endIndex) else { return nil }
            digits = name[name.index(after: lastNonDigit)...]
        } else {
            digits = name[...]
        }
        guard !digits.isEmpty, digits.count <= 6, let value = Int(digits) else { return nil }
        return value
    }

    static func tagRemovingSrc(_ tag: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(?i)\\s*\\bsrc\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s\">]+)") else {
            return tag
        }
        return regex.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag), withTemplate: "")
    }

    static func tagReplacingSrc(_ tag: String, with value: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(?i)\\b(src\\s*=\\s*)(\"[^\"]*\"|'[^']*'|[^\\s\">]+)") else {
            return tag
        }
        // base64 data URI 只含 [A-Za-z0-9+/=:.]，无需转义正则模板。
        return regex.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag),
                                              withTemplate: "$1\"\(value)\"")
    }

    // MARK: - HTML 组装

    static func assembleHTML(title: String, author: String?, publisher: String?, published: String?,
                             description: String?, language: String?, bodyHTML: String, notices: [String]) -> String {
        var meta = "<h1>\(escapeHTML(title))</h1>\n"
        if let author { meta += "<p class=\"mobi-meta-line\">作者：\(escapeHTML(author))</p>\n" }
        if let publisher { meta += "<p class=\"mobi-meta-line\">出版社：\(escapeHTML(publisher))</p>\n" }
        if let published { meta += "<p class=\"mobi-meta-line\">出版日期：\(escapeHTML(published))</p>\n" }
        if let description, !description.isEmpty {
            meta += "<p class=\"mobi-meta-line mobi-meta-desc\">\(escapeHTML(description))</p>\n"
        }
        var noticeHTML = ""
        if !notices.isEmpty {
            let items = notices.map { "<li>\(escapeHTML($0))</li>" }.joined(separator: "")
            noticeHTML = "<div class=\"mobi-notice\"><strong>阅读降级说明</strong><ul>\(items)</ul></div>\n"
        }
        let lang = language.map { " lang=\"\(escapeHTML($0))\"" } ?? ""
        return """
        <!DOCTYPE html>
        <html\(lang)>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escapeHTML(title))</title>
        <style>
        body{margin:0;padding:16px 20px 32px;font-family:-apple-system,"PingFang SC","Hiragino Sans GB","Microsoft YaHei",serif;line-height:1.7;word-break:break-word;color:#1d1d1f;background:#fff;}
        h1{font-size:1.6em;line-height:1.4;}
        img{max-width:100%;height:auto;}
        table{border-collapse:collapse;max-width:100%;}
        td,th{border:1px solid #c8c8c8;padding:4px 8px;}
        .mobi-meta{border-bottom:1px solid #d8d8d8;margin-bottom:16px;padding-bottom:8px;}
        .mobi-meta-line{margin:4px 0;color:#444;}
        .mobi-meta-desc{color:#333;}
        .mobi-notice{margin-top:24px;padding:10px 14px;border:1px solid #e0cfa8;background:#fdf8ec;border-radius:6px;font-size:0.9em;color:#6b5b1e;}
        .mobi-notice ul{margin:6px 0 0;padding-left:1.2em;}
        </style>
        </head>
        <body>
        <div class="mobi-meta">
        \(meta)</div>
        <div class="mobi-content">
        \(bodyHTML)
        </div>
        \(noticeHTML)</body>
        </html>
        """
    }

    static func escapeHTML(_ text: String) -> String {
        var escaped = text
        escaped = escaped.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "'", with: "&#39;")
        return escaped
    }

    // MARK: - 底层读取

    var count: Int { bytes.count }

    func readU16(_ index: Int) -> UInt16 {
        guard index >= 0, index + 1 < count else { return 0 }
        return (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
    }

    func readU32(_ index: Int) -> UInt32 {
        guard index >= 0, index + 3 < count else { return 0 }
        return (UInt32(bytes[index]) << 24) | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8) | UInt32(bytes[index + 3])
    }

    func fourCC(_ index: Int) -> String {
        guard index >= 0, index + 4 <= count else { return "" }
        var result = ""
        for offset in 0..<4 {
            let byte = bytes[index + offset]
            if byte >= 0x20, byte < 0x7F {
                result.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                result.unicodeScalars.append(Unicode.Scalar(0xFFFD)!)
            }
        }
        return result
    }
}

/// 从 MOBI 生成的 HTML 标题中提取目录，并为缺少 id 的标题补上稳定锚点。
enum MOBIHTMLTOC {
    static func extractAndAnnotate(_ html: String, fallbackTitle: String) -> (html: String, toc: [EPUBTOCEntry]) {
        let ns = html as NSString
        var existingIDs: Set<String> = []
        if let idRegex = try? NSRegularExpression(pattern: "\\bid\\s*=\\s*[\"']([^\"']+)[\"']", options: [.caseInsensitive]) {
            for match in idRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 2 {
                existingIDs.insert(ns.substring(with: match.range(at: 1)))
            }
        }
        let headingRegex = try? NSRegularExpression(pattern: "<h([1-6])([^>]*)>([\\s\\S]*?)</h\\1>", options: [.caseInsensitive])
        // 仅收录正文区标题，排除封面元数据里的书名 h1。
        let contentStart = html.range(of: "<div class=\"mobi-content\">")?.upperBound.utf16Offset(in: html) ?? 0
        let contentEnd = html.range(of: "<div class=\"mobi-notice\">")?.lowerBound.utf16Offset(in: html)
            ?? html.range(of: "</body>", options: [.caseInsensitive])?.lowerBound.utf16Offset(in: html)
            ?? ns.length
        let searchRange = NSRange(location: min(contentStart, ns.length), length: max(0, contentEnd - min(contentStart, ns.length)))
        var replacements: [(NSRange, String)] = []
        var links: [(level: Int, title: String, fragment: String)] = []
        var counter = 0
        for match in headingRegex?.matches(in: html, range: searchRange) ?? [] {
            guard match.numberOfRanges >= 4 else { continue }
            let level = Int(ns.substring(with: match.range(at: 1))) ?? 1
            let attrs = ns.substring(with: match.range(at: 2))
            let inner = ns.substring(with: match.range(at: 3))
            let stripped = inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            let title = EPUBTitleScanner.decodeEntities(stripped)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            guard !title.isEmpty else { continue }
            let existingID = idRegexFirst(attrs)
            let fragment: String
            var generatedID: String?
            if let existingID, !existingID.isEmpty {
                fragment = existingID
            } else {
                var candidate = ""
                repeat {
                    counter += 1
                    candidate = "smartpdf-sec-\(counter)"
                } while existingIDs.contains(candidate)
                generatedID = candidate
                fragment = candidate
            }
            existingIDs.insert(fragment)
            let idAttribute = generatedID != nil ? " id=\"\(fragment)\"" : ""
            replacements.append((match.range, "<h\(level)\(idAttribute)\(attrs)>\(inner)</h\(level)>"))
            links.append((level, title, fragment))
        }
        var output = ns
        for (range, replacement) in replacements.reversed() {
            output = output.replacingCharacters(in: range, with: replacement) as NSString
        }
        return (output as String, buildTree(links: links, fallbackTitle: fallbackTitle))
    }

    private static func idRegexFirst(_ attrs: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\bid\\s*=\\s*[\"']([^\"']+)[\"']", options: [.caseInsensitive]),
              let match = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: (attrs as NSString).length)),
              match.numberOfRanges >= 2 else { return nil }
        return (attrs as NSString).substring(with: match.range(at: 1))
    }

    private static func buildTree(links: [(level: Int, title: String, fragment: String)],
                                  fallbackTitle: String) -> [EPUBTOCEntry] {
        guard !links.isEmpty else {
            return [EPUBTOCEntry(id: "mobi-body", title: fallbackTitle, chapterIndex: 0, fragment: nil, children: [])]
        }
        let baseLevel = links.map(\.level).min() ?? 1
        return BookTOCBuilder.build(links.enumerated().map { index, link in
            BookTOCBuilder.Link(id: "mobi-toc-\(index)", title: link.title,
                                chapterIndex: 0, fragment: link.fragment, depth: link.level - baseLevel)
        })
    }
}
