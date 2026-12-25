import AppKit
import PDFKit
import SwiftUI

// MARK: - 纯布局与请求规划（可单测）

struct PDFReaderPageFrame: Equatable {
    let index: Int
    let frame: CGRect
    /// 页面原始（未旋转）cropBox 尺寸，作为后台渲染请求参数。
    let pdfBounds: CGSize
    let rotation: Int
    /// 页面旋转后的 PDF 点尺寸（未缩放）。
    let rotatedSize: CGSize
    /// 显示缩放：每 1pt PDF 对应多少屏幕 pt。fitWidth 下各页可不同。
    let displayScale: CGFloat
}

struct PDFReaderLayout: Equatable {
    var viewport: CGSize = .zero
    var documentSize: CGSize = .zero
    var frames: [PDFReaderPageFrame] = []

    static let empty = PDFReaderLayout()

    /// 视口中心落在哪一页（连续模式）；落在间距时取中心线最近的页。
    func pageIndex(atContentY y: CGFloat, viewportHeight: CGFloat) -> Int? {
        guard !frames.isEmpty else { return nil }
        if let hit = frames.first(where: { y >= $0.frame.minY && y < $0.frame.maxY }) {
            return hit.index
        }
        return frames.min { lhs, rhs in
            abs(lhs.frame.midY - y) < abs(rhs.frame.midY - y)
        }?.index
    }

    func frame(forPage index: Int) -> PDFReaderPageFrame? {
        frames.first { $0.index == index }
    }
}

enum PDFReaderLayoutEngine {
    static let horizontalMargin: CGFloat = 24
    static let verticalMargin: CGFloat = 16
    static let pageSpacing: CGFloat = 12

    static func makeLayout(
        pages: [(bounds: CGSize, rotation: Int)],
        viewMode: ViewMode,
        zoomMode: ZoomMode,
        customScale: CGFloat,
        currentPage: Int,
        viewport: CGSize
    ) -> PDFReaderLayout {
        guard viewport.width > 1, viewport.height > 1, !pages.isEmpty else { return .empty }
        let safeWidth = viewport.width
        let availableWidth = max(40, safeWidth - horizontalMargin * 2)
        let safeCustom = (customScale.isFinite && customScale > 0) ? customScale : 1
        let indices: [Int]
        switch viewMode {
        case .single:
            let clamped = min(max(currentPage, 0), pages.count - 1)
            indices = [clamped]
        case .continuous:
            indices = Array(pages.indices)
        }

        struct Draft {
            let index: Int
            let pdfBounds: CGSize
            let rotation: Int
            let rotated: CGSize
            let scale: CGFloat
            let size: CGSize
        }
        let drafts: [Draft] = indices.map { index in
            let bounds = PageGeometry.finiteSize(pages[index].bounds)
            let rotation = ((pages[index].rotation % 360) + 360) % 360
            let rotated = BackgroundPageRenderer.rotatedSize(bounds, rotation: rotation)
            let scale: CGFloat
            switch zoomMode {
            case .fitWidth: scale = availableWidth / max(rotated.width, 1)
            case .actualSize: scale = 1
            case .custom: scale = safeCustom
            }
            let size = CGSize(width: max(1, (rotated.width * scale).rounded()), height: max(1, (rotated.height * scale).rounded()))
            return Draft(index: index, pdfBounds: bounds, rotation: rotation, rotated: rotated, scale: scale, size: size)
        }

        let widest = drafts.map(\.size.width).max() ?? safeWidth
        let documentWidth = zoomMode == .fitWidth ? safeWidth : max(safeWidth, widest + horizontalMargin * 2)
        var y = verticalMargin
        var frames: [PDFReaderPageFrame] = []
        for draft in drafts {
            let x: CGFloat
            if zoomMode == .fitWidth {
                x = horizontalMargin
            } else {
                x = max(horizontalMargin, ((documentWidth - draft.size.width) / 2).rounded())
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: draft.size)
            frames.append(PDFReaderPageFrame(
                index: draft.index, frame: frame, pdfBounds: draft.pdfBounds,
                rotation: draft.rotation, rotatedSize: draft.rotated, displayScale: draft.scale
            ))
            y += draft.size.height + pageSpacing
        }
        let contentBottom = y - (frames.isEmpty ? 0 : pageSpacing) + verticalMargin
        let documentHeight = max(viewport.height, contentBottom)
        return PDFReaderLayout(viewport: viewport, documentSize: CGSize(width: documentWidth, height: documentHeight), frames: frames)
    }
}

struct PDFReaderRequest: Equatable {
    let pageIndex: Int
    let priority: Int
    let maxPixelSize: CGSize
    let pdfBounds: CGSize
    let rotation: Int
}

enum PDFReaderRequestPlanner {
    /// 缓存/渲染可用的最高像素密度（每 PDF 点多少个物理像素）。覆盖 2x Retina 下
    /// 200% 缩放所需的 4px/pt；层总像素预算仍限制同时在缓存中的页数。
    static let maxRenderTier: CGFloat = 4.0

    /// 量化缩放档位：缓存键随档位而变，拖动缩放时不会为每个中间值反复光栅化。
    static func renderTier(displayScale: CGFloat, backingScale: CGFloat) -> CGFloat {
        let desired = displayScale * max(backingScale, 1)
        let clamped = min(max(desired.isFinite ? desired : 1, 0.25), maxRenderTier)
        return min(maxRenderTier, (ceil(clamped * 4) / 4))
    }

    static func maxPixelSize(for frame: PDFReaderPageFrame, renderTier: CGFloat) -> CGSize {
        CGSize(
            width: max(1, (frame.rotatedSize.width * renderTier).rounded()),
            height: max(1, (frame.rotatedSize.height * renderTier).rounded())
        )
    }

    /// 带批注页的主线程合成像素尺寸与正文层共用同一预算上限，避免高倍率缩放分配超大位图。
    static func annotatedPixelSize(pageBounds: CGSize, rotation: Int, displayPixelSize: CGSize) -> CGSize {
        BackgroundPageRenderer.contentTargetSize(
            pageBounds: pageBounds, rotation: rotation, maxPixelSize: displayPixelSize
        )
    }

    /// 可见页必须请求，上下各一页作为可选预取；按距视口中心页的远近赋优先级（中心页最高）。
    /// 预取总量受正文层像素预算约束：先为全部可见页预留，剩余预算按优先级接纳邻页，避免高倍率
    /// Retina 下单页像素很大时预取把当前页挤出的 LRU 抖动。
    static func plan(
        layout: PDFReaderLayout, visibleRect: CGRect, centerPage: Int,
        backingScale: CGFloat, pixelBudget: Int = RenderLayer.document.defaultPixelBudget
    ) -> [PDFReaderRequest] {
        guard !layout.frames.isEmpty else { return [] }
        func request(forPosition position: Int) -> PDFReaderRequest {
            let frame = layout.frames[position]
            let distance = abs(frame.index - centerPage)
            let priority: Int
            switch distance {
            case 0: priority = 100
            case 1: priority = 90
            case 2: priority = 80
            default: priority = max(10, 70 - (distance - 2) * 5)
            }
            let tier = renderTier(displayScale: frame.displayScale, backingScale: backingScale)
            return PDFReaderRequest(
                pageIndex: frame.index, priority: priority,
                maxPixelSize: maxPixelSize(for: frame, renderTier: tier),
                pdfBounds: frame.pdfBounds, rotation: frame.rotation
            )
        }
        func cost(_ request: PDFReaderRequest) -> Int {
            Int(request.maxPixelSize.width) * Int(request.maxPixelSize.height)
        }

        var requiredPositions = Set<Int>()
        for (position, frame) in layout.frames.enumerated() where frame.frame.intersects(visibleRect) {
            requiredPositions.insert(position)
        }
        if requiredPositions.isEmpty {
            // 初次布局/滚动事件缺失时至少请求当前页（找不到当前页则取第一页）。
            if let currentPosition = layout.frames.firstIndex(where: { $0.index == centerPage }) {
                requiredPositions.insert(currentPosition)
            } else if let first = layout.frames.indices.first {
                requiredPositions.insert(first)
            }
        }
        var optionalPositions = Set<Int>()
        for position in requiredPositions {
            if position > 0 { optionalPositions.insert(position - 1) }
            if position + 1 < layout.frames.count { optionalPositions.insert(position + 1) }
        }
        optionalPositions.subtract(requiredPositions)

        let requiredRequests = requiredPositions.map(request(forPosition:))
        var remaining = max(0, pixelBudget - requiredRequests.reduce(0) { $0 + cost($1) })
        let optionalRequests = optionalPositions.map(request(forPosition:)).sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.pageIndex < $1.pageIndex
        }
        var accepted = requiredRequests
        for candidate in optionalRequests {
            let pixels = cost(candidate)
            guard pixels <= remaining else { continue }
            accepted.append(candidate)
            remaining -= pixels
        }
        return accepted.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.pageIndex < $1.pageIndex
        }
    }
}

// MARK: - 链接点击叠层（不切换到 PDFKit 交互画布）

/// 把 PDF 批注坐标映射到虚拟化页面条的文档坐标，并命中链接批注。
/// 仅处理已有链接动作（URI / GoTo），文字选择和绘图仍留在精确交互模式。
enum PDFReaderLinkOverlay {
    /// PDF 用户坐标（y 向上）→ 虚拟化页面条文档坐标（翻转视图，y 向下）。
    /// /Rotate 顺时针旋转与 CoreGraphics/PDFKit 显示方向一致；必须考虑视图 y 轴翻转。
    static func displayTransform(for page: PDFPage, frame: PDFReaderPageFrame) -> CGAffineTransform {
        let box = page.bounds(for: .cropBox)
        let width = box.width, height = box.height
        let rotation = ((Int(page.rotation) % 360) + 360) % 360
        let displayed = BackgroundPageRenderer.rotatedSize(box.size, rotation: rotation)
        guard displayed.width > 0, displayed.height > 0 else { return .identity }
        let scale = min(frame.frame.width / displayed.width, frame.frame.height / displayed.height)
        let offsetX = frame.frame.minX + (frame.frame.width - displayed.width * scale) / 2
        let offsetY = frame.frame.minY + (frame.frame.height - displayed.height * scale) / 2
        // 令 u=x-minX, v=y-minY（PDF 坐标）；以下为旋转后的 top-down 映射：
        // 0: (u, H-v)；90: (v, u)；180: (W-u, v)；270: (H-v, W-u)。
        switch rotation {
        case 90:
            return CGAffineTransform(a: 0, b: scale, c: scale, d: 0,
                                     tx: offsetX - box.minY * scale, ty: offsetY - box.minX * scale)
        case 180:
            return CGAffineTransform(a: -scale, b: 0, c: 0, d: scale,
                                     tx: offsetX + (width + box.minX) * scale, ty: offsetY - box.minY * scale)
        case 270:
            return CGAffineTransform(a: 0, b: -scale, c: -scale, d: 0,
                                     tx: offsetX + (height + box.minY) * scale, ty: offsetY + (width + box.minX) * scale)
        default:
            return CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                                     tx: offsetX - box.minX * scale, ty: offsetY + (height + box.minY) * scale)
        }
    }

    static func displayRect(for pdfBounds: NSRect, page: PDFPage, frame: PDFReaderPageFrame) -> NSRect {
        let transform = displayTransform(for: page, frame: frame)
        let corners = [
            NSPoint(x: pdfBounds.minX, y: pdfBounds.minY),
            NSPoint(x: pdfBounds.maxX, y: pdfBounds.minY),
            NSPoint(x: pdfBounds.maxX, y: pdfBounds.maxY),
            NSPoint(x: pdfBounds.minX, y: pdfBounds.maxY)
        ].map { $0.applying(transform) }
        let minX = corners.map(\.x).min() ?? 0
        let maxX = corners.map(\.x).max() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        let maxY = corners.map(\.y).max() ?? 0
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 只向系统浏览器转交安全的 http/https/mailto 链接，拒绝 file/javascript/自定义 scheme。
    static func isAllowedExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return false }
            return true
        case "mailto":
            return !url.path.isEmpty || url.query != nil
        default:
            return false
        }
    }

    static func link(at point: NSPoint, page: PDFPage, frame: PDFReaderPageFrame) -> PDFAnnotation? {
        guard frame.frame.contains(point) else { return nil }
        for annotation in page.annotations where annotation.type == "Link" {
            let rect = displayRect(for: annotation.bounds, page: page, frame: frame)
            guard rect.contains(point) else { continue }
            if let action = annotation.action as? PDFActionURL {
                if let url = action.url, isAllowedExternalURL(url) { return annotation }
            } else if annotation.action is PDFActionGoTo {
                return annotation
            }
        }
        return nil
    }
}

// MARK: - SwiftUI 入口

/// 主阅读区默认视图：虚拟化连续/单页页面条，由正文层后台队列渲染并从正文层 LRU 取图。
/// 只有显式开启文字/链接交互、选择批注工具或裁剪时才切换到 PDFKit 交互画布。
struct BackgroundPDFReaderView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab
    @ObservedObject private var contentStore = ContentPageStore.shared

    init(tab: DocumentTab) {
        self.tab = tab
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab)
    }

    func makeNSView(context: Context) -> BackgroundPDFReaderNSView {
        let view = BackgroundPDFReaderNSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ view: BackgroundPDFReaderNSView, context: Context) {
        context.coordinator.update(tab: tab)
    }

    static func dismantleNSView(_ view: BackgroundPDFReaderNSView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - AppKit 容器、虚拟化文档视图与协调器

@MainActor
final class BackgroundPDFReaderNSView: NSView {
    let scrollView = NSScrollView()
    let documentView = PDFPageStripDocumentView()
    weak var coordinator: BackgroundPDFReaderView.Coordinator?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = documentView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        addSubview(scrollView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        if scrollView.frame != bounds { scrollView.frame = bounds }
        coordinator?.viewDidResize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        coordinator?.viewDidChangeBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        coordinator?.viewDidChangeBackingScale()
    }

    var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }
}

@MainActor
final class PDFPageStripDocumentView: NSView {
    weak var coordinator: BackgroundPDFReaderView.Coordinator?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        coordinator?.drawPages(in: dirtyRect)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
            owner: self, userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if coordinator?.handleLinkClick(at: point) == true { return }
        super.mouseDown(with: event)
    }
}

extension BackgroundPDFReaderView {
    @MainActor
    final class Coordinator: NSObject {
        private weak var tab: DocumentTab?
        private weak var readerView: BackgroundPDFReaderNSView?
        private let store = ContentPageStore.shared
        private(set) var layout = PDFReaderLayout.empty
        private var observers: [NSObjectProtocol] = []

        private var lastTabID: UUID?
        private var lastRevision = -1
        private var lastObservedPage = -1
        private var lastViewMode: ViewMode?
        private var lastZoomMode: ZoomMode?
        private var lastCustomScale: CGFloat = -1
        private var lastViewport: CGSize = .zero
        private var lastBackingScale: CGFloat = 0
        private var isProgrammaticScroll = false
        private var pendingScrollReconcile = false

        init(tab: DocumentTab) {
            self.tab = tab
        }

        func attach(to view: BackgroundPDFReaderNSView) {
            readerView = view
            view.coordinator = self
            view.documentView.coordinator = self
            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSView.boundsDidChangeNotification, object: view.scrollView.contentView, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.clipBoundsDidChange() }
            })
            observers.append(center.addObserver(
                forName: NSView.frameDidChangeNotification, object: view.scrollView.contentView, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.viewDidResize() }
            })
            if let tab { update(tab: tab) }
        }

        func detach() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        // MARK: 状态同步

        func update(tab: DocumentTab) {
            self.tab = tab
            guard let view = readerView, view.window != nil || view.bounds.width > 0 else { return }
            let viewport = view.scrollView.contentSize
            guard viewport.width > 1, viewport.height > 1 else { return }
            let backing = view.backingScale

            let documentChanged = tab.id != lastTabID
            let revisionChanged = tab.renderRevision != lastRevision
            let pageChangedExternally = tab.currentPageIndex != lastObservedPage
            // 单页模式只布局当前页：外部跳页必须重建布局，否则主页面仍显示旧页。
            let layoutChanged = documentChanged || lastViewport != viewport || lastBackingScale != backing
                || lastViewMode != tab.viewMode || lastZoomMode != tab.zoomMode
                || (tab.viewMode == .single && pageChangedExternally)
                || abs(lastCustomScale - tab.scale) > 0.0001

            if documentChanged {
                lastTabID = tab.id
                lastObservedPage = tab.currentPageIndex
                if let clip = view.scrollView.contentView as NSClipView? {
                    clip.scroll(to: .zero)
                    view.scrollView.reflectScrolledClipView(clip)
                }
            }
            lastRevision = tab.renderRevision
            lastViewport = viewport
            lastBackingScale = backing
            lastViewMode = tab.viewMode
            lastZoomMode = tab.zoomMode
            lastCustomScale = tab.scale

            if layoutChanged || revisionChanged || layout.frames.isEmpty {
                rebuildLayout(tab: tab, viewport: viewport, view: view)
            } else if pageChangedExternally {
                lastObservedPage = tab.currentPageIndex
                scrollToPage(tab.currentPageIndex)
            }
            if layoutChanged || pageChangedExternally || revisionChanged || documentChanged {
                requestVisiblePages()
            }
            view.documentView.needsDisplay = true
        }

        func viewDidResize() {
            guard let tab else { return }
            update(tab: tab)
        }

        func viewDidChangeBackingScale() {
            guard let tab else { return }
            update(tab: tab)
        }

        private func rebuildLayout(tab: DocumentTab, viewport: CGSize, view: BackgroundPDFReaderNSView) {
            let pages: [(bounds: CGSize, rotation: Int)] = (0..<tab.pageCount).map { index in
                guard let page = tab.page(at: index) else { return (CGSize(width: 612, height: 792), 0) }
                return (page.bounds(for: .cropBox).size, Int(page.rotation))
            }
            layout = PDFReaderLayoutEngine.makeLayout(
                pages: pages, viewMode: tab.viewMode, zoomMode: tab.zoomMode,
                customScale: tab.scale, currentPage: tab.currentPageIndex, viewport: viewport
            )
            let doc = view.documentView
            let target = CGRect(origin: .zero, size: layout.documentSize)
            if doc.frame != target { doc.frame = target }
            lastObservedPage = tab.currentPageIndex
            if let frame = layout.frame(forPage: tab.currentPageIndex) {
                let maxY = max(0, layout.documentSize.height - viewport.height)
                let y = tab.viewMode == .single ? 0 : min(max(frame.frame.minY, 0), maxY)
                let targetOrigin = CGPoint(x: 0, y: y)
                if view.scrollView.contentView.bounds.origin != targetOrigin {
                    programmaticScroll(to: targetOrigin, view: view)
                }
            }
            doc.needsDisplay = true
        }

        private func programmaticScroll(to origin: CGPoint, view: BackgroundPDFReaderNSView) {
            isProgrammaticScroll = true
            view.scrollView.contentView.scroll(to: origin)
            view.scrollView.reflectScrolledClipView(view.scrollView.contentView)
            if pendingScrollReconcile { return }
            pendingScrollReconcile = true
            DispatchQueue.main.async { [weak self] in
                self?.pendingScrollReconcile = false
                self?.isProgrammaticScroll = false
            }
        }

        private func scrollToPage(_ index: Int) {
            guard let view = readerView, let frame = layout.frame(forPage: index) else { return }
            let viewport = view.scrollView.contentSize
            let maxY = max(0, layout.documentSize.height - viewport.height)
            let y = layout.frames.count == 1 ? 0 : min(max(frame.frame.minY, 0), maxY)
            programmaticScroll(to: CGPoint(x: 0, y: y), view: view)
        }

        private func clipBoundsDidChange() {
            guard !isProgrammaticScroll else { return }
            guard let view = readerView, let tab, !layout.frames.isEmpty else { return }
            let visible = view.documentView.visibleRect
            guard visible.height > 0 else { return }
            let centerY = visible.midY
            if let centerPage = layout.pageIndex(atContentY: centerY, viewportHeight: visible.height),
               centerPage != tab.currentPageIndex {
                // 滚动驱动的页码变化：先记录为已观察，避免 update() 将其误判为外部跳页而再次滚动。
                lastObservedPage = centerPage
                tab.currentPageIndex = centerPage
            }
            requestVisiblePages()
            view.documentView.needsDisplay = true
        }

        // MARK: 链接点击（默认后台阅读路径）

        func updateCursor(at point: NSPoint) {
            guard let tab, let frame = layout.frames.first(where: { $0.frame.contains(point) }),
                  let page = tab.page(at: frame.index),
                  PDFReaderLinkOverlay.link(at: point, page: page, frame: frame) != nil else {
                NSCursor.arrow.set()
                return
            }
            NSCursor.pointingHand.set()
        }

        /// 命中 URI/GoTo 链接时直接执行；返回 true 表示事件已消费，无需进入 PDFKit 交互画布。
        @discardableResult
        func handleLinkClick(at point: NSPoint) -> Bool {
            guard let tab, let frame = layout.frames.first(where: { $0.frame.contains(point) }),
                  let page = tab.page(at: frame.index),
                  let link = PDFReaderLinkOverlay.link(at: point, page: page, frame: frame) else { return false }
            if let action = link.action as? PDFActionURL, let url = action.url,
               PDFReaderLinkOverlay.isAllowedExternalURL(url) {
                NSWorkspace.shared.open(url)
                return true
            }
            if let action = link.action as? PDFActionGoTo, let destination = action.destination.page,
               let index = (0..<tab.pageCount).first(where: { tab.page(at: $0) === destination }) {
                tab.goToPage(index)
                return true
            }
            return false
        }

        // MARK: 后台正文预取与绘制

        private func requestVisiblePages() {
            guard let view = readerView, let tab, let data = tab.renderData, !layout.frames.isEmpty else { return }
            let visible = view.documentView.visibleRect
            let requests = PDFReaderRequestPlanner.plan(
                layout: layout, visibleRect: visible, centerPage: tab.currentPageIndex, backingScale: view.backingScale
            )
            for request in requests where request.pageIndex >= 0 && request.pageIndex < tab.pageCount {
                guard let page = tab.page(at: request.pageIndex) else { continue }
                // 带批注的页面由 PDFKit 合成缓存负责显示；无需为它占用后台正文层预算。
                if !page.annotations.isEmpty { continue }
                let bounds = page.bounds(for: .cropBox).size
                let key = BackgroundPageStore.cacheKey(
                    layer: .document, documentID: tab.id, pageIndex: request.pageIndex,
                    pageBounds: bounds, rotation: request.rotation, size: request.maxPixelSize
                )
                if RenderCache.shared.image(layer: .document, key: key) != nil { continue }
                store.request(
                    documentID: tab.id, data: data, pageIndex: request.pageIndex,
                    pageBounds: bounds, rotation: request.rotation,
                    size: request.maxPixelSize, priority: request.priority
                )
            }
        }

        func drawPages(in dirtyRect: NSRect) {
            guard let tab, let data = tab.renderData, NSGraphicsContext.current != nil else { return }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(rect: dirtyRect).fill()
            let backing = readerView?.backingScale ?? 2
            for frame in layout.frames where frame.frame.intersects(dirtyRect) {
                let rect = frame.frame
                NSColor.white.setFill()
                NSBezierPath(rect: rect).fill()
                let tier = PDFReaderRequestPlanner.renderTier(displayScale: frame.displayScale, backingScale: backing)
                let maxPixel = PDFReaderRequestPlanner.maxPixelSize(for: frame, renderTier: tier)
                let pdfPage = tab.page(at: frame.index)
                let annotated = pdfPage.map { !$0.annotations.isEmpty } ?? false
                let image: NSImage?
                if annotated, let pdfPage {
                    // PDFKit 合成包含批注外观的完整页面；键含修订号，新增/修改/撤销批注后自动重建。
                    let pixelSize = PDFReaderRequestPlanner.annotatedPixelSize(
                        pageBounds: pdfPage.bounds(for: .cropBox).size,
                        rotation: Int(pdfPage.rotation),
                        displayPixelSize: CGSize(width: rect.width * backing, height: rect.height * backing)
                    )
                    image = AnnotatedPageRenderer.shared.image(
                        documentID: tab.id, revision: tab.renderRevision, pageIndex: frame.index,
                        page: pdfPage, pixelSize: pixelSize
                    )
                } else {
                    image = store.image(
                        documentID: tab.id, data: data, pageIndex: frame.index,
                        pageBounds: frame.pdfBounds, rotation: frame.rotation,
                        size: maxPixel, requestOnMiss: false
                    )
                }
                if let image {
                    image.draw(
                        in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                        respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high]
                    )
                } else {
                    let message = "正在后台渲染第 \(frame.index + 1) 页…"
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 12),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    let size = (message as NSString).size(withAttributes: attributes)
                    let origin = CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
                    (message as NSString).draw(at: origin, withAttributes: attributes)
                }
                drawSearchHighlights(for: frame, page: pdfPage, in: rect)
            }
        }

        /// 默认后台位图阅读路径也显示全文搜索命中：同页所有命中淡黄，当前命中橙色描边。
        private func drawSearchHighlights(for frame: PDFReaderPageFrame, page: PDFPage?, in pageRect: NSRect) {
            guard let tab, let page, let document = tab.pdfDocument, !tab.searchResults.isEmpty else { return }
            let matches = tab.searchResults.filter { $0.pageIndex == frame.index }
            guard !matches.isEmpty else { return }
            let currentID = tab.currentSearchMatch?.id
            for match in matches {
                guard let selection = PDFSearchService.selection(for: match, in: document) else { continue }
                let isCurrent = match.id == currentID
                for line in selection.selectionsByLine() {
                    let bounds = line.bounds(for: page)
                    guard bounds.width > 0, bounds.height > 0 else { continue }
                    let mapped = PDFReaderLinkOverlay.displayRect(for: bounds, page: page, frame: frame)
                        .intersection(pageRect.insetBy(dx: -2, dy: -2))
                    guard !mapped.isNull, mapped.width > 0, mapped.height > 0 else { continue }
                    let shape = NSBezierPath(roundedRect: mapped.insetBy(dx: -1, dy: -1), xRadius: 2, yRadius: 2)
                    if isCurrent {
                        NSColor.systemOrange.withAlphaComponent(0.42).setFill()
                        shape.fill()
                        NSColor.systemOrange.withAlphaComponent(0.95).setStroke()
                        shape.lineWidth = 1.5
                        shape.stroke()
                    } else {
                        NSColor.systemYellow.withAlphaComponent(0.32).setFill()
                        shape.fill()
                    }
                }
            }
        }
    }
}
