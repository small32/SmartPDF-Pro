import Foundation
import Testing
import WebKit
@testable import SmartPDFPro

private func compileRealOfflineRules() async -> WKContentRuleList? {
    guard let store = WKContentRuleListStore.default() else { return nil }
    return try? await store.compileContentRuleList(
        forIdentifier: "SmartPDFPro-EPUBScroll-\(UUID().uuidString)",
        encodedContentRuleList: EPUBOfflineRules.rulesJSON
    )
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

@Suite("EPUB 解析前资源阻断", .serialized)
@MainActor
struct EPUBOfflineProtectionTests {
    private static let webTestsEnabled = ProcessInfo.processInfo.environment["PRINT_WEB_TESTS"] == "1"

    private func makeBook(files: [String: String]) throws -> EPUBBook {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EPUBOffline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (relative, content) in files {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        return try EPUBLibrary.load(rootURL: root)
    }

    @Test func protectionUnavailableBlocksChapterLoadingUntilRuleInstalled() throws {
        let book = try makeBook(files: [
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """,
            "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>t</dc:title></metadata><manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>
            """,
            "OEBPS/ch1.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>本地正文</p></body></html>"
        ])
        defer { try? FileManager.default.removeItem(at: book.rootURL) }
        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: nil)
        // 规则尚未安装：sync 必须只记下待加载章节，不能提前调用 loadFileURL。
        coordinator.sync(to: 0)
        #expect(!coordinator.isOfflineProtected)
        #expect(coordinator.webView.url == nil)
    }

    @Test func rapidChapterSwitchDuringRuleInstallationLoadsLatestChapter() async throws {
        let key = "epub-m6-\(UUID().uuidString)"
        let book = try makeBook(files: [
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """,
            "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>t</dc:title></metadata><manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/><item id="c3" href="ch3.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/></spine></package>
            """,
            "OEBPS/ch1.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>第一章</p></body></html>",
            "OEBPS/ch2.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>第二章</p></body></html>",
            "OEBPS/ch3.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>第三章</p></body></html>"
        ])
        defer { try? FileManager.default.removeItem(at: book.rootURL) }

        let store = try #require(WKContentRuleListStore.default())
        let rules = try #require(try? await store.compileContentRuleList(
            forIdentifier: "SmartPDFPro-EPUBM6-\(UUID().uuidString)",
            encodedContentRuleList: EPUBOfflineRules.rulesJSON
        ))
        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: key)
        let started = AsyncGate()
        let release = AsyncGate()
        coordinator.compileOfflineRules = {
            await started.open()
            await release.wait()
            return rules
        }

        // 模拟 makeNSView：规则安装前只登记初始章节。
        coordinator.sync(to: 0)
        #expect(EPUBReadingPosition.savedChapterIndex(key: key) == nil)

        let installTask = Task { await coordinator.installOfflineProtection() }
        await started.wait()
        // 安装期间快速切章，安装完成后必须加载最新待处理章节。
        coordinator.sync(to: 1)
        coordinator.sync(to: 2)
        await release.open()
        await installTask.value

        #expect(coordinator.isOfflineProtected)
        #expect(!coordinator.isProtectionFailed)
        #expect(EPUBReadingPosition.savedChapterIndex(key: key) == 2)
    }

    @Test(.disabled(if: !webTestsEnabled, "需要 PRINT_WEB_TESTS=1（真实 WebKit 实测）"))
    func remoteResourcesAreBlockedBeforeParsingWhileLocalContentRenders() async throws {
        let book = try makeBook(files: [
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """,
            "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>离线</dc:title></metadata><manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>
            """,
            "OEBPS/ch1.xhtml": """
            <html xmlns="http://www.w3.org/1999/xhtml"><head>
            <link rel="stylesheet" href="http://127.0.0.1:9/tracker.css"/>
            </head><body style="font-size:20px">
            <p id="local">本地正文仍可阅读</p>
            <img src="http://127.0.0.1:9/remote.png" width="20" height="20"/>
            <img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=" width="20" height="20"/>
            </body></html>
            """
        ])
        defer { try? FileManager.default.removeItem(at: book.rootURL) }
        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: nil)
        await coordinator.installOfflineProtection()
        #expect(coordinator.isOfflineProtected)
        #expect(!coordinator.isProtectionFailed)
        coordinator.sync(to: 0)
        let deadline = Date().addingTimeInterval(10)
        while coordinator.webView.isLoading && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        let text = try await coordinator.webView.evaluateJavaScript("document.getElementById('local') ? document.getElementById('local').textContent : ''") as? String
        #expect(text == "本地正文仍可阅读")
        // 远程图片在解析阶段即被内容规则阻断：自然宽度不会是 20，且本地 data URI 图片正常。
        let remoteWidth = try await coordinator.webView.evaluateJavaScript("document.images[0].naturalWidth") as? Int ?? -1
        let localWidth = try await coordinator.webView.evaluateJavaScript("document.images[1].naturalWidth") as? Int ?? -1
        #expect(remoteWidth == 0, "远程图片不应被加载解析，实际 naturalWidth=\\(remoteWidth)")
        #expect(localWidth == 1, "本地内嵌图片应正常加载，实际 naturalWidth=\\(localWidth)")
        // WebKit 不会把被内容规则拦截的资源加载成为文档内可访问图像；且脚本注入没有留下外链属性。
        let remoteSrc = try await coordinator.webView.evaluateJavaScript("document.images[0].getAttribute('src')") as? String
        #expect(remoteSrc == nil, "documentStart 清洗脚本应已移除远程 src 属性，实际=\\(String(describing: remoteSrc))")
    }

    private func makeTwoChapterBook(label: String) throws -> EPUBBook {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EPUBScroll-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = [
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """,
            "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>t</dc:title></metadata><manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>
            """,
            "OEBPS/ch1.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>第一章</p></body></html>",
            "OEBPS/ch2.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>第二章</p></body></html>",
        ]
        for (relative, content) in files {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        return try EPUBLibrary.load(rootURL: root)
    }

    @Test func staleAndSameURLNavigationsCannotConsumePendingScrollRestore() async throws {
        let key = "epub-stale-nav-\(UUID().uuidString)"
        let book = try makeTwoChapterBook(label: "nav")
        defer { try? FileManager.default.removeItem(at: book.rootURL) }
        EPUBReadingPosition.saveScrollFraction(0.75, key: key, chapterIndex: 0)
        EPUBReadingPosition.saveScrollFraction(0.6, key: key, chapterIndex: 1)
        defer {
            EPUBReadingPosition.saveScrollFraction(0, key: key, chapterIndex: 0)
            EPUBReadingPosition.saveScrollFraction(0, key: key, chapterIndex: 1)
        }

        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: key)
        coordinator.compileOfflineRules = { await compileRealOfflineRules() }
        await coordinator.installOfflineProtection()
        coordinator.sync(to: 0)
        let nav0 = try #require(coordinator.currentNavigation)
        #expect(coordinator.pendingRestoreFraction == 0.75)

        coordinator.sync(to: 1)
        let nav1 = try #require(coordinator.currentNavigation)
        #expect(coordinator.pendingRestoreFraction == 0.6)

        // 旧章节完成回调晚到：不得清零新章节的恢复位置。
        coordinator.webView(coordinator.webView, didFinish: nav0)
        #expect(coordinator.pendingRestoreFraction == 0.6)

        // 同 URL 的外部导航：仅靠 URL 比较的旧修复会误消费，WKNavigation 身份检查必须拒绝。
        let sameURLNav = coordinator.webView.loadFileURL(book.chapters[1].fileURL, allowingReadAccessTo: book.rootURL)
        coordinator.webView(coordinator.webView, didFinish: sameURLNav)
        #expect(coordinator.pendingRestoreFraction == 0.6)

        coordinator.webView(coordinator.webView, didFinish: nav1)
        #expect(coordinator.pendingRestoreFraction == 0)
    }

    @Test func staleScrollMessagesDoNotOverwriteCurrentChapterPosition() async throws {
        let key = "epub-stale-scroll-\(UUID().uuidString)"
        let book = try makeTwoChapterBook(label: "scroll")
        defer { try? FileManager.default.removeItem(at: book.rootURL) }

        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: key)
        coordinator.compileOfflineRules = { await compileRealOfflineRules() }
        await coordinator.installOfflineProtection()
        coordinator.sync(to: 0)
        let nav0 = try #require(coordinator.currentNavigation)
        coordinator.webView(coordinator.webView, didFinish: nav0)
        let generation0 = coordinator.scrollGeneration
        coordinator.recordScroll(fraction: 0.8, token: generation0,
                                 frameURL: book.chapters[0].fileURL, isMainFrame: true)
        #expect(abs(EPUBReadingPosition.savedScrollFraction(key: key, chapterIndex: 0) - 0.8) < 0.001)

        coordinator.sync(to: 1)
        let nav1 = try #require(coordinator.currentNavigation)
        coordinator.webView(coordinator.webView, didFinish: nav1)
        let generation1 = coordinator.scrollGeneration
        #expect(generation1 != generation0)

        // 上一章 300ms 去抖后迟到的滚动消息、旧 frame 地址、子帧消息都不能写入当前章节。
        coordinator.recordScroll(fraction: 0.9, token: generation0,
                                 frameURL: book.chapters[0].fileURL, isMainFrame: true)
        coordinator.recordScroll(fraction: 0.9, token: generation1,
                                 frameURL: book.chapters[0].fileURL, isMainFrame: true)
        coordinator.recordScroll(fraction: 0.9, token: generation1,
                                 frameURL: book.chapters[1].fileURL, isMainFrame: false)
        #expect(EPUBReadingPosition.savedScrollFraction(key: key, chapterIndex: 1) == 0)

        coordinator.recordScroll(fraction: 0.25, token: generation1,
                                 frameURL: book.chapters[1].fileURL, isMainFrame: true)
        #expect(abs(EPUBReadingPosition.savedScrollFraction(key: key, chapterIndex: 1) - 0.25) < 0.001)
        #expect(abs(EPUBReadingPosition.savedScrollFraction(key: key, chapterIndex: 0) - 0.8) < 0.001)
    }

    @Test(.enabled(if: Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func tocAnchorScrollsToTargetWithoutReloadingChapter() async throws {
        let body = "<div style=\"height:1600px\"></div><h2 id=\"sec2\">目标小节</h2><div style=\"height:600px\"></div>"
        let book = try makeBook(files: [
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """,
            "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>t</dc:title></metadata><manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>
            """,
            "OEBPS/ch1.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>"
        ])
        defer { try? FileManager.default.removeItem(at: book.rootURL) }
        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: nil)
        coordinator.compileOfflineRules = { await compileRealOfflineRules() }
        await coordinator.installOfflineProtection()
        coordinator.sync(to: 0, fragment: "sec2", nonce: 1)
        let deadline = Date().addingTimeInterval(5)
        while coordinator.webView.isLoading && Date() < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(coordinator.webView.url != nil)
        // 锚点脚本在 didFinish 中执行，等待一次主线程排空后读取滚动位置。
        var scrollY = 0.0
        let scrollDeadline = Date().addingTimeInterval(3)
        while Date() < scrollDeadline {
            scrollY = (try await coordinator.webView.evaluateJavaScript("window.scrollY") as? Double) ?? 0
            if scrollY > 1000 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(scrollY > 1000, "目录锚点应滚动到目标小节，实际 scrollY=\(scrollY)")
        let firstNavigation = coordinator.currentNavigation
        coordinator.sync(to: 0, fragment: "sec2", nonce: 2)
        #expect(coordinator.currentNavigation === firstNavigation, "同章节锚点跳转不应重新加载页面")
    }

    @Test(.enabled(if: Self.webTestsEnabled, "需要 PRINT_WEB_TESTS=1（WebKit 实测）"))
    func tocAnchorChosenDuringOfflineRuleInstallationIsPreserved() async throws {
        let body = "<div style=\"height:1600px\"></div><h2 id=\"sec2\">目标小节</h2><div style=\"height:600px\"></div>"
        let book = try makeBook(files: [
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """,
            "OEBPS/content.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>t</dc:title></metadata><manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>
            """,
            "OEBPS/ch1.xhtml": "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>"
        ])
        defer { try? FileManager.default.removeItem(at: book.rootURL) }
        let coordinator = ChapterWebViewCoordinator(book: book, storageKey: nil)
        coordinator.compileOfflineRules = { await compileRealOfflineRules() }
        // 规则尚未安装时点击目录锚点，先进入待处理状态。
        coordinator.sync(to: 0, fragment: "sec2", nonce: 1)
        await coordinator.installOfflineProtection()
        let deadline = Date().addingTimeInterval(5)
        while coordinator.webView.isLoading && Date() < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        var scrollY = 0.0
        let scrollDeadline = Date().addingTimeInterval(3)
        while Date() < scrollDeadline {
            scrollY = (try await coordinator.webView.evaluateJavaScript("window.scrollY") as? Double) ?? 0
            if scrollY > 1000 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(scrollY > 1000, "离线规则安装完成后不得抹掉待跳转锚点，实际 scrollY=\(scrollY)")
    }
}
