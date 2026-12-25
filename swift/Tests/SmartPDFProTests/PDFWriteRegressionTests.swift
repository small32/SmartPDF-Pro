import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

/// H1（删页/提取残留）、H4（间接图层合并）、M9（PDF 名称编码）写出回归。
@Suite("PDF 写出回归")
struct PDFWriteRegressionTests {
    @Test func pdfDocSpecialCharactersSurviveRenaming() {
        let key = Data([0x80, 0x93, 0x9E, 0xA0])
        #expect(RawPDFAssembler.decodeTextString(key) == "•ﬁž€")
        #expect(RawPDFAssembler.encodeTextString("•ﬁž€_2", matching: key) == key + Data("_2".utf8))
    }

    // MARK: 原始 PDF 构造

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

    private static func utf16BEBytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = [0xFE, 0xFF]
        for unit in text.utf16 {
            bytes.append(UInt8(unit >> 8))
            bytes.append(UInt8(unit & 0xFF))
        }
        return bytes
    }

    private static func utf16BE(_ text: String) -> String {
        hex(utf16BEBytes(text))
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        "<" + bytes.map { String(format: "%02X", $0) }.joined() + ">"
    }

    // MARK: 对象图核查

    private static func resolved(_ source: RawPDFSource, _ value: RawPDFValue?) throws -> RawPDFValue? {
        var current = value
        var seen = Set<Int>()
        while case .reference(let id)? = current {
            guard seen.insert(id).inserted else { return nil }
            current = try source.object(id)
        }
        return current
    }

    private static func reachableObjects(in source: RawPDFSource) throws -> Set<Int> {
        var visited = Set<Int>()
        var stack = [try source.catalogID]
        while let id = stack.popLast(), visited.insert(id).inserted {
            let value = try source.object(id)
            stack.append(contentsOf: referencedNumbers(value))
        }
        return visited
    }

    private static func referencedNumbers(_ value: RawPDFValue) -> [Int] {
        switch value {
        case .reference(let id): return [id]
        case .array(let items): return items.flatMap(referencedNumbers)
        case .dictionary(let dict): return dict.values.flatMap(referencedNumbers)
        case .stream(let dict, _): return dict.values.flatMap(referencedNumbers)
        default: return []
        }
    }

    private static func allStreamData(in source: RawPDFSource, reachable: Set<Int>) throws -> [Data] {
        var output: [Data] = []
        for id in reachable {
            if case .stream(_, let data) = try source.object(id) { output.append(data) }
        }
        return output
    }

    private static func text(_ value: RawPDFValue?) -> String? {
        guard case .string(let data)? = value else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func rawBytes(_ value: RawPDFValue?) -> [UInt8]? {
        guard case .string(let data)? = value else { return nil }
        return [UInt8](data)
    }

    private static func assertNoDanglingDestinations(in source: RawPDFSource, reachable: Set<Int>) throws {
        for id in reachable {
            guard let dict = try source.object(id).dictionaryValue else { continue }
            func isNullDestination(_ value: RawPDFValue?) -> Bool {
                if case .array(let items)? = value, items.first == .null { return true }
                if case .string(let bytes)? = value, String(data: bytes, encoding: .utf8) == "omitted" { return true }
                return false
            }
            if isNullDestination(dict["Dest"]) {
                Issue.record("对象 \(id) 残留 null/omitted /Dest")
            }
            if let action = try Self.resolved(source, dict["A"])?.dictionaryValue,
               action["S"]?.nameValue == "GoTo", isNullDestination(action["D"]) {
                Issue.record("对象 \(id) 残留 null/omitted GoTo /D")
            }
            if dict.keys.contains("omitted") {
                Issue.record("对象 \(id) 的 /Dests 字典残留 omitted 条目")
            }
            if let pairs = dict["Names"]?.arrayValue {
                var index = 0
                while index + 1 < pairs.count {
                    if isNullDestination(pairs[index + 1]) || Self.text(pairs[index]) == "omitted" {
                        Issue.record("对象 \(id) 的名称树残留 omitted/null 条目")
                    }
                    index += 2
                }
            }
        }
    }

    private static func assertOmittedPageAbsent(_ data: Data, marker: String) throws {
        let output = try RawPDFSource(data: data)
        let pages = try RawPDFAssembler.pages(in: output)
        let reachable = try reachableObjects(in: output)
        let streams = try allStreamData(in: output, reachable: reachable)
        for stream in streams {
            #expect(!String(decoding: stream, as: UTF8.self).contains(marker), "对象图流中残留被排除页内容")
        }
        try assertNoDanglingDestinations(in: output, reachable: reachable)
        #expect(!String(decoding: data, as: UTF8.self).contains(marker), "输出字节中残留被排除页内容")
        #expect(pages.count < 3, "输出页数超出预期")
        #expect(try #require(PDFDocument(data: data)).pageCount == pages.count, "PDFKit 页数与页树不符")
    }

    /// 三页文档：第 3 页为唯一含 SECRET 标记的页；间接 Annots 数组、大纲、名称树与 /Dests 均含指向第 3 页的目标。
    private static func crossReferenceHeavyPDF() -> Data {
        let marker = "OMITTED_PAGE_SECRET_MARKER"
        return rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Outlines 20 0 R /Names << /Dests 30 0 R >> /Dests 40 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 6 0 R /Annots 7 0 R >>"),
            (4, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 8 0 R /Annots [15 0 R] >>"),
            (5, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 9 0 R >>"),
            (6, stream("q 0.5 0.5 0.5 rg 0 0 100 100 re f Q\n")),
            (7, "[10 0 R 11 0 R]"),
            (8, stream("q 0 0 1 rg 0 0 100 100 re f Q\n")),
            (9, stream("BT /F1 12 Tf (\(marker)) Tj ET\n")),
            (10, "<< /Type /Annot /Subtype /Link /Rect [10 10 60 24] /A 12 0 R >>"),
            (11, "<< /Type /Annot /Subtype /Link /Rect [10 30 60 44] /Dest 13 0 R >>"),
            (12, "<< /S /GoTo /D [4 0 R /Fit] >>"),
            (13, "[5 0 R /Fit]"),
            (15, "<< /Type /Annot /Subtype /Link /Rect [10 10 60 24] /A << /S /GoTo /D [5 0 R /Fit] >> >>"),
            (20, "<< /Type /Outlines /First 21 0 R /Last 22 0 R /Count 2 >>"),
            (21, "<< /Title (Keep) /Parent 20 0 R /Next 22 0 R /Dest [4 0 R /Fit] >>"),
            (22, "<< /Title (Deleted) /Parent 20 0 R /Prev 21 0 R /A << /S /GoTo /D [5 0 R /Fit] >> >>"),
            (30, "<< /Names [(kept) [4 0 R /Fit] (omitted) [5 0 R /Fit]] >>"),
            (40, "<< /kept [4 0 R /Fit] /omitted [5 0 R /Fit] >>")
        ])
    }

    // MARK: H1

    @Test func deleteDropsExcludedPageFromTreeObjectGraphAndOutput() throws {
        let deleted = try PageEditService.deleteRaw(Self.crossReferenceHeavyPDF(), pages: [2])
        try Self.assertOmittedPageAbsent(deleted, marker: "OMITTED_PAGE_SECRET_MARKER")
        let output = try RawPDFSource(data: deleted)
        let catalog = try output.catalog
        let pages = try RawPDFAssembler.pages(in: output)
        #expect(pages.count == 2)

        let outlines = try #require(try Self.resolved(output, catalog["Outlines"])?.dictionaryValue)
        let first = try #require(try Self.resolved(output, outlines["First"])?.dictionaryValue)
        #expect(Self.text(first["Title"]) == "Keep")
        let last = try #require(try Self.resolved(output, outlines["Last"])?.dictionaryValue)
        #expect(Self.text(last["Title"]) == "Deleted", "大纲节点标题与层级须保留")
        #expect(last["Dest"] == nil && last["A"] == nil, "指向已删页的大纲目的地必须移除")

        let names = try #require(try Self.resolved(output, catalog["Names"])?.dictionaryValue)
        let destTree = try #require(try Self.resolved(output, names["Dests"])?.dictionaryValue)
        let pairs = try #require(destTree["Names"]?.arrayValue)
        #expect(pairs.count == 2, "只保留指向留存页的命名目的地，实际 pairs=\(pairs)")
        #expect(Self.text(pairs.first) == "kept")

        let dests = try #require(try Self.resolved(output, catalog["Dests"])?.dictionaryValue)
        #expect(Set(dests.keys) == Set(["kept"]), "顶层 /Dests 不应保留已删页条目，实际=\(dests.keys)")

        let indirectAnnots = try #require(try Self.resolved(output, pages[0].dictionary["Annots"])?.arrayValue)
        #expect(indirectAnnots.count == 1, "间接 /Annots 中指向已删页的链接应移除，实际=\(indirectAnnots)")
        let keptAnnot = try #require(try Self.resolved(output, indirectAnnots.first)?.dictionaryValue)
        let action = try #require(try Self.resolved(output, keptAnnot["A"])?.dictionaryValue)
        let destArray = try #require(try Self.resolved(output, action["D"])?.arrayValue)
        let targetRef = try #require(destArray.first?.referenceValue)
        #expect(pages.contains { $0.objectNumber == targetRef }, "保留链接必须指向留存页")

        let directAnnots = try Self.resolved(output, pages[1].dictionary["Annots"])?.arrayValue ?? []
        #expect(directAnnots.isEmpty, "直接 /Annots 中指向已删页的链接应移除")
    }

    @Test func extractDropsExcludedPageFromIndirectAnnotsOutlinesAndNames() throws {
        let extracted = try PageEditService.extractData(from: Self.crossReferenceHeavyPDF(), pages: [0])
        try Self.assertOmittedPageAbsent(extracted, marker: "OMITTED_PAGE_SECRET_MARKER")
        let output = try RawPDFSource(data: extracted)
        let catalog = try output.catalog
        let pages = try RawPDFAssembler.pages(in: output)
        #expect(pages.count == 1)
        let annots = try Self.resolved(output, pages[0].dictionary["Annots"])?.arrayValue ?? []
        #expect(annots.isEmpty, "两处链接均指向未提取页，间接 /Annots 应清空")

        let twoPages = try PageEditService.extractData(from: Self.crossReferenceHeavyPDF(), pages: [0, 1])
        try Self.assertOmittedPageAbsent(twoPages, marker: "OMITTED_PAGE_SECRET_MARKER")
        let twoOutput = try RawPDFSource(data: twoPages)
        let twoPageInfos = try RawPDFAssembler.pages(in: twoOutput)
        let keptAnnots = try #require(try Self.resolved(twoOutput, twoPageInfos[0].dictionary["Annots"])?.arrayValue)
        #expect(keptAnnots.count == 1, "间接 /Annots 中指向留存页的链接须保留，实际=\(keptAnnots)")
        let keptAnnot = try #require(try Self.resolved(twoOutput, keptAnnots.first)?.dictionaryValue)
        let keptAction = try #require(try Self.resolved(twoOutput, keptAnnot["A"])?.dictionaryValue)
        let keptDest = try #require(try Self.resolved(twoOutput, keptAction["D"])?.arrayValue)
        #expect(keptDest.first?.referenceValue == twoPageInfos[1].objectNumber)
        let singleNames = try #require(try Self.resolved(output, catalog["Names"])?.dictionaryValue)
        let singleDestTree = try #require(try Self.resolved(output, singleNames["Dests"])?.dictionaryValue)
        #expect(singleDestTree["Names"]?.arrayValue?.isEmpty == true, "单页提取不得残留指向未提取页的名称目标")
        let singleDests = try #require(try Self.resolved(output, catalog["Dests"])?.dictionaryValue)
        #expect(singleDests.isEmpty, "单页提取不得残留指向未提取页的 /Dests 条目")
        let singleOutlines = try #require(try Self.resolved(output, catalog["Outlines"])?.dictionaryValue)
        let singleLast = try #require(try Self.resolved(output, singleOutlines["Last"])?.dictionaryValue)
        #expect(Self.text(singleLast["Title"]) == "Deleted")
        #expect(singleLast["Dest"] == nil && singleLast["A"] == nil, "大纲节点保留但失效目的地移除")

        let twoCatalog = try twoOutput.catalog
        let names = try #require(try Self.resolved(twoOutput, twoCatalog["Names"])?.dictionaryValue)
        let destTree = try #require(try Self.resolved(twoOutput, names["Dests"])?.dictionaryValue)
        let pairs = try #require(destTree["Names"]?.arrayValue)
        #expect(pairs.count == 2, "仅保留指向留存页的 kept 名称目标，实际=\(pairs)")
        #expect(Self.text(pairs.first) == "kept")
        let keptNameDest = try #require(pairs[1].arrayValue?.first?.referenceValue)
        #expect(keptNameDest == twoPageInfos[1].objectNumber, "名称目标必须指向提取后第 2 页")
        let dests = try #require(try Self.resolved(twoOutput, twoCatalog["Dests"])?.dictionaryValue)
        #expect(Set(dests.keys) == Set(["kept"]))
        #expect(dests["kept"]?.arrayValue?.first?.referenceValue == twoPageInfos[1].objectNumber)
    }

    // MARK: H4

    private static func layeredPDF(
        root: Int, pagesRoot: Int, page: Int, content: Int,
        ocRoot: Int, ocgs: Int, d: Int, order: Int, on: Int, off: Int, locked: Int, asArray: Int,
        layerNames: [(Int, String)]
    ) -> Data {
        var objects: [(Int, String)] = [
            (root, "<< /Type /Catalog /Pages \(pagesRoot) 0 R /OCProperties \(ocRoot) 0 R >>"),
            (pagesRoot, "<< /Type /Pages /Kids [\(page) 0 R] /Count 1 >>"),
            (page, "<< /Type /Page /Parent \(pagesRoot) 0 R /MediaBox [0 0 300 300] /Contents \(content) 0 R >>"),
            (content, stream("q 0 0 1 rg 0 0 80 80 re f Q\n"))
        ]
        let layerRefs = layerNames.map { "\($0.0) 0 R" }.joined(separator: " ")
        objects.append((ocRoot, "<< /OCGs \(ocgs) 0 R /D \(d) 0 R /Name (Default) >>"))
        objects.append((ocgs, "[\(layerRefs)]"))
        objects.append((d, "<< /Order \(order) 0 R /ON \(on) 0 R /OFF \(off) 0 R /Locked \(locked) 0 R /AS \(asArray) 0 R /BaseState /ON /ListMode /All /Name (Default) >>"))
        objects.append((order, "[\(layerRefs)]"))
        objects.append((on, "[\(layerNames.first.map { "\($0.0) 0 R" } ?? "")]"))
        objects.append((off, "[\(layerNames.dropFirst().map { "\($0.0) 0 R" }.joined(separator: " "))]"))
        objects.append((locked, "[]"))
        objects.append((asArray, "[ << /Event /View /OCGs \(ocgs) 0 R >> ]"))
        for (id, name) in layerNames {
            objects.append((id, "<< /Type /OCG /Name (\(name)) >>"))
        }
        return rawPDF(objects)
    }

    private static func ocgNames(_ source: RawPDFSource, _ value: RawPDFValue?) throws -> [String] {
        guard let array = try Self.resolved(source, value)?.arrayValue else { return [] }
        return try array.compactMap { item in
            guard let dict = try Self.resolved(source, item)?.dictionaryValue else { return nil }
            return Self.text(dict["Name"])
        }
    }

    @Test func mergePreservesIndirectOCGsAndIndirectDefaultConfigState() throws {
        let target = Self.layeredPDF(
            root: 1, pagesRoot: 2, page: 3, content: 4,
            ocRoot: 5, ocgs: 6, d: 7, order: 8, on: 9, off: 10, locked: 11, asArray: 12,
            layerNames: [(13, "Target Layer")]
        )
        let source = Self.layeredPDF(
            root: 1, pagesRoot: 2, page: 3, content: 4,
            ocRoot: 5, ocgs: 6, d: 7, order: 8, on: 9, off: 10, locked: 11, asArray: 12,
            layerNames: [(13, "Source Red"), (14, "Source Blue")]
        )
        let merged = try PageEditService.mergeRaw(targetData: target, sourceData: source)
        let output = try RawPDFSource(data: merged)
        #expect(try RawPDFAssembler.pages(in: output).count == 2)
        let catalog = try output.catalog
        let oc = try #require(try Self.resolved(output, catalog["OCProperties"])?.dictionaryValue)
        #expect(try Self.ocgNames(output, oc["OCGs"]) == ["Target Layer", "Source Red", "Source Blue"])
        let d = try #require(try Self.resolved(output, oc["D"])?.dictionaryValue)
        #expect(try Self.ocgNames(output, d["Order"]) == ["Target Layer", "Source Red", "Source Blue"])
        #expect(try Self.ocgNames(output, d["ON"]) == ["Target Layer", "Source Red"])
        #expect(try Self.ocgNames(output, d["OFF"]) == ["Source Blue"])
        #expect(d["BaseState"]?.nameValue == "ON")
        #expect(d["ListMode"]?.nameValue == "All")
        let asArray = try #require(try Self.resolved(output, d["AS"])?.arrayValue)
        #expect(asArray.count == 2)
        let firstAS = try #require(try Self.resolved(output, asArray.first)?.dictionaryValue)
        #expect(try Self.ocgNames(output, firstAS["OCGs"]) == ["Target Layer"])
        let secondAS = try #require(try Self.resolved(output, asArray.last)?.dictionaryValue)
        #expect(try Self.ocgNames(output, secondAS["OCGs"]) == ["Source Red", "Source Blue"])
        #expect(try #require(PDFDocument(data: merged)).pageCount == 2)
    }

    // MARK: M9

    private static func encodedNamesPDF(utf16Intro: String, latinKey: String) -> Data {
        rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /Names << /Dests 5 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [7 0 R 8 0 R] >>"),
            (5, "<< /Names [\(utf16Intro) [3 0 R /Fit] \(latinKey) [3 0 R /Fit]] >>"),
            (7, "<< /Type /Annot /Subtype /Link /Rect [10 10 60 24] /A << /S /GoTo /D \(utf16Intro) >> >>"),
            (8, "<< /Type /Annot /Subtype /Link /Rect [10 30 60 44] /Dest \(latinKey) >> >>")
        ])
    }

    @Test func mergePreservesUTF16BEAndNonUTF8NameKeysAndRewritesCollidingLinks() throws {
        let introUTF16 = Self.utf16BE("intro")
        let latinKey = Self.hex([0xE4])
        let target = Self.encodedNamesPDF(utf16Intro: introUTF16, latinKey: latinKey)
        let source = Self.encodedNamesPDF(utf16Intro: introUTF16, latinKey: latinKey)
        let merged = try PageEditService.mergeRaw(targetData: target, sourceData: source)
        let output = try RawPDFSource(data: merged)
        let catalog = try output.catalog
        let names = try #require(try Self.resolved(output, catalog["Names"])?.dictionaryValue)
        let destTree = try #require(try Self.resolved(output, names["Dests"])?.dictionaryValue)
        let pairs = try #require(destTree["Names"]?.arrayValue)
        var keys: Set<[UInt8]> = []
        var index = 0
        while index + 1 < pairs.count {
            if let bytes = Self.rawBytes(pairs[index]) { keys.insert(bytes) }
            index += 2
        }
        #expect(keys == Set([
            Self.utf16BEBytes("intro"),
            Self.utf16BEBytes("intro_2"),
            [0xE4], [0xE4, 0x5F, 0x32]
        ]), "名称树键必须按原字节编码保留并加后缀，实际=\(keys)")

        let pages = try RawPDFAssembler.pages(in: output)
        let targetAnnots = try #require(pages[0].dictionary["Annots"]?.arrayValue)
        let sourceAnnots = try #require(pages[1].dictionary["Annots"]?.arrayValue)
        let targetGoto = try #require(try Self.resolved(output, try Self.resolved(output, targetAnnots[0])?.dictionaryValue?["A"])?.dictionaryValue)
        #expect(Self.rawBytes(targetGoto["D"]) == Self.utf16BEBytes("intro"))
        let sourceGoto = try #require(try Self.resolved(output, try Self.resolved(output, sourceAnnots[0])?.dictionaryValue?["A"])?.dictionaryValue)
        #expect(Self.rawBytes(sourceGoto["D"]) == Self.utf16BEBytes("intro_2"), "冲突来源 UTF-16BE 链接必须重写为 UTF-16BE")
        let targetDirect = try #require(try Self.resolved(output, targetAnnots[1])?.dictionaryValue)
        #expect(Self.rawBytes(targetDirect["Dest"]) == [0xE4])
        let sourceDirect = try #require(try Self.resolved(output, sourceAnnots[1])?.dictionaryValue)
        #expect(Self.rawBytes(sourceDirect["Dest"]) == [0xE4, 0x5F, 0x32], "非 UTF-8 直接命名目的地应保留单字节编码并重命名")
        #expect(try #require(PDFDocument(data: merged)).pageCount == 2)
    }

    private static func latinFieldPDF(value: String) -> Data {
        rawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [6 0 R] >>"),
            (5, "<< /Fields [6 0 R] >>"),
            (6, "<< /Type /Annot /Subtype /Widget /FT /Tx /T \(Self.hex([0xE4])) /V (\(value)) /Rect [20 20 120 40] /P 3 0 R >>")
        ])
    }

    @Test func mergeRenamesNonUTF8FieldNamesWithoutLosingBytesOrValues() throws {
        let merged = try PageEditService.mergeRaw(targetData: Self.latinFieldPDF(value: "Alice"), sourceData: Self.latinFieldPDF(value: "Bob"))
        let output = try RawPDFSource(data: merged)
        let catalog = try output.catalog
        let form = try #require(try Self.resolved(output, catalog["AcroForm"])?.dictionaryValue)
        let fields = try #require(form["Fields"]?.arrayValue)
        #expect(fields.count == 2)
        var names: [[UInt8]] = []
        var values: [String] = []
        for field in fields {
            let dict = try #require(try Self.resolved(output, field)?.dictionaryValue)
            names.append(Self.rawBytes(dict["T"]) ?? [])
            values.append(Self.text(dict["V"]) ?? "")
        }
        #expect(names == [[0xE4], [0xE4, 0x5F, 0x32]], "字段 /T 应保留原字节并后缀重命名，实际=\(names)")
        #expect(values == ["Alice", "Bob"])
        #expect(try #require(PDFDocument(data: merged)).pageCount == 2)
    }
}
