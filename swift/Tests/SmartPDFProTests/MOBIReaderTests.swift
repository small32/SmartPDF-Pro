import Foundation
import Testing
@testable import SmartPDFPro

/// 自制 MOBI 夹具构造器：按 Mobipocket 文档与 KindleUnpack 验证过的字段布局合成合法样本。
enum MobiFixture {
    static func u16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    static func u32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    /// 仅用字面量指令的 PalmDOC 压缩器（回溯引用留给单元测试手工验证）。
    static func palmdocCompress(_ text: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var run: [UInt8] = []
        func flushRun() {
            guard !run.isEmpty else { return }
            out.append(UInt8(run.count))
            out.append(contentsOf: run)
            run = []
        }
        for byte in text {
            if byte == 0 || (9...127).contains(byte) {
                flushRun()
                out.append(byte)
            } else {
                run.append(byte)
                if run.count == 8 { flushRun() }
            }
        }
        flushRun()
        return out
    }

    static func palmDocHeader(compression: UInt16 = 2, textLength: UInt32 = 0, textRecords: UInt16,
                              cryptoType: UInt16 = 0) -> Data {
        var data = Data()
        data += u16(compression)
        data += u16(0)
        data += u32(textLength)
        data += u16(textRecords)
        data += u16(4096)
        data += u16(cryptoType)
        data += u16(0)
        precondition(data.count == 16)
        return data
    }

    /// MOBI 头（相对 "MOBI" 签名），headerLength 默认 232（0xE8）。
    static func mobiHeader(type: UInt32 = 2, encoding: UInt32 = 65001,
                           firstNonBook: UInt32 = 0xFFFF_FFFF, fullNameOffset: UInt32 = 0, fullNameLength: UInt32 = 0,
                           locale: UInt32 = 2052, minVersion: UInt32 = 6,
                           firstImageIndex: UInt32 = 0xFFFF_FFFF,
                           huffRecordOffset: UInt32 = 0, huffRecordCount: UInt32 = 0,
                           exthFlags: UInt32 = 0,
                           drmOffset: UInt32 = 0xFFFF_FFFF, drmCount: UInt32 = 0,
                           extraDataFlags: UInt16 = 0,
                           headerLength: UInt32 = 232) -> Data {
        var data = Data()
        data += Data("MOBI".utf8)
        data += u32(headerLength)
        data += u32(type)
        data += u32(encoding)
        data += u32(0)          // uniqueId
        data += u32(6)          // generator version
        data += Data(count: 40) // 索引块 24..63
        data += u32(firstNonBook)
        data += u32(fullNameOffset)
        data += u32(fullNameLength)
        data += u32(locale)
        data += u32(0)
        data += u32(0)
        data += u32(minVersion)
        data += u32(firstImageIndex)
        data += u32(huffRecordOffset)
        data += u32(huffRecordCount)
        data += u32(0)
        data += u32(0)
        data += u32(exthFlags)
        data += Data(count: 36)  // 116..151
        data += u32(drmOffset)
        data += u32(drmCount)
        data += u32(0)
        data += u32(0)
        data += Data(count: 58)  // 168..225
        data += u16(extraDataFlags)
        data += Data(count: 4)   // 228..231
        precondition(data.count == Int(headerLength), "MOBI 头长度与声明不符")
        return data
    }

    static func exth(records: [(UInt32, Data)]) -> Data {
        var body = Data()
        for (id, value) in records {
            body += u32(id)
            body += u32(UInt32(8 + value.count))
            body += value
        }
        var data = Data("EXTH".utf8)
        data += u32(UInt32(12 + body.count))
        data += u32(UInt32(records.count))
        data += body
        return data
    }

    static func record0(compression: UInt16 = 2, textLength: UInt32 = 0, textRecords: UInt16,
                        cryptoType: UInt16 = 0, mobi: Data, exth: Data = Data(), fullName: Data = Data()) -> Data {
        var header = mobi
        let fullNameOffset = UInt32(16 + header.count + exth.count)
        if !fullName.isEmpty {
            // fullNameOffset / fullNameLength 字段位于相对签名 68 / 72 处，即 header 索引 68 / 72。
            header.replaceSubrange(68..<72, with: u32(fullNameOffset))
            header.replaceSubrange(72..<76, with: u32(UInt32(fullName.count)))
        }
        var data = palmDocHeader(compression: compression, textLength: textLength,
                                 textRecords: textRecords, cryptoType: cryptoType)
        data += header
        data += exth
        data += fullName
        while data.count % 4 != 0 { data.append(0) }
        return data
    }

    /// 组装单文件 PalmDB：PDB 头 78 字节 + 记录表 + 记录数据（记录按文件绝对位置 4 字节对齐，
    /// 与写入循环的补位一致）。
    static func buildPDB(records: [Data], name: String = "MobiFixture") -> Data {
        var offsets: [Int] = []
        var cursor = 78 + 8 * records.count
        for record in records {
            offsets.append(cursor)
            cursor += record.count
            cursor = (cursor + 3) & ~3
        }
        var data = Data(count: 32)
        let nameBytes = Array(name.utf8.prefix(31))
        data.replaceSubrange(0..<nameBytes.count, with: nameBytes)
        data += Data(count: 28)               // 32..59
        data += Data("BOOK".utf8)             // type @60
        data += Data("MOBI".utf8)             // creator @64
        data += Data(count: 8)                // uniqueId + nextRecordListID
        data += u16(UInt16(records.count))    // numRecords @76
        precondition(data.count == 78)
        for offset in offsets {
            data += u32(UInt32(offset))
            data += Data(count: 4)  // attributes(1) + uniqueID(3)，记录条目共 8 字节
        }
        precondition(data.count == 78 + 8 * records.count)
        for record in records {
            data += record
            while data.count % 4 != 0 { data.append(0) }
        }
        return data
    }

    struct BookOptions {
        var compression: UInt16 = 2
        var cryptoType: UInt16 = 0
        /// 文本按条切分后每条的压缩输入。
        var textChunks: [String]
        var title: String?
        var exth: Data = Data()
        var firstImageIndex: UInt32 = 0xFFFF_FFFF
        var imageRecords: [Int: Data] = [:]
        var extraDataFlags: UInt16 = 0
        /// 文本记录压缩后的额外变换（如追加尾部数据）。
        var recordTransform: (Data) -> Data = { $0 }
        var encoding: UInt32 = 65001
        var minVersion: UInt32 = 6
        var huffRecordOffset: UInt32 = 0
        var huffRecordCount: UInt32 = 0
        var trailingRecords: [Data] = []
    }

    static func mobiBook(_ options: BookOptions) -> Data {
        let chunks = options.textChunks.map { Array($0.utf8) }
        let totalText = chunks.reduce(0) { $0 + $1.count }
        let fullName = options.title.map { Array($0.utf8) } ?? []
        let header = mobiHeader(encoding: options.encoding, minVersion: options.minVersion,
                                firstImageIndex: options.firstImageIndex,
                                huffRecordOffset: options.huffRecordOffset,
                                huffRecordCount: options.huffRecordCount,
                                exthFlags: options.exth.isEmpty ? 0 : 0x40,
                                extraDataFlags: options.extraDataFlags)
        var records: [Data] = []
        records.append(record0(compression: options.compression, textLength: UInt32(totalText),
                               textRecords: UInt16(chunks.count), cryptoType: options.cryptoType,
                               mobi: header, exth: options.exth,
                               fullName: Data(fullName)))
        for chunk in chunks {
            let compressed = options.compression == 1 ? Data(chunk) : Data(palmdocCompress(chunk))
            records.append(options.recordTransform(compressed))
        }
        let maxImageIndex = options.imageRecords.keys.max() ?? -1
        for index in 0...max(maxImageIndex, records.count - 1) {
            if let image = options.imageRecords[index] {
                records.append(image)
            } else if index >= records.count {
                records.append(Data("PAD!".utf8))
            }
        }
        records.append(contentsOf: options.trailingRecords)
        return buildPDB(records: records)
    }
}

@Suite("MOBIReader 解析与安全")
struct MOBIReaderTests {
    // MARK: - 基本解析

    @Test func headingTOCBuildsHierarchyWithStableAnchors() throws {
        let body = "<html><body><h1>第一章</h1><h2>第一节</h2><h2>第二节</h2><h1>第二章</h1></body></html>"
        let (html, warnings) = try MOBIReader.parse(data: Data(MobiFixture.mobiBook(.init(textChunks: [body], title: "目录书"))))
        #expect(warnings.isEmpty)
        let annotated = MOBIHTMLTOC.extractAndAnnotate(html, fallbackTitle: "目录书")
        #expect(annotated.toc.map(\.title) == ["第一章", "第二章"])
        let first = try #require(annotated.toc.first)
        #expect(first.children.map(\.title) == ["第一节", "第二节"])
        let firstID = try #require(first.fragment)
        let childID = try #require(first.children.first?.fragment)
        #expect(annotated.html.contains("id=\"\(firstID)\""))
        #expect(annotated.html.contains("id=\"\(childID)\""))
    }

    @Test func parsesMOBI7BookToSafeOfflineHTML() throws {
        let body = "<html><head></head><body><h1>第一章</h1><p>中文内容测试。</p></body></html>"
        let data = MobiFixture.mobiBook(.init(
            textChunks: [body],
            title: "MOBI 测试书",
            exth: MobiFixture.exth(records: [
                (100, Data("张三".utf8)),
                (101, Data("测试出版社".utf8)),
                (103, Data("一本用于测试的书。".utf8)),
            ])
        ))
        let (html, warnings) = try MOBIReader.parse(data: Data(data))
        #expect(html.contains("<title>MOBI 测试书</title>"))
        #expect(html.contains("张三"))
        #expect(html.contains("测试出版社"))
        #expect(html.contains("第一章"))
        #expect(html.contains("中文内容测试。"))
        #expect(html.contains("default-src 'none'"))
        #expect(html.contains("script-src 'none'"))
        #expect(html.contains("img-src data:"))
        #expect(html.lowercased().contains("<body"))
        #expect(!html.lowercased().contains("<script"))
        #expect(warnings.allSatisfy { !$0.isEmpty })
    }

    @Test func splitsTextAcrossRecordsAndConcatenates() throws {
        let first = "<html><body><p>前半部分。"
        let second = "后半部分。</p></body></html>"
        let data = MobiFixture.mobiBook(.init(textChunks: [first, second], title: "分条书"))
        let (html, _) = try MOBIReader.parse(data: Data(data))
        #expect(html.contains("前半部分。"))
        #expect(html.contains("后半部分。"))
    }

    @Test func uncompressedRecordsAreAccepted() throws {
        let data = MobiFixture.mobiBook(.init(
            compression: 1,
            textChunks: ["<html><body><p>未压缩正文</p></body></html>"],
            title: "未压缩"
        ))
        let (html, _) = try MOBIReader.parse(data: Data(data))
        #expect(html.contains("未压缩正文"))
    }

    @Test func encoding1252IsDecoded() throws {
        let titleBytes: [UInt8] = Array("Caf".utf8) + [0xE9]
        let title = String(decoding: titleBytes.map(MOBIBookParser.cp1252Scalar), as: Unicode.UTF32.self)
        #expect(title == "Café")
        let body = "<html><body><p>Cafe</p></body></html>"
        // 直接构造带 1252 编码 fullName 的书。
        let header = MobiFixture.mobiHeader(encoding: 1252)
        let rec0 = MobiFixture.record0(compression: 1, textLength: UInt32(body.utf8.count),
                                       textRecords: 1, mobi: header, fullName: Data(titleBytes))
        let file = MobiFixture.buildPDB(records: [rec0, Data(body.utf8)])
        let (html, _) = try MOBIReader.parse(data: Data(file))
        #expect(html.contains("Café"))
    }

    // MARK: - 尾部数据

    @Test func trailingDataEntriesAreStripped() throws {
        // extraDataFlags = 0b11：多字节重叠（bit0）+ 索引尾部条目（bit1）。
        // 每条记录追加：[重叠字节][重叠指示 0x01][长度 1 的尾部条目 0x81]。
        let chunk = "<html><body><p>尾部数据剥离测试。</p></body></html>"
        let data = MobiFixture.mobiBook(.init(
            textChunks: [chunk],
            title: "尾部书",
            extraDataFlags: 3,
            recordTransform: { compressed in
                var record = compressed
                record.append(0xE4) // 多字节字符重叠字节
                record.append(0x01) // 指示：1 个重叠字节
                record.append(0x81) // 尾部条目：总长 1（含长度字节）
                return record
            }
        ))
        let (html, warnings) = try MOBIReader.parse(data: Data(data))
        #expect(html.contains("尾部数据剥离测试。"))
        #expect(!html.contains("\u{FFFD}\u{FFFD}"))
        #expect(warnings.allSatisfy { !$0.contains("不完整") })
    }

    // MARK: - 安全清理

    @Test func stripsScriptEventAttributesAndDangerousTags() throws {
        let body = """
        <html><body><p onclick="alert(1)">文字</p><script>alert("x")</script>\
        <a href="javascript:alert(1)">链接</a><img src="ok.png" onerror="alert(2)">\
        <iframe src="http://evil.example"></iframe><form><input></form></body></html>
        """
        let data = MobiFixture.mobiBook(.init(textChunks: [body], title: "注入书"))
        let (html, warnings) = try MOBIReader.parse(data: Data(data))
        let lowercased = html.lowercased()
        #expect(!lowercased.contains("<script"))
        #expect(!lowercased.contains("onclick"))
        #expect(!lowercased.contains("onerror"))
        #expect(!lowercased.contains("javascript:"))
        #expect(!lowercased.contains("<iframe"))
        #expect(!lowercased.contains("<form"))
        #expect(html.contains("文字"))
        #expect(html.contains("链接"))
        #expect(warnings.contains { $0.contains("清理") })
    }

    @Test func plainTextBodyIsEscaped() throws {
        let data = MobiFixture.mobiBook(.init(
            textChunks: ["第一行\n第二行 & 更多"],
            title: "纯文本书"
        ))
        let (html, warnings) = try MOBIReader.parse(data: Data(data))
        #expect(html.contains("第一行</p>"))
        #expect(html.contains("第二行 &amp; 更多"))
        #expect(warnings.contains { $0.contains("纯文本") })
    }

    // MARK: - 图片内联

    @Test func inlinesImagesAsDataURLs() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x42, count: 64) + Data([0xFF, 0xD9])
        let body = "<html><body><p>图一</p><img src=\"file0002\" alt=\"图一\"></body></html>"
        let data = MobiFixture.mobiBook(.init(
            textChunks: [body],
            title: "图片书",
            firstImageIndex: 2,
            imageRecords: [2: jpeg]
        ))
        let (html, warnings) = try MOBIReader.parse(data: Data(data))
        #expect(html.contains("data:image/jpeg;base64,"))
        #expect(html.contains("图一"))
        #expect(warnings.contains { $0.contains("已内联 1 张图片") })
    }

    @Test func unmappableImageSrcIsDropped() throws {
        let body = "<html><body><img src=\"cover.jpg\"></body></html>"
        let data = MobiFixture.mobiBook(.init(textChunks: [body], title: "无图书"))
        let (html, warnings) = try MOBIReader.parse(data: Data(data))
        #expect(!html.contains("cover.jpg"))
        #expect(warnings.contains { $0.contains("无法在文件内定位") })
    }

    // MARK: - DRM 拒绝

    @Test func rejectsEncryptedMOBI() throws {
        let book = MobiFixture.mobiBook(.init(
            cryptoType: 1,
            textChunks: ["<html><body><p>x</p></body></html>"]
        ))
        #expect(throws: MOBIError.self) {
            _ = try MOBIReader.parse(data: Data(book))
        }
        do {
            _ = try MOBIReader.parse(data: Data(book))
            Issue.record("加密文件应当被拒绝")
        } catch let error as MOBIError {
            guard case .drm = error else {
                Issue.record("应抛出 DRM 错误，实际：\(error)")
                return
            }
            #expect(error.localizedDescription.contains("DRM"))
            #expect(error.localizedDescription.contains("不会尝试绕过"))
        }
    }

    @Test(arguments: [UInt32(0x2000), UInt32.max]) func rejectsDRMCountInMobiHeader(offset: UInt32) throws {
        let header = MobiFixture.mobiHeader(drmOffset: offset, drmCount: 2)
        let rec0 = MobiFixture.record0(textRecords: 1, mobi: header)
        let compressed = Data(MobiFixture.palmdocCompress(Array("<html><body><p>x</p></body></html>".utf8)))
        let file = MobiFixture.buildPDB(records: [rec0, compressed])
        #expect(throws: MOBIError.self) {
            _ = try MOBIReader.parse(data: Data(file))
        }
    }

    @Test func rejectsDRMIdentityInEXTH() throws {
        let data = MobiFixture.mobiBook(.init(
            textChunks: ["<html><body><p>x</p></body></html>"],
            exth: MobiFixture.exth(records: [(1, Data([0, 0, 0, 7]))])
        ))
        do {
            _ = try MOBIReader.parse(data: Data(data))
            Issue.record("EXTH DRM 标识应当被拒绝")
        } catch let error as MOBIError {
            guard case .drm = error else { Issue.record("应抛出 DRM 错误"); return }
            #expect(error.localizedDescription.contains("DRM"))
        }
    }

    // MARK: - KF8

    @Test func huffLongCodeCrossesBytesAndHonorsOutputLimit() throws {
        let u32 = MobiFixture.u32, u16 = MobiFixture.u16
        var huff = Data("HUFF".utf8) + u32(24) + u32(24) + u32(1048) + Data(count: 8)
        for prefix in 0..<256 { huff += u32(prefix == 0 ? 8 : 0xff88) }
        for length in 1...32 {
            huff += u32(length == 8 ? 1 : 0) + u32(length == 8 ? 255 : 1)
        }
        var dict = Data("CDIC".utf8) + u32(16) + u32(2) + u32(1)
        dict += u16(4) + u16(7) + u16(0x8001) + Data([65]) + u16(0x8001) + Data([66])
        let decoder = try MOBIHuff(bytes: Array(huff + dict), records: [0..<huff.count, huff.count..<(huff.count + dict.count)])
        // 000000001、11111110、七个填充位。
        #expect(try decoder.decode([0, 0xff, 0], limit: 2) == [65, 66])
        #expect(throws: MOBIError.self) { try decoder.decode([0, 0xff, 0], limit: 1) }
    }

    @Test func kf8HuffDictionaryAndRecursivePhrase() throws {
        let u32 = MobiFixture.u32, u16 = MobiFixture.u16
        var header = MobiFixture.mobiHeader(minVersion: 8, huffRecordOffset: 2, huffRecordCount: 2)
        header.replaceSubrange(20..<24, with: u32(8))
        var huff = Data("HUFF".utf8) + u32(24) + u32(24) + u32(1048) + Data(count: 8)
        for _ in 0..<256 { huff += u32(0xff88) }
        huff += Data(count: 256)
        let literal = Data("原生正文".utf8)
        var dictionary = Data("CDIC".utf8) + u32(16) + u32(2) + u32(1)
        dictionary += u16(4) + u16(UInt16(6 + literal.count))
        dictionary += u16(0x8000 | UInt16(literal.count)) + literal + u16(1) + Data([255])
        let rec = MobiFixture.record0(compression: 0x4448, textLength: UInt32(literal.count * 4), textRecords: 1, mobi: header)
        func book(_ dict: Data) -> Data {
            MobiFixture.buildPDB(records: [rec, Data([254,255,254,255]), huff, dict])
        }
        let result = try MOBIReader.parse(data: book(dictionary))
        #expect(result.html.contains(String(repeating: "原生正文", count: 4)))
        #expect(result.warnings.contains { $0.contains("未重组") })
        dictionary[dictionary.count - 1] = 254
        #expect(throws: MOBIError.self) { try MOBIReader.parse(data: book(dictionary)) }
        #expect(throws: MOBIError.self) { try MOBIReader.parse(data: book(Data(dictionary.prefix(16)))) }
    }

    @Test func kf8WithoutFallbackIsRejectedWithExplanation() throws {
        // KF8 头 + 两条伪文本记录，无回退内容。
        let header = MobiFixture.mobiHeader(type: 2, huffRecordOffset: 1, huffRecordCount: 2)
        let rec0 = MobiFixture.record0(compression: 0x4448, textRecords: 2, mobi: header)
        let junk = Data(repeating: 0x5A, count: 64)
        let file = MobiFixture.buildPDB(records: [rec0, junk, junk])
        do {
            _ = try MOBIReader.parse(data: Data(file))
            Issue.record("KF8 压缩正文应当给出明确的不支持说明")
        } catch let error as MOBIError {
            guard case .unsupported(let message) = error else {
                Issue.record("应抛出不支持错误，实际：\(error)")
                return
            }
            #expect(message.contains("KF8"))
            #expect(message.contains("DRM"))
        }
    }

    @Test func kf8ComboFileUsesMobiFallback() throws {
        // 组合布局：记录 0 为 KF8 头（compression 0x4448），记录 3 为旧版 MOBI7 头。
        let kf8Header = MobiFixture.mobiHeader(huffRecordOffset: 1, huffRecordCount: 1)
        let kf8Rec0 = MobiFixture.record0(compression: 0x4448, textRecords: 2, mobi: kf8Header)
        let kf8Junk = Data(repeating: 0x5A, count: 64)
        let mobi7Header = MobiFixture.mobiHeader(extraDataFlags: 0)
        let fallbackBody = "<html><body><p>组合文件回退正文。</p></body></html>"
        let mobi7Rec0 = MobiFixture.record0(textLength: UInt32(fallbackBody.utf8.count), textRecords: 1,
                                            mobi: mobi7Header,
                                            fullName: Data("回退书".utf8))
        let fallbackText = Data(MobiFixture.palmdocCompress(Array(fallbackBody.utf8)))
        let file = MobiFixture.buildPDB(records: [kf8Rec0, kf8Junk, Data("BOUNDARY".utf8), mobi7Rec0, fallbackText])
        let (html, warnings) = try MOBIReader.parse(data: Data(file))
        #expect(html.contains("组合文件回退正文。"))
        #expect(warnings.contains { $0.contains("旧版 MOBI") })
    }

    // MARK: - 损坏输入

    @Test func corruptInputsThrowReadableErrors() throws {
        var cases: [(String, Data)] = []
        cases.append(("空文件", Data()))
        cases.append(("短文件", Data(repeating: 0x41, count: 40)))
        // 签名错误：合法 PalmDOC 头但记录 0 无 MOBI 签名。
        var badSigRec0 = MobiFixture.palmDocHeader(textRecords: 0)
        badSigRec0 += Data("XXXX".utf8)
        badSigRec0 += Data(count: 228)
        cases.append(("签名错误", MobiFixture.buildPDB(records: [badSigRec0])))
        // 文本记录数超出 PDB 记录数。
        let header = MobiFixture.mobiHeader()
        let rec0 = MobiFixture.record0(textRecords: 5, mobi: header)
        cases.append(("记录数越界", MobiFixture.buildPDB(records: [rec0, Data("xx".utf8)])))
        // 记录偏移越界。
        var file = MobiFixture.buildPDB(records: [rec0])
        file.replaceSubrange(78..<82, with: MobiFixture.u32(0xFFFF_FF00))
        cases.append(("偏移越界", file))
        for (name, data) in cases {
            do {
                _ = try MOBIReader.parse(data: data)
                Issue.record("\(name) 应当抛出错误")
            } catch let error as MOBIError {
                #expect(!error.localizedDescription.isEmpty, "\(name) 错误描述为空")
            }
        }
    }

    // MARK: - PalmDOC 解压单元测试

    @Test func palmDocDecodesLiteralsRunsMatchesAndSpacePairs() throws {
        // 字面量
        let (literals, truncated) = MOBIReader.decompressPalmDoc([0x41, 0x42, 0x43])
        #expect(!truncated)
        #expect(literals == [0x41, 0x42, 0x43])
        // 字面量串
        let (run, _) = MOBIReader.decompressPalmDoc([0x03, 0x80, 0x81, 0x82])
        #expect(run == [0x80, 0x81, 0x82])
        // 回溯引用：6 个 'A' 后，距离 6 长度 4 → 共 10 个 'A'
        let (matched, _) = MOBIReader.decompressPalmDoc([0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x80, 0x31])
        #expect(matched.count == 10)
        #expect(matched.allSatisfy { $0 == 0x41 })
        // 空格对：0xC1 → 空格 + 'A'
        let (spaced, _) = MOBIReader.decompressPalmDoc([0xC1])
        #expect(spaced == [0x20, 0x41])
        // 零字节按字面量输出
        let (zero, _) = MOBIReader.decompressPalmDoc([0x00])
        #expect(zero == [0x00])
    }

    @Test func palmDocDetectsTruncationAndInvalidReferences() throws {
        // 声称 5 字节字面量串但输入不足
        let (short, truncated) = MOBIReader.decompressPalmDoc([0x05, 0x41])
        #expect(truncated)
        #expect(short == [0x41])
        // 距离为 0 的回溯引用
        let (_, zeroDistance) = MOBIReader.decompressPalmDoc([0x80, 0x03])
        #expect(zeroDistance)
        // 距离超出已输出长度（已输出 1 字节，距离 8）
        let (_, farAway) = MOBIReader.decompressPalmDoc([0x41, 0x80, 0x40])
        #expect(farAway)
    }

    @Test func palmDocEnforcesOutputLimit() throws {
        let input = [UInt8](repeating: 0x41, count: 2000)
        let (bytes, truncated) = MOBIReader.decompressPalmDoc(input, maxOutput: 100)
        #expect(truncated)
        #expect(bytes.count == 100)

        // 字面量串与空格对指令也必须受 maxOutput 约束，且不能谎报未截断。
        let (run, runTruncated) = MOBIReader.decompressPalmDoc([0x03, 0x41, 0x42, 0x43], maxOutput: 2)
        #expect(runTruncated)
        #expect(run == [0x41, 0x42])
        let (spaced, spacedTruncated) = MOBIReader.decompressPalmDoc([0xC1, 0xC2], maxOutput: 3)
        #expect(spacedTruncated)
        #expect(spaced == [0x20, 0x41])
    }

    @Test func trailingEntrySizeDecoder() throws {
        #expect(MOBIBookParser.sizeOfTrailingEntry([0x81], at: 1) == 1)
        #expect(MOBIBookParser.sizeOfTrailingEntry([0x82, 0x41], at: 2) == 0x41 | (0x02 << 7))
        #expect(MOBIBookParser.sizeOfTrailingEntry([0x01, 0x82, 0x7F], at: 3) == 0x7F | (0x02 << 7))
    }

    // MARK: - 与 DocumentTab 的接线（lead 负责 makeTab 接入）

    @Test @MainActor func validFixtureFeedsDocumentTab() throws {
        let body = "<html><body><p>接线测试正文。</p></body></html>"
        let data = MobiFixture.mobiBook(.init(textChunks: [body], title: "接线书"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mobi")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(data).write(to: url)
        let tab = DocumentService.shared.makeTab(for: url)
        #expect(tab.errorMessage == nil)
        #expect(tab.kind == .mobi)
        let html = try #require(tab.mobiHTML)
        #expect(html.contains("接线测试正文。"))
        #expect(html.contains("接线书"))
        let printURL = try #require(tab.printURLs.first)
        #expect(tab.webPageURL == printURL)
        #expect(FileManager.default.fileExists(atPath: printURL.path))
        #expect(try String(contentsOf: printURL, encoding: .utf8).contains("接线测试正文。"))
        let folder = tab.tempDirectory
        #expect(folder != nil)
        tab.cleanupTempDirectory()
        if let folder {
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
        #expect(tab.tempDirectory == nil)
    }
}