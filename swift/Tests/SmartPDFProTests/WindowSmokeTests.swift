import AppKit
import PDFKit
import SwiftUI
import Testing
import WebKit
@testable import SmartPDFPro

@MainActor
@Suite("真实阅读窗口", .enabled(if: ProcessInfo.processInfo.environment["SMARTPDF_WINDOW_TESTS"] == "1"))
struct WindowSmokeTests {
    private final class IsolatedPreferences {
        let name = UUID().uuidString
        let defaults: UserDefaults
        let preferences: Preferences

        init() {
            defaults = UserDefaults(suiteName: name)!
            preferences = Preferences(defaults: defaults)
        }

        deinit { defaults.removePersistentDomain(forName: name) }
    }

    private let isolated = IsolatedPreferences()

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

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var result: [T] = []
        if let match = view as? T { result.append(match) }
        for child in view.subviews { result.append(contentsOf: descendants(type, in: child)) }
        return result
    }

    private func splitViews(_ view: NSView) -> [NSSplitView] {
        (view as? NSSplitView).map { [$0] } ?? view.subviews.flatMap(splitViews)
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
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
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

    @Test func sidebarHasBookmarksAndThumbnailTabsWith450PointLimit() async throws {
        _ = NSApplication.shared
        let data = try Self.makeThumbnailTestPDF(pageCount: 5)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sidebar-tabs.pdf")
        try data.write(to: url)
        let tab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
        #expect(tab.pdfDocument != nil)
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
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
        #expect(SidebarPanelView.maximumWidth == 450)
        let initial = try #require(descendant(ThumbnailScrollView.self, in: host))
        initial.layoutSubtreeIfNeeded()
        func splitViews(_ v: NSView) -> [NSSplitView] {
            (v as? NSSplitView).map { [$0] } ?? v.subviews.flatMap(splitViews)
        }
        let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        split.setPosition(390, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        #expect(split.arrangedSubviews[0].frame.width <= 450)
        split.setPosition(650, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        let draggedSidebarWidth = split.arrangedSubviews[0].frame.width
        #expect(draggedSidebarWidth <= 450, "拖动侧栏不得超过 450 点：\(split.arrangedSubviews.map(\.frame))")
        let draggedList = try #require(initial.documentView as? ThumbnailListView)
        let draggedImageWidth = try #require(draggedList.visibleTiles().first).displayedImageSize.width
        let sidebarImageLimit = max(1, draggedList.frame.width - 2 * ThumbnailListView.horizontalMargin)
        #expect(draggedImageWidth <= sidebarImageLimit && draggedImageWidth >= sidebarImageLimit - 2,
                "缩略图图片应填满侧栏扣除边距后的宽度：\(draggedImageWidth)，侧栏=\(draggedSidebarWidth)，内容=\(draggedList.frame.width)")
        #expect(abs(tab.sidebarWidth - draggedSidebarWidth) <= 0.5,
                "实际拖动侧栏后状态必须回写真实宽度：\(tab.sidebarWidth) vs \(draggedSidebarWidth)")
        split.setPosition(390, ofDividerAt: 0)
        #expect(initial.frame.width <= 450, "宽窗口侧栏不得超过 450 点：\(initial.frame)")
        tab.sidebarWidth = 600
        tab.selectSidebarTab(.bookmarks)
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) == nil }
        #expect(tab.isSidebarPresented && tab.isBookmarkPanelPresented && tab.sidebarTab == .bookmarks)
        tab.selectSidebarTab(.thumbnails)
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) != nil }
        #expect(tab.isSidebarPresented && !tab.isBookmarkPanelPresented && tab.sidebarTab == .thumbnails)
        let restore = try #require(descendant(ThumbnailScrollView.self, in: host))
        restore.layoutSubtreeIfNeeded()
        var width = restore.frame.width
        #expect(width <= 450, "即便状态请求 600pt，450 点上限仍生效：\(width)")
        window.setContentSize(NSSize(width: 720, height: 760))
        host.layoutSubtreeIfNeeded()
        restore.layoutSubtreeIfNeeded()
        width = restore.frame.width
        #expect(width <= 450, "窗口变窄后侧栏不得超过 450 点：\(width)")
        let narrowSplit = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        narrowSplit.setPosition(500, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        #expect(narrowSplit.arrangedSubviews[0].frame.width == 450,
                "窄窗口侧栏最大宽度也应为 450 点：\(narrowSplit.arrangedSubviews.map(\.frame))")
        let narrowList = try #require(restore.documentView as? ThumbnailListView)
        let narrowImageWidth = try #require(narrowList.visibleTiles().first).displayedImageSize.width
        let narrowSidebar = narrowSplit.arrangedSubviews[0].frame.width
        let narrowContentCap = max(1, narrowList.frame.width - 2 * ThumbnailListView.horizontalMargin)
        #expect(narrowImageWidth <= narrowContentCap && narrowImageWidth >= min(120, max(1, narrowContentCap - 2)),
                "窄窗口缩略图应适配栏内宽度：\(narrowImageWidth)，栏=\(narrowSidebar)，内容=\(narrowList.frame.width)")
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

    @Test func clickingThumbnailSwitchesMainPage() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-click-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("six.pdf")
        try Self.makeThumbnailTestPDF(pageCount: 6).write(to: url)
        let tab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
        defer { tab.cleanupTempDirectory() }
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor {
            window.isVisible && descendants(ThumbnailTile.self, in: host).contains { $0.index == 3 }
                && descendant(BackgroundPDFReaderNSView.self, in: host) != nil
        }
        let tile = try #require(descendants(ThumbnailTile.self, in: host).first { $0.index == 3 })
        let reader = try #require(descendant(BackgroundPDFReaderNSView.self, in: host))
        #expect(tab.currentPageIndex == 0)
        let initialOriginY = reader.scrollView.contentView.bounds.origin.y
        let visibleTile = tile.convert(tile.bounds, to: nil).intersection(window.contentView!.bounds)
        #expect(visibleTile.height > 10)
        let clickPoint = NSPoint(x: visibleTile.midX, y: visibleTile.midY)
        #expect(tile.acceptsFirstMouse(for: nil))
        let hit = window.contentView?.hitTest(clickPoint)
        #expect(hit === tile, "真实窗口命中链应到达 tile \(tile.index)，实际=\(String(describing: hit))")
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: clickPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        hit?.mouseDown(with: event)
        try await waitFor { reader.scrollView.contentView.bounds.origin.y > initialOriginY + 100 }

        tab.viewMode = .single
        try await waitFor { reader.coordinator?.layout.frames.count == 1 && reader.coordinator?.layout.frames.first?.index == 3 }
        let safeSidebarRect = NSRect(x: 0, y: 0, width: window.contentView!.bounds.width,
                                     height: window.contentView!.bounds.height - 60)
        let singleTile = try #require(descendants(ThumbnailTile.self, in: host).first { tile in
            tile.index != 3 && tile.convert(tile.bounds, to: nil).intersection(safeSidebarRect).height > 40
        })
        let singleVisible = singleTile.convert(singleTile.bounds, to: nil).intersection(safeSidebarRect)
        #expect(singleVisible.height > 10)
        let singlePoint = NSPoint(x: singleVisible.midX, y: singleVisible.midY)
        let singleHit = window.contentView?.hitTest(singlePoint)
        #expect(singleHit === singleTile, "单页模式下真实命中链也应到达 tile \(singleTile.index)，实际=\(String(describing: singleHit)) point=\(singlePoint) tileInWindow=\(singleTile.convert(singleTile.bounds, to: nil))")
        let singleEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: singlePoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        singleHit?.mouseDown(with: singleEvent)
        #expect(tab.currentPageIndex == singleTile.index)
        try await waitFor { reader.coordinator?.layout.frames.first?.index == singleTile.index }
        #expect(reader.coordinator?.layout.frames.first?.index == singleTile.index,
                "单页模式下点击缩略图必须重建主阅读区为被点击的页")
    }

    @Test func thumbnailSidebarFollowsReaderScroll() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-follow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("many.pdf")
        try Self.makeThumbnailTestPDF(pageCount: 24).write(to: url)
        let tab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
        defer { tab.cleanupTempDirectory() }
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor {
            window.isVisible && descendant(BackgroundPDFReaderNSView.self, in: host) != nil
                && descendants(ThumbnailTile.self, in: host).count >= 2
        }
        let reader = try #require(descendant(BackgroundPDFReaderNSView.self, in: host))
        let thumbScroll = try #require(descendant(ThumbnailScrollView.self, in: host))
        let layout = try #require(reader.coordinator?.layout)
        let frame = try #require(layout.frames.first { $0.index == 15 })
        let viewportHeight = reader.scrollView.contentSize.height
        let targetY = min(max(frame.frame.midY - viewportHeight / 2, 0),
                          max(0, layout.documentSize.height - viewportHeight))
        reader.scrollView.contentView.scroll(to: CGPoint(x: 0, y: targetY))
        reader.scrollView.reflectScrolledClipView(reader.scrollView.contentView)
        try await waitFor { tab.currentPageIndex == 15 }
        try await waitFor { descendants(ThumbnailTile.self, in: host).contains { $0.index == 15 } }
        #expect(thumbScroll.contentView.bounds.origin.y > 100, "主阅读区滚到第 16 页时缩略图栏应跟随滚动")

        // 当前页未变时，用户手动滚动缩略图栏不应被强行拉回。
        thumbScroll.contentView.scroll(to: .zero)
        thumbScroll.reflectScrolledClipView(thumbScroll.contentView)
        try await Task.sleep(for: .milliseconds(150))
        #expect(thumbScroll.contentView.bounds.origin.y <= 1)

        // 手动滚动清掉跟随标记后，离开再回到同一页仍应重新居中。
        tab.currentPageIndex = 0
        try await waitFor { tab.currentPageIndex == 0 && reader.scrollView.contentView.bounds.origin.y < 100 }
        tab.currentPageIndex = 15
        let followDeadline = ContinuousClock.now + .seconds(5)
        while thumbScroll.contentView.bounds.origin.y <= 100, ContinuousClock.now < followDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(thumbScroll.contentView.bounds.origin.y > 100,
                "current=\(tab.currentPageIndex) thumbOrigin=\(thumbScroll.contentView.bounds.origin.y) visibleTiles=\(descendants(ThumbnailTile.self, in: host).map(\.index))")

        // 切换标签后页码观察器必须重绑，新文档的滚动也应带动缩略图栏。
        let secondTab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
        defer { secondTab.cleanupTempDirectory() }
        store.tabs.append(secondTab)
        store.activeTabID = secondTab.id
        try await Task.sleep(for: .milliseconds(120))
        try await waitFor { descendant(BackgroundPDFReaderNSView.self, in: host) != nil }
        // 切换标签后页码观察器必须重绑，新文档的翻页也应带动缩略图栏。
        let secondThumbScroll = try #require(descendant(ThumbnailScrollView.self, in: host))
        secondTab.currentPageIndex = 8
        try await waitFor { descendants(ThumbnailTile.self, in: host).contains { $0.index == 8 } }
        #expect(secondThumbScroll.contentView.bounds.origin.y > 100)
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
        let tab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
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

    @Test func sidebarDragWidthWritesBackAndRestoresAfterReexpand() async throws {
        _ = NSApplication.shared
        let data = try Self.makeThumbnailTestPDF(pageCount: 3)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sidebar-restore.pdf")
        try data.write(to: url)
        let tab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor { window.isVisible && descendant(ThumbnailScrollView.self, in: host) != nil }
        func splitViews(_ v: NSView) -> [NSSplitView] {
            (v as? NSSplitView).map { [$0] } ?? v.subviews.flatMap(splitViews)
        }
        let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        split.setPosition(420, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        let draggedWidth = split.arrangedSubviews[0].frame.width
        #expect(draggedWidth == 420)
        try await waitFor { abs(tab.sidebarWidth - draggedWidth) <= 0.5 }
        split.setPosition(650, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        let cappedWidth = split.arrangedSubviews[0].frame.width
        #expect(cappedWidth == SidebarPanelView.maximumWidth)
        try await waitFor { abs(tab.sidebarWidth - cappedWidth) <= 0.5 }
        tab.isSidebarPresented = false
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) == nil }
        tab.isSidebarPresented = true
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) != nil }
        host.layoutSubtreeIfNeeded()
        let restoredSplit = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        #expect(abs(restoredSplit.arrangedSubviews[0].frame.width - cappedWidth) <= 1,
                "收起再展开侧栏应从回写的拖动宽度恢复：\(restoredSplit.arrangedSubviews.map(\.frame))")
    }

    @Test func sidebarWidthRestoresPerTabWhenSwitchingDocuments() async throws {
        _ = NSApplication.shared
        let data = try Self.makeThumbnailTestPDF(pageCount: 3)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = directory.appendingPathComponent("a.pdf")
        let urlB = directory.appendingPathComponent("b.pdf")
        try data.write(to: urlA)
        try data.write(to: urlB)
        let tabA = DocumentService.shared.makeTab(for: urlA, preferences: isolated.preferences)
        let tabB = DocumentService.shared.makeTab(for: urlB, preferences: isolated.preferences)
        let store = DocumentStore()
        store.tabs = [tabA, tabB]
        store.activeTabID = tabA.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        func splitViews(_ v: NSView) -> [NSSplitView] {
            (v as? NSSplitView).map { [$0] } ?? v.subviews.flatMap(splitViews)
        }
        try await waitFor { window.isVisible && descendant(ThumbnailScrollView.self, in: host) != nil }
        let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        split.setPosition(420, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        #expect(split.arrangedSubviews[0].frame.width == 420)
        try await waitFor { abs(tabA.sidebarWidth - 420) <= 0.5 }

        store.activeTabID = tabB.id
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        split.setPosition(280, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        #expect(split.arrangedSubviews[0].frame.width == 280)
        try await waitFor { abs(tabB.sidebarWidth - 280) <= 0.5 }
        #expect(abs(tabA.sidebarWidth - 420) <= 0.5, "切换标签拖动不得覆盖另一标签的宽度")

        store.activeTabID = tabA.id
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(split.arrangedSubviews[0].frame.width - 420) <= 1 }
        #expect(abs(split.arrangedSubviews[0].frame.width - 420) <= 1,
                "切回第一个标签应恢复其拖动宽度：\(split.arrangedSubviews.map(\.frame))")
        tabA.isSidebarPresented = false
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) == nil }
        tabA.isSidebarPresented = true
        try await waitFor { descendant(ThumbnailScrollView.self, in: host) != nil }
        host.layoutSubtreeIfNeeded()
        #expect(abs(split.arrangedSubviews[0].frame.width - 420) <= 1,
                "收起再展开仍应恢复当前标签宽度：\(split.arrangedSubviews.map(\.frame))")
    }

    @Test func nonPDFDocumentBodyFollowsWindowWidthWithoutSidebar() async throws {
        _ = NSApplication.shared
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/no-sidebar.txt"), kind: .unsupported, errorMessage: "测试")
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        func splitViews(_ v: NSView) -> [NSSplitView] {
            (v as? NSSplitView).map { [$0] } ?? v.subviews.flatMap(splitViews)
        }
        try await waitFor {
            window.isVisible && (splitViews(host).first?.arrangedSubviews.count == 1) == true
                && (splitViews(host).first?.bounds.width ?? 0) > 0
        }
        let split = try #require(splitViews(host).first)
        let wide = split.arrangedSubviews[0].frame.width
        #expect(wide >= 880)
        window.setContentSize(NSSize(width: 620, height: 700))
        host.layoutSubtreeIfNeeded()
        #expect(abs(split.arrangedSubviews[0].frame.width - (window.contentView?.bounds.width ?? 0)) <= 1,
                "无侧栏时正文应随窗口变窄：\(split.arrangedSubviews.map(\.frame))")
        #expect(split.arrangedSubviews[0].frame.width < wide - 250)
    }

    @Test @MainActor func sidebarSplitPreservesEnvironmentObject() async throws {
        struct StoreProbe: View {
            @EnvironmentObject var store: DocumentStore
            let onResolve: (Int) -> Void
            var body: some View {
                Text("tabs=\(store.tabs.count)")
                    .background(Color.clear.onAppear { onResolve(store.tabs.count) })
            }
        }
        var resolved: Int?
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/env.txt"), kind: .unsupported, errorMessage: "测试")
        let store = DocumentStore()
        store.tabs = [tab]
        store.activeTabID = tab.id
        let split = SidebarSplitView(tab: tab, hasSidebar: false,
                                     sidebar: AnyView(EmptyView()),
                                     detail: AnyView(StoreProbe { resolved = $0 }))
        let host = NSHostingView(rootView: split.environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor { resolved == 1 }
        #expect(resolved == 1, "新 NSHostingView 内 @EnvironmentObject 必须可解析")
    }

    private static func makeTOCEPUBData() throws -> Data {
        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="bid">toc-test</dc:identifier><dc:title>目录测试书</dc:title><dc:language>zh</dc:language>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
            <item id="c3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/></spine>
        </package>
        """
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <body><nav epub:type="toc"><ol>
            <li><a href="ch1.xhtml">第一章</a><ol><li><a href="ch1.xhtml#s1">第一节</a></li></ol></li>
            <li><a href="ch2.xhtml">第二章</a></li>
            <li><a href="ch3.xhtml">第三章</a></li>
          </ol></nav></body>
        </html>
        """
        func chapter(_ title: String) -> String {
            "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>\(title)</title></head><body><h1>\(title)</h1><p>正文</p></body></html>"
        }
        return XPSReaderTests.makeZipData(files: [
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/nav.xhtml", Data(nav.utf8)),
            ("OEBPS/ch1.xhtml", Data(chapter("第一章").utf8)),
            ("OEBPS/ch2.xhtml", Data(chapter("第二章").utf8)),
            ("OEBPS/ch3.xhtml", Data(chapter("第三章").utf8)),
        ])
    }

    @Test func epubTOCSidebarSharesPDFWidthStrategyAndPersists() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("epub-toc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let epubURL = directory.appendingPathComponent("toc.epub")
        try Self.makeTOCEPUBData().write(to: epubURL)
        let tabA = DocumentService.shared.makeTab(for: epubURL, preferences: isolated.preferences)
        defer { tabA.cleanupTempDirectory() }
        let book = try #require(tabA.epub)
        #expect(book.toc.count == 3, "EPUB 应解析出三层 spine 目录")
        #expect(book.toc.first?.children.first?.title == "第一节")
        let store = DocumentStore()
        store.tabs = [tabA]
        store.activeTabID = tabA.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor { window.isVisible && descendant(WKWebView.self, in: host) != nil }
        let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        host.layoutSubtreeIfNeeded()
        #expect(abs(split.arrangedSubviews[0].frame.width - isolated.preferences.sidebarWidth) <= 1)

        split.setPosition(320, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(tabA.sidebarWidth - 320) <= 0.5 }
        #expect(abs(isolated.preferences.sidebarWidth - 320) <= 0.5)

        tabA.toggleSidebar()
        try await waitFor { abs(split.arrangedSubviews[0].frame.width - SidebarPanelView.collapsedWidth) <= 1 }
        tabA.toggleSidebar()
        try await waitFor { abs(split.arrangedSubviews[0].frame.width - 320) <= 1 }
        #expect(abs(tabA.sidebarWidth - 320) <= 0.5, "收起再展开不得污染 EPUB 侧栏宽度")

        let tabB = DocumentService.shared.makeTab(for: epubURL, preferences: isolated.preferences)
        defer { tabB.cleanupTempDirectory() }
        #expect(abs(tabB.sidebarWidth - 320) <= 0.5)
        store.tabs.append(tabB)
        store.activeTabID = tabB.id
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(split.arrangedSubviews[0].frame.width - 320) <= 1 }
        split.setPosition(260, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(tabB.sidebarWidth - 260) <= 0.5 }
        #expect(abs(tabA.sidebarWidth - 320) <= 0.5, "切换文档拖动不得覆盖另一标签的侧栏宽度")
        store.activeTabID = tabA.id
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(split.arrangedSubviews[0].frame.width - 320) <= 1 }
        let relaunched = Preferences(defaults: isolated.defaults)
        #expect(abs(relaunched.sidebarWidth - 260) <= 0.5, "EPUB 拖动后的宽度应持久化供重启与新文档使用")
    }

    @Test func fb2AndMOBIShareLeftTOCSidebarWidthStrategy() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("book-toc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fb2URL = directory.appendingPathComponent("book.fb2")
        let fb2XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
          <description><title-info><book-title>FB2 目录</book-title></title-info></description>
          <body><section><title>第一章</title><p>正文</p></section></body>
        </FictionBook>
        """
        try fb2XML.write(to: fb2URL, atomically: true, encoding: .utf8)
        let mobiURL = directory.appendingPathComponent("book.mobi")
        try Data(MobiFixture.mobiBook(.init(
            textChunks: ["<html><body><h1>第一章</h1><h2>第一节</h2></body></html>"],
            title: "MOBI 目录"
        ))).write(to: mobiURL)

        let fb2Tab = DocumentService.shared.makeTab(for: fb2URL, preferences: isolated.preferences)
        defer { fb2Tab.cleanupTempDirectory() }
        #expect(fb2Tab.pdfDocument == nil && !fb2Tab.tocEntries.isEmpty)
        let store = DocumentStore()
        store.tabs = [fb2Tab]
        store.activeTabID = fb2Tab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor { window.isVisible && descendant(WKWebView.self, in: host) != nil }
        let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
        host.layoutSubtreeIfNeeded()
        #expect(abs(split.arrangedSubviews[0].frame.width - isolated.preferences.sidebarWidth) <= 1)
        split.setPosition(300, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(fb2Tab.sidebarWidth - 300) <= 0.5 }
        #expect(abs(isolated.preferences.sidebarWidth - 300) <= 0.5)

        let mobiTab = DocumentService.shared.makeTab(for: mobiURL, preferences: isolated.preferences)
        defer { mobiTab.cleanupTempDirectory() }
        #expect(mobiTab.pdfDocument == nil && !mobiTab.tocEntries.isEmpty)
        store.tabs.append(mobiTab)
        store.activeTabID = mobiTab.id
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(split.arrangedSubviews[0].frame.width - 300) <= 1 }
        split.setPosition(240, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        try await waitFor { abs(mobiTab.sidebarWidth - 240) <= 0.5 }
        #expect(abs(fb2Tab.sidebarWidth - 300) <= 0.5)
        #expect(abs(isolated.preferences.sidebarWidth - 240) <= 0.5)

        let entry = try #require(mobiTab.tocEntries.first?.children.first)
        let nonce = mobiTab.bookNavigationNonce
        mobiTab.selectTOCEntry(entry)
        #expect(mobiTab.bookAnchorFragment == entry.fragment)
        #expect(mobiTab.bookNavigationNonce == nonce + 1)
    }

    @Test func pdfBackedFormatsUseSharedSidebar() async throws {
        _ = NSApplication.shared
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("format-sidebar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let svgURL = directory.appendingPathComponent("vector.svg")
        try "<svg xmlns='http://www.w3.org/2000/svg' width='90' height='60'><rect width='90' height='60' fill='red'/></svg>"
            .write(to: svgURL, atomically: true, encoding: .utf8)
        let xpsURL = directory.appendingPathComponent("page.xps")
        try XPSReaderTests.clippedPageFixture().write(to: xpsURL)
        let urls = [
            samples.appendingPathComponent("demo.cbz"),
            samples.appendingPathComponent("sample.ofd"),
            samples.appendingPathComponent("out-cbz-p0.png"),
            svgURL, xpsURL
        ]
        for url in urls {
            let tab = DocumentService.shared.makeTab(for: url, preferences: isolated.preferences)
            defer { tab.cleanupTempDirectory() }
            #expect(tab.errorMessage == nil && tab.pdfDocument != nil, "\(url.lastPathComponent) 应成功转换为 PDF 阅读")
            let store = DocumentStore()
            store.tabs = [tab]
            store.activeTabID = tab.id
            let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
            let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1100, height: 720),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.order(.below, relativeTo: 0)
            defer { window.close() }
            try await waitFor { window.isVisible && splitViews(host).contains { $0.arrangedSubviews.count == 2 } }
            let split = try #require(splitViews(host).first { $0.arrangedSubviews.count == 2 })
            host.layoutSubtreeIfNeeded()
            #expect(abs(split.arrangedSubviews[0].frame.width - isolated.preferences.sidebarWidth) <= 1,
                    "\(url.lastPathComponent) 应复用 PDF 侧栏宽度")
        }
    }

    @Test func sidebarDragPersistsToNewWindowAndSurvivesRelaunch() async throws {
        _ = NSApplication.shared
        let defaults = isolated.defaults
        let first = isolated.preferences
        #expect(first.sidebarWidth == 150)
        let data = try Self.makeThumbnailTestPDF(pageCount: 4)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-persist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = directory.appendingPathComponent("a.pdf")
        let urlB = directory.appendingPathComponent("b.pdf")
        try data.write(to: urlA)
        try data.write(to: urlB)

        let tabA = DocumentService.shared.makeTab(for: urlA, preferences: isolated.preferences)
        #expect(tabA.sidebarWidth == 150)
        let store1 = DocumentStore()
        store1.tabs = [tabA]
        store1.activeTabID = tabA.id
        let host1 = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store1))
        let window1 = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                               styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window1.isReleasedWhenClosed = false
        window1.contentView = host1
        window1.order(.below, relativeTo: 0)
        defer { window1.close() }
        try await waitFor { window1.isVisible && descendant(ThumbnailScrollView.self, in: host1) != nil }
        let split1 = try #require(splitViews(host1).first { $0.arrangedSubviews.count == 2 })
        host1.layoutSubtreeIfNeeded()
        #expect(split1.arrangedSubviews[0].frame.width == 150)

        split1.setPosition(340, ofDividerAt: 0)
        host1.layoutSubtreeIfNeeded()
        #expect(split1.arrangedSubviews[0].frame.width == 340)
        try await waitFor { abs(tabA.sidebarWidth - 340) <= 0.5 }
        #expect(first.sidebarWidth == 340)
        #expect(defaults.object(forKey: "view.sidebarWidth") as? Double == 340)

        window1.setContentSize(NSSize(width: 1000, height: 760))
        host1.layoutSubtreeIfNeeded()
        #expect(first.sidebarWidth == 340, "窗口自动布局不得覆盖已保存的拖动宽度")
        #expect(abs(tabA.sidebarWidth - 340) <= 0.5)
        tabA.isSidebarPresented = false
        try await waitFor { descendant(ThumbnailScrollView.self, in: host1) == nil }
        tabA.isSidebarPresented = true
        try await waitFor { descendant(ThumbnailScrollView.self, in: host1) != nil }
        host1.layoutSubtreeIfNeeded()
        let restored = try #require(splitViews(host1).first { $0.arrangedSubviews.count == 2 })
        #expect(abs(restored.arrangedSubviews[0].frame.width - 340) <= 1, "临时收起再展开应恢复 340 点")
        #expect(first.sidebarWidth == 340)

        let tabB = DocumentService.shared.makeTab(for: urlB, preferences: isolated.preferences)
        #expect(tabB.sidebarWidth == 340, "新打开文档应继承全局拖动宽度")
        store1.tabs.append(tabB)
        store1.activeTabID = tabB.id
        try await waitFor {
            guard let split = splitViews(host1).first(where: { $0.arrangedSubviews.count == 2 }),
                  let coordinator = split.delegate as? SidebarSplitView.Coordinator else { return false }
            return coordinator.tab === tabB && abs(split.arrangedSubviews[0].frame.width - 340) <= 1
        }
        let splitB = try #require(splitViews(host1).first { $0.arrangedSubviews.count == 2 })
        splitB.setPosition(260, ofDividerAt: 0)
        host1.layoutSubtreeIfNeeded()
        try await waitFor { abs(tabB.sidebarWidth - 260) <= 0.5 }
        #expect(first.sidebarWidth == 260)
        first.applyViewSettings(to: tabA)
        first.applyViewSettings(to: tabB)
        #expect(abs(tabA.sidebarWidth - 340) <= 0.5, "模拟切换标签不得覆盖已打开文档宽度")
        #expect(abs(tabB.sidebarWidth - 260) <= 0.5)

        let relaunched = Preferences(defaults: defaults)
        #expect(relaunched.sidebarWidth == 260)
        let reopened = DocumentService.shared.makeTab(for: urlA, preferences: relaunched)
        #expect(reopened.sidebarWidth == 260)
        let store2 = DocumentStore()
        store2.tabs = [reopened]
        store2.activeTabID = reopened.id
        let host2 = NSHostingView(rootView: ContentView(preferences: relaunched).environmentObject(store2))
        let window2 = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 1200, height: 760),
                               styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window2.isReleasedWhenClosed = false
        window2.contentView = host2
        window2.order(.below, relativeTo: 0)
        defer { window2.close() }
        try await waitFor { window2.isVisible && descendant(ThumbnailScrollView.self, in: host2) != nil }
        let split2 = try #require(splitViews(host2).first { $0.arrangedSubviews.count == 2 })
        host2.layoutSubtreeIfNeeded()
        #expect(abs(split2.arrangedSubviews[0].frame.width - 260) <= 1,
                "重启后真实新窗口应恢复上次拖动宽度：\(split2.arrangedSubviews.map(\.frame))")
        #expect(relaunched.sidebarWidth == 260)
        #expect(abs(reopened.sidebarWidth - 260) <= 0.5)
    }

    @Test func thumbnailListResetsScrollWhenSwitchingDocuments() async throws {
        _ = NSApplication.shared
        let longData = try Self.makeThumbnailTestPDF(pageCount: 30)
        let shortData = try Self.makeThumbnailTestPDF(pageCount: 10)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let longURL = directory.appendingPathComponent("long.pdf")
        let shortURL = directory.appendingPathComponent("short.pdf")
        try longData.write(to: longURL)
        try shortData.write(to: shortURL)
        let longTab = DocumentService.shared.makeTab(for: longURL, preferences: isolated.preferences)
        let shortTab = DocumentService.shared.makeTab(for: shortURL, preferences: isolated.preferences)
        let store = DocumentStore()
        store.tabs = [longTab, shortTab]
        store.activeTabID = longTab.id
        let host = NSHostingView(rootView: ContentView(preferences: isolated.preferences).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 1200, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        try await waitFor { window.isVisible && descendant(ThumbnailScrollView.self, in: host) != nil }
        let scroll = try #require(descendant(ThumbnailScrollView.self, in: host))
        scroll.layoutSubtreeIfNeeded()
        let longList = try #require(scroll.documentView as? ThumbnailListView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 2000))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitFor { longList.visibleTiles().contains { $0.index >= 10 } }
        store.activeTabID = shortTab.id
        try await waitFor {
            guard let current = descendant(ThumbnailScrollView.self, in: host),
                  let list = current.documentView as? ThumbnailListView,
                  !list.visibleTiles().isEmpty else { return false }
            return current.contentView.bounds.origin.y <= 0.5
        }
        let switched = try #require(descendant(ThumbnailScrollView.self, in: host))
        let tiles = (switched.documentView as? ThumbnailListView)?.visibleTiles() ?? []
        #expect(tiles.first?.index == 0)
    }
}
