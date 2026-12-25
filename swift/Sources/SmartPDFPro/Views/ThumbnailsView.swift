import AppKit
import Combine
import PDFKit
import SwiftUI

/// 左侧页缩略图：宽度跟随侧栏，图片最大宽度不超过传入的 maxWidth（窗口三分之一），滚动时只更新视口内的行。
struct ThumbnailsView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab
    @ObservedObject var thumbnails: ThumbnailStore = .shared
    var maxWidth: CGFloat = ThumbnailListView.maximumWidth

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, thumbnails: thumbnails)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ThumbnailScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.drawsBackground = true
        scroll.backgroundColor = .controlBackgroundColor
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        let document = ThumbnailListView(frame: .zero)
        document.maximumWidth = maxWidth
        document.coordinator = context.coordinator
        document.autoresizingMask = [.width]
        scroll.documentView = document
        context.coordinator.scrollView = scroll
        context.coordinator.documentView = document
        context.coordinator.startObserving()
        context.coordinator.reloadLayout(immediately: true)
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.tab = tab
        context.coordinator.thumbnails = thumbnails
        if let document = scrollView.documentView as? ThumbnailListView {
            document.maximumWidth = maxWidth
            document.layoutTiles()
        }
        context.coordinator.reloadLayout(immediately: false)
    }

    @MainActor
    final class Coordinator: NSObject {
        var tab: DocumentTab
        var thumbnails: ThumbnailStore
        weak var scrollView: NSScrollView?
        weak var documentView: ThumbnailListView?
        private var pageObserver: AnyCancellable?
        private var thumbObserver: AnyCancellable?
        private var pendingLayout = false
        private var lastCount = -1
        private var lastTabID: UUID?

        init(tab: DocumentTab, thumbnails: ThumbnailStore) {
            self.tab = tab
            self.thumbnails = thumbnails
            super.init()
            pageObserver = tab.objectWillChange.sink { [weak self] in
                DispatchQueue.main.async { self?.reloadLayout(immediately: false) }
            }
            thumbObserver = thumbnails.objectWillChange.sink { [weak self] in
                // 存储在主线程通知，立即取图以免下一批渲染结果先淘汰可见页。
                self?.reloadVisibleTiles()
            }
        }

        func startObserving() {
            NotificationCenter.default.addObserver(
                self, selector: #selector(viewportDidChange(_:)),
                name: NSView.boundsDidChangeNotification, object: scrollView?.contentView
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(viewportDidChange(_:)),
                name: NSView.frameDidChangeNotification, object: scrollView?.contentView
            )
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        func reloadLayout(immediately: Bool) {
            if !immediately, pendingLayout { return }
            pendingLayout = true
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(applyLayout), object: nil)
            if immediately {
                pendingLayout = false
                applyLayout()
            } else {
                perform(#selector(applyLayout), with: nil, afterDelay: 0.03)
            }
        }

        @objc private func viewportDidChange(_ note: Notification) {
            if note.name == NSView.frameDidChangeNotification { reloadLayout(immediately: false) }
            reloadVisibleTiles()
        }

        @objc private func applyLayout() {
            pendingLayout = false
            guard let documentView, let scrollView else { return }
            if lastTabID != tab.id {
                lastTabID = tab.id
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            let viewport = scrollView.contentView.bounds
            let count = max(0, tab.pageCount)
            let height = ThumbnailListView.contentHeight(forCount: count, width: max(1, viewport.width), imageLimit: documentView.maximumWidth)
            if count != lastCount || abs(documentView.frame.width - viewport.width) > 0.5
                || abs(documentView.frame.height - height) > 0.5 {
                lastCount = count
                documentView.frame = NSRect(x: 0, y: 0, width: max(1, viewport.width), height: height)
            }
            documentView.tab = tab
            documentView.thumbnails = thumbnails
            documentView.currentPage = tab.currentPageIndex
            documentView.layoutTiles()
        }

        func reloadVisibleTiles() {
            guard let documentView else { return }
            documentView.tab = tab
            documentView.thumbnails = thumbnails
            documentView.currentPage = tab.currentPageIndex
            documentView.reloadVisibleTiles()
        }
    }
}

/// 滚轮事件后 NSScrollView 的内容边界可能先变，而 boundsDidChange 稍后才到。
/// 在滚轮结束时同步排布，避免旧位置的缩略图露出或消失。
final class ThumbnailScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        guard let document = documentView as? ThumbnailListView else { return }
        contentView.layoutSubtreeIfNeeded()
        document.layoutTiles()
    }
}

@MainActor
final class ThumbnailListView: NSView {
    static let margin: CGFloat = 10
    static let bottomMargin: CGFloat = 14
    static let horizontalMargin: CGFloat = 12
    static let labelHeight: CGFloat = 16
    static let labelGap: CGFloat = 4
    static let minimumWidth: CGFloat = 100
    static let maximumWidth: CGFloat = 440
    static let maximumImageHeight: CGFloat = 600

    weak var coordinator: ThumbnailsView.Coordinator?
    var maximumWidth: CGFloat = maximumWidth
    var currentPage = -1
    var tab: DocumentTab?
    var thumbnails: ThumbnailStore?
    private var tiles: [Int: ThumbnailTile] = [:]

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
    }

    private static func geometry(width: CGFloat, imageLimit: CGFloat? = nil) -> (image: CGSize, rowHeight: CGFloat) {
        let wrappedWidth = max(width, Self.minimumWidth)
        let cap = max(1, imageLimit ?? maximumWidth)
        let imageWidth = min(cap, wrappedWidth - Self.horizontalMargin * 2)
        let imageHeight = min(Self.maximumImageHeight, max(40, (imageWidth * 150 / 110).rounded()))
        return (CGSize(width: imageWidth, height: imageHeight),
                imageHeight + Self.labelGap + Self.labelHeight)
    }

    static func contentHeight(forCount count: Int, width: CGFloat, imageLimit: CGFloat? = nil) -> CGFloat {
        let height = count > 0 ? margin + CGFloat(count) * geometry(width: width, imageLimit: imageLimit).rowHeight + bottomMargin
            : margin + bottomMargin
        return max(height, 1)
    }

    static func geometryForTesting(width: CGFloat, imageLimit: CGFloat? = nil) -> (image: CGSize, rowHeight: CGFloat) {
        return geometry(width: width, imageLimit: imageLimit)
    }

    override func layout() {
        super.layout()
        layoutTiles()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { layoutTiles() }
    }

    private func indices(in visible: NSRect, total: Int) -> [Int] {
        guard total > 0, visible.width > 0, visible.height > 0 else { return [] }
        let rowHeight = Self.geometry(width: bounds.width, imageLimit: maximumWidth).rowHeight
        guard rowHeight > 0 else { return [] }
        let first = max(0, Int(floor((visible.minY - Self.margin) / rowHeight)))
        let last = min(total - 1, Int(ceil((visible.maxY - Self.margin) / rowHeight)))
        return first <= last ? Array(first...last) : []
    }

    func layoutTiles() {
        guard let tab, let thumbnails else { return }
        let total = max(0, tab.pageCount)
        let width = max(bounds.width, Self.minimumWidth)
        let imageSize = Self.geometry(width: width, imageLimit: maximumWidth).image
        let rowHeight = imageSize.height + Self.labelGap + Self.labelHeight
        let visible = visibleRect
        let wanted = Set(indices(in: visible, total: total))
        for (index, tile) in tiles where !wanted.contains(index) {
            tile.removeFromSuperview()
            tiles[index] = nil
        }
        let x = Self.horizontalMargin
        for index in wanted {
            let frame = NSRect(x: x, y: Self.margin + CGFloat(index) * rowHeight,
                               width: imageSize.width, height: rowHeight)
            let tile = tiles[index] ?? ThumbnailTile(tab: tab, index: index)
            if tiles[index] == nil {
                addSubview(tile)
                tiles[index] = tile
            }
            if tile.frame != frame {
                tile.frame = frame
            }
            tile.update(tab: tab, thumbnails: thumbnails, isCurrent: index == tab.currentPageIndex,
                        imageSize: imageSize)
        }
    }

    func reloadVisibleTiles() {
        layoutTiles()
    }

    func visibleTiles() -> [ThumbnailTile] {
        tiles.keys.sorted().compactMap { tiles[$0] }
    }
}


@MainActor
final class ThumbnailTile: NSView {
    let index: Int
    private let imageView = NSImageView()
    private let placeholder = NSView()
    private let pageLabel = NSTextField(labelWithString: "")
    private var imageWidth: CGFloat = 110
    private var imageHeight: CGFloat = 150
    private var displayedKey: String?
    private var displayedRevision: Int?
    private var current = false
    var displayedImageSize: CGSize { CGSize(width: imageWidth, height: imageHeight) }
    var hasDisplayedImage: Bool { imageView.image != nil }

    init(tab: DocumentTab, index: Int) {
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        placeholder.wantsLayer = true
        placeholder.layer?.backgroundColor = NSColor.white.cgColor
        placeholder.layer?.cornerRadius = 3
        addSubview(placeholder)
        addSubview(imageView)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.wantsLayer = true
        pageLabel.alignment = .center
        pageLabel.font = .systemFont(ofSize: 11)
        pageLabel.stringValue = String(index + 1)
        addSubview(pageLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        imageView.frame = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        placeholder.frame = imageView.frame
        pageLabel.frame = CGRect(x: 0, y: imageHeight, width: imageWidth, height: ThumbnailListView.labelHeight)
    }

    func update(tab: DocumentTab, thumbnails: ThumbnailStore, isCurrent: Bool, imageSize: CGSize) {
        let size = CGSize(width: max(1, imageSize.width), height: max(1, imageSize.height))
        if abs(imageWidth - size.width) > 0.5 || abs(imageHeight - size.height) > 0.5 {
            imageWidth = size.width
            imageHeight = size.height
            imageView.frame = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
            placeholder.frame = imageView.frame
            pageLabel.frame = CGRect(x: 0, y: imageHeight, width: imageWidth, height: ThumbnailListView.labelHeight)
        }
        if current != isCurrent {
            current = isCurrent
            let color = (current ? NSColor.controlAccentColor : NSColor.gray.withAlphaComponent(0.3)).cgColor
            imageView.layer?.borderWidth = current ? 2 : 1
            imageView.layer?.borderColor = color
            pageLabel.textColor = current ? .controlAccentColor : .secondaryLabelColor
        }
        guard let page = tab.page(at: index), let data = tab.renderData else {
            imageView.image = nil
            placeholder.isHidden = true
            return
        }
        let pageBounds = page.bounds(for: .cropBox).size
        let rotation = Int(page.rotation)
        let key = BackgroundPageStore.cacheKey(layer: .thumbnail, documentID: tab.id, pageIndex: index,
                                               pageBounds: pageBounds, rotation: rotation, size: size)
        if displayedKey == key, displayedRevision == tab.renderRevision, imageView.image != nil { return }
        let image = thumbnails.image(documentID: tab.id, data: data, pageIndex: index, pageBounds: pageBounds,
                                     rotation: rotation, size: size, requestOnMiss: false)
        imageView.image = image
        placeholder.isHidden = image != nil
        displayedKey = key
        displayedRevision = tab.renderRevision
        if image == nil {
            let distance = min(100, abs(index - tab.currentPageIndex) * 10)
            thumbnails.request(documentID: tab.id, data: data, pageIndex: index, pageBounds: pageBounds,
                               rotation: rotation, size: size, priority: 100 - distance)
        }
    }
}
