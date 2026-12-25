import AppKit
import CoreText
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("画笔坐标与编辑失败回滚")
struct InkRollbackTests {
    private struct InjectedFailure: LocalizedError {
        var errorDescription: String? { "注入的编辑失败" }
    }

    private final class UnwritablePDFDocument: PDFDocument {
        override func dataRepresentation() -> Data? { Data("not-a-pdf".utf8) }
    }

    private static func makePDF(pageCount: Int = 1, width: CGFloat = 400, height: CGFloat = 300) throws -> PDFDocument {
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

    private static func makeTextPDF() throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in ["Page one target alpha.", "Page two target beta."] {
            ctx.beginPDFPage(nil)
            let attributed = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let path = CGPath(rect: CGRect(x: 40, y: 600, width: 500, height: 180), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil), ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    private static func renderPixels(_ page: PDFPage, width: Int, height: Int) throws -> (bytes: [UInt8], bytesPerRow: Int) {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        page.draw(with: .mediaBox, to: ctx)
        let raw = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (Array(UnsafeBufferPointer(start: raw, count: width * height * 4)), width * 4)
    }

    private static func blueInkBounds(_ page: PDFPage, width: Int = 400, height: Int = 300) throws -> (minX: Int, maxX: Int, minRow: Int, maxRow: Int, count: Int) {
        let rendered = try renderPixels(page, width: width, height: height)
        var minX = width, maxX = -1, minRow = height, maxRow = -1, count = 0
        for row in 0..<height {
            for x in 0..<width {
                let i = row * rendered.bytesPerRow + x * 4
                let r = Int(rendered.bytes[i]), g = Int(rendered.bytes[i + 1]), b = Int(rendered.bytes[i + 2])
                if b > 150 && b > r + 60 && b > g + 30 {
                    count += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minRow = min(minRow, row); maxRow = max(maxRow, row)
                }
            }
        }
        return (minX, maxX, minRow, maxRow, count)
    }

    private static func inkListPoints(_ annotation: PDFAnnotation) -> [NSPoint] {
        guard let paths = (annotation as? PDFAnnotationInk)?.paths else { return [] }
        let origin = annotation.bounds.origin
        return paths.flatMap { path -> [NSPoint] in
            var points: [NSPoint] = []
            for index in 0..<path.elementCount {
                var associated = [NSPoint](repeating: .zero, count: 3)
                let type = path.element(at: index, associatedPoints: &associated)
                guard type == .moveTo || type == .lineTo, let point = associated.first else { continue }
                points.append(NSPoint(x: point.x + origin.x, y: point.y + origin.y))
            }
            return points
        }
    }

    @Test func addInkRendersAndSavesAtPageCoordinatesWithNonZeroOrigin() throws {
        let document = try Self.makePDF()
        let page = try #require(document.page(at: 0))
        let points = [
            NSPoint(x: 100, y: 100), NSPoint(x: 140, y: 130),
            NSPoint(x: 180, y: 110), NSPoint(x: 220, y: 150)
        ]
        AnnotationWriter.addInk(points: points, on: page)
        let ink = try #require(page.annotations.first { $0.type == "Ink" })
        #expect(ink.shouldPrint)
        #expect(ink.bounds == NSRect(x: 100, y: 100, width: 120, height: 50))

        let savedData = try #require(document.dataRepresentation())
        let reloaded = try #require(PDFDocument(data: savedData))
        let savedPage = try #require(reloaded.page(at: 0))
        let savedInk = try #require(savedPage.annotations.first { $0.type == "Ink" })
        #expect(savedInk.shouldPrint)
        #expect(savedInk.bounds == NSRect(x: 100, y: 100, width: 120, height: 50))
        let savedPoints = Self.inkListPoints(savedInk)
        #expect(savedPoints.count >= 4, "InkList=\(savedPoints)")
        for point in points {
            #expect(savedPoints.contains { abs($0.x - point.x) <= 1 && abs($0.y - point.y) <= 1 },
                    "期望 \(point) 出现在 InkList=\(savedPoints)")
        }

        let blue = try Self.blueInkBounds(savedPage)
        #expect(blue.count > 20, "未渲染出蓝色笔迹")
        #expect(abs(blue.minX - 100) <= 4, "blue=\(blue)")
        #expect(abs(blue.maxX - 220) <= 4, "blue=\(blue)")
        #expect(abs(blue.minRow - (300 - 1 - 150)) <= 4, "blue=\(blue)")
        #expect(abs(blue.maxRow - (300 - 1 - 100)) <= 4, "blue=\(blue)")
        #expect(!(blue.minX > 180 || blue.maxRow < 120), "笔迹被非零原点重复偏移：\(blue)")
    }

    @Test @MainActor func failedMutateRestoresRevisionPageAndClearsSearchSelection() throws {
        let data = try Self.makeTextPDF()
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/t.pdf"), pdfDocument: document, sourceData: data)
        tab.searchQuery = "target"
        #expect(tab.performSearch())
        #expect(tab.searchResults.count == 2)
        tab.selectSearchResult(at: 1)
        #expect(tab.currentPageIndex == 1)
        let selection = try #require(tab.searchSelection)
        #expect(selection.pages.first === document.page(at: 1))
        tab.selectedPages = [0, 1]
        tab.selectedText = "旧选择"
        let revisionBefore = tab.renderRevision

        let failed = tab.mutate {
            AnnotationWriter.addNote(at: NSPoint(x: 20, y: 20), on: try #require(tab.pdfDocument?.page(at: 0)))
            throw InjectedFailure()
        }
        #expect(!failed)
        #expect(tab.errorMessage == "注入的编辑失败")
        #expect(tab.renderRevision == revisionBefore + 1)
        #expect(tab.currentPageIndex == 1)
        #expect(tab.selectedPages == [0, 1])
        #expect(tab.selectedText == nil)
        #expect(tab.searchResults.isEmpty)
        #expect(tab.searchResultIndex == 0)
        #expect(tab.searchSelection == nil)
        #expect(tab.canUndo == false)
        #expect(tab.canRedo == false)
        #expect(!tab.isDirty)
        #expect(tab.pdfDocument?.page(at: 0)?.annotations.isEmpty == true)
        #expect(tab.renderData == data)
        #expect(tab.pageCount == 2)

        let retried = tab.mutate {
            AnnotationWriter.addNote(at: NSPoint(x: 20, y: 20), on: try #require(tab.pdfDocument?.page(at: 0)))
        }
        #expect(retried)
        #expect(tab.errorMessage == "注入的编辑失败")
        #expect(tab.renderRevision == revisionBefore + 2)
        #expect(tab.canUndo)
    }

    @Test @MainActor func annotationPanelRowsExcludePopupAndEditsPersist() throws {
        let data = try Self.makeTextPDF()
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/t.pdf"), pdfDocument: document, sourceData: data)
        let page = try #require(tab.page(at: 0))
        AnnotationWriter.addNote(at: NSPoint(x: 20, y: 20), on: page)
        AnnotationWriter.addSquare(from: NSPoint(x: 100, y: 100), to: NSPoint(x: 140, y: 130), on: page)
        #expect(page.annotations.contains { $0.type == "Popup" })
        let panel = AnnotationPanel(tab: tab)
        #expect(panel.rows.count == 2)
        #expect(panel.rows.allSatisfy { $0.annotation.type != "Popup" })
        #expect(panel.rows.map(\.title) == ["便笺", "矩形"])

        let note = try #require(tab.page(at: 0)?.annotations.first { $0.type == "Text" })
        #expect(tab.mutate { note.contents = "修改后" })
        let savedData = try #require(tab.renderData)
        let reloaded = try #require(PDFDocument(data: savedData))
        #expect(reloaded.page(at: 0)?.annotations.first { $0.type == "Text" }?.contents == "修改后")
    }

    @Test @MainActor func failedSaveRollbackRestoresStateAndKeepsMessage() throws {
        let data = try Self.makeTextPDF()
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/t.pdf"), pdfDocument: document, sourceData: data)
        tab.searchQuery = "target"
        #expect(tab.performSearch())
        tab.selectSearchResult(at: 1)
        let revisionBefore = tab.renderRevision

        let failed = tab.mutate {
            tab.pdfDocument = UnwritablePDFDocument()
        }
        #expect(!failed)
        #expect(tab.errorMessage == "无法保存本次修改，已恢复原文档。")
        #expect(tab.renderRevision == revisionBefore + 1)
        #expect(tab.currentPageIndex == 1)
        #expect(tab.pageCount == 2)
        #expect(tab.searchResults.isEmpty)
        #expect(tab.searchSelection == nil)
        #expect(tab.renderData == data)
        #expect(!tab.canUndo)
    }
}
