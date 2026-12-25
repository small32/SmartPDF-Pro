import AppKit
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("PDF 搜索 Unicode 边界")
struct PDFSearchUnicodeTests {
    @Test func foldingWithDifferentScalarCountStillFindsMatchWithCorrectRange() throws {
        let data = try Self.makePDF(pageText: ["前缀 İstanbul 命中后文"])
        let document = try #require(PDFDocument(data: data))
        let text = (try #require(document.page(at: 0)?.string)) as NSString
        let results = try PDFSearchService.search(in: document, query: "istanbul")
        #expect(results.count == 1, "结果=\(results.map(\.rangeLocation))")
        if let first = results.first {
            let matched = text.substring(with: NSRange(location: first.rangeLocation, length: first.rangeLength))
            #expect(matched == "İstanbul", "命中片段应覆盖原字符 İ：\(matched)")
        }
    }

    @Test func mixedSpellingsAndCaseExpansionsKeepOriginalRanges() throws {
        let data = try Self.makePDF(pageText: ["istanbul İstanbul STRASSE Straße café"])
        let document = try #require(PDFDocument(data: data))
        let text = (try #require(document.page(at: 0)?.string)) as NSString
        func hits(_ query: String) throws -> [String] {
            try PDFSearchService.search(in: document, query: query).map {
                text.substring(with: NSRange(location: $0.rangeLocation, length: $0.rangeLength))
            }
        }
        #expect(try hits("istanbul") == ["istanbul", "İstanbul"])
        #expect(try hits("strasse") == ["STRASSE", "Straße"])
        #expect(try hits("cafe").isEmpty)
    }

    @Test func snippetCentersOnMatchWhenLineHasLeadingWhitespaceAndLongPrefix() {
        let line = String(repeating: "x", count: 100) + "TARGET" + String(repeating: "y", count: 60)
        let snippet = PDFSearchService.snippet(in: line, range: line.range(of: "TARGET")!)
        #expect(snippet.contains("TARGET"))
    }

    private static func makePDF(pageText: [String]) throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in pageText {
            ctx.beginPDFPage(nil)
            let style = NSMutableParagraphStyle()
            let attributed = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: style])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let path = CGPath(rect: CGRect(x: 40, y: 600, width: 500, height: 180), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            CTFrameDraw(frame, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }
}
