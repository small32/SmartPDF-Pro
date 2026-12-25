import AppKit
import CoreGraphics
import Testing
@testable import SmartPDFPro

@Suite("核心逻辑")
struct CoreLogicTests {
    @MainActor @Test func normalTerminationCleansOpenBooks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tab = DocumentTab(url: directory.appendingPathComponent("book.epub"), tempDirectory: directory)
        let store = DocumentStore()
        store.tabs = [tab]
        let delegate = AppDelegate()
        delegate.store = store
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(tab.tempDirectory == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func versionCompare() {
        #expect(VersionCompare.isNewer("0.6.1", than: "0.6.0"))
        #expect(!VersionCompare.isNewer("0.6.0", than: "0.6.0"))
        #expect(!VersionCompare.isNewer("0.5.9", than: "0.6.0"))
        #expect(!VersionCompare.isNewer("0.6.0-beta.1", than: "0.6.0"))
    }

    @Test func naturalSort() {
        let files = ["page10.png", "page2.png", "page1.png"]
        let sorted = files.sorted(by: NaturalSort.compare)
        #expect(sorted == ["page1.png", "page2.png", "page10.png"])
        #expect(NaturalSort.compare("page10.png", "page10000000000000000000.png"))
        #expect(NaturalSort.compare("page2.png", "page00010.png"))
    }

    @Test func finitePageSizeFallback() {
        let size = PageGeometry.finiteSize(CGSize(width: CGFloat.nan, height: -1))
        #expect(size.width == 612)
        #expect(size.height == 792)
    }

    @Test func rotationSnap() {
        #expect(PageGeometry.snappedRotation(60) == 90)
        #expect(PageGeometry.snappedRotation(350) == 0)
        #expect(PageGeometry.snappedRotation(180) == 180)
    }

    @Test func renderScaleClamp() {
        let scale = PageGeometry.clampScale(10, for: CGSize(width: 4000, height: 6000), maxSide: 2048, pixelBudget: 4_000_000)
        #expect(scale <= 2048.0 / 6000.0)
    }

    @Test func documentKindRouting() {
        #expect(DocumentKind(pathExtension: "PDF") == .pdf)
        #expect(DocumentKind(pathExtension: "cbz") == .cbz)
        #expect(DocumentKind(pathExtension: "unknown") == .unsupported)
        #expect(!DocumentKind(pathExtension: "djvu").isSupported)
    }
}
