import SwiftUI
import WebKit

enum WebContentGuard {
    static let script = """
    (function(){
      function isExternal(u){try{var p=new URL(u,location.href);return p.protocol==='http:'||p.protocol==='https:';}catch(e){return false;}}
      var tags='img,script,iframe,embed,object,link,source,video,audio,track';
      var attrs=['src','href','data','poster','srcset','xlink:href'];
      function scrub(el){
        if(!el||el.nodeType!==1||!el.getAttribute)return;
        if(tags.indexOf(el.tagName.toLowerCase())<0)return;
        attrs.forEach(function(a){var v=el.getAttribute(a);if(v&&isExternal(v))el.removeAttribute(a);});
      }
      function scrubAll(){document.querySelectorAll(tags).forEach(scrub);}
      function observe(){
        if(!document.documentElement)return;
        new MutationObserver(function(muts){
          muts.forEach(function(m){
            if(!m.addedNodes)return;
            m.addedNodes.forEach(function(n){
              scrub(n);
              if(n.querySelectorAll)n.querySelectorAll(tags).forEach(scrub);
            });
          });
        }).observe(document.documentElement,{childList:true,subtree:true});
      }
      if(document.readyState==='loading'){
        document.addEventListener('DOMContentLoaded',function(){scrubAll();observe();});
      }else{scrubAll();observe();}
      var origFetch=window.fetch;
      window.fetch=function(input){
        var u=typeof input==='string'?input:(input&&input.url);
        if(u&&isExternal(u))return Promise.reject(new TypeError('Remote loading is disabled'));
        return origFetch.apply(this,arguments);
      };
      var origOpen=XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open=function(m,u){
        if(isExternal(String(u)))throw new Error('Remote loading is disabled');
        return origOpen.apply(this,arguments);
      };
    })();
    """
}

enum EPUBReadingPosition {
    static func savedChapterIndex(key: String) -> Int? {
        UserDefaults.standard.object(forKey: chapterKey(key)) as? Int
    }

    static func saveChapterIndex(_ index: Int, key: String) {
        UserDefaults.standard.set(index, forKey: chapterKey(key))
    }

    static func savedScrollFraction(key: String, chapterIndex: Int) -> Double {
        let map = UserDefaults.standard.dictionary(forKey: scrollKey(key)) as? [String: Double]
        return map?["\(chapterIndex)"] ?? 0
    }

    static func saveScrollFraction(_ fraction: Double, key: String, chapterIndex: Int) {
        var map = UserDefaults.standard.dictionary(forKey: scrollKey(key)) as? [String: Double] ?? [:]
        map["\(chapterIndex)"] = fraction
        UserDefaults.standard.set(map, forKey: scrollKey(key))
    }

    private static func chapterKey(_ key: String) -> String {
        "SmartPDFPro.EPUBPosition.\(key)"
    }

    private static func scrollKey(_ key: String) -> String {
        "SmartPDFPro.EPUBScroll.\(key)"
    }
}

struct EPUBReaderView: View {
    @ObservedObject var tab: DocumentTab
    let book: EPUBBook
    private final class WarningState: ObservableObject { @Published var show = false }
    @StateObject private var warningState = WarningState()

    private var storageKey: String { tab.url.absoluteString }
    private var chapterIndex: Int { tab.bookChapterIndex }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    tab.selectBookChapter(chapterIndex - 1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(chapterIndex <= 0)
                .help("上一章")

                Button {
                    tab.isSidebarPresented = true
                } label: {
                    HStack(spacing: 4) {
                        Text(book.chapters.indices.contains(chapterIndex) ? book.chapters[chapterIndex].title : "目录")
                            .lineLimit(1)
                        Image(systemName: "list.bullet")
                    }
                    .frame(maxWidth: 320)
                }
                .buttonStyle(.plain)
                .help("打开左侧目录")

                Button {
                    tab.selectBookChapter(chapterIndex + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(chapterIndex >= book.chapters.count - 1)
                .help("下一章")

                Text("第 \(chapterIndex + 1) / \(book.chapters.count) 章")
                    .fixedSize()

                Spacer()

                if !book.warnings.isEmpty {
                    Button {
                        warningState.show.toggle()
                    } label: {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.orange)
                    }
                    .help("解析警告 \(book.warnings.count) 条")
                    .popover(isPresented: $warningState.show) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(book.warnings, id: \.self) { warning in
                                    Text(warning).font(.caption)
                                }
                            }
                            .padding(10)
                        }
                        .frame(maxWidth: 360)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            ChapterWebView(
                tab: tab,
                book: book,
                chapterIndex: chapterIndex,
                storageKey: storageKey,
                targetFragment: tab.bookAnchorFragment,
                navigationNonce: tab.bookNavigationNonce
            )
        }
    }
}

private struct ChapterWebView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab
    let book: EPUBBook
    let chapterIndex: Int
    let storageKey: String?
    var targetFragment: String? = nil
    var navigationNonce: Int = 0

    func makeNSView(context: Context) -> WKWebView {
        // 先异步安装解析前离线规则，安装完成后 coordinator 才加载最新待处理章节。
        let coordinator = context.coordinator
        Task { @MainActor in
            await coordinator.installOfflineProtection()
        }
        return coordinator.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let observedTab = self.tab
        coordinator.onChapterNavigation = { [weak observedTab] target, fragment in
            // 章节内链由 WebView 自己处理，同步标签的目录高亮与跳转代次。
            guard let observedTab else { return 0 }
            observedTab.bookChapterIndex = target
            observedTab.bookAnchorFragment = fragment
            observedTab.bookNavigationNonce &+= 1
            return observedTab.bookNavigationNonce
        }
        Task { @MainActor in
            coordinator.sync(to: chapterIndex, fragment: targetFragment, nonce: navigationNonce)
        }
    }

    func makeCoordinator() -> ChapterWebViewCoordinator {
        ChapterWebViewCoordinator(book: book, storageKey: storageKey, initialChapterIndex: chapterIndex)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: ChapterWebViewCoordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
    }
}

/// EPUB 离线内容规则：在 WebKit 解析 HTML 发出子资源请求之前就阻断 http/https，
/// 覆盖 <img>/<link>/CSS url()/字体/媒体/脚本等，不依赖 DOMContentLoaded 之后的脚本清洗。
enum EPUBOfflineRules {
    static let identifier = "SmartPDFPro-EPUBOffline-v1"
    static let rulesJSON = """
    [{"trigger":{"url-filter":"^https?://","resource-types":["image","style-sheet","script","font","media","fetch","websocket","other"]},"action":{"type":"block"}}]
    """

    /// 从共享编译器获取或编译规则列表。失败时返回 nil，调用方必须阻止书籍加载（不能降级为联网）。
    static func compiledRuleList() async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        if let existing = try? await store.contentRuleList(forIdentifier: identifier) {
            return existing
        }
        return try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON)
    }
}

final class ChapterWebViewCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static func scrollReporter(generation: UInt64) -> String {
        """
        (function(){
          var token=\(generation);
          var t=null;
          function send(){
            var h=document.documentElement;
            var hgt=Math.max(1,h.scrollHeight-(window.innerHeight||0));
            window.webkit.messageHandlers.epubScroll.postMessage({token:token,fraction:(window.scrollY||h.scrollTop||0)/hgt});
          }
          window.addEventListener('scroll',function(){if(t)return;t=setTimeout(function(){t=null;send();},300);});
        })();
        """
    }

    let webView: WKWebView
    private let book: EPUBBook
    private let storageKey: String?
    private let contentController = WKUserContentController()
    private var currentChapterIndex = -1
    private(set) var currentNavigation: WKNavigation?
    private(set) var scrollGeneration: UInt64 = 0
    private var scrollReporterInstalled = false
    private(set) var pendingRestoreFraction: Double = 0
    private var pendingChapterIndex: Int?
    private var pendingFragment: String?
    private var pendingNonce = 0
    private(set) var lastNavigationNonce = -1
    var onChapterNavigation: ((Int, String?) -> Int)?
    private var ruleListInstalled = false
    /// 离线规则编译失败时禁止加载任何章节，避免以无保护 WebView 访问远程资源。
    private(set) var protectionFailed = false
    /// 仅供测试注入规则编译结果；默认使用真实 WKContentRuleListStore。
    var compileOfflineRules: () async -> WKContentRuleList? = EPUBOfflineRules.compiledRuleList

    init(book: EPUBBook, storageKey: String?, initialChapterIndex: Int? = nil) {
        self.book = book
        self.storageKey = storageKey
        pendingChapterIndex = initialChapterIndex
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // 书籍内容是不可信输入：禁止页面脚本执行；原生滚动进度由宿主 evaluateJavaScript 完成。
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController = contentController
        let handler = WeakScriptMessageHandler()
        contentController.add(handler, name: "epubScroll")
        contentController.addUserScript(WKUserScript(
            source: WebContentGuard.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        handler.target = self
    }

    /// 安装解析前离线规则；安装完成前不加载章节，完成后消费最新待处理章节。
    @MainActor
    func installOfflineProtection() async {
        if let rules = await compileOfflineRules() {
            contentController.add(rules)
            ruleListInstalled = true
            if let target = pendingChapterIndex {
                pendingChapterIndex = nil
                let fragment = pendingFragment
                let nonce = pendingNonce
                pendingFragment = nil
                // sync→loadChapter 会把 fragment 写回 pendingFragment 供 didFinish 滚动，
                // 因此必须在调用前清空，不能在调用后抹掉它。
                sync(to: target, fragment: fragment, nonce: nonce)
            }
        } else {
            ruleListInstalled = false
            protectionFailed = true
            pendingChapterIndex = nil
        }
    }

    @MainActor
    func sync(to index: Int, fragment: String? = nil, nonce: Int = 0) {
        guard book.chapters.indices.contains(index) else { return }
        guard ruleListInstalled else {
            pendingChapterIndex = index
            pendingFragment = fragment
            pendingNonce = nonce
            return
        }
        if index == currentChapterIndex {
            guard nonce != lastNavigationNonce else { return }
            lastNavigationNonce = nonce
            pendingFragment = fragment
            if let fragment { scrollToFragment(fragment) }
            else { webView.evaluateJavaScript("window.scrollTo(0, 0);", completionHandler: nil) }
            return
        }
        lastNavigationNonce = nonce
        loadChapter(index, fragment: fragment)
    }

    @MainActor
    private func loadChapter(_ index: Int, fragment: String? = nil) {
        guard book.chapters.indices.contains(index), index != currentChapterIndex else { return }
        currentChapterIndex = index
        pendingFragment = fragment
        scrollGeneration &+= 1
        scrollReporterInstalled = false
        let chapter = book.chapters[index]
        pendingRestoreFraction = storageKey
            .map { EPUBReadingPosition.savedScrollFraction(key: $0, chapterIndex: index) } ?? 0
        if let key = storageKey {
            EPUBReadingPosition.saveChapterIndex(index, key: key)
        }
        currentNavigation = webView.loadFileURL(chapter.fileURL, allowingReadAccessTo: book.rootURL)
    }

    /// 仅为测试暴露当前导航状态：是否已挂载离线规则、是否因规则不可用而拒绝加载。
    @MainActor var isOfflineProtected: Bool { ruleListInstalled }
    @MainActor var isProtectionFailed: Bool { protectionFailed }

    private func isCurrentChapterURL(_ url: URL?) -> Bool {
        guard let url, book.chapters.indices.contains(currentChapterIndex) else { return false }
        return url.standardizedFileURL.path == book.chapters[currentChapterIndex].fileURL.standardizedFileURL.path
    }

    @MainActor
    func recordScroll(fraction: Double, token: UInt64, frameURL: URL?, isMainFrame: Bool) {
        guard isMainFrame,
              token == scrollGeneration,
              scrollReporterInstalled,
              isCurrentChapterURL(frameURL),
              let key = storageKey else { return }
        EPUBReadingPosition.saveScrollFraction(min(max(fraction, 0), 1), key: key, chapterIndex: currentChapterIndex)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView,
              let body = message.body as? [String: Any],
              let fraction = body["fraction"] as? Double,
              let token = (body["token"] as? NSNumber)?.uint64Value else { return }
        Task { @MainActor in
            self.recordScroll(fraction: fraction, token: token,
                              frameURL: message.frameInfo.request.url,
                              isMainFrame: message.frameInfo.isMainFrame)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 仅消费由 loadChapter 发起且仍为当前导航的完成回调；
        // 旧导航或同 URL 的外部导航不得清掉新章节的 pendingRestoreFraction。
        guard webView === self.webView,
              let nav = navigation, nav === currentNavigation,
              isCurrentChapterURL(webView.url) else { return }
        if !scrollReporterInstalled {
            scrollReporterInstalled = true
            webView.evaluateJavaScript(Self.scrollReporter(generation: scrollGeneration), completionHandler: nil)
        }
        if let fragment = pendingFragment {
            pendingFragment = nil
            pendingRestoreFraction = 0
            scrollToFragment(fragment)
            return
        }
        let fraction = pendingRestoreFraction
        pendingRestoreFraction = 0
        guard fraction > 0.02 else { return }
        let script = "window.scrollTo(0, Math.max(0, (document.documentElement.scrollHeight - (window.innerHeight || 0)) * \(fraction)));"
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    @MainActor
    private func scrollToFragment(_ fragment: String) {
        let data = (try? JSONEncoder().encode(fragment)) ?? Data("\"\"".utf8)
        let literal = String(data: data, encoding: .utf8) ?? "\"\""
        let script = """
        (function(){
          var id = \(literal);
          var el = document.getElementById(id) || document.getElementsByName(id)[0];
          if (el) { el.scrollIntoView({block: 'start'}); }
        })();
        """
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === currentNavigation { currentNavigation = nil }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme?.lowercased() == "file" else {
            decisionHandler(.cancel)
            return
        }
        guard navigationAction.sourceFrame.isMainFrame,
              let target = book.chapters.firstIndex(where: { $0.fileURL.standardizedFileURL.path == url.standardizedFileURL.path }) else {
            decisionHandler(.allow)
            return
        }
        let fragment = url.fragment.map { $0.removingPercentEncoding ?? $0 }
        if target != currentChapterIndex {
            // 章节内链交给 sync 统一处理，保留 #锚点并同步目录高亮。
            decisionHandler(.cancel)
            let nonce = onChapterNavigation?(target, fragment) ?? (lastNavigationNonce + 1)
            Task { @MainActor in self.sync(to: target, fragment: fragment, nonce: nonce) }
            return
        }
        if let fragment {
            decisionHandler(.cancel)
            _ = onChapterNavigation?(target, fragment)
            Task { @MainActor in self.scrollToFragment(fragment) }
            return
        }
        decisionHandler(.allow)
    }
}

final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}