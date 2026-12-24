import AppKit
import PDFKit
import SwiftUI
import Testing
import WebKit
@testable import SmartPDFPro

@MainActor
@Suite("真实阅读窗口", .enabled(if: ProcessInfo.processInfo.environment["SMARTPDF_WINDOW_TESTS"] == "1"))
struct WindowSmokeTests {
    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = descendant(type, in: child) { return match }
        }
        return nil
    }

    private static func makeThumbnailTestPDF(pageCount: Int, width: CGFloat = 400, height: CGFloat = 600) throws -> Data {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        for _ in 0..<pageCount {
            context.beginPage(mediaBox: &box)
            context.setFillColor(CGColor(gray: 0.8, alpha: 1))
            context.fill(CGRect(x: 40, y: 40, width: width - 80, height: height - 80))
            context.endPage()
        }
        context.closePDF()
        return data as Data
    }

    private func waitFor(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NSError(domain: "窗口状态等待超时，调用行", code: line) }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    @Test func windowSmokeSwitchesXPSAndMOBI() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("page.xps")
        let book = folder.appendingPathComponent("book.mobi")
        try XPSReaderTests.clippedPageFixture().write(to: page)
        try MobiFixture.mobiBook(.init(textChunks: ["<html><body><p>窗口正文验证</p></body></html>"], title: "测试书")).write(to: book)
        let xps = DocumentService.shared.makeTab(for: page)
        let mobi = DocumentService.shared.makeTab(for: book)
        defer { mobi.cleanupTempDirectory() }
        try #require(xps.pageCount == 1 && mobi.mobiHTML != nil)
        let store = DocumentStore()
        store.tabs = [xps, mobi]
        store.activeTabID = xps.id
        let host = NSHostingView(rootView: ContentView().environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 960, height: 680), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "SmartPDF Pro 窗口测试"
        window.contentView = host
        window.order(.below, relativeTo: 0)
        window.displayIfNeeded()
        defer { window.close() }
        try await waitFor { window.isVisible && descendant(BackgroundPDFReaderNSView.self, in: host) != nil }
        let reader = try #require(descendant(BackgroundPDFReaderNSView.self, in: host))
        host.layoutSubtreeIfNeeded()
        reader.layoutSubtreeIfNeeded()
        try await waitFor {
            let strip = reader.documentView
            let rect = strip.visibleRect
            guard rect.width > 200, rect.height > 200,
                  let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(rect.width), pixelsHigh: Int(rect.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let graphics = NSGraphicsContext(bitmapImageRep: image) else { return false }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            graphics.cgContext.translateBy(x: -rect.minX, y: rect.maxY)
            graphics.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: graphics.cgContext, flipped: true)
            strip.draw(rect)
            NSGraphicsContext.restoreGraphicsState()
            for y in stride(from: 0, to: image.pixelsHigh, by: 8) {
                for x in stride(from: 0, to: image.pixelsWide, by: 8) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.redComponent > 0.85, color.greenComponent < 0.15, color.blueComponent < 0.15 { return true }
                }
            }
            return false
        }
        store.activeTabID = mobi.id
        try await waitFor { descendant(WKWebView.self, in: host)?.isLoading == false && reader.window == nil }
        let web = try #require(descendant(WKWebView.self, in: host))
        try await waitFor { web.url != nil && !web.isLoading && web.visibleRect.width > 200 }
        let content = try await web.evaluateJavaScript("document.body.innerText") as? String
        #expect(content?.contains("窗口正文验证") == true)
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        store.activeTabID = xps.id
        try await waitFor { web.window == nil && descendant(BackgroundPDFReaderNSView.self, in: host)?.window === window }
    }

    @Test func sidebarHasBookmarksAndThumbnailTabsWithThirdOfWindowLimit() async throws {
        _ = NSApplication.shared
        let data = try Self.makeThumbnailTestPDF(pageCount: 5)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sidebar-tabs.pdf")
        try data.write(to: url)
        let tab = DocumentService.shared.makeTab(for: url)
        #expect(tab.pdfDocument != nil)
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let host = NSHostingView(rootView: ContentView().environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor { window.isVisible && descendant(BackgroundPDFReaderNSView.self, in: host) != nil }
        #expect(tab.isSidebarPresented && !tab.isBookmarkPanelPresented)
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) != nil }
        #expect(!tab.isBookmarkPanelPresented, "打开 PDF 默认应显示缩略图标签，不能同时堆叠书签面板")
        #expect(SidebarPanelView.widthLimit(windowWidth: 1200) == 400)
        #expect(SidebarPanelView.widthLimit(windowWidth: 600) == 200)
        #expect(SidebarPanelView.widthLimit(windowWidth: 3000) == 1000)
        #expect(SidebarPanelView.widthLimit(windowWidth: 240) == 80)
        let initial = try #require(descendant(ThumbnailScrollView.self, in: host))
        initial.layoutSubtreeIfNeeded()
        func splitViews(_ v: NSView) -> [NSSplitView] {
            (v as? NSSplitView).map { [$0] } ?? v.subviews.flatMap(splitViews)
        }
        let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        split.setPosition(390, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        #expect(split.arrangedSubviews[0].frame.width <= 401)
        split.setPosition(650, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        let draggedSidebarWidth = split.arrangedSubviews[0].frame.width
        #expect(draggedSidebarWidth <= 401, "拖动侧栏不得突破 1/3：\(split.arrangedSubviews.map(\.frame))")
        let draggedList = try #require(initial.documentView as? ThumbnailListView)
        let draggedImageWidth = try #require(draggedList.visibleTiles().first).displayedImageSize.width
        let sidebarImageLimit = max(1, draggedList.frame.width - 2 * ThumbnailListView.horizontalMargin)
        #expect(draggedImageWidth <= sidebarImageLimit && draggedImageWidth >= sidebarImageLimit - 2,
                "缩略图图片应占满窗口 1/3 栏内边距后宽度：\(draggedImageWidth)，侧栏=\(draggedSidebarWidth)，内容=\(draggedList.frame.width)")
        tab.sidebarWidth = draggedSidebarWidth
        split.setPosition(390, ofDividerAt: 0)
        #expect(initial.frame.width <= 401, "1200 宽窗口侧栏不得大于约 1/3：\(initial.frame)")
        tab.sidebarWidth = 400
        tab.selectSidebarTab(.bookmarks)
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) == nil }
        #expect(tab.isSidebarPresented && tab.isBookmarkPanelPresented && tab.sidebarTab == .bookmarks)
        tab.selectSidebarTab(.thumbnails)
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) != nil }
        #expect(tab.isSidebarPresented && !tab.isBookmarkPanelPresented && tab.sidebarTab == .thumbnails)
        let restore = try #require(descendant(ThumbnailScrollView.self, in: host))
        restore.layoutSubtreeIfNeeded()
        var width = restore.frame.width
        #expect(width <= 401, "即便状态请求 400pt，窗口 1/3 上限仍生效：\(width)")
        window.setContentSize(NSSize(width: 720, height: 760))
        host.layoutSubtreeIfNeeded()
        restore.layoutSubtreeIfNeeded()
        width = restore.frame.width
        #expect(width <= 241, "窗口变窄后侧栏应立即收缩到 1/3：\(width)")
        let narrowSplit = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        narrowSplit.setPosition(350, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        #expect(narrowSplit.arrangedSubviews[0].frame.width <= 241,
                "窄窗口拖动侧栏不得突破 1/3：\(narrowSplit.arrangedSubviews.map(\.frame))")
        let narrowList = try #require(restore.documentView as? ThumbnailListView)
        let narrowImageWidth = try #require(narrowList.visibleTiles().first).displayedImageSize.width
        let narrowSidebar = narrowSplit.arrangedSubviews[0].frame.width
        let narrowContentCap = max(1, narrowList.frame.width - 2 * ThumbnailListView.horizontalMargin)
        #expect(narrowImageWidth <= narrowContentCap && narrowImageWidth >= min(120, max(1, narrowContentCap - 2)),
                "窄窗口缩略图图片应随侧栏 1/3 上限缩小：\(narrowImageWidth)，栏=\(narrowSidebar)，内容=\(narrowList.frame.width)")
        tab.toggleBookmarkSidebar()
        try await waitFor { tab.isSidebarPresented && tab.sidebarTab == .bookmarks }
        tab.toggleBookmarkSidebar()
        #expect(!tab.isSidebarPresented)
        tab.toggleSidebar()
        #expect(tab.isSidebarPresented)
    }

    @Test func thumbnailScrollingKeepsCurrentVisibleAndDoesNotRestartRows() async throws {
        _ = NSApplication.shared
        let data = try Self.makeThumbnailTestPDF(pageCount: 30)
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/thumbnail-scroll.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        let thumbnails = ThumbnailStore()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 150, height: 520))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        let list = ThumbnailListView(frame: .zero)
        let coordinator = ThumbnailsView.Coordinator(tab: tab, thumbnails: thumbnails)
        coordinator.scrollView = scroll
        coordinator.documentView = list
        list.coordinator = coordinator
        scroll.documentView = list
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 160, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        coordinator.startObserving()
        coordinator.reloadLayout(immediately: true)
        try await waitFor { list.visibleTiles().count >= 3 }
        let firstTiles = Dictionary(uniqueKeysWithValues: list.visibleTiles().map { ($0.index, ObjectIdentifier($0)) })
        let visibleClipHeight = scroll.contentView.bounds.height
        let targetY = CGFloat(24) * 170
        let maxOffset = max(0, list.frame.height - visibleClipHeight)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: min(targetY, maxOffset)))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.contentView.needsDisplay = true
        try await waitFor { list.visibleTiles().contains { $0.index >= 18 } }
        let scrolledTiles = list.visibleTiles()
        #expect(!scrolledTiles.isEmpty && scrolledTiles.allSatisfy { $0.window === window })
        #expect(scrolledTiles.allSatisfy { $0.frame.height > 150 })
        let secondTiles = Dictionary(uniqueKeysWithValues: scrolledTiles.map { ($0.index, ObjectIdentifier($0)) })
        #expect(secondTiles != firstTiles)
        #expect(list.currentPage == tab.currentPageIndex)
        func tileHasImage(_ tile: ThumbnailTile) -> Bool {
            let index = tile.index
            guard let page = tab.page(at: index), let data = tab.renderData else { return false }
            return thumbnails.image(documentID: tab.id, data: data, pageIndex: index,
                                    pageBounds: page.bounds(for: .cropBox).size,
                                    rotation: Int(page.rotation), size: tile.displayedImageSize,
                                    requestOnMiss: false) != nil
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while !scrolledTiles.contains(where: tileHasImage), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(scrolledTiles.contains(where: tileHasImage),
                "滚动到第 \(scrolledTiles.map(\.index)) 页后应至少一页实际取到缩略图缓存")
        scroll.contentView.layoutSubtreeIfNeeded()
        let visibleHeight = scroll.contentView.bounds.height
        let visibleY = scroll.contentView.bounds.minY
        for tile in scrolledTiles {
            let rect = tile.convert(tile.bounds, to: scroll.contentView)
            let intersects = rect.maxY > visibleY && rect.minY < visibleY + visibleHeight
            if intersects {
                #expect(!tile.isHidden && tile.frame.width > 0 && tile.frame.height > 100,
                        "滚动后视口内缩略图行必须可见且有尺寸：\(tile.index), \(tile.frame)")
            }
        }
        #expect(scrolledTiles.count >= 2, "滚动后应有多个可见缩略图行")
    }

    @Test func thumbnailSizeFollowsSidebarWidth() async throws {
        _ = NSApplication.shared
        let narrow = ThumbnailListView.geometryForTesting(width: 150)
        let wide = ThumbnailListView.geometryForTesting(width: 300)
        #expect(wide.image.width > narrow.image.width * 1.7)
        #expect(wide.image.height > narrow.image.height * 1.7)
        #expect(abs(wide.image.width / wide.image.height - 110.0 / 150.0) < 0.02)
        #expect(ThumbnailListView.geometryForTesting(width: 400, imageLimit: 200).image.width == 200)
        #expect(ThumbnailListView.geometryForTesting(width: 300, imageLimit: 400).image.width == 276)
        #expect(ThumbnailListView.geometryForTesting(width: 900, imageLimit: 300).image.width == 300)
        #expect(ThumbnailListView.contentHeight(forCount: 30, width: 300)
                > ThumbnailListView.contentHeight(forCount: 30, width: 150))

        let data = try Self.makeThumbnailTestPDF(pageCount: 12)
        let document = try #require(PDFDocument(data: data))
        #expect(document.page(at: 0)?.bounds(for: .cropBox).size == CGSize(width: 400, height: 600))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-resize-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("thumbnail-resize.pdf")
        try data.write(to: url)
        let tab = DocumentService.shared.makeTab(for: url)
        let store = ThumbnailStore()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 150, height: 480))
        scroll.contentView.postsBoundsChangedNotifications = true
        let list = ThumbnailListView(frame: .zero)
        let coordinator = ThumbnailsView.Coordinator(tab: tab, thumbnails: store)
        coordinator.scrollView = scroll
        coordinator.documentView = list
        scroll.documentView = list
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 160, height: 500),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        coordinator.startObserving()
        coordinator.reloadLayout(immediately: true)
        try #require(!list.visibleTiles().isEmpty)
        let firstTile = try #require(list.visibleTiles().first)
        let first = firstTile.frame.size
        let initialDeadline = ContinuousClock.now + .seconds(8)
        while !firstTile.hasDisplayedImage && ContinuousClock.now < initialDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(firstTile.hasDisplayedImage, "初始尺寸缩略图应从后台返回")
        scroll.setFrameSize(NSSize(width: 300, height: 480))
        coordinator.reloadLayout(immediately: true)
        let wideTile = try #require(list.visibleTiles().first)
        #expect(wideTile === firstTile)
        let second = wideTile.frame.size
        #expect(second.width > first.width * 1.7 && second.height > first.height * 1.7,
                "栏宽变化后缩略图应从 \(first) 增至 \(second)")
        let resizedDeadline = ContinuousClock.now + .seconds(8)
        while !wideTile.hasDisplayedImage && ContinuousClock.now < resizedDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(wideTile.hasDisplayedImage, "栏宽变大后同一行必须按新尺寸重新加载缩略图")
        scroll.setFrameSize(NSSize(width: 150, height: 480))
        coordinator.reloadLayout(immediately: true)
        let backTile = try #require(list.visibleTiles().first)
        #expect(backTile === firstTile)
        let back = backTile.frame.size
        let shrunkDeadline = ContinuousClock.now + .seconds(8)
        while !backTile.hasDisplayedImage && ContinuousClock.now < shrunkDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(back.width < second.width * 0.7 && back.width > 70 && backTile.hasDisplayedImage,
                "栏宽带回收缩后缩略图应缩回并显示：\(back) hasImage=\(backTile.hasDisplayedImage) size=\(backTile.displayedImageSize)")
    }
}
