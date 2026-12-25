import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import SmartPDFPro

@Suite("非 PDF 打印预检")
struct PrintPreflightTests {
    private static let webTestsEnabled = ProcessInfo.processInfo.environment["PRINT_WEB_TESTS"] == "1"

    private func htmlFiles() throws -> (URL, URL, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintPreflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let first = dir.appendingPathComponent("ch1.html")
        let second = dir.appendingPathComponent("ch2.html")
        // 每个块 300px(pt) 高：ch1 1800pt 切 3 页(792,792,216)；ch2 700pt 切 1 页。
        let blocks = String(repeating: "<div style=\"height:300px\"></div>", count: 6)
        try "<html><body style=\"margin:0\">\(blocks)</body></html>".write(to: first, atomically: true, encoding: .utf8)
        try "<html><body style=\"margin:0\"><div style=\"height:700px\"></div></body></html>".write(to: second, atomically: true, encoding: .utf8)
        return (dir, first, second)
    }

    @Test(.disabled(if: !webTestsEnabled, "需要 PRINT_WEB_TESTS=1（真实 WebKit 预训练）"))
    @MainActor
    func measuresPageCountsResolutionAndChapterSelection() async throws {
        let (dir, first, second) = try htmlFiles()
        defer { try? FileManager.default.removeItem(at: dir) }
        let renderer = WebPrintRenderer(options: .init(loadTimeout: 20, snapshotTimeout: 40))
        let measurements = try await renderer.measure(urls: [first, second], resourceRoot: dir)
        #expect(measurements.count == 2)
        #expect(measurements[0].url == first && measurements[0].pageCount == 3)
        #expect(measurements[1].url == second && measurements[1].pageCount == 1)
        #expect(measurements[0].scale == 2.0 && measurements[0].dpi == 144)
        #expect(measurements[0].pixelWidth == 1224 && measurements[0].pixelHeight == 1584)
        // 真实逐页高度：前两页整页 792pt→1584px，末页仅 216pt→432px；不得把末页也标成 1584px。
        #expect(measurements[0].pagePixelHeights == [1584, 1584, 432], "heights=\(measurements[0].pagePixelHeights)")
        // 短章内容 700pt 小于视口页高 792pt：scrollHeight 取视口高度，单页按整页 792pt 输出。
        #expect(measurements[1].pagePixelHeights == [1584], "heights=\(measurements[1].pagePixelHeights)")
        #expect(measurements[0].pixelSpecSummary.contains("1224×[1584/1584/432]"), "summary=\(measurements[0].pixelSpecSummary)")
        #expect(measurements[1].pixelSpecSummary.contains("每页 1224×1584"), "summary=\(measurements[1].pixelSpecSummary)")
        #expect(measurements[0].title == "ch1" && measurements[1].title == "ch2")
        // 每章真实首屏缩略图：PNG 可解码为足够清晰的位图，宽高比接近 Letter 首页。
        let firstPNG = try #require(measurements[0].thumbnailPNG)
        let firstBitmap = try #require(NSBitmapImageRep(data: firstPNG))
        let thumbWidth = firstBitmap.pixelsWide
        let thumbHeight = firstBitmap.pixelsHigh
        #expect(thumbWidth >= 200 && thumbHeight >= 260, "thumbnail=\(thumbWidth)x\(thumbHeight)")
        let thumbAspect = Double(thumbWidth) / Double(thumbHeight)
        #expect(abs(thumbAspect - 612.0 / 792.0) < 0.06, "thumbnail aspect=\(thumbAspect)")
        #expect(measurements[1].thumbnailPNG != nil)

        let model = PrintPreflightModel()
        model.thumbnails = Dictionary(uniqueKeysWithValues: measurements.compactMap { item in
            item.thumbnailPNG.flatMap { NSImage(data: $0) }.map { (item.url, $0) }
        })
        model.previewURL = first
        model.measurements = measurements
        model.selectedURLs = [second]
        #expect(model.thumbnail(for: first) != nil && model.thumbnail(for: second) != nil)
        #expect(model.selectedMeasurements.map(\.url) == [second])
        #expect(model.selectedPageCount == 1)
        #expect(model.totalPageCount == 4)
        #expect(model.previewTitle(for: first, tab: DocumentTab(url: first, kind: .unsupported)) == "ch1")

        // 缩略图缺失/解码失败：明确记录失败 URL，不再永久停留在“正在生成”，且不误将可用缩略图标为失败。
        let broken = PrintChapterMeasurement(
            url: first, contentHeightPt: 1800, pageCount: 3, scale: 2, pixelWidth: 1224, pixelHeight: 1584,
            pagePixelHeights: [1584, 1584, 432], thumbnailPNG: Data([0x00, 0x01, 0x02])
        )
        model.applyMeasurements([broken, measurements[1]])
        #expect(model.thumbnailFailedURLs == [first])
        #expect(model.thumbnail(for: first) == nil && model.thumbnail(for: second) != nil)
        #expect(model.previewURL == first && model.selectedURLs.count == 2)
        #expect(model.selectedPageCount == 4 && model.totalPageCount == 4)
        model.selectedURLs = Set(measurements.map(\.url))
        #expect(model.selectedPageCount == 4)
    }

    @MainActor @Test func remeasurePreservesChapterSelectionAndPreviewURL() throws {
        let first = URL(fileURLWithPath: "/tmp/remeasure-ch1.html")
        let second = URL(fileURLWithPath: "/tmp/remeasure-ch2.html")
        let context = CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let png = try #require(
            NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])
        )
        func measurement(_ url: URL) -> PrintChapterMeasurement {
            PrintChapterMeasurement(
                url: url, contentHeightPt: 792, pageCount: 1, scale: 2,
                pixelWidth: 1224, pixelHeight: 1584, pagePixelHeights: [1584], thumbnailPNG: png
            )
        }
        let model = PrintPreflightModel()
        model.applyMeasurements([measurement(first), measurement(second)])
        #expect(model.selectedURLs == [first, second])
        #expect(model.previewURL == first)
        #expect(model.thumbnailFailedURLs.isEmpty)

        // 重试预览：用户已勾选的章节与正在查看的章节不应被重置。
        model.selectedURLs = [second]
        model.previewURL = second
        model.applyMeasurements([measurement(second), measurement(first)])
        #expect(model.selectedURLs == [second])
        #expect(model.previewURL == second)
        #expect(model.thumbnail(for: first) != nil && model.thumbnail(for: second) != nil)

        // 用户主动清空勾选后重试仍保持清空。
        model.selectedURLs = []
        model.applyMeasurements([measurement(first), measurement(second)])
        #expect(model.selectedMeasurements.isEmpty)

        // 重复 URL 不应导致 Dictionary(uniqueKeysWithValues:) 崩溃。
        model.applyMeasurements([measurement(first), measurement(first)])
        #expect(model.measurements.count == 2)
        #expect(model.thumbnail(for: first) != nil)
    }

    @MainActor @Test func measureRejectsSymlinkEscapingResourceRoot() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreflightEscape-\(UUID().uuidString)", isDirectory: true)
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreflightOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: outsideDir)
        }
        let outsideHTML = outsideDir.appendingPathComponent("outside.html")
        try "<html><body>outside</body></html>".write(to: outsideHTML, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("link.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideHTML)
        let tab = DocumentTab(url: link, kind: .unsupported)
        tab.printURLs = [link]
        tab.tempDirectory = dir
        let model = PrintPreflightModel()
        await model.measure(tab: tab)
        #expect(model.errorMessage?.contains("不在允许的文档目录内") == true)
        #expect(model.measurements.isEmpty)
        #expect(!model.isMeasuring)
    }
}
