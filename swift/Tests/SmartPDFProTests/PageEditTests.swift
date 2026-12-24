import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("页面编辑保真")
struct PageEditTests {
    private static func makePDF(pageCount: Int, width: CGFloat = 300, height: CGFloat = 400) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    private static func tag(_ doc: PDFDocument, page index: Int, text: String) {
        let page = doc.page(at: index)
        let annotation = PDFAnnotation(
            bounds: NSRect(x: 10, y: 10, width: 100, height: 20),
            forType: .freeText, withProperties: nil
        )
        annotation.contents = text
        annotation.shouldPrint = true
        page?.addAnnotation(annotation)
    }

    private static func tags(_ doc: PDFDocument) -> [String] {
        (0..<doc.pageCount).compactMap { index in
            doc.page(at: index)?.annotations.first { $0.type == "FreeText" }?.contents
        }
    }

    @Test func rotateDeleteMoveExtractMergeAndCrop() throws {
        let doc = try Self.makePDF(pageCount: 4)
        for (i, name) in ["A", "B", "C", "D"].enumerated() { Self.tag(doc, page: i, text: name) }

        try PageEditService.rotate(doc, pages: [1])
        #expect(doc.page(at: 1)?.rotation == 90)
        try PageEditService.rotate(doc, pages: [1])
        #expect(doc.page(at: 1)?.rotation == 180)

        // 移动页面后顺序与批注保持对应。
        try PageEditService.move(doc, pages: [2], finalStartIndex: 0)
        #expect(Self.tags(doc) == ["C", "A", "B", "D"])
        try PageEditService.move(doc, pages: [0, 3], finalStartIndex: 2)
        #expect(Self.tags(doc) == ["A", "B", "C", "D"])

        let extracted = try PageEditService.extract(doc, pages: [0, 2])
        #expect(Self.tags(extracted) == ["A", "C"])

        let source = try Self.makePDF(pageCount: 2)
        Self.tag(source, page: 0, text: "E")
        Self.tag(source, page: 1, text: "F")
        let combinedData = try #require(doc.dataRepresentation())
        let combined = try #require(PDFDocument(data: combinedData))
        try PageEditService.merge(target: combined, with: source)
        #expect(combined.pageCount == 6)
        let roundTripData = try #require(combined.dataRepresentation())
        let roundTrip = try #require(PDFDocument(data: roundTripData))
        #expect(Self.tags(roundTrip) == ["A", "B", "C", "D", "E", "F"])

        try PageEditService.crop(combined, page: 0, rect: CGRect(x: 20, y: 20, width: 100, height: 120))
        #expect(combined.page(at: 0)?.bounds(for: .cropBox) == CGRect(x: 20, y: 20, width: 100, height: 120))
        #expect(throws: PageEditError.self) {
            try PageEditService.crop(combined, page: 0, rect: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 100))
        }
    }

    @Test func deleteKeepsRepliesCleanAndAtLeastOnePage() throws {
        let doc = try Self.makePDF(pageCount: 3)
        Self.tag(doc, page: 0, text: "主批注")
        let main = try #require(doc.page(at: 0)?.annotations.first)
        let reply = PDFAnnotation(bounds: NSRect(x: 30, y: 30, width: 20, height: 20), forType: .text, withProperties: nil)
        reply.contents = "回复"
        reply.setValue(String(describing: main), forAnnotationKey: PDFAnnotationKey(rawValue: "IRT"))
        doc.page(at: 1)?.addAnnotation(reply)

        #expect(throws: PageEditError.self) { try PageEditService.delete(doc, pages: [0, 1, 2]) }
        #expect(throws: PageEditError.self) { try PageEditService.delete(doc, pages: [0, 0]) }
        try PageEditService.delete(doc, pages: [0])
        #expect(doc.pageCount == 2)
        let savedData = try #require(doc.dataRepresentation())
        let saved = try #require(PDFDocument(data: savedData))
        let remaining = saved.page(at: 0)?.annotations.first { $0.contents == "回复" }
        #expect(remaining != nil)
        #expect(remaining?.value(forAnnotationKey: PDFAnnotationKey(rawValue: "IRT")) == nil)
    }

    @Test func preservesLinkAnnotationsAcrossMergeAndExtract() throws {
        let doc = try Self.makePDF(pageCount: 2)
        let link = PDFAnnotation(
            bounds: NSRect(x: 20, y: 20, width: 100, height: 20),
            forType: .link, withProperties: nil
        )
        link.action = PDFActionURL(url: URL(string: "https://example.com/test")!)
        doc.page(at: 0)?.addAnnotation(link)
        let extracted = try PageEditService.extract(doc, pages: [0])
        let savedLink = extracted.page(at: 0)?.annotations.first { $0.type == "Link" }
        #expect((savedLink?.action as? PDFActionURL)?.url?.absoluteString == "https://example.com/test")
        let other = try Self.makePDF(pageCount: 1)
        try PageEditService.merge(target: doc, with: other)
        let afterMergeData = try #require(doc.dataRepresentation())
        let afterMerge = try #require(PDFDocument(data: afterMergeData))
        #expect(afterMerge.pageCount == 3)
        #expect(afterMerge.page(at: 0)?.annotations.contains { $0.type == "Link" } == true)
    }
}
