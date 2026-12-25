import AppKit
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("文档打开和编辑")
struct DocumentIntegrationTests {
    private let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples")

    @Test(arguments: ["demo.epub", "demo.cbz", "sample.ofd", "multi-document.ofd"])
    func extractSamples(_ name: String) throws {
        let folder = try DocumentArchive.extract(samples.appendingPathComponent(name))
        defer { try? FileManager.default.removeItem(at: folder) }
        let entries = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        #expect(!entries.isEmpty)
        if name.hasSuffix("ofd") { #expect(entries.contains("OFD.xml")) }
        if name.hasSuffix("epub") { #expect(entries.contains("META-INF/container.xml")) }
    }

    @Test func rejectBrokenContainers() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try Data(contentsOf: samples.appendingPathComponent("demo.epub"))
        var malicious = source
        let original = Data("mimetype".utf8)
        while let range = malicious.range(of: original) { malicious.replaceSubrange(range, with: "../a.txt".utf8) }
        var symlink = source
        let central = try #require(source.range(of: Data([0x50, 0x4b, 1, 2])))
        symlink[central.lowerBound + 41] = 0xa0
        var corrupt = source
        corrupt[central.lowerBound + 16] ^= 1
        for data in [Data(), source.prefix(32), malicious, symlink, corrupt] {
            try data.write(to: url)
            #expect(throws: DocumentArchive.Failure.self) { try DocumentArchive.extract(url) }
        }
    }

    @Test @MainActor func comicAndImage() throws {
        let comic = DocumentService.shared.makeTab(for: samples.appendingPathComponent("demo.cbz"))
        defer { comic.cleanupTempDirectory() }
        #expect(comic.pageCount == 5)
        let data = try #require(comic.renderData)
        #expect(PDFDocument(data: data)?.pageCount == 5)
        let image = DocumentService.shared.makeTab(for: samples.appendingPathComponent("out-cbz-p0.png"))
        #expect(image.pageCount == 1)
        let svg = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).svg")
        defer { try? FileManager.default.removeItem(at: svg) }
        try "<svg xmlns='http://www.w3.org/2000/svg' width='90' height='60'><rect width='90' height='60' fill='red'/></svg>".write(to: svg, atomically: true, encoding: .utf8)
        let vector = DocumentService.shared.makeTab(for: svg)
        #expect(vector.kind == .svg)
        #expect(vector.pageCount == 1)
    }

    @Test @MainActor func cbzRejectsOversizedImageDimensions() throws {
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 9000, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bomb = try #require(image.representation(using: .png, properties: [:]))
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).cbz")
        let zip = XPSReaderTests.makeZipData(files: [("001.png", bomb)])
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }
        let tab = DocumentService.shared.makeTab(for: zipURL)
        defer { tab.cleanupTempDirectory() }
        #expect(tab.errorMessage?.contains("像素") == true)
        #expect(tab.pageCount == 0)
    }

    @Test func rejectCanonicalEquivalentDuplicatePaths() throws {
        let zip = XPSReaderTests.makeZipData(files: [
            ("caf\u{00E9}.txt", Data("a".utf8)),
            ("cafe\u{0301}.txt", Data("b".utf8)),
        ])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).zip")
        try zip.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: DocumentArchive.Failure.self) { try DocumentArchive.extract(url) }
    }

    @Test @MainActor func cbzRejectsExcessivePageCount() throws {
        let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
        let files = (0..<4097).map { (path: String(format: "p%04d.png", $0), data: tinyPNG) }
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).cbz")
        try XPSReaderTests.makeZipData(files: files).write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }
        let tab = DocumentService.shared.makeTab(for: zipURL)
        defer { tab.cleanupTempDirectory() }
        #expect(tab.errorMessage?.contains("上限") == true)
        #expect(tab.pageCount == 0)
    }

    @Test @MainActor func readingAndPrintSources() throws {
        let epub = DocumentService.shared.makeTab(for: samples.appendingPathComponent("demo.epub"))
        defer { epub.cleanupTempDirectory() }
        let book = try #require(epub.epub)
        #expect(!book.chapters.isEmpty)
        #expect(epub.printURLs == book.chapters.map(\.fileURL))
        #expect(epub.printURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).fb2")
        defer { try? FileManager.default.removeItem(at: input) }
        try "<FictionBook><body><section><p>测试段落</p></section></body></FictionBook>".write(to: input, atomically: true, encoding: .utf8)
        let fb2 = DocumentService.shared.makeTab(for: input)
        defer { fb2.cleanupTempDirectory() }
        let html = try #require(fb2.printURLs.first)
        #expect(try String(contentsOf: html, encoding: .utf8).contains("测试段落"))
        fb2.cleanupTempDirectory()
        #expect(!FileManager.default.fileExists(atPath: html.path))
        #expect(FileManager.default.fileExists(atPath: input.path))
    }

    @Test @MainActor func failedMutationLeavesDocumentClean() throws {
        let tab = DocumentService.shared.makeTab(for: samples.appendingPathComponent("demo.pdf"))
        let original = try #require(tab.renderData)
        let changed = tab.mutate {
            try PageEditService.crop(tab.pdfDocument!, page: 0, rect: CGRect(x: 0, y: 0, width: 0, height: 0))
        }
        #expect(!changed)
        #expect(tab.renderData == original)
        #expect(!tab.isDirty && !tab.canUndo)
        #expect(tab.errorMessage != nil)
    }

    @Test @MainActor func navigationAndHistory() throws {
        let tab = DocumentService.shared.makeTab(for: samples.appendingPathComponent("demo.pdf"))
        let original = try #require(tab.renderData)
        #expect(tab.pageCount == 6)
        tab.goToPage(99)
        #expect(tab.currentPageIndex == 5)
        #expect(!tab.isDirty && !tab.canUndo)
        tab.mutate { tab.page(at: 0)?.rotation = 90 }
        #expect(tab.isDirty && tab.canUndo)
        let edited = try #require(tab.renderData)
        #expect(PDFDocument(data: edited)?.page(at: 0)?.rotation == 90)
        tab.undo()
        #expect(tab.renderData == original)
        #expect(!tab.isDirty && tab.canRedo)
        tab.redo()
        #expect(tab.renderData == edited)
        #expect(tab.isDirty)
        tab.undo()
        tab.mutate { tab.page(at: 0)?.rotation = 180 }
        #expect(!tab.canRedo)
    }
}
