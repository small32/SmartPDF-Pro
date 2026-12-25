import SwiftUI
import WebKit

@MainActor
final class FB2HTMLCache: ObservableObject {
    /// 每个 FB2 文档只生成一次 HTML：导出会遍历全部章节并对内嵌图片做 Base64 编码。
    let html: String
    init(book: FB2Book) { self.html = book.exportHTML() }
}

struct FB2ReaderView: View {
    @StateObject private var cache: FB2HTMLCache
    let storageKey: String?

    init(book: FB2Book, storageKey: String? = nil) {
        _cache = StateObject(wrappedValue: FB2HTMLCache(book: book))
        self.storageKey = storageKey
    }

    var body: some View {
        OfflineBookWebView(html: cache.html, storageKey: storageKey)
    }
}

struct OfflineBookWebView: NSViewRepresentable {
    let html: String
    let storageKey: String?

    func makeNSView(context: Context) -> WKWebView {
        context.coordinator.loadIfNeeded(html: html)
        return context.coordinator.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.loadIfNeeded(html: html)
    }

    func makeCoordinator() -> FB2HTMLCoordinator {
        FB2HTMLCoordinator(storageKey: storageKey)
    }
}

final class FB2HTMLCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    private let storageKey: String?
    private var loaded = false
    private var scrollReporterInstalled = false
    private(set) var scrollRestoreCount = 0

    init(storageKey: String?) {
        self.storageKey = storageKey
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // 书籍内容是不可信输入：禁止页面脚本执行；原生滚动进度由宿主 evaluateJavaScript 完成。
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let handler = WeakScriptMessageHandler()
        configuration.userContentController.add(handler, name: "fb2Scroll")
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebContentGuard.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        handler.target = self
    }

    func loadIfNeeded(html: String) {
        guard !loaded else { return }
        loaded = true
        scrollReporterInstalled = false
        scrollRestoreCount = 0
        webView.loadHTMLString(html, baseURL: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView,
              message.frameInfo.isMainFrame,
              scrollReporterInstalled,
              let key = storageKey,
              let fraction = message.body as? Double else { return }
        UserDefaults.standard.set(min(max(fraction, 0), 1), forKey: "SmartPDFPro.FB2Scroll.\(key)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, !scrollReporterInstalled else { return }
        scrollReporterInstalled = true
        webView.evaluateJavaScript("""
        (function(){var t=null;function send(){var h=document.documentElement;var hgt=Math.max(1,h.scrollHeight-(window.innerHeight||0));window.webkit.messageHandlers.fb2Scroll.postMessage((window.scrollY||h.scrollTop||0)/hgt);}window.addEventListener('scroll',function(){if(t)return;t=setTimeout(function(){t=null;send();},300);});})();
        """, completionHandler: nil)
        guard let key = storageKey else { return }
        let saved = UserDefaults.standard.double(forKey: "SmartPDFPro.FB2Scroll.\(key)")
        guard saved > 0.02 else { return }
        scrollRestoreCount += 1
        webView.evaluateJavaScript("window.scrollTo(0, Math.max(0, (document.documentElement.scrollHeight - (window.innerHeight || 0)) * \(saved)));", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let scheme = navigationAction.request.url?.scheme?.lowercased() else {
            decisionHandler(.cancel)
            return
        }
        if scheme == "file" || scheme == "about" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}