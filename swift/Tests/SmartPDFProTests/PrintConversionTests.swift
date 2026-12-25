import AppKit
import CoreGraphics
import Foundation
import PDFKit
import Testing
import WebKit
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
    private func writePDF(_ bitmaps: [PrintBitmapPage], to url: URL) throws {
        let writer = try PrintPDFWriter(url: url)
        for bitmap in bitmaps { try writer.append(bitmap) }
        try writer.finish()
    }

    @Test func streamingPagesKeepPageCountAndMediaBox() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SPWriter-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let bitmaps = [
            PrintBitmapPage(image: makeTestImage(width: 80, height: 60), boundsPt: CGRect(x: 0, y: 0, width: 400, height: 300)),
            PrintBitmapPage(image: makeTestImage(width: 40, height: 40), boundsPt: CGRect(x: 0, y: 0, width: 612, height: 792)),
        ]
        try writePDF(bitmaps, to: url)
        let document = try #require(PDFDocument(url: url))
        #expect(document.pageCount == 2)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 400, height: 300))
        #expect(document.page(at: 1)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 612, height: 792))
    }

    @Test func emptyAndInvalidInputsRejected() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SPWriterEmpty-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = makeTestImage(width: 8, height: 8)
        let writer = try PrintPDFWriter(url: url)
        #expect(throws: (any Error).self) {
            try writer.append(PrintBitmapPage(image: image, boundsPt: CGRect(x: 0, y: 0, width: 0, height: 10)))
        }
        #expect(throws: (any Error).self) {
            try writer.append(PrintBitmapPage(image: image, boundsPt: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 10)))
        }
        #expect(throws: (any Error).self) { try writer.finish() }
        writer.abort()

        let secondWriter = try PrintPDFWriter(url: url)
        try secondWriter.append(PrintBitmapPage(image: image, boundsPt: CGRect(x: 0, y: 0, width: 300, height: 400)))
        try secondWriter.finish()
        #expect(throws: (any Error).self) {
            try secondWriter.append(PrintBitmapPage(image: image, boundsPt: CGRect(x: 0, y: 0, width: 300, height: 400)))
        }
    }

    @Test func writeRoundTripsThroughTempStoreAndKeepsTopStripeAtTop() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintWriteTest-\(UUID().uuidString)", isDirectory: true)
        let store = PrintTemporaryStore(baseDirectory: base)
        defer { store.cleanup() }
        let url = try store.fileURL("print.pdf")
        try writePDF([
            PrintBitmapPage(image: makeTestImage(width: 80, height: 60, topStripeColor: (1, 0, 0)),
                            boundsPt: CGRect(x: 0, y: 0, width: 300, height: 400)),
        ], to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let reopened = try #require(PDFDocument(url: url))
        #expect(reopened.pageCount == 1)
        #expect(reopened.page(at: 0)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 300, height: 400))
        let data = try #require(reopened.dataRepresentation())
        let tiff = try #require(NSImage(data: data)?.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let bytes = try #require(rep.bitmapData)
        let topIndex = 0 * rep.pixelsWide * 4
        let bottomIndex = (rep.pixelsHigh - 1) * rep.pixelsWide * 4
        let top = (Int(bytes[topIndex]), Int(bytes[topIndex + 1]), Int(bytes[topIndex + 2]))
        let bottom = (Int(bytes[bottomIndex]), Int(bytes[bottomIndex + 1]), Int(bytes[bottomIndex + 2]))
        #expect(top.0 > 200 && top.1 < 80, "top=\(top)")
        #expect(bottom.0 < 100 && bottom.2 > 150, "bottom=\(bottom)")
        store.cleanup()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        store.cleanup()
    }

    /// 流式写出 70 页 1224×1584（约 1.36 亿像素，超过旧 120MP 累计上限）不降质、不中断。
    @Test func streamingWriterExceedsOldCumulativePixelLimitWithoutDegrading() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SPWriterLong-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try PrintPDFWriter(url: url)
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        for _ in 0..<70 {
            try autoreleasepool {
                try writer.append(PrintBitmapPage(
                    image: makeTestImage(width: 1224, height: 1584), boundsPt: bounds
                ))
            }
        }
        try writer.finish()
        #expect(writer.pageCount == 70)
        let document = try #require(PDFDocument(url: url))
        #expect(document.pageCount == 70)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox) == bounds)
        #expect(document.page(at: 69)?.bounds(for: .mediaBox) == bounds)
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

    private func renderPages(_ renderer: WebPrintRenderer, urls: [URL], resourceRoot: URL?) async throws -> [PrintBitmapPage] {
        var pages: [PrintBitmapPage] = []
        try await renderer.render(urls: urls, resourceRoot: resourceRoot) { pages.append($0) }
        return pages
    }

    /// 非 file URL 一律拒绝：离线阻断在入口即生效，不依赖 WebKit 渲染。
    @MainActor @Test func rejectsNonFileURLs() async throws {
        let renderer = WebPrintRenderer()
        do {
            try await renderer.render(urls: [URL(string: "https://example.com/chapter.html")!], resourceRoot: nil) { _ in }
            Issue.record("期望抛出 noPages")
        } catch WebPrintRendererError.noPages {
        } catch {
            Issue.record("意外错误：\(error)")
        }
    }

    /// 预检与正式渲染共用同一符号链接/授权根校验，避免预检通过而转换失败。
    @MainActor @Test func measureAndRenderRejectSymlinkEscapingResourceRoot() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintEscape-\(UUID().uuidString)", isDirectory: true)
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintOutside-\(UUID().uuidString)", isDirectory: true)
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
        let renderer = WebPrintRenderer()

        do {
            _ = try await renderer.measure(urls: [link], resourceRoot: dir)
            Issue.record("期望 measure 拒绝越界符号链接")
        } catch WebPrintRendererError.loadFailed(let reason) {
            #expect(reason.contains("不在允许的文档目录内"))
        } catch {
            Issue.record("意外错误：\(error)")
        }
        do {
            try await renderer.render(urls: [link], resourceRoot: dir) { _ in }
            Issue.record("期望 render 拒绝越界符号链接")
        } catch WebPrintRendererError.loadFailed(let reason) {
            #expect(reason.contains("不在允许的文档目录内"))
        } catch {
            Issue.record("意外错误：\(error)")
        }
    }

    @MainActor @Test func offlineRuleListCompilesOnceForConcurrentCallers() async {
        let lists = await withTaskGroup(of: WKContentRuleList?.self) { group in
            for _ in 0..<4 {
                group.addTask { await WebPrintRenderer.sharedOfflineRuleList() }
            }
            var result: [WKContentRuleList?] = []
            for await list in group { result.append(list) }
            return result
        }
        #expect(lists.count == 4)
        #expect(lists.allSatisfy { $0 != nil })
        #expect(Set(lists.compactMap { $0 }.map(ObjectIdentifier.init)).count == 1)
    }

    /// 取消回调为真时在触碰 WebView 前短路抛出 cancelled。
    @MainActor @Test func cancelledBeforeRenderShortCircuits() async throws {
        let html = FileManager.default.temporaryDirectory
            .appendingPathComponent("print-cancel-\(UUID().uuidString).html")
        try "<html><body></body></html>".write(to: html, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: html) }
        let renderer = WebPrintRenderer(isCancelled: { true })
        do {
            try await renderer.render(urls: [html], resourceRoot: nil) { _ in }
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
        let pages = try await renderPages(renderer, urls: [html], resourceRoot: dir)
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
        let pages = try await renderPages(renderer, urls: urls, resourceRoot: dir)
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
        let pages = try await renderPages(renderer, urls: [chapterURL], resourceRoot: out)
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
        let pages = try await renderPages(renderer, urls: [html], resourceRoot: dir)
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
        let pages = try await renderPages(renderer, urls: [html], resourceRoot: dir)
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

    /// 真实生产流式路径：4 章 × 16000px = 84 页 144 DPI 位图（约 1.57 亿像素，超过旧 120MP 累计上限），
    /// 每页仍按单页 144 DPI 预算输出，不发生历史页累计降质或中断。
    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func longBookStreamsBeyondOldCumulativePixelBudget() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPWebLongBook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocks = String(repeating: "<div style=\"height:400px\"></div>", count: 40)
        var urls: [URL] = []
        for name in ["ch1.html", "ch2.html", "ch3.html", "ch4.html"] {
            let url = dir.appendingPathComponent(name)
            try "<html><body style=\"margin:0\">\(blocks)</body></html>".write(to: url, atomically: true, encoding: .utf8)
            urls.append(url)
        }
        let pdfURL = dir.appendingPathComponent("book.pdf")
        let writer = try PrintPDFWriter(url: pdfURL)
        let renderer = WebPrintRenderer(options: .init(loadTimeout: 20, snapshotTimeout: 40))
        var totalPixels = 0
        var lastWidth = 0
        try await renderer.render(urls: urls, resourceRoot: dir) { page in
            try writer.append(page)
            totalPixels += page.image.width * page.image.height
            lastWidth = page.image.width
        }
        try writer.finish()
        #expect(writer.pageCount == 84)
        #expect(totalPixels > 120_000_000, "total=\(totalPixels)")
        #expect(lastWidth == 1224)
        let document = try #require(PDFDocument(url: pdfURL))
        #expect(document.pageCount == 84)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 612, height: 792))
    }

    /// 流式写出期间取消：在首份页面写出后立即生效，不会继续渲染后续页。
    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    @MainActor
    func cancelDuringStreamingStopsFurtherPages() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPWebCancelTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocks = String(repeating: "<div style=\"height:400px\"></div>", count: 10)
        let html = dir.appendingPathComponent("cancel.html")
        try "<html><body style=\"margin:0\">\(blocks)</body></html>".write(to: html, atomically: true, encoding: .utf8)
        var cancelled = false
        var delivered = 0
        let options = WebPrintRenderer.Options(
            pageWidthPt: 300, pageHeightPt: 350, scaleFactor: 1.0,
            loadTimeout: 20, snapshotTimeout: 40
        )
        let renderer = WebPrintRenderer(options: options, isCancelled: { cancelled })
        do {
            try await renderer.render(urls: [html], resourceRoot: dir) { _ in
                delivered += 1
                cancelled = true
            }
            Issue.record("期望抛出 cancelled")
        } catch WebPrintRendererError.cancelled {
        } catch {
            Issue.record("意外错误：\(error)")
        }
        #expect(delivered == 1, "delivered=\(delivered)")
    }
}

@Suite("Print preview window")
@MainActor
struct PrintPreviewTests {
    private static let webTestsEnabled = ProcessInfo.processInfo.environment["PRINT_WEB_TESTS"] == "1"

    private func makePDFDocument(fill: (CGFloat, CGFloat, CGFloat)) -> PDFDocument {
        let context = CGContext(
            data: nil, width: 60, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: fill.0, green: fill.1, blue: fill.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        let image = NSImage(cgImage: context.makeImage()!, size: NSSize(width: 300, height: 400))
        let document = PDFDocument()
        document.insert(PDFPage(image: image)!, at: 0)
        return document
    }

    @Test func visiblePreviewReplacesDocumentAndTitleForAnotherTab() throws {
        let service = PrintingService()
        defer { service.closePreview() }
        let first = makePDFDocument(fill: (1, 0, 0))
        let second = makePDFDocument(fill: (0, 0, 1))
        let firstTab = DocumentTab(url: URL(fileURLWithPath: "/tmp/A.pdf"), title: "文档 A", kind: .pdf, pdfDocument: first)
        let secondTab = DocumentTab(url: URL(fileURLWithPath: "/tmp/B.pdf"), title: "文档 B", kind: .pdf, pdfDocument: second)

        service.preview(tab: firstTab)
        let window = try #require(service.previewWindow)
        #expect(window.isVisible)
        #expect(window.title == "打印预览 — 文档 A")
        #expect(service.previewView?.document === first)

        service.preview(tab: secondTab)
        #expect(service.previewWindow === window)
        #expect(window.isVisible)
        #expect(window.title == "打印预览 — 文档 B")
        #expect(service.previewView?.document === second)
        #expect(service.previewView?.document !== first)
    }

    @Test func replacingStoreOwnedPreviewCleansPreviousTempFileButNotExternalURLs() throws {
        let service = PrintingService()
        defer { service.closePreview() }
        let externalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreviewExternal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: externalDir) }
        let externalURL = externalDir.appendingPathComponent("external.pdf")
        try Data("external".utf8).write(to: externalURL)
        let oldURL = try service.tempStore.fileURL("old.pdf")
        let newURL = try service.tempStore.fileURL("new.pdf")
        try Data("old".utf8).write(to: oldURL)
        try Data("new".utf8).write(to: newURL)
        let first = makePDFDocument(fill: (1, 0, 0))
        let second = makePDFDocument(fill: (0, 1, 0))

        service.showPreview(document: first, title: "外部路径", tempURL: externalURL)
        service.showPreview(document: first, title: "旧文档", tempURL: oldURL)
        #expect(FileManager.default.fileExists(atPath: externalURL.path), "store 外路径不应被删除")
        service.showPreview(document: second, title: "新文档", tempURL: newURL)
        #expect(service.previewTempURL == newURL)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(FileManager.default.fileExists(atPath: newURL.path))
        service.showPreview(document: first, title: "PDF 直读", tempURL: nil)
        #expect(service.previewTempURL == nil)
        #expect(!FileManager.default.fileExists(atPath: newURL.path))
        #expect(FileManager.default.fileExists(atPath: externalURL.path))
    }

    @Test func staleCloseNotificationDoesNotClearNewPreview() async throws {
        let service = PrintingService()
        defer { service.closePreview() }
        let first = makePDFDocument(fill: (1, 0, 0))
        let second = makePDFDocument(fill: (0, 0, 1))
        let firstTab = DocumentTab(url: URL(fileURLWithPath: "/tmp/A.pdf"), title: "文档 A", kind: .pdf, pdfDocument: first)
        let secondTab = DocumentTab(url: URL(fileURLWithPath: "/tmp/B.pdf"), title: "文档 B", kind: .pdf, pdfDocument: second)
        service.preview(tab: firstTab)
        let oldWindow = try #require(service.previewWindow)
        service.closePreview()
        service.preview(tab: secondTab)
        let newWindow = try #require(service.previewWindow)
        #expect(newWindow !== oldWindow)

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: oldWindow)
        await Task.yield()
        await Task.yield()
        #expect(service.previewWindow === newWindow)
        #expect(newWindow.title == "打印预览 — 文档 B")
        #expect(service.previewView?.document === second)
    }

    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func closingPreviewDuringWebConversionDoesNotClearRunningTask() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreviewConvert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let html = dir.appendingPathComponent("chapter.html")
        try "<html><body style=\"margin:0\"><div style=\"height:900px\"></div></body></html>"
            .write(to: html, atomically: true, encoding: .utf8)
        let tab = DocumentTab(url: html, title: "Web 书", kind: .unsupported)
        tab.printURLs = [html]
        tab.tempDirectory = dir
        let service = PrintingService()
        defer { service.closePreview() }

        service.preview(tab: tab, chapterURLs: [html])
        #expect(service.isBusy)
        service.closePreview()
        let deadline = Date().addingTimeInterval(30)
        while service.isBusy && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!service.isBusy)
        #expect(service.conversionStatus == nil)
        let window = try #require(service.previewWindow)
        #expect(window.isVisible)
        #expect(window.title == "打印预览 — Web 书")
        #expect(service.previewView?.document?.pageCount == 2)
        let tempURL = try #require(service.previewTempURL)
        #expect(FileManager.default.fileExists(atPath: tempURL.path))
    }

    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func newConversionDoesNotOverwriteOpenPreviewFile() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreviewNoOverwrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let html = dir.appendingPathComponent("chapter.html")
        try "<html><body style=\"margin:0\"><div style=\"height:900px\"></div></body></html>"
            .write(to: html, atomically: true, encoding: .utf8)
        let service = PrintingService()
        defer { service.closePreview() }
        let oldURL = try service.tempStore.fileURL("print.pdf")
        let oldDirectory = try #require(service.tempStore.directory)
        try Data("old-preview".utf8).write(to: oldURL)
        let oldDocument = makePDFDocument(fill: (1, 0, 0))
        service.showPreview(document: oldDocument, title: "旧预览", tempURL: oldURL)
        #expect(service.previewTempURL == oldURL)

        let tab = DocumentTab(url: html, title: "新书", kind: .unsupported)
        tab.printURLs = [html]
        tab.tempDirectory = dir
        service.preview(tab: tab, chapterURLs: [html])
        #expect(service.previewWindow == nil)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(service.tempStore.directory != oldDirectory)

        let deadline = Date().addingTimeInterval(30)
        while service.isBusy && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!service.isBusy)
        let newURL = try #require(service.previewTempURL)
        #expect(newURL != oldURL)
        #expect(FileManager.default.fileExists(atPath: newURL.path))
        #expect(service.previewWindow?.title == "打印预览 — 新书")
        #expect(service.previewView?.document?.pageCount == 2)
    }

    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func staleConversionCancellationDoesNotClearCurrentPreview() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreviewStale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let longHTML = dir.appendingPathComponent("long.html")
        let shortHTML = dir.appendingPathComponent("short.html")
        let blocks = String(repeating: "<div style=\"height:400px\"></div>", count: 40)
        try "<html><body style=\"margin:0\">\(blocks)</body></html>".write(to: longHTML, atomically: true, encoding: .utf8)
        try "<html><body style=\"margin:0\"><div style=\"height:700px\"></div></body></html>"
            .write(to: shortHTML, atomically: true, encoding: .utf8)
        let service = PrintingService()
        defer { service.closePreview() }
        let first = DocumentTab(url: longHTML, title: "长书", kind: .unsupported)
        first.printURLs = [longHTML]
        first.tempDirectory = dir
        let second = DocumentTab(url: shortHTML, title: "短章", kind: .unsupported)
        second.printURLs = [shortHTML]
        second.tempDirectory = dir

        service.beginWebConversion(tab: first, urls: [longHTML], showPrintPanel: false)
        service.beginWebConversion(tab: second, urls: [shortHTML], showPrintPanel: false)
        let deadline = Date().addingTimeInterval(30)
        while service.isBusy && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!service.isBusy)
        let window = try #require(service.previewWindow)
        #expect(window.isVisible)
        #expect(window.title == "打印预览 — 短章")
        #expect(service.previewView?.document?.pageCount == 1)
        let tempURL = try #require(service.previewTempURL)
        #expect(FileManager.default.fileExists(atPath: tempURL.path))
    }

    @Test func conversionFailureExposesErrorWithoutStuckProgress() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintFail-\(UUID().uuidString)", isDirectory: true)
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintFailOutside-\(UUID().uuidString)", isDirectory: true)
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
        let tab = DocumentTab(url: link, title: "越界链接", kind: .unsupported)
        tab.printURLs = [link]
        tab.tempDirectory = dir
        let service = PrintingService()
        defer { service.closePreview() }

        service.beginWebConversion(tab: tab, urls: [link], showPrintPanel: false)
        let deadline = Date().addingTimeInterval(10)
        while service.isBusy && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!service.isBusy)
        #expect(service.conversionError?.contains("不在允许的文档目录内") == true)
        #expect(service.conversionStatus == nil)
        #expect(service.conversionProgress == nil)
        #expect(!service.isConversionCancellable)
        #expect(service.previewWindow == nil)
        #expect(service.previewTempURL == nil)
        #expect(service.tempStore.directory == nil)
    }

    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func overlappingConversionsUseIsolatedTempDirectories() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPrintOverlap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let longHTML = dir.appendingPathComponent("long.html")
        let shortHTML = dir.appendingPathComponent("short.html")
        try "<html><body style=\"margin:0\">\(String(repeating: "<div style=\"height:400px\"></div>", count: 40))</body></html>"
            .write(to: longHTML, atomically: true, encoding: .utf8)
        try "<html><body style=\"margin:0\"><div style=\"height:700px\"></div></body></html>"
            .write(to: shortHTML, atomically: true, encoding: .utf8)
        let service = PrintingService()
        defer { service.closePreview() }
        let firstTab = DocumentTab(url: longHTML, title: "长书", kind: .unsupported)
        firstTab.printURLs = [longHTML]
        firstTab.tempDirectory = dir
        let secondTab = DocumentTab(url: shortHTML, title: "短章", kind: .unsupported)
        secondTab.printURLs = [shortHTML]
        secondTab.tempDirectory = dir

        service.beginWebConversion(tab: firstTab, urls: [longHTML], showPrintPanel: false)
        await Task.yield()
        let firstDir = try #require(service.tempStore.directory)
        service.beginWebConversion(tab: secondTab, urls: [shortHTML], showPrintPanel: false)
        await Task.yield()
        let secondDir = try #require(service.tempStore.directory)
        #expect(firstDir != secondDir)
        #expect(!FileManager.default.fileExists(atPath: firstDir.path))

        let deadline = Date().addingTimeInterval(30)
        while service.isBusy && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!service.isBusy)
        #expect(service.conversionError == nil)
        #expect(service.previewWindow?.title == "打印预览 — 短章")
        #expect(service.previewView?.document?.pageCount == 1)
        let tempURL = try #require(service.previewTempURL)
        #expect(tempURL.deletingLastPathComponent() == secondDir)
        #expect(FileManager.default.fileExists(atPath: tempURL.path))
    }

    @Test(.disabled(if: !Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func cancelConversionCleansCurrentTempWithoutLeavingPreview() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SPPreviewCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let html = dir.appendingPathComponent("long.html")
        let blocks = String(repeating: "<div style=\"height:400px\"></div>", count: 40)
        try "<html><body style=\"margin:0\">\(blocks)</body></html>".write(to: html, atomically: true, encoding: .utf8)
        let service = PrintingService()
        defer { service.closePreview() }
        let tab = DocumentTab(url: html, title: "长书", kind: .unsupported)
        tab.printURLs = [html]
        tab.tempDirectory = dir

        service.beginWebConversion(tab: tab, urls: [html], showPrintPanel: false)
        #expect(service.isBusy)
        service.cancelConversion()
        let deadline = Date().addingTimeInterval(30)
        while service.isBusy && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!service.isBusy)
        #expect(service.previewWindow == nil)
        #expect(service.previewTempURL == nil)
        #expect(service.conversionStatus == nil)
        #expect(service.tempStore.directory == nil)
    }
}
