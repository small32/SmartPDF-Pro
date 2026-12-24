import AppKit
import Combine
import PDFKit
import SwiftUI

/// 左侧页缩略图。用稳定的 AppKit 视图承载可见单元，滚动只重绘新进入视口的行，
/// 不再让 SwiftUI LazyVStack 因全局缩略图缓存变更而销毁、重建可见行。
struct ThumbnailsView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab
    @ObservedObject var thumbnails: ThumbnailStore = .shared

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, thumbnails: thumbnails)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .controlBackgroundColor
        scroll.borderType = .noBorder
        let documentView = ThumbnailListView(frame: .zero)
        documentView.coordinator = context.coordinator
        documentView.autoresizingMask = [.width]
        scroll.documentView = documentView
        context.coordinator.scrollView = scroll
        context.coordinator.documentView = documentView
        context.coordinator.reloadLayout()
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.tab = tab
        context.coordinator.thumbnails = thumbnails
        context.coordinator.reloadLayout()
    }

    @MainActor
    final class Coordinator: NSObject {
        var tab: DocumentTab
        var thumbnails: ThumbnailStore
        weak var scrollView: NSScrollView?
        weak var documentView: ThumbnailListView?
        private var pageObserver: AnyCancellable?
        private var thumbObserver: AnyCancellable?
        private var lastCount = -1
        private var lastCurrent = -1

        init(tab: DocumentTab, thumbnails: ThumbnailStore) {
            self.tab = tab
            self.thumbnails = thumbnails
            super.init()
            pageObserver = tab.objectWillChange.sink { [weak self] in
                DispatchQueue.main.async { self?.reloadLayout() }
            }
            thumbObserver = thumbnails.objectWillChange.sink { [weak self] in
                DispatchQueue.main.async { self?.reloadVisibleTiles() }
            }
        }

        func reloadLayout() {
            guard let documentView, let scrollView else { return }
            let count = max(0, tab.pageCount)
            if count != lastCount {
                lastCount = count
                let height = ThumbnailListView.rowHeight * CGFloat(count) + 20
                documentView.frame = CGRect(x: 0, y: 0, width: 150,
                                            height: max(height, scrollView.contentSize.height))
                documentView.needsDisplay = true
            }
            if tab.currentPageIndex != lastCurrent {
                lastCurrent = tab.currentPageIndex
                documentView.currentPage = lastCurrent
                reloadVisibleTiles()
            }
        }

        func reloadVisibleTiles() {
            guard let documentView else { return }
            documentView.tab = tab
            documentView.thumbnails = thumbnails
            for tile in documentView.visibleTiles() {
                tile.update(tab: tab, thumbnails: thumbnails, isCurrent: tile.index == tab.currentPageIndex)
            }
        }
    }
}

@MainActor
final class ThumbnailListView: NSView {
    static let rowHeight: CGFloat = 166
    static let width: CGFloat = 150
    weak var coordinator: ThumbnailsView.Coordinator?
    var currentPage = -1
    var tab: DocumentTab?
    var thumbnails: ThumbnailStore?
    private var visibleRowRange: ClosedRange<Int>?
    private var rowViews: [Int: ThumbnailTile] = [:]

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
        self.tab = coordinator?.tab
        self.thumbnails = coordinator?.thumbnails
        let pageIndex = tab?.currentPageIndex ?? -1
        currentPage = pageIndex
        guard let tab, let thumbnails else { return }
        let count = max(0, tab.pageCount)
        guard count > 0 else { return }
        let first = max(0, Int(floor((dirtyRect.minY - 10) / Self.rowHeight)))
        let last = min(count - 1, Int(floor((dirtyRect.maxY - 10) / Self.rowHeight)))
        guard first <= last else { return }
        let wanted = first...last
        if wanted != visibleRowRange {
            for (index, tile) in rowViews where !wanted.contains(index) {
                tile.removeFromSuperview()
                rowViews[index] = nil
            }
            visibleRowRange = wanted
        }
        for index in first...last {
            let tile = rowViews[index] ?? ThumbnailTile(tab: tab, index: index, thumbnails: thumbnails)
            if rowViews[index] == nil {
                addSubview(tile)
                rowViews[index] = tile
            }
            tile.frame = CGRect(x: 20, y: 10 + CGFloat(index) * Self.rowHeight,
                                width: 110, height: Self.rowHeight - 6)
            tile.update(tab: tab, thumbnails: thumbnails, isCurrent: index == pageIndex)
        }
    }

    func visibleTiles() -> [ThumbnailTile] {
        Array(rowViews.values)
    }
}

@MainActor
final class ThumbnailTile: NSView {
    static let displaySize = CGSize(width: 110, height: 150)
    let index: Int
    private let imageView = NSImageView()
    private let placeholder = NSView()
    private let pageLabel = NSTextField(labelWithString: "")
    private var requested = false

    init(tab: DocumentTab, index: Int, thumbnails: ThumbnailStore) {
        self.index = index
        super.init(frame: .zero)
        placeholder.wantsLayer = true
        placeholder.layer?.backgroundColor = NSColor.white.cgColor
        placeholder.layer?.cornerRadius = 3
        addSubview(placeholder)
        addSubview(imageView)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        pageLabel.alignment = .center
        pageLabel.font = .systemFont(ofSize: 11)
        pageLabel.stringValue = "\(index + 1)"
        addSubview(pageLabel)
        wantsLayer = true
        update(tab: tab, thumbnails: thumbnails, isCurrent: index == tab.currentPageIndex)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        imageView.frame = CGRect(x: 0, y: 0, width: 110, height: 150)
        placeholder.frame = imageView.frame
        pageLabel.frame = CGRect(x: 0, y: 154, width: 110, height: 14)
    }

    func update(tab: DocumentTab, thumbnails: ThumbnailStore, isCurrent: Bool? = nil) {
        let selected = isCurrent ?? (index == tab.currentPageIndex)
        self.layer?.borderWidth = selected ? 2 : 1
        self.layer?.borderColor = (selected ? NSColor.controlAccentColor : NSColor.gray.withAlphaComponent(0.3)).cgColor
        pageLabel.textColor = selected ? .controlAccentColor : .secondaryLabelColor
        imageView.layer?.borderWidth = selected ? 2 : 1
        imageView.layer?.borderColor = (selected ? NSColor.controlAccentColor : NSColor.gray.withAlphaComponent(0.3)).cgColor
        guard let page = tab.page(at: index), let data = tab.renderData else {
            imageView.image = nil
            return
        }
        if let image = thumbnails.image(documentID: tab.id, data: data, pageIndex: index,
                                        pageBounds: page.bounds(for: .cropBox).size,
                                        rotation: Int(page.rotation), size: Self.displaySize,
                                        requestOnMiss: false) {
            imageView.image = image
            imageView.isHidden = false
        } else {
            imageView.image = nil
            imageView.isHidden = false
            // 使用固定白底占位，不用旋转的 ProgressView，避免滚动时出现闪烁。
            if !requested {
                requested = true
                let distance = abs(index - tab.currentPageIndex)
                let priority = max(0, 100 - distance * 10)
                thumbnails.request(documentID: tab.id, data: data, pageIndex: index,
                                   pageBounds: page.bounds(for: .cropBox).size,
                                   rotation: Int(page.rotation), size: Self.displaySize,
                                   priority: priority)
            }
        }
    }
}
