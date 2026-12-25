import AppKit
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("Skim 导入与批注")
struct SkimImporterTests {
    private static func makePDF(pageCount: Int = 2, width: CGFloat = 612, height: CGFloat = 792, rotations: [Int] = []) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let document = try #require(PDFDocument(data: data as Data))
        for (index, rotation) in rotations.enumerated() where index < document.pageCount {
            document.page(at: index)?.rotation = rotation
        }
        return document
    }

    /// 真实 NSKeyedArchiver 归档（根为数组），产生带 CFKeyedArchiverUID 的二进制 plist。
    private static func realArchive(_ root: Any) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: root, requiringSecureCoding: false)
    }

    private static func flatRTFDWithAttachment() throws -> Data {
        let content = NSMutableAttributedString(string: "附件前 ")
        let wrapper = FileWrapper(regularFileWithContents: Data("sample attachment".utf8))
        wrapper.preferredFilename = "sample.txt"
        content.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
        content.append(NSAttributedString(string: " 附件后"))
        return try #require(content.rtfd(
            from: NSRange(location: 0, length: content.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        ))
    }

    private static func renderPixels(_ page: PDFPage, width: Int, height: Int) throws -> (bytes: [UInt8], width: Int, bytesPerRow: Int) {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        page.draw(with: .mediaBox, to: ctx)
        let raw = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (Array(UnsafeBufferPointer(start: raw, count: width * height * 4)), width, width * 4)
    }

    @Test func importsRealNSKeyedArchiveWithMultiStrokeInkQuadsAndRTF() throws {
        let rtf = try #require(
            NSAttributedString(string: "富文本正文", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
                .rtf(from: NSRange(location: 0, length: 5), documentAttributes: [:])
        )
        let notes: [[String: Any]] = [
            [
                "type": "/Ink", "pageIndex": NSNumber(value: 0), "bounds": NSString(string: "{{10, 20}, {80, 60}}"),
                "pointLists": [
                    [NSString(string: "{0, 0}"), NSString(string: "{20, 30}"), NSString(string: "{40, 10}")],
                    [NSString(string: "{50, 0}"), NSString(string: "{70, 40}")]
                ]
            ],
            [
                "type": "/Note", "pageIndex": NSNumber(value: 0), "bounds": NSString(string: "{{100, 100}, {20, 20}}"),
                "contents": NSString(string: "标题"), "text": rtf
            ],
            [
                "type": "/Highlight", "pageIndex": NSNumber(value: 1), "bounds": NSString(string: "{{50, 50}, {200, 15}}"),
                "quadrilateralPoints": [
                    NSString(string: "{0, 0}"), NSString(string: "{200, 0}"),
                    NSString(string: "{200, 15}"), NSString(string: "{0, 15}")
                ]
            ]
        ]
        let data = try Self.realArchive(notes)
        // 夹具必须是真正的 keyed archive：$top.root 是 CFKeyedArchiverUID 而不是普通整数。
        let plist = try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        let top = try #require(plist["$top"] as? [String: Any])
        let rootReference = try #require(top["root"])
        #expect(String(describing: rootReference).contains("CFKeyedArchiverUID"))
        #expect(!(rootReference is NSNumber))

        let parsed = SkimImporter.annotations(from: data)
        #expect(parsed.count == 3)
        #expect(parsed[0].strokes.count == 2)
        #expect(parsed[0].strokes[0].count == 3)
        #expect(parsed[0].bounds == NSRect(x: 10, y: 20, width: 80, height: 60))
        #expect(parsed[1].contents.contains("富文本正文"))
        #expect(parsed[1].attributedContents != nil)
        #expect(parsed[2].quads.count == 1)
        #expect(parsed[2].quads[0].count == 4)

        let document = try Self.makePDF()
        try SkimImporter.validate(parsed, for: document)
        AnnotationWriter.importSkim(parsed, into: document)
        let page0 = try #require(document.page(at: 0))
        let page1 = try #require(document.page(at: 1))
        let ink = try #require(page0.annotations.first { $0.type == "Ink" })
        #expect(ink.shouldPrint)
        let inkList = ink.value(forAnnotationKey: PDFAnnotationKey(rawValue: "InkList"))
        let paths = (ink as? PDFAnnotationInk)?.paths?.count
        let listCount = (inkList as? [Any])?.count
        #expect(paths == 2 || listCount == 2, "paths=\(paths as Any), inkList=\(listCount as Any)")
        let note = try #require(page0.annotations.first { $0.type == "Text" })
        #expect(note.contents?.contains("富文本正文") == true)
        #expect(note.shouldPrint)
        let highlight = try #require(page1.annotations.first { $0.type == "Highlight" })
        #expect(highlight.shouldPrint)
        #expect(highlight.quadrilateralPoints?.count == 4)
        let savedData = try #require(document.dataRepresentation())
        let reloaded = try #require(PDFDocument(data: savedData))
        let savedHighlight = try #require(reloaded.page(at: 1)?.annotations.first { $0.type == "Highlight" })
        let quadPoints = (savedHighlight.quadrilateralPoints ?? []).map(\.pointValue)
        #expect(quadPoints.count == 4)
        #expect(quadPoints.map(\.x).min() == 0 && quadPoints.map(\.x).max() == 200)
        #expect(quadPoints.map(\.y).min() == 0 && quadPoints.map(\.y).max() == 15)
    }

    @Test func importsSkimInkAtNonZeroOriginAndRendersAtSavedPosition() throws {
        let notes: [[String: Any]] = [[
            "type": "/Ink", "pageIndex": 0, "bounds": "{{50, 60}, {120, 90}}",
            "contents": "手写", "color": [0.0, 0.0, 1.0, 1.0] as [Double],
            "pointLists": [
                [NSString(string: "{0, 0}"), NSString(string: "{40, 30}"), NSString(string: "{80, 10}"), NSString(string: "{120, 60}")],
                [NSString(string: "{10, 70}"), NSString(string: "{60, 80}")]
            ]
        ]]
        let parsed = SkimImporter.annotations(from: try Self.realArchive(notes))
        #expect(parsed.count == 1)
        let item = try #require(parsed.first)
        #expect(item.bounds == NSRect(x: 50, y: 60, width: 120, height: 90))
        #expect(item.strokes[0].first == NSPoint(x: 50, y: 60))
        #expect(item.strokes[0].last == NSPoint(x: 170, y: 120))

        let document = try Self.makePDF(pageCount: 1, width: 400, height: 300)
        try SkimImporter.validate(parsed, for: document)
        AnnotationWriter.importSkim(parsed, into: document)
        let savedData = try #require(document.dataRepresentation())
        let saved = try #require(PDFDocument(data: savedData))
        let savedPage = try #require(saved.page(at: 0))
        let ink = try #require(savedPage.annotations.first { $0.type == "Ink" })
        #expect(ink.bounds == item.bounds)
        #expect(ink.shouldPrint)
        let origin = ink.bounds.origin
        let points = (ink as? PDFAnnotationInk)?.paths?.flatMap { path -> [NSPoint] in
            (0..<path.elementCount).compactMap { index in
                var associated = [NSPoint](repeating: .zero, count: 3)
                let type = path.element(at: index, associatedPoints: &associated)
                guard type == .moveTo || type == .lineTo, let point = associated.first else { return nil }
                return NSPoint(x: point.x + origin.x, y: point.y + origin.y)
            }
        } ?? []
        for expected in [NSPoint(x: 50, y: 60), NSPoint(x: 170, y: 120), NSPoint(x: 60, y: 130), NSPoint(x: 110, y: 140)] {
            #expect(points.contains { abs($0.x - expected.x) <= 1 && abs($0.y - expected.y) <= 1 },
                    "期望 \(expected) 出现在 InkList=\(points)")
        }

        let rendered = try Self.renderPixels(savedPage, width: 400, height: 300)
        var minX = 400, maxX = -1, minRow = 300, maxRow = -1, count = 0
        for row in 0..<300 {
            for x in 0..<400 {
                let i = row * rendered.bytesPerRow + x * 4
                let r = Int(rendered.bytes[i]), g = Int(rendered.bytes[i + 1]), b = Int(rendered.bytes[i + 2])
                if b > 150 && b > r + 60 && b > g + 30 {
                    count += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minRow = min(minRow, row); maxRow = max(maxRow, row)
                }
            }
        }
        #expect(count > 20, "Skim 手写未渲染")
        #expect(abs(minX - 50) <= 4 && abs(maxX - 170) <= 4, "x=\(minX)..\(maxX)")
        #expect(abs(minRow - (300 - 1 - 140)) <= 4 && abs(maxRow - (300 - 1 - 60)) <= 4, "row=\(minRow)..\(maxRow)")
    }

    @Test func decodesFlatRTFDAttachmentsAndRemovesPlaceholder() throws {
        let rtfd = try Self.flatRTFDWithAttachment()
        #expect(String(decoding: rtfd.prefix(4), as: UTF8.self) == "rtfd")
        let notes: [[String: Any]] = [
            ["type": "/Note", "pageIndex": 0, "bounds": "{{100, 100}, {20, 20}}", "contents": "", "text": rtfd]
        ]
        let data = try Self.realArchive(notes)
        let parsed = SkimImporter.annotations(from: data)
        #expect(parsed.count == 1)
        let item = try #require(parsed.first)
        #expect(item.attributedContents != nil)
        #expect(item.contents.split(whereSeparator: \.isWhitespace) == ["附件前", "附件后"])
        #expect(!item.contents.contains("\u{FFFC}"))

        let document = try Self.makePDF()
        try SkimImporter.validate(parsed, for: document)
        AnnotationWriter.importSkim(parsed, into: document)
        let annotation = try #require(document.page(at: 0)?.annotations.first { $0.type == "Text" })
        #expect(annotation.contents?.contains("附件前") == true)
        #expect(annotation.contents?.contains("附件后") == true)
        #expect(!(annotation.contents ?? "").contains("\u{FFFC}"))
    }

    @Test func importsRealArchivedNoteOnTargetRotatedPageAtCorrectVisualPosition() throws {
        let document = try Self.makePDF(pageCount: 1, width: 400, height: 300, rotations: [90])
        let notes: [[String: Any]] = [[
            "type": "/Square", "pageIndex": 0, "bounds": "{{50, 50}, {40, 30}}",
            "contents": "", "color": [1.0, 0.0, 0.0, 1.0] as [Double]
        ]]
        let data = try Self.realArchive(notes)
        let parsed = SkimImporter.annotations(from: data)
        #expect(parsed.count == 1)
        let item = try #require(parsed.first)
        #expect(item.bounds == NSRect(x: 50, y: 50, width: 40, height: 30))
        #expect(item.color != nil)

        // 原始 bounds 位于未旋转的 400×300 页面坐标内，旋转页校验必须接受而不是按显示尺寸拒绝。
        try SkimImporter.validate(parsed, for: document)
        AnnotationWriter.importSkim(parsed, into: document)
        let savedData = try #require(document.dataRepresentation())
        let saved = try #require(PDFDocument(data: savedData))
        let page = try #require(saved.page(at: 0))
        #expect(page.rotation == 90)
        let annotation = try #require(page.annotations.first { $0.type == "Square" })
        #expect(annotation.bounds == NSRect(x: 50, y: 50, width: 40, height: 30))

        // PDFKit 渲染旋转页时会把批注随页旋转：原始 (50,50,40,30) 在顺时针 90° 后
        // 显示为 x=50..80、原始位图行 450..490。旧实现按目标旋转再次变换会落到错误位置。
        let rendered = try Self.renderPixels(page, width: 800, height: 800)
        var minX = rendered.width, maxX = -1, minY = 800, maxY = -1
        let bpr = rendered.bytesPerRow
        for y in 0..<800 {
            for x in 0..<800 {
                let i = y * bpr + x * 4
                let r = Int(rendered.bytes[i]), g = Int(rendered.bytes[i + 1]), b = Int(rendered.bytes[i + 2])
                if r > 150 && r > g + 40 && r > b + 40 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        #expect(abs(minX - 50) <= 3, "minX=\(minX)")
        #expect(abs(maxX - 79) <= 3, "maxX=\(maxX)")
        #expect(abs(minY - 450) <= 3, "minY=\(minY)")
        #expect(abs(maxY - 489) <= 3, "maxY=\(maxY)")
    }

    @Test func normalizesOldAndNewSkimQuadOrdersAndRendersMultiLineHighlight() throws {
        // 旧版 Skim：每行 [左上, 右上, 右下, 左下]；新版：每行 [左上, 右上, 左下, 右下]。
        // 坐标相对批注 bounds 原点 (50,150)，两行分别为 y=200..220 与 y=150..170。
        let oldOrderNote: [String: Any] = [
            "type": "/Highlight", "pageIndex": 0, "bounds": "{{50, 150}, {150, 70}}",
            "contents": "", "color": [1.0, 1.0, 0.0, 1.0] as [Double],
            "quadrilateralPoints": [
                "{0, 70}", "{150, 70}", "{150, 50}", "{0, 50}",
                "{0, 20}", "{150, 20}", "{150, 0}", "{0, 0}"
            ]
        ]
        let newOrderNote: [String: Any] = [
            "type": "/Highlight", "pageIndex": 1, "bounds": "{{50, 150}, {150, 70}}",
            "contents": "",
            "quadrilateralPoints": [
                "{0, 70}", "{150, 70}", "{0, 50}", "{150, 50}",
                "{0, 20}", "{150, 20}", "{0, 0}", "{150, 0}"
            ]
        ]
        let data = try Self.realArchive([oldOrderNote, newOrderNote])
        let parsed = SkimImporter.annotations(from: data)
        #expect(parsed.count == 2)
        let expected: [[NSPoint]] = [
            [NSPoint(x: 50, y: 220), NSPoint(x: 200, y: 220), NSPoint(x: 50, y: 200), NSPoint(x: 200, y: 200)],
            [NSPoint(x: 50, y: 170), NSPoint(x: 200, y: 170), NSPoint(x: 50, y: 150), NSPoint(x: 200, y: 150)]
        ]
        #expect(parsed[0].quads == expected)
        #expect(parsed[1].quads == expected)

        let document = try Self.makePDF(pageCount: 1, width: 400, height: 300)
        try SkimImporter.validate([parsed[0]], for: document)
        AnnotationWriter.importSkim([parsed[0]], into: document)
        let savedData = try #require(document.dataRepresentation())
        let saved = try #require(PDFDocument(data: savedData))
        let page = try #require(saved.page(at: 0))
        let highlight = try #require(page.annotations.first { $0.type == "Highlight" })
        // PDF 锯齿顺序 [左上, 右上, 左下, 右下] 相对批注 bounds 原点保存。
        let stored = (highlight.quadrilateralPoints ?? []).map(\.pointValue)
        #expect(stored.count == 8)
        let expectedRelative: [NSPoint] = [
            NSPoint(x: 0, y: 70), NSPoint(x: 150, y: 70), NSPoint(x: 0, y: 50), NSPoint(x: 150, y: 50),
            NSPoint(x: 0, y: 20), NSPoint(x: 150, y: 20), NSPoint(x: 0, y: 0), NSPoint(x: 150, y: 0)
        ]
        #expect(stored == expectedRelative)

        let rendered = try Self.renderPixels(page, width: 400, height: 300)
        func yellowAt(x: Int, rawRow: Int) -> Bool {
            let i = rawRow * rendered.bytesPerRow + x * 4
            let r = Int(rendered.bytes[i]), g = Int(rendered.bytes[i + 1]), b = Int(rendered.bytes[i + 2])
            return r > 180 && g > 180 && b < 200
        }
        // 原始位图行自上而下；CG y=210 → raw row≈89，间隙 y=185 → 114，第二行 y=160 → 139。
        #expect(yellowAt(x: 100, rawRow: 300 - 1 - 210), "first line not highlighted")
        #expect(yellowAt(x: 100, rawRow: 300 - 1 - 160), "second line not highlighted")
        #expect(!yellowAt(x: 100, rawRow: 300 - 1 - 185), "gap between lines must remain unhighlighted")
        #expect(!yellowAt(x: 20, rawRow: 300 - 1 - 210), "outside highlight bounds must remain clean")
    }

    @Test @MainActor func reportsSkippedNotesAndPreservesGrayscaleAndGrayAlphaColors() throws {
        let notes: [[String: Any]] = [
            ["type": "/Square", "pageIndex": 0, "bounds": "{{10, 10}, {30, 30}}", "contents": "", "color": [0.25] as [Double]],
            ["type": "/Note", "pageIndex": 0, "bounds": "{{50, 50}, {20, 20}}", "contents": "灰红", "color": [0.5, 0.4] as [Double]],
            ["type": "/UnderlineText", "pageIndex": 0, "bounds": "{{10, 10}, {30, 30}}", "contents": "不支持"],
            ["type": "/Square", "pageIndex": "bad", "bounds": "{{10, 10}, {30, 30}}"]
        ]
        let data = try Self.realArchive(notes)
        let report = SkimImporter.report(from: data)
        #expect(report.totalNotes == 4)
        #expect(report.annotations.count == 2)
        #expect(report.skippedCount == 2)
        #expect(report.invalidCount == 1)
        #expect(report.unsupportedTypes == ["UnderlineText"])
        #expect(report.summary.contains("已导入 2 条") && report.summary.contains("跳过 2 条") && report.summary.contains("UnderlineText"))
        #expect(report.issues.count == 2)
        #expect(report.issues.contains { $0.type == "UnderlineText" && $0.reason.contains("不支持") })
        #expect(report.issues.contains { $0.reason.contains("几何") || $0.reason.contains("格式") })
        let model = SkimImportPreviewModel(report: report)
        #expect(model.selectedIDs.count == 2)
        #expect(model.availablePages == [0])
        model.selectedIDs.remove(report.annotations[1].id)
        #expect(model.selectedAnnotations.map(\.id) == [report.annotations[0].id])
        #expect(model.shortDescription(for: report.annotations[0]).contains("矩形"))
        let gray = try #require(report.annotations[0].color)
        #expect(abs(gray.whiteComponent - 0.25) < 0.02)
        #expect(abs(gray.alphaComponent - 1) < 0.02)
        let grayAlpha = try #require(report.annotations[1].color)
        #expect(abs(grayAlpha.whiteComponent - 0.5) < 0.02)
        #expect(abs(grayAlpha.alphaComponent - 0.4) < 0.03)
    }

    @Test func readsLegacyInlineIntegerArchiveAndPlistFallback() throws {
        let value: [String: Any] = ["type": "/Square", "pageIndex": 0, "bounds": "{{5, 5}, {30, 40}}"]
        let archive: [String: Any] = [
            "$archiver": "NSKeyedArchiver", "$version": 100_000,
            "$objects": ["$null", ["NS.keys": [], "NS.objects": []], value],
            "$top": ["root": 2]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: archive, format: .xml, options: 0)
        let parsed = SkimImporter.annotations(from: data)
        #expect(parsed.count == 1)
        #expect(parsed.first?.type == .square)
        #expect(parsed.first?.bounds == NSRect(x: 5, y: 5, width: 30, height: 40))

        let plain = try PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0)
        #expect(SkimImporter.annotations(from: plain).count == 1)
    }

    @Test func rejectsMismatchedPageAndSize() throws {
        let document = try Self.makePDF()
        let badPage = SkimAnnotation(pageIndex: 5, type: .note, bounds: NSRect(x: 0, y: 0, width: 20, height: 20), contents: "x")
        #expect(throws: SkimImportError.self) { try SkimImporter.validate([badPage], for: document) }
        let wrongSize = SkimAnnotation(pageIndex: 0, type: .square, bounds: NSRect(x: 0, y: 0, width: 1000, height: 1000), contents: "")
        #expect(throws: SkimImportError.self) { try SkimImporter.validate([wrongSize], for: document) }
        let invalid = SkimAnnotation(pageIndex: 0, type: .note, bounds: NSRect(x: CGFloat.nan, y: 0, width: 20, height: 20), contents: "x")
        #expect(throws: SkimImportError.self) { try SkimImporter.validate([invalid], for: document) }
    }

    private static func redPixelBounds(_ bytes: [UInt8], bytesPerRow: Int, size: Int) -> (minX: Int, maxX: Int, minY: Int, maxY: Int, count: Int) {
        var minX = size, maxX = -1, minY = size, maxY = -1, count = 0
        for y in 0..<size {
            for x in 0..<size {
                let i = y * bytesPerRow + x * 4
                let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
                if r > 150 && r > g + 40 && r > b + 40 {
                    count += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        return (minX, maxX, minY, maxY, count)
    }

    private static func assertOverlayMatchesPDFKit(page: PDFPage, item: SkimAnnotation, size: Int) throws {
        let cropBox = page.bounds(for: .cropBox)
        let box = PageGeometry.finiteSize(cropBox.size)
        let rotation = ((Int(page.rotation) % 360) + 360) % 360
        let displayedWidth = rotation % 180 == 0 ? box.width : box.height
        let displayedHeight = rotation % 180 == 0 ? box.height : box.width
        let scale = min((CGFloat(size) - 24) / displayedWidth, (CGFloat(size) - 24) / displayedHeight)
        let origin = CGPoint(
            x: (CGFloat(size) - displayedWidth * scale) / 2,
            y: (CGFloat(size) - displayedHeight * scale) / 2
        )
        let pdfContext = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        pdfContext.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        pdfContext.fill(CGRect(x: 0, y: 0, width: size, height: size))
        pdfContext.translateBy(x: origin.x, y: origin.y)
        pdfContext.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: pdfContext)
        let pdfRaw = try #require(pdfContext.data).assumingMemoryBound(to: UInt8.self)
        let expected = redPixelBounds(Array(UnsafeBufferPointer(start: pdfRaw, count: size * size * 4)), bytesPerRow: size * 4, size: size)

        let overlay = SkimOverlayNSView(page: page, annotations: [item])
        overlay.frame = NSRect(x: 0, y: 0, width: size, height: size)
        let overlayContext = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: overlayContext, flipped: false)
        overlay.draw(overlay.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let overlayRaw = try #require(overlayContext.data).assumingMemoryBound(to: UInt8.self)
        let actual = redPixelBounds(Array(UnsafeBufferPointer(start: overlayRaw, count: size * size * 4)), bytesPerRow: size * 4, size: size)
        #expect(expected.count > 20 && actual.count > 20, "expected=\(expected) actual=\(actual)")
        #expect(abs(actual.minX - expected.minX) <= 3 && abs(actual.maxX - expected.maxX) <= 3,
                "叠层预览水平位置与 PDFKit 不一致：overlay=\(actual) pdfkit=\(expected)")
        #expect(abs(actual.minY - expected.minY) <= 3 && abs(actual.maxY - expected.maxY) <= 3,
                "叠层预览垂直位置与 PDFKit 不一致：overlay=\(actual) pdfkit=\(expected)")
    }

    @Test @MainActor func previewModelStartsOnFirstAvailablePage() throws {
        let notes: [[String: Any]] = [
            ["type": "/Square", "pageIndex": 1, "bounds": "{{10, 10}, {30, 30}}", "contents": "第二页"],
            ["type": "/UnderlineText", "pageIndex": 2, "bounds": "{{10, 10}, {30, 30}}", "contents": "跳过"]
        ]
        let report = SkimImporter.report(from: try Self.realArchive(notes))
        let model = SkimImportPreviewModel(report: report)
        #expect(model.previewPageIndex == 1)
        #expect(model.availablePages == [1, 2])
        #expect(model.annotations(on: 1).count == 1)
        #expect(model.issues(on: 2).count == 1)
        model.selectedIDs.removeAll()
        #expect(model.selectedAnnotations.isEmpty)

        let laterNotes: [[String: Any]] = [
            ["type": "/Square", "pageIndex": 3, "bounds": "{{10, 10}, {30, 30}}", "contents": "第四页"]
        ]
        let laterModel = SkimImportPreviewModel(report: SkimImporter.report(from: try Self.realArchive(laterNotes)))
        #expect(laterModel.previewPageIndex == 3)
    }

    @Test func validateRejectsInvalidQuadsStrokesAndTinyBounds() throws {
        let document = try Self.makePDF()
        let tiny = SkimAnnotation(pageIndex: 0, type: .square, bounds: NSRect(x: 10, y: 10, width: 0.2, height: 0.2), contents: "tiny")
        let shortQuad = SkimAnnotation(pageIndex: 0, type: .highlight, bounds: NSRect(x: 10, y: 10, width: 40, height: 20), contents: "",
                                       quads: [[NSPoint(x: 10, y: 10), NSPoint(x: 20, y: 20)]])
        let nanQuad = SkimAnnotation(pageIndex: 0, type: .highlight, bounds: NSRect(x: 10, y: 10, width: 40, height: 20), contents: "",
                                     quads: [[NSPoint(x: CGFloat.nan, y: 10), .zero, .zero, .zero]])
        let shortStroke = SkimAnnotation(pageIndex: 0, type: .ink, bounds: NSRect(x: 10, y: 10, width: 40, height: 20), contents: "",
                                         strokes: [[NSPoint(x: 10, y: 10)]])
        for item in [tiny, shortQuad, nanQuad, shortStroke] {
            #expect(throws: SkimImportError.self) { try SkimImporter.validate([item], for: document) }
        }
        AnnotationWriter.importSkim([tiny, shortQuad, nanQuad, shortStroke], into: document)
        #expect(document.page(at: 0)?.annotations.filter { $0.type != "Popup" }.isEmpty == true)
    }

    @Test func reportSkipsNotesWithDegenerateBounds() throws {
        let notes: [[String: Any]] = [
            ["type": "/Square", "pageIndex": 0, "bounds": "{{10, 10}, {0.2, 0.2}}", "contents": "tiny"],
            ["type": "/Square", "pageIndex": 0, "bounds": "{{nan, 10}, {30, 30}}", "contents": "nan"],
            ["type": "/Square", "pageIndex": 0, "bounds": "{{10, 10}, {30, 30}}", "contents": "ok"]
        ]
        let report = SkimImporter.report(from: try Self.realArchive(notes))
        #expect(report.totalNotes == 3)
        #expect(report.annotations.count == 1)
        #expect(report.invalidCount == 2)
        #expect(report.issues.count == 2)
    }

    @Test func importSkimExpandsInkBoundsToCoverAllStrokePoints() throws {
        let notes: [[String: Any]] = [[
            "type": "/Ink", "pageIndex": 0, "bounds": "{{50, 60}, {100, 80}}",
            "contents": "手写", "color": [0.0, 0.0, 1.0, 1.0] as [Double],
            "pointLists": [[NSString(string: "{-10, 0}"), NSString(string: "{110, 90}")]]
        ]]
        let parsed = SkimImporter.annotations(from: try Self.realArchive(notes))
        let item = try #require(parsed.first)
        #expect(item.bounds == NSRect(x: 50, y: 60, width: 100, height: 80))
        let document = try Self.makePDF(pageCount: 1, width: 400, height: 300)
        try SkimImporter.validate(parsed, for: document)
        AnnotationWriter.importSkim(parsed, into: document)
        let data = try #require(document.dataRepresentation())
        let saved = try #require(PDFDocument(data: data))
        let page = try #require(saved.page(at: 0))
        let ink = try #require(page.annotations.first { $0.type == "Ink" })
        #expect(ink.bounds == NSRect(x: 40, y: 60, width: 120, height: 90))
        let rendered = try Self.renderPixels(page, width: 400, height: 300)
        func isBlue(x: Int, y: Int) -> Bool {
            let i = (300 - 1 - y) * rendered.bytesPerRow + x * 4
            return Int(rendered.bytes[i + 2]) > 150 && Int(rendered.bytes[i + 2]) > Int(rendered.bytes[i]) + 60
        }
        #expect((36...44).contains { x in (56...64).contains { y in isBlue(x: x, y: y) } }, "起点 (40,60) 未绘制")
        #expect((156...164).contains { x in (146...154).contains { y in isBlue(x: x, y: y) } }, "终点 (160,150) 未绘制")
    }

    @Test func overlayPreviewMatchesPDFKitOnRotatedAndCropBoxPages() throws {
        let rotatedItem = SkimAnnotation(pageIndex: 0, type: .square, bounds: NSRect(x: 50, y: 50, width: 40, height: 30), contents: "", color: .red)
        for rotation in [90, 180, 270] {
            let rotatedDoc = try Self.makePDF(pageCount: 1, width: 400, height: 300, rotations: [rotation])
            AnnotationWriter.importSkim([rotatedItem], into: rotatedDoc)
            let rotatedData = try #require(rotatedDoc.dataRepresentation())
            let rotatedReloaded = try #require(PDFDocument(data: rotatedData))
            let rotatedPage = try #require(rotatedReloaded.page(at: 0))
            try Self.assertOverlayMatchesPDFKit(page: rotatedPage, item: rotatedItem, size: 800)
        }

        let croppedDoc = try Self.makePDF(pageCount: 1, width: 400, height: 300)
        let croppedPage = try #require(croppedDoc.page(at: 0))
        croppedPage.setBounds(NSRect(x: 50, y: 40, width: 300, height: 200), for: .cropBox)
        let croppedItem = SkimAnnotation(pageIndex: 0, type: .square, bounds: NSRect(x: 100, y: 100, width: 40, height: 30), contents: "", color: .red)
        AnnotationWriter.importSkim([croppedItem], into: croppedDoc)
        let croppedData = try #require(croppedDoc.dataRepresentation())
        let croppedReloaded = try #require(PDFDocument(data: croppedData))
        let savedCroppedPage = try #require(croppedReloaded.page(at: 0))
        try Self.assertOverlayMatchesPDFKit(page: savedCroppedPage, item: croppedItem, size: 400)
    }

    @Test func skipsDegenerateGeometryAndCleansReplyChain() throws {
        let document = try Self.makePDF()
        let page = try #require(document.page(at: 0))
        AnnotationWriter.addNote(at: NSPoint(x: 10, y: 10), on: page)
        AnnotationWriter.addSquare(from: NSPoint(x: 100, y: 100), to: NSPoint(x: 100, y: 100), on: page)
        AnnotationWriter.addInk(points: [NSPoint(x: 1, y: 1)], on: page)
        #expect(page.annotations.filter { $0.type != "Popup" }.count == 1)
        let main = try #require(page.annotations.first { $0.type == "Text" })
        let reply = PDFAnnotation(bounds: NSRect(x: 20, y: 20, width: 20, height: 20), forType: .text, withProperties: nil)
        reply.contents = "回复"
        let irtKey = PDFAnnotationKey(rawValue: "IRT")
        let rtKey = PDFAnnotationKey(rawValue: "RT")
        reply.setValue(String(describing: main), forAnnotationKey: irtKey)
        reply.setValue("R", forAnnotationKey: rtKey)
        page.addAnnotation(reply)
        #expect(reply.value(forAnnotationKey: irtKey) != nil)
        #expect(reply.value(forAnnotationKey: rtKey) as? String == "R")

        AnnotationWriter.remove(main, from: page)
        #expect(page.annotations.filter { $0.type != "Popup" }.count == 1)
        #expect(page.annotations.first === reply)
        #expect(reply.value(forAnnotationKey: irtKey) == nil)
        // RT 是回复类型（R/Group），不指向被删批注，但必须随 IRT 一并清理。
        #expect(reply.value(forAnnotationKey: rtKey) == nil)
    }
}
