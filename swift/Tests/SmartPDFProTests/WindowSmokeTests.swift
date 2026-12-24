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

    private static func makeThumbnailTestPDF(pageCount: Int) throws -> Data {
        let document = PDFDocument()
        for index in 0..<pageCount {
            let page = PDFPage()
            document.insert(page, at: index)
        }
        return try #require(document.dataRepresentation())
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
        coordinator.reloadLayout()
        try await waitFor { list.visibleTiles().count >= 3 }
        let firstTiles = Dictionary(uniqueKeysWithValues: list.visibleTiles().map { ($0.index, ObjectIdentifier($0)) })
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 3600))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.contentView.needsDisplay = true
        try await waitFor { list.visibleTiles().contains { $0.index >= 21 } }
        let scrolledTiles = list.visibleTiles()
        #expect(!scrolledTiles.isEmpty && scrolledTiles.allSatisfy { $0.window === window })
        #expect(scrolledTiles.allSatisfy { $0.frame.height > 150 })
        let secondTiles = Dictionary(uniqueKeysWithValues: scrolledTiles.map { ($0.index, ObjectIdentifier($0)) })
        #expect(secondTiles != firstTiles)
        #expect(list.currentPage == tab.currentPageIndex)
    }
}
