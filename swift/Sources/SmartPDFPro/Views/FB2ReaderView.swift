import SwiftUI
import WebKit

@MainActor
final class FB2HTMLCache: ObservableObject {
    /// 每个 FB2 文档只生成一次 HTML：导出会遍历全部章节并对内嵌图片做 Base64 编码。
    let html: String
    init(book: FB2Book) { self.html = book.exportHTMLWithTOC().html }
}

struct FB2ReaderView: View {
    @StateObject private var cache: FB2HTMLCache
    let storageKey: String?
    let targetFragment: String?
    let navigationNonce: Int

    init(book: FB2Book, storageKey: String? = nil, targetFragment: String? = nil, navigationNonce: Int = 0) {
        _cache = StateObject(wrappedValue: FB2HTMLCache(book: book))
        self.storageKey = storageKey
        self.targetFragment = targetFragment
        self.navigationNonce = navigationNonce
    }

    var body: some View {
        OfflineBookWebView(html: cache.html, storageKey: storageKey,
                           targetFragment: targetFragment, navigationNonce: navigationNonce)
    }
}

struct OfflineBookWebView: NSViewRepresentable {
    let html: String
    let storageKey: String?
    var targetFragment: String? = nil
    var navigationNonce: Int = 0

    func makeNSView(context: Context) -> WKWebView {
        context.coordinator.loadIfNeeded(html: html)
        return context.coordinator.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.loadIfNeeded(html: html)
        context.coordinator.sync(to: targetFragment, nonce: navigationNonce)
    }

    func makeCoordinator() -> FB2HTMLCoordinator {
        FB2HTMLCoordinator(storageKey: storageKey)
    }
}

final class FB2HTMLCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    private let storageKey: String?
    private var loaded = false
    private var didFinishLoad = false
    private var scrollReporterInstalled = false
    private(set) var scrollRestoreCount = 0
    private var lastNavigationNonce = -1
    private var pendingFragment: String?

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
        didFinishLoad = false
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
        didFinishLoad = true
        webView.evaluateJavaScript("""
        (function(){var t=null;function send(){var h=document.documentElement;var hgt=Math.max(1,h.scrollHeight-(window.innerHeight||0));window.webkit.messageHandlers.fb2Scroll.postMessage((window.scrollY||h.scrollTop||0)/hgt);}window.addEventListener('scroll',function(){if(t)return;t=setTimeout(function(){t=null;send();},300);});})();
        """, completionHandler: nil)
        if let fragment = pendingFragment {
            pendingFragment = nil
            scrollToFragment(fragment)
            return
        }
        guard let key = storageKey else { return }
        let saved = UserDefaults.standard.double(forKey: "SmartPDFPro.FB2Scroll.\(key)")
        guard saved > 0.02 else { return }
        scrollRestoreCount += 1
        webView.evaluateJavaScript("window.scrollTo(0, Math.max(0, (document.documentElement.scrollHeight - (window.innerHeight || 0)) * \(saved)));", completionHandler: nil)
    }

    @MainActor
    func sync(to fragment: String?, nonce: Int) {
        guard nonce != lastNavigationNonce else { return }
        lastNavigationNonce = nonce
        guard didFinishLoad else {
            pendingFragment = fragment
            return
        }
        if let fragment { scrollToFragment(fragment) }
        else { webView.evaluateJavaScript("window.scrollTo(0, 0);", completionHandler: nil) }
    }

    @MainActor
    private func scrollToFragment(_ fragment: String) {
        let data = (try? JSONEncoder().encode(fragment)) ?? Data("\"\"".utf8)
        let literal = String(data: data, encoding: .utf8) ?? "\"\""
        let script = """
        (function(){
          var id = \(literal);
          var el = document.getElementById(id) || document.getElementsByName(id)[0];
          if (el) {
            function jump(){
              var top = el.getBoundingClientRect().top + (window.scrollY || 0);
              if (top > 0) window.scrollTo(0, top);
            }
            jump();
            // 高负载下 WebKit 首次回调时布局可能尚未完成，延迟复核一次。
            setTimeout(jump, 120);
          }
        })();
        """
        webView.evaluateJavaScript(script, completionHandler: nil)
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