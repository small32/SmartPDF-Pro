import CoreGraphics
import Foundation
import PDFKit
import Testing
import zlib
@testable import SmartPDFPro

/// H2/H3/M8/M12 解析边界回归：循环依赖、非法路径、TIFF 预测与 MOBI 回退开销。
@Suite("解析器回归")
struct ParserRegressionTests {
    // MARK: - PDF 夹具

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
        precondition(status == Z_OK)
        return Data(destination.prefix(Int(bound)))
    }

    private static func rawPDF(_ objects: [(Int, String)], root: Int = 1) -> Data {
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
            output.append(Data(String(format: "%010d 00000 n \n", offsets[number] ?? 0).utf8))
        }
        output.append(Data("trailer\n<< /Size \(maxNumber + 1) /Root \(root) 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    private static func contentStream(_ content: String) -> String {
        "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream"
    }

    /// W=[1 3 1] 的交叉引用流，可按参数注入 Predictor/DecodeParms 或覆盖压缩负载。
    private static func xrefStreamPDF(
        predictorSuffix: String = "",
        tiffEncode: Bool = false,
        xrefPayloadOverride: Data? = nil
    ) -> Data {
        let content = "q 0 0 1 rg 0 0 50 50 re f Q\n"
        var output = Data("%PDF-1.5\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)
        var offsets: [Int: Int] = [:]
        let objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R >>"),
            (4, contentStream(content))
        ]
        for (number, body) in objects {
            offsets[number] = output.count
            output.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let xrefOffset = output.count
        offsets[5] = xrefOffset
        var rows: [UInt8] = [0, 0, 0, 0, 255]
        for number in 1...5 {
            let offset = offsets[number]!
            rows.append(contentsOf: [1, UInt8((offset >> 16) & 0xFF), UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF), 0])
        }
        var payload = Data(rows)
        if tiffEncode {
            var encoded: [UInt8] = []
            for rowStart in stride(from: 0, to: rows.count, by: 5) {
                var previous: UInt8 = 0
                for i in 0..<5 {
                    encoded.append(rows[rowStart + i] &- previous)
                    previous = rows[rowStart + i]
                }
            }
            payload = Data(encoded)
        }
        payload = xrefPayloadOverride ?? deflate(payload)
        output.append(Data("5 0 obj\n<< /Type /XRef /Size 6 /W [1 3 1] /Index [0 6] /Root 1 0 R /Filter /FlateDecode /Length \(payload.count)\(predictorSuffix) >>\nstream\n".utf8))
        output.append(payload)
        output.append(Data("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    /// 对象流使用 TIFF 水平差分；可按颜色分量跨距编码，或故意用错误的相邻字节编码作反例。
    private static func objectStreamWithTIFFPredictorPDF(colors: Int, wrongSingleChannel: Bool = false) -> Data {
        let columns = 4
        let header = "1 0\n"
        let catalog = "<< /Type /Catalog /Pages 2 0 R >>\n"
        var decoded = Data((header + catalog).utf8)
        let rowBytes = columns * colors
        while decoded.count % rowBytes != 0 { decoded.append(UInt8(ascii: " ")) }
        let bytes = [UInt8](decoded)
        var encoded = [UInt8](repeating: 0, count: bytes.count)
        for rowStart in stride(from: 0, to: bytes.count, by: rowBytes) {
            if wrongSingleChannel {
                var previous: UInt8 = 0
                for i in 0..<rowBytes {
                    encoded[rowStart + i] = bytes[rowStart + i] &- previous
                    previous = bytes[rowStart + i]
                }
            } else {
                for component in 0..<colors {
                    var previous: UInt8 = 0
                    for sample in 0..<columns {
                        let index = rowStart + sample * colors + component
                        encoded[index] = bytes[index] &- previous
                        previous = bytes[index]
                    }
                }
            }
        }
        let compressed = deflate(Data(encoded))
        var output = Data("%PDF-1.5\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)
        let pagesOffset = output.count
        output.append(Data("2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n".utf8))
        let streamOffset = output.count
        let parms = "<< /Predictor 2 /Columns \(columns) /Colors \(colors) /BitsPerComponent 8 >>"
        output.append(Data("5 0 obj\n<< /Type /ObjStm /N 1 /First \(header.utf8.count) /Filter /FlateDecode /DecodeParms \(parms) /Length \(compressed.count) >>\nstream\n".utf8))
        output.append(compressed)
        output.append(Data("\nendstream\nendobj\n".utf8))
        let xrefOffset = output.count
        var rows: [UInt8] = [0, 0, 0, 0, 255]
        func appendRow(_ type: UInt8, _ f2: Int, _ f3: UInt8) {
            rows.append(contentsOf: [type, UInt8((f2 >> 16) & 0xFF), UInt8((f2 >> 8) & 0xFF), UInt8(f2 & 0xFF), f3])
        }
        appendRow(2, 5, 0)
        appendRow(1, pagesOffset, 0)
        appendRow(0, 0, 0)
        appendRow(0, 0, 0)
        appendRow(1, streamOffset, 0)
        appendRow(1, xrefOffset, 0)
        let xrefPayload = deflate(Data(rows))
        output.append(Data("6 0 obj\n<< /Type /XRef /Size 7 /W [1 3 1] /Index [0 7] /Root 1 0 R /Filter /FlateDecode /Length \(xrefPayload.count) >>\nstream\n".utf8))
        output.append(xrefPayload)
        output.append(Data("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    /// 对象流容器自身通过交叉引用流登记为压缩在该对象流内的成员，构成解析自环。
    private static func selfCompressedObjectStreamPDF() -> Data {
        var output = Data("%PDF-1.5\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)
        let pagesOffset = output.count
        output.append(Data("2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n".utf8))
        let catalog = "<< /Type /Catalog /Pages 2 0 R >>"
        let member5 = "<< /Type /ObjStm >>"
        let header = "1 0\n5 \(catalog.utf8.count + 1)\n"
        let decoded = Data((header + catalog + "\n" + member5 + "\n").utf8)
        let compressed = deflate(decoded)
        let streamOffset = output.count
        output.append(Data("5 0 obj\n<< /Type /ObjStm /N 2 /First \(header.utf8.count) /Filter /FlateDecode /Length \(compressed.count) >>\nstream\n".utf8))
        output.append(compressed)
        output.append(Data("\nendstream\nendobj\n".utf8))
        let xrefOffset = output.count
        var rows: [UInt8] = [0, 0, 0, 0, 255]
        func appendRow(_ type: UInt8, _ f2: Int, _ f3: UInt8) {
            rows.append(contentsOf: [type, UInt8((f2 >> 16) & 0xFF), UInt8((f2 >> 8) & 0xFF), UInt8(f2 & 0xFF), f3])
        }
        appendRow(2, 5, 0)              // 1: 对象流 5 内第 0 个成员（Catalog）
        appendRow(1, pagesOffset, 0)    // 2: 普通对象
        appendRow(0, 0, 0)              // 3
        appendRow(0, 0, 0)              // 4
        appendRow(2, 5, 1)              // 5: 对象流自身，压缩在对象流 5 内
        appendRow(1, xrefOffset, 0)     // 6: xref 流
        let xrefPayload = deflate(Data(rows))
        output.append(Data("6 0 obj\n<< /Type /XRef /Size 7 /W [1 3 1] /Index [0 7] /Root 1 0 R /Filter /FlateDecode /Length \(xrefPayload.count) >>\nstream\n".utf8))
        output.append(xrefPayload)
        output.append(Data("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    // MARK: - H2 对象递归

    @Test func cyclicIndirectLengthThrowsInsteadOfOverflowingStack() throws {
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [] /Count 0 >>"),
            (3, "<< /Length 4 0 R >>\nstream\nhello\nendstream"),
            (4, "<< /Length 5 0 R >>\nstream\nhello\nendstream"),
            (5, "<< /Length 4 0 R >>\nstream\nhello\nendstream")
        ])
        let source = try RawPDFSource(data: pdf)
        #expect(throws: RawPDFError.self) { _ = try source.object(3) }
    }

    @Test func longIndirectLengthChainThrowsInsteadOfOverflowingStack() throws {
        var objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [] /Count 0 >>"),
            (3, "<< /Length 4 0 R >>\nstream\nhello\nendstream")
        ]
        for number in 4...103 {
            objects.append((number, "<< /Length \(number + 1) 0 R >>\nstream\nx\nendstream"))
        }
        objects.append((104, "<< /Length 1 >>\nstream\nx\nendstream"))
        let source = try RawPDFSource(data: Self.rawPDF(objects))
        #expect(throws: RawPDFError.self) { _ = try source.object(3) }
    }

    @Test func shallowIndirectLengthStillParses() throws {
        let content = "q 1 0 0 rg 0 0 10 10 re f Q\n"
        let pdf = Self.rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [] /Count 0 >>"),
            (3, "<< /Length 4 0 R >>\nstream\n\(content)endstream"),
            (4, "\(content.utf8.count)")
        ])
        let source = try RawPDFSource(data: pdf)
        guard case .stream(_, let data) = try source.object(3) else {
            Issue.record("对象 3 应为流"); return
        }
        #expect(String(data: data, encoding: .utf8) == content)
    }

    @Test func selfCompressedObjectStreamThrowsInsteadOfOverflowingStack() throws {
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: Self.selfCompressedObjectStreamPDF()) }
    }

    // MARK: - M8 交叉引用流预测器

    @Test func tiffPredictorXRefStreamDecodesOffsets() throws {
        let pdf = Self.xrefStreamPDF(predictorSuffix: " /DecodeParms << /Predictor 2 /Columns 5 /Colors 1 /BitsPerComponent 8 >>",
                                     tiffEncode: true)
        let source = try RawPDFSource(data: pdf)
        #expect(try source.catalog["Type"]?.nameValue == "Catalog")
        #expect(try RawPDFAssembler.pages(in: source).count == 1)
        guard case .stream(_, let data) = try source.object(4) else {
            Issue.record("对象 4 应为内容流"); return
        }
        #expect(String(data: data, encoding: .utf8) == "q 0 0 1 rg 0 0 50 50 re f Q\n")
    }

    @Test func tiffPredictorHonorsColorStride() throws {
        let source = try RawPDFSource(data: Self.objectStreamWithTIFFPredictorPDF(colors: 3))
        #expect(try source.catalog["Type"]?.nameValue == "Catalog")
        let wrong = Self.objectStreamWithTIFFPredictorPDF(colors: 3, wrongSingleChannel: true)
        #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: wrong) }
    }

    @Test func unsupportedPredictorsAreRejected() throws {
        for suffix in [
            " /DecodeParms << /Predictor 3 /Columns 5 >>",
            " /DecodeParms << /Predictor 2 /Columns 5 /BitsPerComponent 4 >>",
            " /DecodeParms << /Predictor 12 /Columns 9223372036854775807 >>"
        ] {
            let pdf = Self.xrefStreamPDF(predictorSuffix: suffix, tiffEncode: true)
            #expect(throws: RawPDFError.self) { _ = try RawPDFSource(data: pdf) }
        }
    }

    // MARK: - H3 XPS 路径

    private static func makeXPSPackage(body: String) throws -> URL {
        let ns = "http://schemas.microsoft.com/xps/2005/06"
        let rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rseq" Type="\(ns)/fixedrepresentation" Target="/Documents/FixedDocumentSequence.fpxs"/>
        </Relationships>
        """
        let sequence = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FixedDocumentSequence xmlns="\(ns)">
          <DocumentSequence.DocReferences><DocumentReference Source="/Documents/1/FixedDocument.fdoc"/></DocumentSequence.DocReferences>
        </FixedDocumentSequence>
        """
        let document = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FixedDocument xmlns="\(ns)"><PageContent Source="/Pages/1/P1.wppage"/></FixedDocument>
        """
        let page = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FixedPage xmlns="\(ns)" Width="816" Height="1056">\(body)</FixedPage>
        """
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("XPSParserRegression-\(UUID())", isDirectory: true)
        let files: [String: String] = [
            "[Content_Types].xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
              <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
              <Default Extension="xml" ContentType="application/xml"/>
            </Types>
            """,
            "_rels/.rels": rels,
            "Documents/FixedDocumentSequence.fpxs": sequence,
            "Documents/1/FixedDocument.fdoc": document,
            "Pages/1/P1.wppage": page
        ]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return root
    }

    private static func pixelAt(_ pdfData: Data, dipX: Double, dipY: Double) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard let document = PDFDocument(data: pdfData), let page = document.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let width = Int(bounds.width.rounded()), height = Int(bounds.height.rounded())
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        page.draw(with: .mediaBox, to: ctx)
        guard let rawPointer = ctx.data else { return nil }
        let pixels = UnsafeBufferPointer(start: rawPointer.assumingMemoryBound(to: UInt8.self),
                                         count: width * height * 4)
        let x = min(max(Int((dipX * 72.0 / 96.0).rounded()), 0), width - 1)
        let y = min(max(Int((dipY * 72.0 / 96.0).rounded()), 0), height - 1)
        let base = y * width * 4 + x * 4
        return (pixels[base], pixels[base + 1], pixels[base + 2])
    }

    @Test func malformedXPSPathsTerminateAndWarn() throws {
        let root = try Self.makeXPSPackage(body: """
          <Path Fill="#FF0000FF" Data="M 1"/>
          <Path Fill="#FF00FF00" Data="10,20"/>
          <Path Fill="#FFFF0000" Data="F0 M 10,10 X 20,20"/>
          <Path Fill="#FF0000FF" Data="F0 M 200,200 L 300,200 300,300 200,300 Z"/>
          <Path Fill="#FF00FF00" Data="F0 M 10,10 L 50,10 50,50 Z 5,5"/>
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try XPSReader.convert(root: root)
        let warned = warnings.contains { $0.contains("路径数据存在无法解析的内容") }
        #expect(warned)
        let pixel = Self.pixelAt(pdfData, dipX: 250, dipY: 250)
        let blueFilled = pixel.map { $0.2 == 255 && $0.0 < 40 } == true
        #expect(blueFilled, "合法路径仍须正常绘制蓝色填充")
    }

    @Test func extremeXPSArcRadiiDoNotBreakRendering() throws {
        let root = try Self.makeXPSPackage(body: """
          <Path Fill="#FF0000FF" Data="F0 M 10,10 A 1e155,1e155 0 1 1 100,100 Z"/>
          <Path Fill="#FF0000FF" Data="F0 M 200,200 L 300,200 300,300 200,300 Z"/>
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, _) = try XPSReader.convert(root: root)
        guard let pixel = Self.pixelAt(pdfData, dipX: 250, dipY: 250) else {
            Issue.record("极端弧半径不应破坏 PDF 输出"); return
        }
        #expect(pixel.2 == 255 && pixel.0 < 40)
    }

    // MARK: - M12 MOBI 回退

    private static func u16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    private static func u32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private static func mobiHeader(headerLength: UInt32 = 232) -> Data {
        var data = Data(count: Int(headerLength))
        data.replaceSubrange(0..<4, with: Data("MOBI".utf8))
        data.replaceSubrange(4..<8, with: u32(headerLength))
        data.replaceSubrange(8..<12, with: u32(2))
        data.replaceSubrange(12..<16, with: u32(65001))
        data.replaceSubrange(88..<92, with: u32(6))
        data.replaceSubrange(92..<96, with: u32(0xFFFF_FFFF))
        data.replaceSubrange(156..<160, with: u32(0xFFFF_FFFF))
        return data
    }

    private static func rec0(compression: UInt16, textRecords: UInt16, headerLength: UInt32 = 232) -> Data {
        var data = Data()
        data += u16(compression)
        data += u16(0)
        data += u32(0)
        data += u16(textRecords)
        data += u16(4096)
        data += u16(0)
        data += u16(0)
        data += mobiHeader(headerLength: headerLength)
        while data.count % 4 != 0 { data.append(0) }
        return data
    }

    private static func malformedHeaderRec0() -> Data {
        var data = Self.rec0(compression: 2, textRecords: 1)
        let mobiBase = 16
        data.replaceSubrange((mobiBase + 4)..<(mobiBase + 8), with: Self.u32(9999))
        return data
    }

    private static func buildPDB(records: [Data]) -> Data {
        var offsets: [Int] = []
        var cursor = 78 + 8 * records.count
        for record in records {
            offsets.append(cursor)
            cursor += record.count
            cursor = (cursor + 3) & ~3
        }
        var data = Data(count: 78)
        data.replaceSubrange(60..<64, with: Data("BOOK".utf8))
        data.replaceSubrange(64..<68, with: Data("MOBI".utf8))
        data.replaceSubrange(76..<78, with: u16(UInt16(records.count)))
        for offset in offsets {
            data += u32(UInt32(offset))
            data += Data(count: 4)
        }
        for record in records {
            data += record
            while data.count % 4 != 0 { data.append(0) }
        }
        return data
    }

    @Test func fallbackBudgetBoundsCandidateCountAndBytes() {
        var budget = MOBIBookParser.FallbackBudget()
        for _ in 0..<MOBIBookParser.maxFallbackCandidates {
            let accepted = budget.allow(1024)
            #expect(accepted)
        }
        let rejected = budget.allow(1024)
        #expect(!rejected)
        #expect(budget.exhausted)

        var byteBudget = MOBIBookParser.FallbackBudget()
        let full = byteBudget.allow(MOBIBookParser.maxFallbackTextBytes)
        #expect(full)
        let overflow = byteBudget.allow(1)
        #expect(!overflow)
        #expect(byteBudget.exhausted)
    }

    @Test func malformedFallbackHeadersAreSkippedCheaplyAndValidFallbackStillWorks() throws {
        let kf8Rec0 = Self.rec0(compression: 0x4448, textRecords: 1)
        let junk = Data(repeating: 0x5A, count: 32)
        var records: [Data] = [kf8Rec0, junk]
        for _ in 0..<30 {
            // MOBI 签名与压缩类型均合法，但头长度越界：低成本预检直接拒绝。
            records.append(Self.malformedHeaderRec0())
            records.append(junk)
        }
        let body = "<html><body><p>有效回退正文</p></body></html>"
        records.append(Self.rec0(compression: 1, textRecords: 1))
        records.append(Data(body.utf8))
        let pdb = try MOBIBookParser(data: Data(Self.buildPDB(records: records))).parsePDB(base: 0)
        let parser = MOBIBookParser(data: Data(Self.buildPDB(records: records)))
        let validShift = records.count - 2
        #expect(parser.fallbackCandidate(pdb, recordShift: 2) == nil)
        #expect((parser.fallbackCandidate(pdb, recordShift: validShift)?.textBytes ?? 0) >= body.utf8.count)
        let (html, warnings) = try MOBIReader.parse(data: Data(Self.buildPDB(records: records)))
        #expect(html.contains("有效回退正文"))
        let usedFallback = warnings.contains { $0.contains("旧版 MOBI") }
        #expect(usedFallback)
    }

    @Test func concatenatedEmbeddedPDBFallbackStillWorks() throws {
        let kf8Rec0 = Self.rec0(compression: 0x4448, textRecords: 1)
        let body = "<html><body><p>内嵌 PalmDB 回退</p></body></html>"
        let embedded = Self.buildPDB(records: [Self.rec0(compression: 1, textRecords: 1), Data(body.utf8)])
        let outer = Self.buildPDB(records: [kf8Rec0, Data(repeating: 0x5A, count: 64)])
        let file = outer + Data(repeating: 0, count: (4 - outer.count % 4) % 4) + embedded
        let (html, warnings) = try MOBIReader.parse(data: file)
        #expect(html.contains("内嵌 PalmDB 回退"))
        let usedFallback = warnings.contains { $0.contains("旧版 MOBI") }
        #expect(usedFallback)
    }
}
