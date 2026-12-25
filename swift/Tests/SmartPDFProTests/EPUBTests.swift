import Foundation
import Testing
@testable import SmartPDFPro

@Suite("EPUB 解析与阅读位置")
struct EPUBTests {
    private let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples")

    // MARK: - 包构造工具

    private func createRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EPUBTest-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func put(_ text: String, _ relativePath: String, in root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makePackage(_ files: [String: String], label: String = "pkg") throws -> URL {
        let root = try createRoot(label)
        for (path, content) in files.sorted(by: { $0.key < $1.key }) {
            try put(content, path, in: root)
        }
        return root
    }

    private func container(opfPath: String = "OEBPS/content.opf") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
          <rootfiles>
            <rootfile full-path="\(opfPath)" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
    }

    private func opf(manifest: String, spine: String, title: String = "测试书籍", language: String = "zh", version: String = "3.0") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="\(version)" unique-identifier="bid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="bid">test-book</dc:identifier>
            <dc:title>\(title)</dc:title>
            <dc:language>\(language)</dc:language>
          </metadata>
          <manifest>
        \(manifest)
          </manifest>
          <spine>
        \(spine)
          </spine>
        </package>
        """
    }

    private func chapter(_ heading: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>页面标题</title></head>
        <body><h1>\(heading)</h1><p>章节正文。</p></body>
        </html>
        """
    }

    private func captureEPUBError(_ block: () throws -> Void) -> EPUBParseError? {
        do {
            try block()
            return nil
        } catch let error as EPUBParseError {
            return error
        } catch {
            return nil
        }
    }

    // MARK: - 测试

    @Test func demoSampleLoads() throws {
        let root = try DocumentArchive.extract(samples.appendingPathComponent("demo.epub"))
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try EPUBLibrary.load(rootURL: root)
        #expect(book.bookTitle == "MuPDF image page height repro")
        #expect(book.language == "en")
        #expect(book.warnings.isEmpty)
        #expect(book.chapters.count == 1)
        let chapter = try #require(book.chapters.first)
        // demo.epub 没有 TOC，标题回退到章节页的首个 heading。
        #expect(chapter.title == "MuPDF image page height repro")
        #expect(chapter.fileURL.lastPathComponent == "content.xhtml")
        #expect(FileManager.default.fileExists(atPath: chapter.fileURL.path))
        #expect(book.readingChapters.count == 1)
    }

    @Test func spineOrderAndNavTitles() throws {
        let root = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: """
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="extra" href="extra.xhtml" media-type="application/xhtml+xml"/>
                """,
                spine: """
                <itemref idref="c1"/>
                <itemref idref="c2"/>
                <itemref idref="extra" linear="no"/>
                """
            ),
            "OEBPS/nav.xhtml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <head><title>目录</title></head>
            <body>
            <nav epub:type="toc">
              <ol>
                <li><a href="ch1.xhtml">导航第一章</a></li>
                <li><a href="ch2.xhtml">导航第二章</a></li>
              </ol>
            </nav>
            <nav epub:type="page-list">
              <ol>
                <li><a href="ch1.xhtml#p5">第 5 页</a></li>
              </ol>
            </nav>
            </body>
            </html>
            """,
            "OEBPS/ch1.xhtml": chapter("页面第一章"),
            "OEBPS/ch2.xhtml": chapter("页面第二章"),
            "OEBPS/extra.xhtml": chapter("附加页"),
        ], label: "spine")
        defer { try? FileManager.default.removeItem(at: root) }

        let book = try EPUBLibrary.load(rootURL: root)
        #expect(book.bookTitle == "测试书籍")
        #expect(book.language == "zh")
        // 章节顺序跟随 spine 而不是 manifest 的书写顺序。
        #expect(book.chapters.map(\.id) == ["c1", "c2", "extra"])
        // TOC 标题优先于页面 heading；page-list 不干扰 toc 标题。
        #expect(book.chapters.map(\.title) == ["导航第一章", "导航第二章", "附加页"])
        #expect(book.readingChapters.map(\.id) == ["c1", "c2"])
        #expect(book.warnings.isEmpty)
    }

    @Test func ncxTitles() throws {
        let root = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: """
                <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                """,
                spine: """
                <itemref idref="c1"/>
                <itemref idref="c2"/>
                """,
                title: "NCX 书籍",
                version: "2.0"
            ),
            "OEBPS/toc.ncx": """
            <?xml version="1.0" encoding="UTF-8"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
              <head><meta name="dtb:uid" content="uid"/></head>
              <docTitle><text>NCX 书籍</text></docTitle>
              <navMap>
                <navPoint id="np1" playOrder="1">
                  <navLabel><text>NCX 第一章</text></navLabel>
                  <content src="ch1.xhtml"/>
                </navPoint>
                <navPoint id="np2" playOrder="2">
                  <navLabel><text>NCX 第二章</text></navLabel>
                  <content src="ch2.xhtml"/>
                </navPoint>
              </navMap>
            </ncx>
            """,
            "OEBPS/ch1.xhtml": chapter("页面第一章"),
            "OEBPS/ch2.xhtml": chapter("页面第二章"),
        ], label: "ncx")
        defer { try? FileManager.default.removeItem(at: root) }

        let book = try EPUBLibrary.load(rootURL: root)
        #expect(book.bookTitle == "NCX 书籍")
        #expect(book.chapters.map(\.title) == ["NCX 第一章", "NCX 第二章"])
    }

    @Test func nestedNavBuildsHierarchicalTOCWithFragments() throws {
        let root = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: """
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                """,
                spine: """
                <itemref idref="c1"/>
                <itemref idref="c2"/>
                """
            ),
            "OEBPS/nav.xhtml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <body>
              <nav epub:type="toc">
                <ol>
                  <li><a href="ch1.xhtml">第一章</a>
                    <ol>
                      <li><a href="ch1.xhtml#sec1">第一节</a></li>
                      <li><a href="ch1.xhtml#sec2">第二节</a></li>
                    </ol>
                  </li>
                  <li><a href="ch2.xhtml">第二章</a></li>
                </ol>
              </nav>
              <nav epub:type="page-list"><ol><li><a href="ch1.xhtml#p1">第 1 页</a></li></ol></nav>
            </body>
            </html>
            """,
            "OEBPS/ch1.xhtml": chapter("页面第一章"),
            "OEBPS/ch2.xhtml": chapter("页面第二章"),
        ], label: "nested-nav")
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try EPUBLibrary.load(rootURL: root)
        #expect(book.toc.count == 2)
        let first = try #require(book.toc.first)
        #expect(first.title == "第一章")
        #expect(first.chapterIndex == 0)
        #expect(first.fragment == nil)
        #expect(first.children.map(\.title) == ["第一节", "第二节"])
        #expect(first.children.map(\.fragment) == ["sec1", "sec2"])
        #expect(first.children.allSatisfy { $0.chapterIndex == 0 })
        #expect(book.toc[1].title == "第二章")
        #expect(book.toc[1].chapterIndex == 1)
    }

    @Test func nestedNCXBuildsHierarchicalTOC() throws {
        let root = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: """
                <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                """,
                spine: "<itemref idref=\"c1\"/>",
                version: "2.0"
            ),
            "OEBPS/toc.ncx": """
            <?xml version="1.0" encoding="UTF-8"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
              <navMap>
                <navPoint id="np1" playOrder="1">
                  <navLabel><text>卷一</text></navLabel>
                  <content src="ch1.xhtml"/>
                  <navPoint id="np1-1" playOrder="2">
                    <navLabel><text>卷一·第一节</text></navLabel>
                    <content src="ch1.xhtml#part1"/>
                  </navPoint>
                </navPoint>
              </navMap>
            </ncx>
            """,
            "OEBPS/ch1.xhtml": chapter("页面第一章"),
        ], label: "nested-ncx")
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try EPUBLibrary.load(rootURL: root)
        #expect(book.toc.count == 1)
        let rootEntry = try #require(book.toc.first)
        #expect(rootEntry.title == "卷一")
        #expect(rootEntry.children.map(\.title) == ["卷一·第一节"])
        #expect(rootEntry.children.first?.fragment == "part1")
        #expect(rootEntry.children.first?.chapterIndex == 0)
    }

    @Test func relativePathsAndPercentEncoding() throws {
        let root = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: """
                <item id="c1" href="../Text%20ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="%E7%AC%AC%20%E4%BA%8C%20%E7%AB%A0.xhtml" media-type="application/xhtml+xml"/>
                <item id="c3" href="../Text/ch3.xhtml" media-type="application/xhtml+xml"/>
                """,
                spine: """
                <itemref idref="c1"/>
                <itemref idref="c2"/>
                <itemref idref="c3"/>
                """
            ),
            "Text ch1.xhtml": chapter("百分号章节"),
            "OEBPS/第 二 章.xhtml": chapter("中文章节"),
            "Text/ch3.xhtml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><body><p>没有标题。</p></body></html>
            """,
        ], label: "paths")
        defer { try? FileManager.default.removeItem(at: root) }

        let book = try EPUBLibrary.load(rootURL: root)
        #expect(book.warnings.isEmpty)
        let paths = book.chapters.map(\.fileURL.path)
        #expect(paths.count == 3)
        #expect(paths[0].hasSuffix("/Text ch1.xhtml"))
        #expect(paths[1].hasSuffix("/第 二 章.xhtml"))
        #expect(paths[2].hasSuffix("/Text/ch3.xhtml"))
        #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0) })
        // 无 TOC 且无 heading 时回退到文件名。
        #expect(book.chapters.map(\.title) == ["百分号章节", "中文章节", "ch3"])
    }

    @Test func rejectsPathsOutsidePackage() throws {
        let root = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: """
                <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="evil" href="../../escape.xhtml" media-type="application/xhtml+xml"/>
                <item id="abs" href="/etc/hosts" media-type="application/xhtml+xml"/>
                """,
                spine: """
                <itemref idref="c1"/>
                <itemref idref="evil"/>
                <itemref idref="abs"/>
                """
            ),
            "OEBPS/ch1.xhtml": chapter("正常章节"),
        ], label: "traversal")
        defer { try? FileManager.default.removeItem(at: root) }

        let book = try EPUBLibrary.load(rootURL: root)
        // 越界与绝对路径的章节被跳过并给出中文警告。
        #expect(book.chapters.map(\.id) == ["c1"])
        #expect(book.warnings.count == 2)
        #expect(book.warnings.joined(separator: "|").contains("越出包目录"))

        let outside = try makePackage([
            "META-INF/container.xml": container(opfPath: "../../outside.opf"),
        ], label: "outside")
        defer { try? FileManager.default.removeItem(at: outside) }
        let error = captureEPUBError { _ = try EPUBLibrary.load(rootURL: outside) }
        #expect(error != nil)
        if case .missingPackage(let path)? = error {
            #expect(path == "../../outside.opf")
            #expect(error?.errorDescription?.contains("找不到出版物文件") == true)
        } else {
            Issue.record("期望 missingPackage，实际是 \(String(describing: error))")
        }
    }

    @Test func brokenPackagesReportChineseErrors() throws {
        let noContainer = try createRoot("nocontainer")
        defer { try? FileManager.default.removeItem(at: noContainer) }
        #expect(captureEPUBError { _ = try EPUBLibrary.load(rootURL: noContainer) }?
            .errorDescription?.contains("找不到 META-INF/container.xml") == true)

        let badContainer = try makePackage([
            "META-INF/container.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
              <rootfiles/>
            </container>
            """
        ], label: "badcontainer")
        defer { try? FileManager.default.removeItem(at: badContainer) }
        #expect(captureEPUBError { _ = try EPUBLibrary.load(rootURL: badContainer) }?
            .errorDescription?.contains("没有有效的 rootfile 条目") == true)

        let missingOPF = try makePackage([
            "META-INF/container.xml": container()
        ], label: "missingopf")
        defer { try? FileManager.default.removeItem(at: missingOPF) }
        #expect(captureEPUBError { _ = try EPUBLibrary.load(rootURL: missingOPF) }?
            .errorDescription?.contains("找不到出版物文件 OEBPS/content.opf") == true)

        let corruptOPF = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": "<package xmlns=\"http://www.idpf.org/2007/opf\"><metadata>"
        ], label: "corruptopf")
        defer { try? FileManager.default.removeItem(at: corruptOPF) }
        #expect(captureEPUBError { _ = try EPUBLibrary.load(rootURL: corruptOPF) }?
            .errorDescription?.contains("无法解析 EPUB 的 OPF 元数据文件") == true)

        let emptySpine = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(manifest: "", spine: "")
        ], label: "emptyspine")
        defer { try? FileManager.default.removeItem(at: emptySpine) }
        #expect(captureEPUBError { _ = try EPUBLibrary.load(rootURL: emptySpine) }?
            .errorDescription?.contains("spine 中没有任何可读章节") == true)

        let unknownRef = try makePackage([
            "META-INF/container.xml": container(),
            "OEBPS/content.opf": opf(
                manifest: "<item id=\"c1\" href=\"ch1.xhtml\" media-type=\"application/xhtml+xml\"/>",
                spine: "<itemref idref=\"ghost\"/>"
            ),
            "OEBPS/ch1.xhtml": chapter("第一章"),
        ], label: "unknownref")
        defer { try? FileManager.default.removeItem(at: unknownRef) }
        let unknownError = captureEPUBError { _ = try EPUBLibrary.load(rootURL: unknownRef) }
        #expect(unknownError?.errorDescription?.contains("spine 中没有任何可读章节") == true)
    }

    @Test func readingPositionPersistence() throws {
        let key = "test-\(UUID().uuidString)"
        EPUBReadingPosition.saveChapterIndex(2, key: key)
        EPUBReadingPosition.saveScrollFraction(0.35, key: key, chapterIndex: 2)
        #expect(EPUBReadingPosition.savedChapterIndex(key: key) == 2)
        #expect(abs(EPUBReadingPosition.savedScrollFraction(key: key, chapterIndex: 2) - 0.35) < 0.001)
    }
}