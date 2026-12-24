import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

/// 原始 PDF 对象级保真测试夹具与服务断言。
@Suite("页面编辑对象级保真")
struct PageEditFidelityTests {
    // MARK: 原始 PDF 生成辅助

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
            let line = String(format: "%010d 00000 n \n", offsets[number] ?? 0)
            output.append(Data(line.utf8))
        }
        output.append(Data("trailer\n<< /Size \(maxNumber + 1) /Root \(root) 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return output
    }

    private static func stream(_ content: String, extra: String = "") -> String {
        let length = content.utf8.count
        return "<< \(extra.isEmpty ? "" : extra + " ") /Length \(length) >>\nstream\n\(content)endstream"
    }

    /// 两页、含两个 OCG（Layer Red / Layer Blue）的真实图层 PDF；页面内容用 /OC /MCn BDC … EMC 标记。
    private static func layeredPDF() -> Data {
        let content1 = "q 1 0 0 rg /OC /MC0 BDC 0 0 100 100 re f EMC Q\nq 0 0 1 rg /OC /MC1 BDC 100 0 100 100 re f EMC Q\nq 1 1 0 rg 100 150 80 80 re f Q\n"
        let content2 = "q 0 1 0 rg /OC /MC0 BDC 0 0 200 100 re f EMC Q\n"
        return rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /OCProperties << /OCGs [5 0 R 6 0 R] /D << /Name (Default) /Order [5 0 R 6 0 R] /ON [5 0 R 6 0 R] /OFF [] /AS [ << /Event /View /Category [/OC] /OCGs [5 0 R 6 0 R] >> << /Event /Print /Category [/OC] /OCGs [6 0 R 5 0 R] >> ] >> >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Properties << /MC0 5 0 R /MC1 6 0 R >> >> /Contents 7 0 R >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Properties << /MC0 5 0 R >> >> /Contents 8 0 R >>"),
            (5, "<< /Type /OCG /Name (Layer Red) >>"),
            (6, "<< /Type /OCG /Name (Layer Blue) >>"),
            (7, stream(content1)),
            (8, stream(content2))
        ])
    }

    private static func plainPDF(pageCount: Int = 1) -> Data {
        var objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [\( (3..<(3 + pageCount)).map { "\($0) 0 R" }.joined(separator: " ") )] /Count \(pageCount) >>")
        ]
        let content = stream("q 0.5 0.5 0.5 rg 0 0 100 100 re f Q\n")
        for index in 0..<pageCount {
            let pageNumber = 3 + index
            let contentNumber = 3 + pageCount + index
            objects.append((pageNumber, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents \(contentNumber) 0 R >>"))
            objects.append((contentNumber, content))
        }
        return rawPDF(objects)
    }

    /// 两页互链的 GoTo 文档：第 1 页链接到第 2 页，第 2 页链接回第 1 页。
    private static func linkedPDF() -> Data {
        rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << >> /Annots [6 0 R] >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << >> /Annots [8 0 R] >>"),
            (6, "<< /Type /Annot /Subtype /Link /Rect [20 20 120 44] /Border [0 0 0] /A << /S /GoTo /D [4 0 R /XYZ 0 300 0] >> >>"),
            (8, "<< /Type /Annot /Subtype /Link /Rect [30 30 130 54] /Border [0 0 0] /A << /S /GoTo /D [3 0 R /XYZ 0 300 0] >> >>")
        ])
    }

    /// 带 AcroForm 文本字段、字段值 Alice 与显式外观流 /AP 的表单 PDF。
    private static func formPDF() -> Data {
        let appearance = "BT /Helv 12 Tf 0 g 4 8 Td (Alice) Tj ET"
        return rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 6 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /Helv 5 0 R >> >> /Annots [8 0 R] >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << >> >>"),
            (5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
            (6, "<< /Fields [8 0 R] /NeedAppearances false /DR << /Font << /Helv 5 0 R >> >> /DA (/Helv 12 Tf 0 g) >>"),
            (7, stream(appearance, extra: "/Type /XObject /Subtype /Form /FormType 1 /BBox [0 0 150 30] /Resources << /Font << /Helv 5 0 R >> >>")),
            (8, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (fullname) /TU (Full Name) /V (Alice) /DV () /Rect [50 50 200 80] /P 3 0 R /F 4 /AP << /N 7 0 R >> /DA (/Helv 12 Tf 0 g) /Border [0 0 1] >>")
        ])
    }

    // MARK: 原始对象读取辅助

    private static func resolved(_ source: RawPDFSource, _ value: RawPDFValue?) throws -> RawPDFValue? {
        guard let value else { return nil }
        if case .reference(let id) = value { return try source.object(id) }
        return value
    }

    private static func text(_ value: RawPDFValue?) -> String? {
        guard case .string(let data)? = value else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func ocgNames(_ source: RawPDFSource) throws -> [String] {
        let catalog = try source.catalog
        let ocProperties = try resolved(source, catalog["OCProperties"])?.dictionaryValue
        let ocgs = ocProperties?["OCGs"]?.arrayValue ?? []
        return try ocgs.compactMap { ref in
            text(try resolved(source, ref)?.dictionaryValue?["Name"])
        }
    }

    private static func contentStrings(_ source: RawPDFSource) throws -> [String] {
        let pages = try RawPDFAssembler.pages(in: source)
        return try pages.map { page in
            guard let raw = page.dictionary["Contents"], case .stream(_, let data) = try resolved(source, raw) else {
                return ""
            }
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: 测试

    @Test func rawParserReadsLayeredFixtureAndPDFKitOutput() throws {
        let source = try RawPDFSource(data: Self.layeredPDF())
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 2)
        #expect(try Self.ocgNames(source) == ["Layer Red", "Layer Blue"])
        let contents = try Self.contentStrings(source)
        #expect(contents[0].contains("/OC /MC0 BDC") && contents[0].contains("/OC /MC1 BDC"))
        // PDFKit 生成的普通 PDF（xref 表/Flate 内容流）也必须可被原生解析器读取。
        let kitData = try #require(PDFDocument(data: Self.plainPDF(pageCount: 2))?.dataRepresentation())
        let kitSource = try RawPDFSource(data: kitData)
        #expect(try RawPDFAssembler.pages(in: kitSource).count == 2)
    }

    @Test func mergePreservesOCGDefinitionsPropertiesStreamsAndDefaultStates() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.plainPDF(), sourceData: Self.layeredPDF())
        let output = try RawPDFSource(data: merged)
        #expect(try RawPDFAssembler.pages(in: output).count == 3)
        #expect(try Self.ocgNames(output) == ["Layer Red", "Layer Blue"])
        let catalog = try output.catalog
        let ocProperties = try #require(try Self.resolved(output, catalog["OCProperties"])?.dictionaryValue)
        #expect(ocProperties["OCGs"]?.arrayValue?.count == 2)
        let defaultConfig = try #require(ocProperties["D"]?.dictionaryValue)
        #expect(defaultConfig["ON"]?.arrayValue?.count == 2)
        #expect(defaultConfig["Order"]?.arrayValue?.count == 2)
        #expect(defaultConfig["AS"]?.arrayValue?.count == 2)
        let contents = try Self.contentStrings(output)
        #expect(contents[1].contains("/OC /MC0 BDC") && contents[1].contains("/OC /MC1 BDC"), "合并后不得剥离图层标记内容流")
        // 来源页的 Resources/Properties 仍引用输出文档中的真实 OCG 对象（具有 Name）。
        let pages = try RawPDFAssembler.pages(in: output)
        let resources = try #require(try Self.resolved(output, pages[1].dictionary["Resources"])?.dictionaryValue)
        let properties = try #require(try Self.resolved(output, resources["Properties"])?.dictionaryValue)
        let names = try properties.compactMap { try Self.text(try Self.resolved(output, $0.value)?.dictionaryValue?["Name"]) }.sorted()
        #expect(names == ["Layer Blue", "Layer Red"])
        // 输出应由 PDFKit 正常加载并显示三页（原始对象图同时可被系统 PDF 引擎读取）。
        let pdfKit = try #require(PDFDocument(data: merged))
        #expect(pdfKit.pageCount == 3)
        let renderedPixels = try Self.pageRender(at: 1, data: merged)
        #expect(renderedPixels?.isEmpty == false)
    }

    @Test func extractKeepsOCGLayersAndMarkedContentForSelectedPages() throws {
        let extracted = try PageEditService.extractData(from: Self.layeredPDF(), pages: [0])
        let output = try RawPDFSource(data: extracted)
        #expect(try RawPDFAssembler.pages(in: output).count == 1)
        #expect(try Self.ocgNames(output) == ["Layer Red", "Layer Blue"])
        let contents = try Self.contentStrings(output)
        #expect(contents.count == 1 && contents[0].contains("/OC /MC0 BDC") && contents[0].contains("/OC /MC1 BDC"))
        let pdfKit = try #require(PDFDocument(data: extracted))
        #expect(pdfKit.pageCount == 1)
    }

    @Test func sameDocumentOperationsPreserveLayersRotationMoveDeleteAndCrop() throws {
        let rotated = try PageEditService.rotateRaw(Self.layeredPDF(), pages: [0])
        let rotatedSource = try RawPDFSource(data: rotated)
        #expect(try Self.ocgNames(rotatedSource) == ["Layer Red", "Layer Blue"])
        #expect(try RawPDFAssembler.pages(in: rotatedSource)[0].dictionary["Rotate"]?.integerValue == 90)
        #expect(try Self.contentStrings(rotatedSource)[0].contains("/OC /MC0 BDC"))

        let moved = try PageEditService.moveRaw(Self.layeredPDF(), pages: [1], finalStartIndex: 0)
        let movedSource = try RawPDFSource(data: moved)
        let movedContents = try Self.contentStrings(movedSource)
        #expect(movedContents[0].contains("/OC /MC0 BDC") && movedContents[0].contains("0 0 200 100"))
        #expect(try Self.ocgNames(movedSource).count == 2)

        let cropped = try PageEditService.cropRaw(Self.layeredPDF(), page: 0, rect: CGRect(x: 10, y: 20, width: 100, height: 120))
        let croppedSource = try RawPDFSource(data: cropped)
        let cropBox = try RawPDFAssembler.pages(in: croppedSource)[0].dictionary["CropBox"]?.arrayValue?.compactMap(\.integerValue)
        #expect(cropBox == [10, 20, 110, 140])
        #expect(try Self.ocgNames(croppedSource).count == 2)

        let deleted = try PageEditService.deleteRaw(Self.layeredPDF(), pages: [0])
        let deletedSource = try RawPDFSource(data: deleted)
        let deletedPages = try RawPDFAssembler.pages(in: deletedSource)
        #expect(deletedPages.count == 1)
        #expect(try Self.contentStrings(deletedSource)[0].contains("0 0 200 100"))
        #expect(try Self.ocgNames(deletedSource).count == 2)
    }

    @Test func mergeRemapsCrossDocumentGoToDestinationsAndExtractDropsOutsideLinks() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.plainPDF(), sourceData: Self.linkedPDF())
        let mergedKit = try #require(PDFDocument(data: merged))
        #expect(mergedKit.pageCount == 3)
        // 合并后：目标原页 0；来源页 1（链接到来源第 2 页 → 合并索引 2）；来源页 2（链接回索引 1）。
        let forward = try #require(mergedKit.page(at: 1)?.annotations.first { $0.type == "Link" })
        let forwardAction = try #require(forward.action as? PDFActionGoTo)
        let forwardIndex = forwardAction.destination.page.flatMap { mergedKit.index(for: $0) }
        #expect(forwardIndex == 2, "GoTo 目标必须重映射到合并后的来源第二页")
        let backward = try #require(mergedKit.page(at: 2)?.annotations.first { $0.type == "Link" })
        let backwardAction = try #require(backward.action as? PDFActionGoTo)
        let backwardIndex = backwardAction.destination.page.flatMap { mergedKit.index(for: $0) }
        #expect(backwardIndex == 1)

        // 只提取第 1 页：指向未提取第 2 页的链接必须移除，不保留悬空目标。
        let single = try PageEditService.extractData(from: Self.linkedPDF(), pages: [0])
        let singleKit = try #require(PDFDocument(data: single))
        #expect(singleKit.pageCount == 1)
        #expect(singleKit.page(at: 0)?.annotations.filter { $0.type == "Link" }.isEmpty == true)

        // 提取两页：保留两条互链并分别映射到新文档中的 1 与 0。
        let both = try PageEditService.extractData(from: Self.linkedPDF(), pages: [0, 1])
        let bothKit = try #require(PDFDocument(data: both))
        #expect(bothKit.pageCount == 2)
        let firstLink = try #require(bothKit.page(at: 0)?.annotations.first { $0.type == "Link" }?.action as? PDFActionGoTo)
        let secondLink = try #require(bothKit.page(at: 1)?.annotations.first { $0.type == "Link" }?.action as? PDFActionGoTo)
        #expect(firstLink.destination.page.flatMap { bothKit.index(for: $0) } == 1)
        #expect(secondLink.destination.page.flatMap { bothKit.index(for: $0) } == 0)
    }

    @Test func mergeAndExtractPreserveAcroFormFieldValueAndWidgetAppearance() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.plainPDF(), sourceData: Self.formPDF())
        try assertFormPreserved(in: merged, widgetPageIndex: 1)
        let extracted = try PageEditService.extractData(from: Self.formPDF(), pages: [0])
        try assertFormPreserved(in: extracted, widgetPageIndex: 0)
    }

    private func assertFormPreserved(in data: Data, widgetPageIndex: Int) throws {
        let source = try RawPDFSource(data: data)
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(widgetPageIndex < pages.count)
        let annots = pages[widgetPageIndex].dictionary["Annots"]?.arrayValue ?? []
        let widgetRef = try #require(annots.first?.referenceValue)
        let widget = try #require(try source.object(widgetRef).dictionaryValue)
        #expect(widget["Subtype"]?.nameValue == "Widget")
        #expect(widget["FT"]?.nameValue == "Tx")
        #expect(Self.text(widget["T"]) == "fullname")
        #expect(Self.text(widget["V"]) == "Alice")
        #expect(Self.text(widget["TU"]) == "Full Name")
        let appearance = try #require(widget["AP"]?.dictionaryValue)
        let normalStreamRef = try #require(appearance["N"]?.referenceValue)
        let normal = try source.object(normalStreamRef)
        guard case .stream(let appearanceDict, let appearanceData) = normal else {
            Issue.record("Widget /AP /N 必须保留为外观流")
            return
        }
        #expect(appearanceDict["Subtype"]?.nameValue == "Form")
        #expect(String(decoding: appearanceData, as: UTF8.self).contains("(Alice) Tj"))
        let catalog = try source.catalog
        let form = try #require(try Self.resolved(source, catalog["AcroForm"])?.dictionaryValue)
        let fields = form["Fields"]?.arrayValue ?? []
        #expect(fields.contains { $0.referenceValue == widgetRef }, "widgetRef=\(widgetRef) fields=\(fields) form=\(form.keys)")
        #expect(Self.text(form["DA"]) == "/Helv 12 Tf 0 g", "DA raw=\(String(describing: form["DA"]))")
        // 系统 PDFKit 能加载输出且识别页面。
        let kit = try #require(PDFDocument(data: data))
        #expect(kit.pageCount == pages.count)
    }

    @Test @MainActor func documentUndoRedoKeepsRawFidelityData() throws {
        let targetData = Self.plainPDF()
        let document = try #require(PDFDocument(data: targetData))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/raw-edit.pdf"), kind: .pdf, pdfDocument: document, sourceData: targetData)
        let layered = Self.layeredPDF()
        let changed = tab.mutateRaw { _ in try PageEditService.mergeRaw(targetData: targetData, sourceData: layered) }
        #expect(changed)
        #expect(tab.pageCount == 3)
        let mergedRaw = try #require(tab.renderData)
        #expect(try Self.ocgNames(try RawPDFSource(data: mergedRaw)).count == 2)
        #expect(try Self.contentStrings(try RawPDFSource(data: mergedRaw))[1].contains("/OC /MC0 BDC"))
        #expect(tab.canUndo)
        tab.undo()
        #expect(tab.pageCount == 1)
        #expect(tab.renderData == targetData)
        tab.redo()
        #expect(tab.pageCount == 3)
        #expect(try Self.ocgNames(try RawPDFSource(data: try #require(tab.renderData))).count == 2)
    }

    private static func pageRender(at index: Int, data: Data) throws -> [UInt8]? {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              let page = document.page(at: index + 1) else { return nil }
        let width = 300, height = 300
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let box = page.getBoxRect(.cropBox)
        let transform = page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: width, height: height), rotate: 0, preserveAspectRatio: true)
        context.concatenate(transform)
        context.drawPDFPage(page)
        _ = box
        guard let image = context.makeImage(), let raw = image.dataProvider?.data else { return nil }
        return [UInt8](raw as Data)
    }
}

@Suite("对象级高级保真")
struct RawPDFAdvancedFidelityTests {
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

    private static func stream(_ content: String) -> String {
        "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream"
    }

    private static func plain(_ pageCount: Int = 1) -> Data {
        var objects: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [\( (3..<(3 + pageCount)).map { "\($0) 0 R" }.joined(separator: " ") )] /Count \(pageCount) >>")
        ]
        for index in 0..<pageCount {
            let page = 3 + index, content = 3 + pageCount + index
            objects.append((page, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents \(content) 0 R >>"))
            objects.append((content, stream("q 0.5 0.5 0.5 rg 0 0 50 50 re f Q\n")))
        }
        return rawPDF(objects)
    }

    /// 带 Catalog /Names/Dests 命名目的地（intro → 第 2 页）的源文档。
    private static func namedDestinationPDF() -> Data {
        rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 8 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 5 0 R >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 6 0 R >>"),
            (5, stream("q 1 0 0 rg 0 0 20 20 re f Q\n")),
            (6, stream("q 0 0 1 rg 0 0 20 20 re f Q\n")),
            (8, "<< /Names [(intro) [4 0 R /XYZ 0 300 0]] >>")
        ])
    }

    /// 带 AcroForm 文本字段 fullname=Alice 与外观流的单页表单。
    private static func formPDF() -> Data {
        let appearance = "BT /Helv 12 Tf 0 g 4 8 Td (Alice) Tj ET"
        return rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 6 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /Helv 5 0 R >> >> /Annots [8 0 R] >>"),
            (5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
            (6, "<< /Fields [8 0 R] /NeedAppearances false /DR << /Font << /Helv 5 0 R >> >> /DA (/Helv 12 Tf 0 g) >>"),
            (7, "<< \(stream(appearance).dropFirst(2)) /Type /XObject /Subtype /Form /FormType 1 /BBox [0 0 150 30] /Resources << /Font << /Helv 5 0 R >> >>"),
            (8, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (fullname) /TU (Full Name) /V (Alice) /Rect [50 50 200 80] /P 3 0 R /F 4 /AP << /N 7 0 R >> /DA (/Helv 12 Tf 0 g) /Border [0 0 1] >>")
        ])
    }

    @Test func mergePreservesNamedDestinationsAndRemapsTarget() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.plain(), sourceData: Self.namedDestinationPDF())
        let source = try RawPDFSource(data: merged)
        let catalog = try source.catalog
        let names = try #require(try source.dictionary(catalog["Names"]))
        let dests = try #require(try source.dictionary(names["Dests"]))
        let pairs = try #require(dests["Names"]?.arrayValue)
        #expect(pairs.count == 2)
        guard case .string(let keyData)? = pairs.first, String(data: keyData, encoding: .utf8) == "intro" else {
            Issue.record("命名目的地键 intro 丢失"); return
        }
        guard case .array(let destItems) = pairs[1],
              let pageRef = destItems.first?.referenceValue,
              let pageDict = try source.dictionary(.reference(pageRef)) else {
            Issue.record("命名目标页引用无效"); return
        }
        #expect(pageDict["Type"]?.nameValue == "Page")
        let pages = try RawPDFAssembler.pages(in: source)
        let targetIndex = pages.firstIndex { $0.objectNumber == pageRef }
        #expect(targetIndex == 2, "命名目的地应指向合并后第 3 页（目标 1 页 + 来源第 2 页），实际=\(String(describing: targetIndex))")
        #expect(try #require(PDFDocument(data: merged)).pageCount == 3)
    }

    @Test func mergeRenamesCollidingFormFieldWithoutLosingValueOrAppearance() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.formPDF(), sourceData: Self.formPDF())
        let source = try RawPDFSource(data: merged)
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 2)
        let fields = pages.compactMap { page -> [String: RawPDFValue]? in
            guard let ref = page.dictionary["Annots"]?.arrayValue?.first?.referenceValue else { return nil }
            return try? source.dictionary(.reference(ref))
        }
        #expect(fields.count == 2)
        func string(_ value: RawPDFValue?) -> String? {
            guard case .string(let data)? = value else { return nil }
            return String(data: data, encoding: .utf8)
        }
        let names = fields.compactMap { string($0["T"]) }
        #expect(names == ["fullname", "fullname_2"], "同名字段应自动重命名，实际=\(names)")
        #expect(fields.allSatisfy { string($0["V"]) == "Alice" && $0["AP"]?.dictionaryValue?["N"] != nil })
        let catalog = try source.catalog
        let acroForm = try #require(try source.dictionary(catalog["AcroForm"]))
        let acroFields = try #require(acroForm["Fields"]?.arrayValue)
        #expect(acroFields.count == 2)
        #expect(try #require(PDFDocument(data: merged)).pageCount == 2)
    }

    // MARK: 深层字段树与命名目的地冲突

    private static func nestedFormPDF(value: String) -> Data {
        rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [8 0 R] >>"),
            (5, "<< /Fields [6 0 R] /NeedAppearances false >>"),
            (6, "<< /T (form) /Kids [7 0 R] >>"),
            (7, "<< /T (user) /Parent 6 0 R /Kids [8 0 R] >>"),
            (8, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Parent 7 0 R /V (\(value)) /Rect [40 40 180 70] /P 3 0 R >>")
        ])
    }

    private static func namedDestPDF(target: Bool) -> Data {
        if target {
            return rawPDF([
                (1, "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 6 0 R >> >>"),
                (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [7 0 R] >>"),
                (6, "<< /Names [(intro) [3 0 R /Fit] (targetOnly) [3 0 R /Fit]] >>"),
                (7, "<< /Type /Annot /Subtype /Link /Rect [10 10 60 24] /Dest (intro) >>")
            ])
        }
        return rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 6 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [8 0 R 9 0 R] >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>"),
            (6, "<< /Names [(intro) [4 0 R /Fit] (sourceOnly) [4 0 R /Fit]] >>"),
            (8, "<< /Type /Annot /Subtype /Link /Rect [10 10 60 24] /A << /S /GoTo /D (intro) >> >>"),
            (9, "<< /Type /Annot /Subtype /Link /Rect [10 30 60 44] /Dest (sourceOnly) >>")
        ])
    }

    @Test func mergeRenamesCollidingDeepFieldBranchesByFullyQualifiedPath() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.nestedFormPDF(value: "Alice"), sourceData: Self.nestedFormPDF(value: "Bob"))
        let source = try RawPDFSource(data: merged)
        let catalog = try source.catalog
        let acro = try #require(try source.dictionary(catalog["AcroForm"]))
        let fields = try #require(acro["Fields"]?.arrayValue)
        #expect(fields.count == 2)
        let roots = try fields.map { try #require(try source.dictionary($0)) }
        #expect(roots.compactMap { Self.textFromRaw($0["T"]) } == ["form", "form_2"])
        var leafPaths: [(String, String?)] = []
        for root in roots {
            let child = try #require(root["Kids"]?.arrayValue?.first)
            let middle = try #require(try source.dictionary(child))
            #expect(Self.textFromRaw(middle["T"]) == "user")
            let leafRef = try #require(middle["Kids"]?.arrayValue?.first)
            let leaf = try #require(try source.dictionary(leafRef))
            let rootName = Self.textFromRaw(root["T"]) ?? ""
            let leafName = "form.user.name".replacingOccurrences(of: "form", with: rootName)
            leafPaths.append((leafName, Self.textFromRaw(leaf["V"])))
            #expect(Self.textFromRaw(leaf["T"]) == "name")
        }
        #expect(leafPaths.contains { $0.0 == "form.user.name" && $0.1 == "Alice" })
        #expect(leafPaths.contains { $0.0 == "form_2.user.name" && $0.1 == "Bob" })
        // 页面 Widget 批注与终端字段共享同一克隆对象映射（两页各一 Widget）。
        let pages = try RawPDFAssembler.pages(in: source)
        #expect(pages.count == 2)
        let annots = try pages.map { page -> [String: RawPDFValue]? in
            guard let ref = page.dictionary["Annots"]?.arrayValue?.first else { return nil }
            return try? source.dictionary(ref)
        }
        #expect(annots.compactMap { Self.textFromRaw($0?["V"]) } == ["Alice", "Bob"])
        #expect(try #require(PDFDocument(data: merged)).pageCount == 2)
    }

    @Test func mergeRenamesCollidingNamedDestinationsAndRewritesSourceLinksOnly() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.namedDestPDF(target: true), sourceData: Self.namedDestPDF(target: false))
        let source = try RawPDFSource(data: merged)
        let catalog = try source.catalog
        let names = try #require(try source.dictionary(catalog["Names"]))
        let dests = try #require(try source.dictionary(names["Dests"]))
        let pairs = try #require(dests["Names"]?.arrayValue)
        var keys: [String: Int] = [:]
        var pageIndexByKey: [String: Int] = [:]
        let pages = try RawPDFAssembler.pages(in: source)
        var index = pairs.startIndex
        while index + 1 < pairs.endIndex {
            let key = try #require(Self.textFromRaw(pairs[index]))
            keys[key] = (keys[key] ?? 0) + 1
            if case .array(let items) = pairs[index + 1],
               let pageRef = items.first?.referenceValue,
               let pagePosition = pages.firstIndex(where: { $0.objectNumber == pageRef }) {
                pageIndexByKey[key] = pagePosition
            }
            index += 2
        }
        #expect(keys == ["intro": 1, "intro_2": 1, "sourceOnly": 1, "targetOnly": 1], "keys=\(keys)")
        // 目标 intro 保持第 0 页；来源 intro→intro_2、sourceOnly 都指向合并后来源第 2 页（索引 2）。
        #expect(pageIndexByKey["intro"] == 0)
        #expect(pageIndexByKey["intro_2"] == 2)
        #expect(pageIndexByKey["sourceOnly"] == 2)
        #expect(pageIndexByKey["targetOnly"] == 0)

        let targetLink = try #require(try source.dictionary(pages[0].dictionary["Annots"]?.arrayValue?.first))
        #expect(Self.textFromRaw(targetLink["Dest"]) == "intro")
        let sourceAnnots = try #require(pages[1].dictionary["Annots"]?.arrayValue)
        let gotoLink = try #require(try source.dictionary(sourceAnnots[0]))
        let action = try #require(try source.dictionary(gotoLink["A"]))
        #expect(Self.textFromRaw(action["D"]) == "intro_2", "来源 GoTo 命名目的地引用必须重写")
        let directLink = try #require(try source.dictionary(sourceAnnots[1]))
        #expect(Self.textFromRaw(directLink["Dest"]) == "sourceOnly")
        #expect(try #require(PDFDocument(data: merged)).pageCount == 3)
    }

    private static func textFromRaw(_ value: RawPDFValue?) -> String? {
        guard case .string(let data)? = value else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
