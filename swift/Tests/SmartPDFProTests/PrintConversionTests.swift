import AppKit
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

// MARK: - 辅助

private func makeTestImage(width: Int, height: Int, topStripeColor: (CGFloat, CGFloat, CGFloat)? = nil) -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if let (r, g, b) = topStripeColor {
        // CGImage/CGContext 中 y=height 一侧是图像顶部；这里直接按像素写入顶部两条横带。
        context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        context.fill(CGRect(x: 0, y: CGFloat(height) - 2, width: CGFloat(width), height: 2))
    }
    return context.makeImage()!
}

// MARK: - 像素预算

@Suite("Print pixel budget")
struct PrintPixelBudgetTests {
    @Test func normalPageKeepsRequestedScale() {
        #expect(PrintPixelBudget.clampedScale(widthPt: 612, heightPt: 792) == 2.0)
        #expect(PrintPixelBudget.pixelSize(for: CGSize(width: 612, height: 792), scale: 2.0) == CGSize(width: 1224, height: 1584))
        #expect(PrintPixelBudget.fits(widthPt: 612, heightPt: 792, scale: 2.0))
    }

    @Test func oversizedSideIsClamped() {
        let scale = PrintPixelBudget.clampedScale(widthPt: 20000, heightPt: 100)
        #expect(scale > 0)
        #expect(scale < 2.0)
        let pixels = PrintPixelBudget.pixelSize(for: CGSize(width: 20000, height: 100), scale: scale)
        #expect(pixels.width <= CGFloat(PrintPixelBudget.defaultMaxSide))
        #expect(PrintPixelBudget.fits(widthPt: 20000, heightPt: 100, scale: scale))
    }

    @Test func totalPixelBudgetTriggersBinarySearch() {
        // 2000x2000pt @2x ≈ 1601.6 万像素，超出 1600 万预算，需要轻微降采样。
        #expect(!PrintPixelBudget.fits(widthPt: 2000, heightPt: 2000, scale: 2.0))
        let scale = PrintPixelBudget.clampedScale(widthPt: 2000, heightPt: 2000)
        #expect(scale < 2.0)
        #expect(scale > 1.9)
        #expect(PrintPixelBudget.fits(widthPt: 2000, heightPt: 2000, scale: scale))
    }

    @Test func veryLongPageIsClampedBySideBudget() {
        let scale = PrintPixelBudget.clampedScale(widthPt: 612, heightPt: 50000)
        #expect(scale > 0)
        let pixels = PrintPixelBudget.pixelSize(for: CGSize(width: 612, height: 50000), scale: scale)
        #expect(pixels.height <= CGFloat(PrintPixelBudget.defaultMaxSide))
        #expect(PrintPixelBudget.fits(widthPt: 612, heightPt: 50000, scale: scale))
    }

    @Test func invalidInputsFallBack() {
        #expect(PrintPixelBudget.clampedScale(widthPt: CGFloat.nan, heightPt: CGFloat.nan) == 2.0)
        #expect(PrintPixelBudget.clampedScale(widthPt: 612, heightPt: 792, requested: -1) == 2.0)
        #expect(PrintPixelBudget.clampedScale(widthPt: 612, heightPt: 792, requested: CGFloat.nan) == 2.0)
        #expect(PrintPixelBudget.clampedScale(widthPt: -612, heightPt: -792) == 2.0)
        #expect(PrintPixelBudget.pixelSize(for: CGSize(width: CGFloat.nan, height: -5), scale: 2.0) == CGSize(width: 1224, height: 1584))
        #expect(PrintPixelBudget.fits(widthPt: CGFloat.nan, heightPt: CGFloat.nan, scale: 2.0))
    }
}

// MARK: - 分页

@Suite("Print pagination")
struct PrintPaginationTests {
    @Test func sliceHeights() {
        #expect(PrintPagination.sliceHeights(totalHeight: 2000, pageHeight: 792) == [792, 792, 416])
        #expect(PrintPagination.sliceHeights(totalHeight: 792, pageHeight: 792) == [792])
        #expect(PrintPagination.sliceHeights(totalHeight: 0, pageHeight: 792) == [])
        #expect(PrintPagination.sliceHeights(totalHeight: .nan, pageHeight: 792) == [])
        #expect(PrintPagination.sliceHeights(totalHeight: 100, pageHeight: 0) == [100])
    }

    @Test func pageRectsCoverContentExactly() {
        let rects = PrintPagination.pageRects(contentSize: CGSize(width: 612, height: 2000), pageWidth: 612, pageHeight: 792)
        #expect(rects.count == 3)
        #expect(rects[0].height == 792)
        #expect(rects[1].origin.y == 792)
        #expect(rects[2].height == 416)
        #expect(rects.reduce(0) { $0 + $1.height } == 2000)
    }
}

// MARK: - 取消/进度状态机

@Suite("Print conversion state machine")
struct PrintConversionStateTests {
    @Test func idleToFinished() {
        var state = PrintConversionState()
        #expect(state.phase == .idle)
        #expect(!state.isBusy)
        #expect(!state.isCancellable)
        state.beginPreparing()
        #expect(state.phase == .preparing)
        #expect(state.progress == 0)
        #expect(state.isCancellable)
        state.beginConverting(totalPages: 3)
        #expect(state.phase == .converting)
        state.setCompleted(1)
        #expect(state.progress == 1.0 / 3.0)
        state.advance()
        #expect(state.completedPages == 2)
        state.setCompleted(3)
        state.finish()
        #expect(state.phase == .finished)
        #expect(!state.isBusy)
        #expect(!state.isCancellable)
        #expect(state.progress == nil)
    }

    @Test func cancelOnlyWhileBusy() {
        var state = PrintConversionState()
        state.cancel()
        #expect(state.phase == .idle)
        state.beginPreparing()
        state.cancel()
        #expect(state.phase == .cancelled)
        #expect(!state.isCancellable)
        state.beginConverting(totalPages: 2)
        #expect(state.phase == .cancelled)
        state.cancel()
        #expect(state.phase == .cancelled)
    }

    @Test func failRecordsReasonOnce() {
        var state = PrintConversionState()
        state.beginPreparing()
        state.fail("boom")
        #expect(state.phase == .failed)
        #expect(state.failureReason == "boom")
        state.fail("later")
        #expect(state.failureReason == "boom")
    }

    @Test func transitionsIgnoreWrongPhases() {
        var state = PrintConversionState()
        state.beginPreparing()
        state.beginConverting(totalPages: 0)
        state.finish()
        state.beginPreparing()
        #expect(state.phase == .finished)
        state.beginConverting(totalPages: 5)
        #expect(state.phase == .finished)
    }

    @Test func completedClampedAndProgressCapped() {
        var state = PrintConversionState()
        state.beginPreparing()
        state.beginConverting(totalPages: 4)
        state.setCompleted(-3)
        #expect(state.completedPages == 0)
        let before = state.completedPages
        state.advance(by: -5)
        #expect(state.completedPages == before)
        state.setCompleted(10)
        #expect(state.progress == 1.0)
    }
}

// MARK: - 位图转 PDF

@Suite("Print PDF writer")
struct PrintPDFWriterTests {
    @Test func documentKeepsPageCountAndMediaBox() throws {
        let bitmaps = [
            PrintBitmapPage(image: makeTestImage(width: 80, height: 60), boundsPt: CGRect(x: 0, y: 0, width: 400, height: 300)),
            PrintBitmapPage(image: makeTestImage(width: 40, height: 40), boundsPt: CGRect(x: 0, y: 0, width: 612, height: 792)),
        ]
        let document = try #require(PrintPDFWriter.document(bitmaps: bitmaps))
        #expect(document.pageCount == 2)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 400, height: 300))
        #expect(document.page(at: 1)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 612, height: 792))
    }

    @Test func emptyAndInvalidInputsRejected() throws {
        #expect(PrintPDFWriter.document(bitmaps: []) == nil)
        let image = makeTestImage(width: 8, height: 8)
        #expect(PrintPDFWriter.page(for: PrintBitmapPage(image: image, boundsPt: CGRect(x: 0, y: 0, width: 0, height: 10))) == nil)
        #expect(PrintPDFWriter.page(for: PrintBitmapPage(image: image, boundsPt: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 10))) == nil)
    }

    @Test func writeRoundTripsThroughTempStore() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintWriteTest-\(UUID().uuidString)", isDirectory: true)
        let store = PrintTemporaryStore(baseDirectory: base)
        defer { store.cleanup() }
        let document = try #require(PrintPDFWriter.document(bitmaps: [
            PrintBitmapPage(image: makeTestImage(width: 8, height: 8), boundsPt: CGRect(x: 0, y: 0, width: 300, height: 400)),
        ]))
        let url = try store.fileURL("print.pdf")
        try PrintPDFWriter.write(document, to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let reopened = try #require(PDFDocument(url: url))
        #expect(reopened.pageCount == 1)
        #expect(reopened.page(at: 0)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 300, height: 400))
        store.cleanup()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        store.cleanup()
    }
}

// MARK: - 临时目录

@Suite("Print temporary store")
struct PrintTemporaryStoreTests {
    @Test func makeDirectoryReuseAndIdempotentCleanup() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPTempStoreTest-\(UUID().uuidString)", isDirectory: true)
        let store = PrintTemporaryStore(baseDirectory: base)
        let first = try store.makeDirectory()
        #expect(FileManager.default.fileExists(atPath: first.path))
        let second = try store.makeDirectory()
        #expect(first == second)
        let fileURL = try store.fileURL("print.pdf")
        #expect(fileURL.deletingLastPathComponent() == first)
        store.cleanup()
        #expect(!FileManager.default.fileExists(atPath: first.path))
        store.cleanup()
        let third = try store.makeDirectory()
        #expect(third != first)
        store.cleanup()
    }
}

// MARK: - Web 转换（WebKit 实测需 PRINT_WEB_TESTS=1；无窗口环境下可能不可用）

@Suite("Print web rendering")
struct WebPrintRendererTests {
    private static let webTestsEnabled = ProcessInfo.processInfo.environment["PRINT_WEB_TESTS"] == "1"

    /// 非 file URL 一律拒绝：离线阻断在入口即生效，不依赖 WebKit 渲染。
    @MainActor @Test func rejectsNonFileURLs() async throws {
        let renderer = WebPrintRenderer()
        do {
            _ = try await renderer.render(urls: [URL(string: "https://example.com/chapter.html")!], resourceRoot: nil)
            Issue.record("期望抛出 noPages")
        } catch WebPrintRendererError.noPages {
        } catch {
            Issue.record("意外错误：\(error)")
        }
    }

    /// 取消回调为真时在触碰 WebView 前短路抛出 cancelled。
    @MainActor @Test func cancelledBeforeRenderShortCircuits() async throws {
        let html = FileManager.default.temporaryDirectory
            .appendingPathComponent("print-cancel-\(UUID().uuidString).html")
        try "<html><body></body></html>".write(to: html, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: html) }
        let renderer = WebPrintRenderer(isCancelled: { true })
        do {
            _ = try await renderer.render(urls: [html], resourceRoot: nil)
            Issue.record("期望抛出 cancelled")
        } catch WebPrintRendererError.cancelled {
        } catch {
            Issue.record("意外错误：\(error)")
        }
    }

    /// 本地 HTML 真实渲染：验证分页数量、页宽与像素/pt 对应关系。
    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func rendersLocalHTMLIntoSlicedPages() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPWebRenderTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let block = String(repeating: "<p style=\"margin:0;height:300px;background:#eeeeee\"></p>", count: 12)
        let html = dir.appendingPathComponent("chapter.html")
        try "<html><body style=\"margin:0\">\(block)</body></html>".write(to: html, atomically: true, encoding: .utf8)
        let renderer = WebPrintRenderer(
            options: .init(pageWidthPt: 300, pageHeightPt: 400, scaleFactor: 1.0, loadTimeout: 20, snapshotTimeout: 40)
        )
        let pages = try await renderer.render(urls: [html], resourceRoot: dir)
        #expect(pages.count >= 2)
        for page in pages {
            #expect(page.boundsPt.width == 300)
            #expect(page.boundsPt.height > 0)
            #expect(Double(page.image.width) == Double(page.boundsPt.width))
        }
        #expect(pages.reduce(0) { $0 + $1.boundsPt.height } > 400)
    }

    /// 多章节：两个 HTML 文件各产生页面。
    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func rendersMultipleChapters() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPWebMultiTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for name in ["c1.html", "c2.html"] {
            let url = dir.appendingPathComponent(name)
            try "<html><body style=\"margin:0\"><p style=\"margin:0;height:500px\"></p></body></html>"
                .write(to: url, atomically: true, encoding: .utf8)
            urls.append(url)
        }
        let renderer = WebPrintRenderer(
            options: .init(pageWidthPt: 300, pageHeightPt: 400, scaleFactor: 1.0, loadTimeout: 20, snapshotTimeout: 40)
        )
        let pages = try await renderer.render(urls: urls, resourceRoot: dir)
        #expect(pages.count >= 2)
    }

    /// samples/demo.epub 解包后的章节 URL 实测；缺文件时静默跳过。
    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func rendersDemoEPUBChapter() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let epub = repoRoot.appendingPathComponent("samples/demo.epub")
        guard FileManager.default.fileExists(atPath: epub.path) else { return }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPDemoEPUBTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-oq", epub.path, "-d", out.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { return }
        guard let enumerator = FileManager.default.enumerator(at: out, includingPropertiesForKeys: nil) else { return }
        var chapter: URL?
        for case let file as URL in enumerator {
            let ext = file.pathExtension.lowercased()
            if ext == "html" || ext == "xhtml" {
                chapter = file
                break
            }
        }
        guard let chapterURL = chapter else { return }
        let renderer = WebPrintRenderer(options: .init(loadTimeout: 20, snapshotTimeout: 40))
        let pages = try await renderer.render(urls: [chapterURL], resourceRoot: out)
        #expect(!pages.isEmpty)
        #expect(pages[0].boundsPt.width > 0)
    }


    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func rendersLongChapterAtPerPageResolution() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPWebLongTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 40 段 × 400px = 16000px，约 20.2 个 Letter 页高。旧实现整章压成一张快照，
        // 会被 8192px 单边预算压到约 0.5px/pt；按页预算后每页应保持 2x（144 DPI）。
        let blocks = String(repeating: "<div style=\"height:400px\"></div>", count: 40)
        let html = dir.appendingPathComponent("long.html")
        try "<html><body style=\"margin:0\">\(blocks)</body></html>".write(to: html, atomically: true, encoding: .utf8)
        let renderer = WebPrintRenderer(options: .init(loadTimeout: 20, snapshotTimeout: 40))
        let pages = try await renderer.render(urls: [html], resourceRoot: dir)
        let expectedCount = PrintPagination.sliceHeights(totalHeight: 16000, pageHeight: 792).count
        #expect(pages.count == expectedCount)
        #expect(pages.count == 21)
        #expect(pages.reduce(0) { $0 + $1.boundsPt.height } == 16000)
        for page in pages {
            #expect(page.boundsPt.width == 612)
            #expect(page.boundsPt.height > 0 && page.boundsPt.height <= 792)
            // 清晰度按页计算：即使整章 21 页，每页仍以 2px/pt 输出，而不是整章降采样。
            #expect(page.image.width == 1224, "page pixel width \(page.image.width)")
            #expect(page.image.height == Int((page.boundsPt.height * 2).rounded(.up)))
        }
    }

    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func tilesPreserveTopToBottomOrderAndColors() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPWebOrderTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let html = dir.appendingPathComponent("bands.html")
        try """
        <html><body style="margin:0">
        <div style="height:350px;background:#ff0000"></div>
        <div style="height:350px;background:#00ff00"></div>
        <div style="height:350px;background:#0000ff"></div>
        <div style="height:350px;background:#ffff00"></div>
        </body></html>
        """.write(to: html, atomically: true, encoding: .utf8)
        let renderer = WebPrintRenderer(options: .init(pageWidthPt: 300, pageHeightPt: 350, scaleFactor: 1.0, loadTimeout: 20, snapshotTimeout: 40))
        let pages = try await renderer.render(urls: [html], resourceRoot: dir)
        #expect(pages.count == 4)
        func centerRGB(_ image: CGImage) throws -> (r: Int, g: Int, b: Int) {
            let raw = try #require(image.dataProvider?.data) as Data
            let x = image.width / 2, y = image.height / 2
            let i = y * image.bytesPerRow + x * 4
            return (Int(raw[i]), Int(raw[i + 1]), Int(raw[i + 2]))
        }
        let colors = try pages.map { try centerRGB($0.image) }
        // 第一页对应 HTML 顶部红带，其后依次绿、蓝、黄；顺序颠倒会在导出 PDF 中错页。
        #expect(colors[0].r > 200 && colors[0].g < 80 && colors[0].b < 80, "\(colors[0])")
        #expect(colors[1].g > 200 && colors[1].r < 80 && colors[1].b < 80, "\(colors[1])")
        #expect(colors[2].b > 200 && colors[2].r < 80 && colors[2].g < 80, "\(colors[2])")
        #expect(colors[3].r > 200 && colors[3].g > 200 && colors[3].b < 80, "\(colors[3])")
    }
}
