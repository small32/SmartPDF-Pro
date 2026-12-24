import AppKit
import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("后台正文主阅读路径")
@MainActor
struct BackgroundReaderTests {
    private func letterPages(_ count: Int) -> [(bounds: CGSize, rotation: Int)] {
        Array(repeating: (CGSize(width: 612, height: 792), 0), count: count)
    }

    private func makePDFDocument(pageCount: Int, width: CGFloat = 612, height: CGFloat = 792) throws -> (PDFDocument, Data) {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: 0.2, green: 0.7, blue: 0.3, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let bytes = data as Data
        return (try #require(PDFDocument(data: bytes)), bytes)
    }

    @Test func continuousFitWidthLayoutStacksPagesAndSingleShowsOnlyCurrent() {
        let pages = [(bounds: CGSize(width: 612, height: 792), rotation: 0), (bounds: CGSize(width: 612, height: 792), rotation: 90)]
        let viewport = CGSize(width: 800, height: 1000)
        let continuous = PDFReaderLayoutEngine.makeLayout(
            pages: pages, viewMode: .continuous, zoomMode: .fitWidth, customScale: 1, currentPage: 0, viewport: viewport
        )
        #expect(continuous.frames.count == 2)
        let first = continuous.frames[0]
        let second = continuous.frames[1]
        #expect(first.index == 0 && second.index == 1)
        #expect(first.frame.minX == 24 && second.frame.minX == 24)
        #expect(first.frame.width == 752 && second.frame.width == 752)
        #expect(abs(first.displayScale - 752.0 / 612.0) < 0.0001)
        // 第二页旋转 90° 后显示尺寸为 792×612，适配统一宽度后高度为 752×612/792≈581。
        #expect(abs(second.rotatedSize.width - 792) < 0.001 && abs(second.rotatedSize.height - 612) < 0.001)
        #expect(abs(second.frame.height - (752 * 612 / 792).rounded()) <= 1)
        #expect(second.frame.minY == first.frame.maxY + PDFReaderLayoutEngine.pageSpacing)
        #expect(continuous.documentSize.height == second.frame.maxY + PDFReaderLayoutEngine.verticalMargin)

        // 视口中心映射：中部→第一页；滚到第二页范围→第二页；间距取更近者。
        #expect(continuous.pageIndex(atContentY: 500, viewportHeight: 1000) == 0)
        #expect(continuous.pageIndex(atContentY: second.frame.midY, viewportHeight: 1000) == 1)

        let single = PDFReaderLayoutEngine.makeLayout(
            pages: pages, viewMode: .single, zoomMode: .actualSize, customScale: 1, currentPage: 1, viewport: viewport
        )
        #expect(single.frames.count == 1)
        #expect(single.frames[0].index == 1)
        #expect(single.frames[0].displayScale == 1)
        #expect(single.frames[0].frame.width == 792 && single.frames[0].frame.height == 612)
        #expect(single.frames[0].frame.minY == PDFReaderLayoutEngine.verticalMargin)

        let zoomed = PDFReaderLayoutEngine.makeLayout(
            pages: pages, viewMode: .single, zoomMode: .custom, customScale: 1.5, currentPage: 0, viewport: viewport
        )
        #expect(zoomed.frames[0].frame.width == 918 && zoomed.frames[0].frame.height == 1188)
        #expect(zoomed.documentSize.width == 918 + PDFReaderLayoutEngine.horizontalMargin * 2)
    }

    @Test func renderTierIsQuantizedAndClamped() {
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 1, backingScale: 2) == 2.0)
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 0.5, backingScale: 1) == 0.5)
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 0.55, backingScale: 1) == 0.75)
        // 2x Retina 下 200% 缩放需要 4px/pt；更高倍率以 4px/pt 为渲染上限。
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 2, backingScale: 2) == 4.0)
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 3, backingScale: 2) == 4.0)
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 3, backingScale: 1) == 3.0)
        #expect(PDFReaderRequestPlanner.renderTier(displayScale: 0.01, backingScale: 1) == 0.25)
    }

    @Test func plannerPrefetchesVisibleAndAdjacentPagesByPriority() {
        let layout = PDFReaderLayoutEngine.makeLayout(
            pages: letterPages(500), viewMode: .continuous, zoomMode: .actualSize, customScale: 1,
            currentPage: 5, viewport: CGSize(width: 800, height: 1000)
        )
        #expect(layout.frames.count == 500)
        let visible = CGRect(x: 0, y: layout.frames[5].frame.minY, width: 800, height: 1000)
        let requests = PDFReaderRequestPlanner.plan(layout: layout, visibleRect: visible, centerPage: 5, backingScale: 2)
        // 可见页 5、部分可见页 6，加上下各一页预取 → 4、5、6、7；绝不为全部 500 页入队。
        #expect(requests.map(\.pageIndex) == [5, 4, 6, 7])
        #expect(requests.map(\.priority) == [100, 90, 90, 80])
        #expect(requests[0].maxPixelSize == CGSize(width: 1224, height: 1584))
        #expect(requests[0].pdfBounds == CGSize(width: 612, height: 792))
        #expect(requests[0].rotation == 0)

        let single = PDFReaderLayoutEngine.makeLayout(
            pages: letterPages(10), viewMode: .single, zoomMode: .actualSize, customScale: 1,
            currentPage: 5, viewport: CGSize(width: 800, height: 1000)
        )
        let singleRequests = PDFReaderRequestPlanner.plan(
            layout: single, visibleRect: CGRect(x: 0, y: 0, width: 800, height: 1000), centerPage: 5, backingScale: 1
        )
        #expect(singleRequests.map(\.pageIndex) == [5])
        #expect(singleRequests[0].maxPixelSize == CGSize(width: 612, height: 792))
    }

    @Test func mainReaderUsesBackgroundContentLayerLRUAndScrollUpdatesCurrentPage() async throws {
        let (document, data) = try makePDFDocument(pageCount: 12)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-int-\(UUID().uuidString).pdf")
        let tab = DocumentTab(url: url, kind: .pdf, pdfDocument: document, sourceData: data)
        let view = BackgroundPDFReaderNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 1000))
        let coordinator = BackgroundPDFReaderView.Coordinator(tab: tab)
        coordinator.attach(to: view)
        defer { coordinator.detach() }
        view.layoutSubtreeIfNeeded()
        coordinator.viewDidResize()

        let viewport = view.scrollView.contentSize
        #expect(viewport.width > 1 && viewport.height > 1)
        let layout = PDFReaderLayoutEngine.makeLayout(
            pages: Array(repeating: (document.page(at: 0)!.bounds(for: .cropBox).size, 0), count: 12),
            viewMode: .continuous, zoomMode: .fitWidth, customScale: 1, currentPage: 0, viewport: viewport
        )
        let requests = PDFReaderRequestPlanner.plan(
            layout: layout, visibleRect: view.documentView.visibleRect, centerPage: 0, backingScale: view.backingScale
        )
        #expect(requests.first?.pageIndex == 0)
        #expect(requests.first?.priority == 100)
        let firstRequest = try #require(requests.first)
        let key = BackgroundPageStore.cacheKey(
            layer: .document, documentID: tab.id, pageIndex: firstRequest.pageIndex,
            pageBounds: firstRequest.pdfBounds, rotation: firstRequest.rotation, size: firstRequest.maxPixelSize
        )

        // 等待每文档后台 worker 完成真实 CGPDFDocument 光栅化并写入正文层 LRU。
        let deadline = Date().addingTimeInterval(30)
        var cached = RenderCache.shared.image(layer: .document, key: key)
        while cached == nil && Date() < deadline {
            // 后台 worker 完成后经 DispatchQueue.main.async 发布到 LRU；主线程必须让出运行循环。
            try await Task.sleep(nanoseconds: 25_000_000)
            cached = RenderCache.shared.image(layer: .document, key: key)
        }
        let image = try #require(cached)
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let expectedSize = CGSize(width: 765 * view.backingScale, height: 990 * view.backingScale)
        #expect(firstRequest.maxPixelSize == expectedSize)
        #expect(cg.width == Int(expectedSize.width) && cg.height == Int(expectedSize.height))
        // 同一缓存键在缩略图层不应该存在：两层物理隔离。
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) == nil)

        // 虚拟化页面条的实际绘制路径从正文层缓存取图：将首屏绘入位图，页面区域中心应为 PDF 内容的绿色，
        // 而不是白色占位或窗口背景色。
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 1000, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let graphics = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        coordinator.drawPages(in: view.documentView.visibleRect)
        NSGraphicsContext.restoreGraphicsState()
        let drawn = try #require(rep.colorAt(x: 400, y: 500)?.usingColorSpace(.deviceRGB))
        #expect(drawn.greenComponent > 0.5 && drawn.redComponent < 0.4 && drawn.blueComponent < 0.5,
                "主阅读区应从正文层缓存画出后台渲染页面，实际颜色=\(drawn)")

        // 模拟用户滚动到第 3 页（索引 2）：主阅读区应更新 currentPageIndex。
        let clip = view.scrollView.contentView
        let targetY = layout.frames[2].frame.minY
        clip.scroll(to: CGPoint(x: 0, y: targetY))
        view.scrollView.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
        let scrollDeadline = Date().addingTimeInterval(2)
        while tab.currentPageIndex != 2 && Date() < scrollDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(tab.currentPageIndex == 2)
    }

    @Test func retinaFitWidthAndZoomAbove100RenderAtDisplayResolution() throws {
        let viewport = CGSize(width: 800, height: 1000)
        let fit = PDFReaderLayoutEngine.makeLayout(
            pages: letterPages(3), viewMode: .continuous, zoomMode: .fitWidth, customScale: 1, currentPage: 0, viewport: viewport
        )
        #expect(abs(fit.frames[0].displayScale - 752.0 / 612.0) < 0.001)
        let fitRequests = PDFReaderRequestPlanner.plan(
            layout: fit, visibleRect: CGRect(x: 0, y: 0, width: 800, height: 1000), centerPage: 0, backingScale: 2
        )
        let fitFirst = try #require(fitRequests.first)
        #expect(fitFirst.maxPixelSize == CGSize(width: 1530, height: 1980))
        #expect(CGFloat(fitFirst.maxPixelSize.width) >= fit.frames[0].frame.width * 2)

        // 200% 自定义缩放 + 2x 屏：每 PDF 点 4 物理像素。2448×3168 单页约 776 万像素，
        // 低于正文层单页 1200 万上限，必须原样渲染而非压缩到 2px/pt。
        let zoomed = PDFReaderLayoutEngine.makeLayout(
            pages: letterPages(3), viewMode: .single, zoomMode: .custom, customScale: 2, currentPage: 0, viewport: viewport
        )
        let zoomRequests = PDFReaderRequestPlanner.plan(
            layout: zoomed, visibleRect: CGRect(x: 0, y: 0, width: 800, height: 1000), centerPage: 0, backingScale: 2
        )
        #expect(zoomRequests.map(\.pageIndex) == [0], "高像素档位预取受总预算约束，不挤占当前页")
        #expect(zoomRequests[0].maxPixelSize == CGSize(width: 2448, height: 3168))
        let (_, data) = try makePDFDocument(pageCount: 1)
        let rendered = try BackgroundPageRenderer.renderPage(data: data, pageIndex: 0, targetPixelSize: zoomRequests[0].maxPixelSize)
        #expect(rendered.pixelWidth == 2448 && rendered.pixelHeight == 3168)
        #expect(rendered.pixelWidth * rendered.pixelHeight <= RenderLayer.document.perPagePixelLimit)
        #expect(rendered.pixelWidth * rendered.pixelHeight <= RenderLayer.document.defaultPixelBudget)
    }

    @Test func defaultReaderShowsExistingAndNewAnnotationsAndClearsAfterUndo() async throws {
        let (document, data) = try makePDFDocument(pageCount: 1)
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/annotated-reader.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        let view = BackgroundPDFReaderNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 1000))
        let coordinator = BackgroundPDFReaderView.Coordinator(tab: tab)
        coordinator.attach(to: view)
        defer { coordinator.detach() }
        view.layoutSubtreeIfNeeded()
        coordinator.viewDidResize()

        func snapshotCounts() throws -> (red: Int, green: Int) {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 1000, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ))
            let graphics = try #require(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            coordinator.drawPages(in: view.documentView.visibleRect)
            NSGraphicsContext.restoreGraphicsState()
            let raw = rep.bitmapData!
            var red = 0, green = 0
            let bpp = rep.bitsPerPixel / 8, bpr = rep.bytesPerRow
            for y in 0..<1000 {
                for x in 0..<800 {
                    let i = y * bpr + x * bpp
                    let r = Int(raw[i]), g = Int(raw[i + 1]), b = Int(raw[i + 2])
                    if r > 170 && g < 120 && b < 120 { red += 1 }
                    if g > 140 && r < 130 && b < 160 { green += 1 }
                }
            }
            return (red, green)
        }

        // 无批注：纯后台 CG 正文层渲染绿色页面。
        let cacheKeyForBackground = BackgroundPageStore.cacheKey(
            layer: .document, documentID: tab.id, pageIndex: 0,
            pageBounds: CGSize(width: 612, height: 792), rotation: 0,
            size: CGSize(width: 765 * view.backingScale, height: 990 * view.backingScale)
        )
        let deadline = Date().addingTimeInterval(5)
        while RenderCache.shared.image(layer: .document, key: cacheKeyForBackground) == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(RenderCache.shared.image(layer: .document, key: cacheKeyForBackground) != nil)
        let clean = try snapshotCounts()
        #expect(clean.red == 0)
        #expect(clean.green > 500_000)

        // 默认视图（未开启精确交互）下新增红色 Square 批注：修订号递增后合成层必须显示它。
        #expect(!tab.showsInteractiveCanvas)
        let changed = tab.mutate {
            let annotation = PDFAnnotation(bounds: NSRect(x: 120, y: 140, width: 280, height: 160), forType: .square, withProperties: nil)
            annotation.color = .red
            let border = PDFBorder()
            border.lineWidth = 6
            annotation.border = border
            annotation.shouldPrint = true
            tab.page(at: 0)?.addAnnotation(annotation)
        }
        #expect(changed)
        coordinator.update(tab: tab) // 模拟 SwiftUI 在 @Published 变化后调用 updateNSView
        let withAnnotation = try snapshotCounts()
        #expect(withAnnotation.red > 1_000, "默认阅读路径必须显示批注，实际红像素=\(withAnnotation.red)")
        #expect(withAnnotation.green > 500_000, "批注页仍保留 PDF 页面内容")

        // 撤销删除批注：缓存键随修订号变化，回到后台 CG 位图且不再出现红色标注。
        tab.undo()
        #expect(tab.page(at: 0)?.annotations.filter { $0.type != "Popup" }.isEmpty == true)
        coordinator.update(tab: tab)
        let undoDeadline = Date().addingTimeInterval(5)
        while RenderCache.shared.image(layer: .document, key: cacheKeyForBackground) == nil && Date() < undoDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(RenderCache.shared.image(layer: .document, key: cacheKeyForBackground) != nil, "撤销后应重新请求后台正文层")
        let afterUndo = try snapshotCounts()
        #expect(afterUndo.red == 0, "撤销后批注不得残留，实际红像素=\(afterUndo.red)")
        #expect(afterUndo.green > 500_000)
    }

    @Test func interactiveCanvasOnlyWhenExplicitOrToolOrCrop() throws {
        let (document, data) = try makePDFDocument(pageCount: 1)
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/none.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        #expect(!tab.showsInteractiveCanvas, "默认阅读必须走后台正文视图而非 PDFView")
        tab.usesInteractiveCanvas = true
        #expect(tab.showsInteractiveCanvas)
        tab.usesInteractiveCanvas = false
        tab.tool = .highlight
        #expect(tab.showsInteractiveCanvas)
        tab.tool = .none
        #expect(!tab.showsInteractiveCanvas)
        tab.cropPageIndex = 0
        #expect(tab.showsInteractiveCanvas)
    }
}

@Suite("默认后台阅读链接叠层")
@MainActor
struct BackgroundReaderLinkOverlayTests {
    private func makeLinkPDF() throws -> (PDFDocument, Data) {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<2 { ctx.beginPDFPage(nil); ctx.endPDFPage() }
        ctx.closePDF()
        let bytes = data as Data
        let doc = try #require(PDFDocument(data: bytes))
        let link = PDFAnnotation(
            bounds: NSRect(x: 50, y: 50, width: 80, height: 40),
            forType: .link, withProperties: nil
        )
        let destination = PDFDestination(page: try #require(doc.page(at: 1)), at: .zero)
        link.action = PDFActionGoTo(destination: destination)
        doc.page(at: 0)?.addAnnotation(link)
        return (doc, try #require(doc.dataRepresentation()))
    }

    @Test func linkHitTestMapsAllRotationsAndGoToWorksWithoutPDFKitCanvas() throws {
        let (document, data) = try makeLinkPDF()
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/link.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        tab.viewMode = .single
        tab.zoomMode = .actualSize
        #expect(!tab.showsInteractiveCanvas)
        let view = BackgroundPDFReaderNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 1000))
        let coordinator = BackgroundPDFReaderView.Coordinator(tab: tab)
        coordinator.attach(to: view)
        defer { coordinator.detach() }
        view.layoutSubtreeIfNeeded()
        coordinator.viewDidResize()

        func center(of rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }
        for angle in [0, 90, 180, 270] {
            document.page(at: 0)?.rotation = angle
            let page = try #require(tab.page(at: 0))
            let frame = PDFReaderLayoutEngine.makeLayout(
                pages: [(page.bounds(for: .cropBox).size, angle)],
                viewMode: .single, zoomMode: .actualSize, customScale: 1,
                currentPage: 0, viewport: CGSize(width: 800, height: 1000)
            ).frames[0]
            let rect = PDFReaderLinkOverlay.displayRect(
                for: NSRect(x: 50, y: 50, width: 80, height: 40), page: page, frame: frame
            )
            // 精确断言 top-down 落点：考虑视图翻转与 /Rotate 顺时针方向。
            let expected: [Int: NSRect] = [
                0: NSRect(x: 250, y: 226, width: 80, height: 40),
                90: NSRect(x: 300, y: 66, width: 40, height: 80),
                180: NSRect(x: 470, y: 66, width: 80, height: 40),
                270: NSRect(x: 460, y: 286, width: 40, height: 80)
            ]
            let want = try #require(expected[angle])
            #expect(abs(rect.minX - want.minX) < 0.5 && abs(rect.minY - want.minY) < 0.5 && abs(rect.width - want.width) < 0.5 && abs(rect.height - want.height) < 0.5, "angle \(angle): got \(rect), want \(want)")
            #expect(rect.width > 0 && rect.height > 0, "angle \(angle) rect empty")
            #expect(frame.frame.contains(center(of: rect)), "angle \(angle) link outside page")
            #expect(PDFReaderLinkOverlay.link(at: center(of: rect), page: page, frame: frame) != nil, "angle \(angle) missed link")
            let outside = NSPoint(x: frame.frame.midX, y: frame.frame.maxY - 2)
            if !rect.contains(outside) {
                #expect(PDFReaderLinkOverlay.link(at: outside, page: page, frame: frame) == nil)
            }
        }

        // 恢复 0°，模拟点击链接中心：默认后台路径直接跳到目标页，无需进入 PDFKit 精确交互。
        document.page(at: 0)?.rotation = 0
        coordinator.viewDidResize()
        let page = try #require(tab.page(at: 0))
        let frame = PDFReaderLayoutEngine.makeLayout(
            pages: [(page.bounds(for: .cropBox).size, 0)],
            viewMode: .single, zoomMode: .actualSize, customScale: 1,
            currentPage: 0, viewport: CGSize(width: 800, height: 1000)
        ).frames[0]
        let linkRect = PDFReaderLinkOverlay.displayRect(
            for: NSRect(x: 50, y: 50, width: 80, height: 40), page: page, frame: frame
        )
        #expect(coordinator.handleLinkClick(at: center(of: linkRect)))
        #expect(tab.currentPageIndex == 1)
        #expect(!tab.showsInteractiveCanvas)
    }
}

@Suite("默认后台阅读搜索高亮")
@MainActor
struct BackgroundReaderSearchHighlightTests {
    private func makeTextPDF() throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        let attributed = NSAttributedString(string: "Visible search highlight target", attributes: [
            .font: NSFont.systemFont(ofSize: 24)
        ])
        let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        ctx.textPosition = CGPoint(x: 30, y: 140)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private func yellowPixelCount(in coordinator: BackgroundPDFReaderView.Coordinator, view: BackgroundPDFReaderNSView) throws -> Int {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 1000, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let graphics = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        coordinator.drawPages(in: view.documentView.visibleRect)
        NSGraphicsContext.restoreGraphicsState()
        let raw = rep.bitmapData!
        let bpp = rep.bitsPerPixel / 8, bpr = rep.bytesPerRow
        var count = 0
        for y in 0..<1000 {
            for x in 0..<800 {
                let i = y * bpr + x * bpp
                let r = Int(raw[i]), g = Int(raw[i + 1]), b = Int(raw[i + 2])
                if r > 190 && g > 130 && r - b > 35 && g - b > 15 { count += 1 }
            }
        }
        return count
    }

    @Test func backgroundReaderDrawsSearchHighlightsIncludingRotatedPages() throws {
        let data = try makeTextPDF()
        let document = try #require(PDFDocument(data: data))
        #expect(document.page(at: 0)?.string?.contains("highlight") == true)
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/search-highlight.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        let view = BackgroundPDFReaderNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 1000))
        let coordinator = BackgroundPDFReaderView.Coordinator(tab: tab)
        coordinator.attach(to: view)
        defer { coordinator.detach() }
        view.layoutSubtreeIfNeeded()
        coordinator.viewDidResize()

        // 未搜索：白页黑字，不应出现黄色/橙色高亮像素。
        #expect(!tab.showsInteractiveCanvas)
        let before = try yellowPixelCount(in: coordinator, view: view)
        #expect(before == 0, "无搜索时不应有高亮像素，实际=\(before)")

        tab.searchQuery = "highlight"
        #expect(tab.performSearch())
        #expect(tab.currentSearchMatch?.pageIndex == 0)
        #expect(tab.searchSelection != nil)
        coordinator.update(tab: tab)
        let after = try yellowPixelCount(in: coordinator, view: view)
        #expect(after > 150, "默认后台位图路径必须绘制搜索高亮，实际黄色像素=\(after)")

        // 旋转 90°：坐标映射翻转后仍应在正确位置画出高亮（非法负坐标/空交集会得到 0 像素）。
        document.page(at: 0)?.rotation = 90
        tab.invalidate()
        coordinator.update(tab: tab)
        let rotated = try yellowPixelCount(in: coordinator, view: view)
        #expect(rotated > 100, "旋转页默认后台搜索高亮缺失，实际=\(rotated)")
    }
}
