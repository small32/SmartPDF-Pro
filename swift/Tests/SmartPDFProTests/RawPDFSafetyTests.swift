import Foundation
import PDFKit
import Testing
import zlib
@testable import SmartPDFPro

/// RawPDFDocument 解析/序列化边界的防御性回归：正常数据仍须完整读写，异常数据必须抛错而不是崩溃或静默破坏目标。
@Suite("Raw PDF 安全边界")
struct RawPDFSafetyTests {
    // MARK: 生成辅助

    private static func rawPDF(_ objects: [(Int, String)], root: Int = 1, xrefLineOverrides: [Int: String] = [:]) -> Data {
        var output = Data("%PDF-1.5\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)
        var offsets: [Int: Int] = [:]
        for (number, body) in objects {
            offsets[number] = output.count
            output.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let xrefOffset = output.count
        let maxNumber = offsets.keys.max() ?? root
        output.append(Data("xref\n0 \(maxNumber + 1)\n0000000000 65535 f \n".utf8))
        for number in 1...maxNumber {
            let line = xrefLineOverrides[number] ?? String(format: "%010d 00000 n \n", offsets[number] ?? 0)
            output.append(Data(line.utf8))
        }
        output.append(Data("trailer\n<< /Size \(maxNumber + 1) /Root \(root) 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    private static func contentStream(_ content: String) -> String {
        "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream"
    }

    private static func plainPDF(pageCount: Int = 2) -> Data {
        var objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [\( (3..<(3 + pageCount)).map { "\($0) 0 R" }.joined(separator: " ") )] /Count \(pageCount) >>")
        ]
        for index in 0..<pageCount {
            let page = 3 + index
            let content = 3 + pageCount + index
            objects.append((page, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents \(content) 0 R >>"))
            objects.append((content, contentStream("q 0.5 0.5 0.5 rg 0 0 100 100 re f Q\n")))
        }
        return rawPDF(objects)
    }

    /// 带 Catalog /Names/Dests 命名目的地的文档（键 intro、extra）。
    private static func namedDestsPDF() -> Data {
        rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 5 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (5, "<< /Names [(intro) [3 0 R /Fit] (extra) [4 0 R /Fit]] >>")
        ])
    }

    private static func deflate(_ input: Data) -> Data {
        let source = [UInt8](input)
        var bound = compressBound(uLong(source.count))
        var destination = [UInt8](repeating: 0, count: Int(bound))
        let status: Int32 = source.withUnsafeBufferPointer { src in
            destination.withUnsafeMutableBufferPointer { dst in
                var length = bound
                let result = compress2(dst.baseAddress, &length, src.baseAddress!, uLong(source.count), 9)
                bound = length
                return result
            }
        }
        precondition(status == Z_OK, "deflate failed")
        return Data(destination.prefix(Int(bound)))
    }

    /// 组装含交叉引用流的 PDF；可选对象流。对象号须自 1 起连续无空洞；xref 行编码 W = [1 3 1]。
    /// 各 *Override/*Suffix 参数用于在合法结构上注入恶意键值。
    private static func xrefStreamPDF(
        directObjects: [(Int, String)],
        members: [(Int, String)] = [],
        objectStreamNumber: Int? = nil,
        objectStreamDictSuffix: String = "",
        objectStreamHeaderOverride: String? = nil,
        xrefDictSuffix: String = "",
        xrefPayloadOverride: Data? = nil,
        xrefNumber: Int,
        root: Int = 1
    ) -> Data {
        var output = Data("%PDF-1.5\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)
        var offsets: [Int: Int] = [:]
        for (number, body) in directObjects {
            offsets[number] = output.count
            output.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
        }
        if let streamNumber = objectStreamNumber {
            var header = Data()
            var cursor = 0
            for (number, body) in members {
                header.append(Data("\(number) \(cursor)\n".utf8))
                cursor += body.utf8.count + 1
            }
            if let override = objectStreamHeaderOverride { header = Data(override.utf8) }
            let first = header.count
            var decoded = header
            for (_, body) in members {
                decoded.append(Data(body.utf8))
                decoded.append(0x0A)
            }
            let compressed = deflate(decoded)
            offsets[streamNumber] = output.count
            output.append(Data("\(streamNumber) 0 obj\n<< /Type /ObjStm /N \(members.count) /First \(first) /Filter /FlateDecode /Length \(compressed.count)\(objectStreamDictSuffix) >>\nstream\n".utf8))
            output.append(compressed)
            output.append(Data("\nendstream\nendobj\n".utf8))
        }
        let allNumbers = directObjects.map(\.0) + members.map(\.0) + [xrefNumber] + (objectStreamNumber.map { [$0] } ?? [])
        let maxNumber = allNumbers.max() ?? 1
        let xrefOffset = output.count
        offsets[xrefNumber] = xrefOffset
        let memberNumbers = Set(members.map(\.0))
        var rowBytes = [UInt8(0), 0, 0, 0, 255]
        func appendRow(_ type: UInt8, _ field2: Int, _ field3: UInt8) {
            rowBytes.append(type)
            rowBytes.append(UInt8((field2 >> 16) & 0xFF))
            rowBytes.append(UInt8((field2 >> 8) & 0xFF))
            rowBytes.append(UInt8(field2 & 0xFF))
            rowBytes.append(field3)
        }
        for number in 1...maxNumber {
            if memberNumbers.contains(number) {
                appendRow(2, objectStreamNumber ?? 0, 0)
            } else {
                appendRow(1, offsets[number] ?? 0, 0)
            }
        }
        let payload = xrefPayloadOverride ?? deflate(Data(rowBytes))
        output.append(Data("\(xrefNumber) 0 obj\n<< /Type /XRef /Size \(maxNumber + 1) /W [1 3 1] /Root \(root) 0 R /Index [0 \(maxNumber + 1)] /Filter /FlateDecode /Length \(payload.count)\(xrefDictSuffix) >>\nstream\n".utf8))
        output.append(payload)
        output.append(Data("\nendstream\nendobj\n".utf8))
        output.append(Data("startxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    private static func replacingStartxref(_ data: Data, with numberText: String) -> Data {
        let bytes = [UInt8](data)
        let needle = Array("startxref".utf8)
        guard bytes.count >= needle.count else { return data }
        var index = bytes.count - needle.count
        while index >= 0, Array(bytes[index..<(index + needle.count)]) != needle { index -= 1 }
        guard index >= 0 else { return data }
        var output = Data(bytes[0..<index])
        output.append(Data("startxref\n\(numberText)\n%%EOF\n".utf8))
        return output
    }

    private static func text(_ value: RawPDFValue?) -> String? {
        guard case .string(let data)? = value else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: 正常路径

    @Test func classicDocumentParsesAndStreamsIntact() throws {
        let source = try RawPDFSource(data: Self.plainPDF(pageCount: 2))
        #expect(try source.catalog["Type"]?.nameValue == "Catalog")
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 2)
        guard case .stream(_, let data) = try source.object(5) else {
            Issue.record("对象 5 应为内容流"); return
        }
        #expect(String(data: data, encoding: .utf8) == "q 0.5 0.5 0.5 rg 0 0 100 100 re f Q\n")
    }

    @Test func xrefStreamDocumentParses() throws {
        let pdf = Self.xrefStreamPDF(
            directObjects: [
                (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R >>"),
                (4, Self.contentStream("q 0 0 1 rg 0 0 50 50 re f Q\n"))
            ],
            xrefNumber: 5
        )
        let source = try RawPDFSource(data: pdf)
        #expect(try source.catalog["Type"]?.nameValue == "Catalog")
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 1)
        guard case .stream(_, let data) = try source.object(4) else {
            Issue.record("对象 4 应为内容流"); return
        }
        #expect(String(data: data, encoding: .utf8) == "q 0 0 1 rg 0 0 50 50 re f Q\n")
    }

    @Test func objectStreamDocumentParsesCompressedObjects() throws {
        let pdf = Self.xrefStreamPDF(
            directObjects: [
                (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Properties << /MC0 6 0 R /MC1 7 0 R >> >> /Contents 4 0 R >>"),
                (4, Self.contentStream("q 1 0 0 rg 0 0 50 50 re f Q\n"))
            ],
            members: [(6, "<< /Type /OCG /Name (Layer Red) >>"), (7, "<< /Type /OCG /Name (Layer Blue) >>")],
            objectStreamNumber: 5,
            xrefNumber: 8
        )
        let source = try RawPDFSource(data: pdf)
        let red = try source.object(6)
        let blue = try source.object(7)
        #expect(red.dictionaryValue?["Type"]?.nameValue == "OCG")
        #expect(blue.dictionaryValue?["Type"]?.nameValue == "OCG")
        #expect(Self.text(red.dictionaryValue?["Name"]) == "Layer Red")
        #expect(Self.text(blue.dictionaryValue?["Name"]) == "Layer Blue")
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 1)
    }

    @Test func mergePlainDocumentsProducesValidTwoPagePDF() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.plainPDF(pageCount: 1), sourceData: Self.plainPDF(pageCount: 1))
        #expect(try #require(PDFDocument(data: merged)).pageCount == 2)
        let reopened = try RawPDFSource(data: merged)
        let pages = try RawPDFAssembler.pages(in: reopened)
        #expect(pages.count == 2)
    }

    @Test func mergeKeepsNonConflictingNamedDestinations() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.plainPDF(pageCount: 1), sourceData: Self.namedDestsPDF())
        let reopened = try RawPDFSource(data: merged)
        let catalog = try reopened.catalog
        let names = try #require(try reopened.dictionary(catalog["Names"]))
        let dests = try #require(try reopened.dictionary(names["Dests"]))
        let pairs = try #require(dests["Names"]?.arrayValue)
        var keys: [String] = []
        var index = pairs.startIndex
        while index + 1 < pairs.endIndex {
            if let key = Self.text(pairs[index]), !key.isEmpty { keys.append(key) }
            index += 2
        }
        #expect(Set(keys) == Set(["intro", "extra"]))
    }

    @Test func shallowReferenceChainClonesAndSerializes() throws {
        var objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R /OCProperties 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>")
        ]
        for link in 5...54 { objects.append((link, "\(link + 1) 0 R")) }
        objects.append((55, "<< /OCGs [] >>"))
        let source = try RawPDFSource(data: Self.rawPDF(objects))
        let pages = try RawPDFAssembler.pages(in: source)
        let assembler = RawPDFAssembler()
        let catalogID = try assembler.beginExtract(from: source, selectedPages: pages)
        #expect(catalogID == 1)
        let data = try assembler.serialize()
        let reopened = try RawPDFSource(data: data)
        let catalog = try reopened.catalog
        // OCProperties 克隆为引用链，需跟到链尾字典。
        var resolved = catalog["OCProperties"]
        for _ in 0..<200 {
            guard let ref = resolved?.referenceValue else { break }
            resolved = try reopened.object(ref)
        }
        #expect(resolved?.dictionaryValue?["OCGs"]?.arrayValue?.isEmpty == true)
    }

    // MARK: 解析边界（须抛错而非崩溃）

    @Test func startxrefDigitOverflowThrows() throws {
        let pdf = Self.replacingStartxref(Self.plainPDF(pageCount: 1), with: "99999999999999999999999999")
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func classicXrefSubsectionRangeOverflowThrows() throws {
        var output = Data("%PDF-1.5\n".utf8)
        output.append(Data("1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n".utf8))
        output.append(Data("2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n".utf8))
        let xrefOffset = output.count
        output.append(Data("xref\n0 4000000000 5\n".utf8))
        output.append(Data("trailer\n<< /Size 4000000000 /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: output) }
    }

    @Test func negativeXrefOffsetIsRejectedWithoutCrash() throws {
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>")
        ], xrefLineOverrides: [1: "-0000000015 00000 n \n"])
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func streamLengthBeyondEOFDoesNotTrapAndFallsBackToEndstream() throws {
        let content = "q 1 0 0 rg 0 0 10 10 re f Q"
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Length 9223372036854775807 >>\nstream\n\(content)\nendstream")
        ])
        let source = try RawPDFSource(data: pdf)
        guard case .stream(_, let data) = try source.object(3) else {
            Issue.record("对象 3 应为流"); return
        }
        #expect(String(data: data, encoding: .utf8) == content)
    }

    @Test func xrefStreamWidthBoundsThrow() throws {
        for widths in ["[8 1 1]", "[-1 2 1]"] {
            let pdf = Self.xrefStreamPDF(
                directObjects: [
                    (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                    (2, "<< /Type /Pages /Kids [] /Count 0 >>")
                ],
                xrefDictSuffix: " /W \(widths)",
                xrefNumber: 3
            )
            #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
        }
    }

    @Test func xrefStreamIndexRangeOverflowThrows() throws {
        let pdf = Self.xrefStreamPDF(
            directObjects: [
                (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                (2, "<< /Type /Pages /Kids [] /Count 0 >>")
            ],
            xrefDictSuffix: " /Index [9223372036854775800 10]",
            xrefNumber: 3
        )
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func xrefStreamNonIntegerIndexAndWidthEntriesThrow() throws {
        // 非整数元素被静默丢弃会把非法 /Index、/W 凑成合法长度，必须直接拒绝而不是错位解析。
        for suffix in [" /Index [0 4 /Bad 1]", " /Index [/Bad 0 4]"] {
            let pdf = Self.xrefStreamPDF(
                directObjects: [
                    (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                    (2, "<< /Type /Pages /Kids [] /Count 0 >>")
                ],
                xrefDictSuffix: suffix,
                xrefNumber: 3
            )
            #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
        }
        // 多一个非整数但剩余整数恰好 3 个：旧 compactMap 会让它凑成合法 /W。
        for widths in ["[/Bad 3 1]", "[1 3 1 /Bad]", "[1 3 1 0 /Bad]"] {
            let badWidth = Self.xrefStreamPDF(
                directObjects: [
                    (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                    (2, "<< /Type /Pages /Kids [] /Count 0 >>")
                ],
                xrefDictSuffix: " /W \(widths)",
                xrefNumber: 3
            )
            #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: badWidth) }
        }
    }

    @Test func xrefStreamNonArrayIndexThrows() throws {
        // /Index 非数组时不得静默退回默认 [0 /Size]，否则会错位解析交叉引用行。
        for suffix in [" /Index 5", " /Index (0 5)", " /Index 4 0 R"] {
            let pdf = Self.xrefStreamPDF(
                directObjects: [
                    (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                    (2, "<< /Type /Pages /Kids [] /Count 0 >>"),
                    (4, "5")
                ],
                xrefDictSuffix: suffix,
                xrefNumber: 5
            )
            #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
        }
    }

    @Test func xrefStreamIndirectArrayIndexIsRejected() throws {
        // 交叉引用表解析时对象索引尚未建立，间接 /Index 无法安全解析，必须拒绝而不是退回默认 [0 /Size]。
        let pdf = Self.xrefStreamPDF(
            directObjects: [
                (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                (2, "<< /Type /Pages /Kids [] /Count 0 >>"),
                (4, "[0 5]")
            ],
            xrefDictSuffix: " /Index 4 0 R",
            xrefNumber: 5
        )
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func xrefStreamFilterArrayWithNonNameEntryThrows() throws {
        // 非名称项被 compactMap 丢弃会让非法 /Filter 数组凑成合法过滤器链并错位 DecodeParms。
        for filter in ["[/FlateDecode 5]", "[/FlateDecode (Bad)]"] {
            let pdf = Self.xrefStreamPDF(
                directObjects: [
                    (1, "<< /Type /Catalog /Pages 2 0 R >>"),
                    (2, "<< /Type /Pages /Kids [] /Count 0 >>")
                ],
                xrefDictSuffix: " /Filter \(filter)",
                xrefNumber: 3
            )
            #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
        }
    }

    @Test func indirectPageTreeKidsArrayReadsCompletely() throws {
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids 10 0 R /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R >>"),
            (4, Self.contentStream("q 1 0 0 rg 0 0 50 50 re f Q\n")),
            (10, "[3 0 R]")
        ])
        let source = try RawPDFSource(data: pdf)
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 1)
        let extracted = try PageEditService.extractData(from: pdf, pages: [0])
        #expect(try RawPDFAssembler.pages(in: RawPDFSource(data: extracted)).count == 1)
    }

    @Test func objectStreamNegativeFirstThrows() throws {
        let pdf = Self.xrefStreamPDF(
            directObjects: [
                (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
                (4, Self.contentStream("q 0 0 1 rg 0 0 10 10 re f Q\n"))
            ],
            members: [(1, "<< /Type /Catalog /Pages 2 0 R >>")],
            objectStreamNumber: 5,
            objectStreamDictSuffix: " /First -5",
            xrefNumber: 6
        )
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func objectStreamHugeMemberOffsetThrows() throws {
        let pdf = Self.xrefStreamPDF(
            directObjects: [
                (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
                (4, Self.contentStream("q 0 0 1 rg 0 0 10 10 re f Q\n"))
            ],
            members: [(1, "<< /Type /Catalog /Pages 2 0 R >>")],
            objectStreamNumber: 5,
            objectStreamHeaderOverride: "1 9223372036854775800\n",
            xrefNumber: 6
        )
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func deepNestedValueParseThrows() throws {
        let depth = 100_000
        let deep = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Deep \(deep) >>"),
            (2, "<< /Type /Pages /Kids [] /Count 0 >>")
        ])
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func deepPageTreeThrows() throws {
        var objects: [(Int, String)] = [(1, "<< /Type /Catalog /Pages 2 0 R >>")]
        for node in 2...601 { objects.append((node, "<< /Type /Pages /Kids [\(node + 1) 0 R] >>")) }
        objects.append((602, "<< /Type /Page /Parent 601 0 R /MediaBox [0 0 100 100] >>"))
        let source = try RawPDFSource(data: Self.rawPDF(objects))
        #expect(throws: RawPDFError.self) { _ = try RawPDFAssembler.pages(in: source) }
    }

    @Test func deepReferenceChainCloneThrows() throws {
        var objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R /OCProperties 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>")
        ]
        for link in 5...304 { objects.append((link, "\(link + 1) 0 R")) }
        objects.append((305, "<< /OCGs [] >>"))
        let source = try RawPDFSource(data: Self.rawPDF(objects))
        let pages = try RawPDFAssembler.pages(in: source)
        let assembler = RawPDFAssembler()
        #expect(throws: RawPDFError.self) { _ = try assembler.beginExtract(from: source, selectedPages: pages) }
    }

    // MARK: 解压与预测器限额

    @Test func inflateBombExceedingLimitThrows() throws {
        let bomb = Data(repeating: 0, count: 66 * 1024 * 1024)
        let compressed = Self.deflate(bomb)
        let pdf = Self.xrefStreamPDF(
            directObjects: [(1, "<< /Type /Catalog /Pages 2 0 R >>")],
            xrefPayloadOverride: compressed,
            xrefNumber: 2
        )
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    @Test func predictorColumnOverflowThrows() throws {
        let pdf = Self.xrefStreamPDF(
            directObjects: [(1, "<< /Type /Catalog /Pages 2 0 R >>")],
            xrefDictSuffix: " /DecodeParms << /Predictor 12 /Columns 9223372036854775807 /Colors 1 /BitsPerComponent 8 >>",
            xrefPayloadOverride: Self.deflate(Data([1, 2, 3, 4])),
            xrefNumber: 2
        )
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
    }

    // MARK: 序列化转义

    @Test func dictionaryKeysWithRawBytesRoundTripThroughSerialization() throws {
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /A#20B 5 /K#E4 true >>")
        ])
        let source = try RawPDFSource(data: pdf)
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 1)
        #expect(pages[0].dictionary["A B"]?.integerValue == 5)
        #expect(pages[0].dictionary["K\u{E4}"] == RawPDFValue.boolean(true))
        let assembler = RawPDFAssembler(mainSource: source)
        let catalogID = try assembler.begin(baseCatalogOf: source, selectedPages: pages)
        let data = try assembler.serialize()
        #expect(catalogID == 1)
        let serializedText = String(decoding: data, as: UTF8.self)
        #expect(serializedText.contains("/A#20B"), "含空格的键必须按 #XX 转义输出")
        let reopened = try RawPDFSource(data: data)
        let pages2 = try RawPDFAssembler.pages(in: reopened)
        #expect(pages2.count == 1)
        #expect(pages2[0].dictionary["A B"]?.integerValue == 5)
        #expect(pages2[0].dictionary["K\u{E4}"] == RawPDFValue.boolean(true))
    }

    // MARK: Names/Dests 合并异常上抛

    @Test func mergeThrowsWhenTargetNamesIsNotDictionary() throws {
        let target = try RawPDFSource(data: Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Names 9 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (9, "5")
        ]))
        let source = try RawPDFSource(data: Self.namedDestsPDF())
        let pages = try RawPDFAssembler.pages(in: target)
        let assembler = RawPDFAssembler(mainSource: target)
        let catalogID = try assembler.begin(baseCatalogOf: target, selectedPages: pages)
        #expect(throws: RawPDFError.self) {
            try assembler.mergeDocumentLevelResources(from: source, catalogID: catalogID)
        }
    }

    @Test func mergeThrowsWhenTargetDestsIsNotDictionary() throws {
        let target = try RawPDFSource(data: Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Dests 9 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (9, "5")
        ]))
        let source = try RawPDFSource(data: Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Dests 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (5, "<< /intro [3 0 R /Fit] >>")
        ]))
        let pages = try RawPDFAssembler.pages(in: target)
        let assembler = RawPDFAssembler(mainSource: target)
        let catalogID = try assembler.begin(baseCatalogOf: target, selectedPages: pages)
        #expect(throws: RawPDFError.self) {
            try assembler.mergeDocumentLevelResources(from: source, catalogID: catalogID)
        }
    }

    @Test func cyclicSourceNameTreeThrowsInsteadOfOverflowing() throws {
        let source = try RawPDFSource(data: Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 6 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (6, "<< /Kids [6 0 R] >>")
        ]))
        let target = try RawPDFSource(data: Self.plainPDF(pageCount: 1))
        let targetPages = try RawPDFAssembler.pages(in: target)
        let assembler = RawPDFAssembler(mainSource: target)
        let catalogID = try assembler.begin(baseCatalogOf: target, selectedPages: targetPages)
        #expect(throws: RawPDFError.self) {
            try assembler.mergeDocumentLevelResources(from: source, catalogID: catalogID)
        }
    }
}