import AppKit
import SwiftUI
import Testing
@testable import SmartPDFPro

@MainActor
@Suite("更新面板", .enabled(if: ProcessInfo.processInfo.environment["SMARTPDF_WINDOW_TESTS"] == "1"))
struct UpdatePanelTests {
    @Test func presentingStartupNoticeDoesNotCheckTwiceWithoutDocuments() async throws {
        _ = NSApplication.shared
        let service = UpdateService()
        let store = DocumentStore()
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        service.preferences = Preferences(defaults: defaults)
        var checks = 0
        service.releaseFetcher = {
            checks += 1
            return [UpdateRelease(tagName: "swift-v99.0.0", name: "SmartPDF Pro 99", body: "本次更新说明", htmlURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/tag/swift-v99.0.0")!, draft: false, prerelease: false, assets: [])]
        }
        service.onAutomaticUpdateFound = { store.isUpdatePanelPresented = true }
        await service.check(automatic: true)
        try #require(store.tabs.isEmpty && store.isUpdatePanelPresented)
        let host = NSHostingView(rootView: UpdateView(service: service).environmentObject(store))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.visibleRect.width >= 500)
        #expect(host.visibleRect.height > 200)
        #expect(checks == 1)
    }
}
