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

final class EPUBReaderModel: ObservableObject {
    @Published var chapterIndex: Int
    @Published var showWarnings = false

    private let chapterCount: Int
    private let book: EPUBBook

    init(book: EPUBBook, storageKey: String?) {
        self.book = book
        chapterCount = book.chapters.count
        let saved = storageKey.flatMap { EPUBReadingPosition.savedChapterIndex(key: $0) } ?? 0
        chapterIndex = min(max(saved, 0), max(chapterCount - 1, 0))
    }

    var canGoPrevious: Bool { chapterIndex > 0 }
    var canGoNext: Bool { chapterIndex < chapterCount - 1 }

    func title(at index: Int) -> String {
        guard book.chapters.indices.contains(index) else { return "目录" }
        return book.chapters[index].title
    }

    func goTo(_ index: Int) {
        chapterIndex = min(max(index, 0), max(chapterCount - 1, 0))
    }
}

struct EPUBReaderView: View {
    let book: EPUBBook
    var storageKey: String? = nil

    @StateObject private var model: EPUBReaderModel

    init(book: EPUBBook, storageKey: String? = nil) {
        self.book = book
        self.storageKey = storageKey
        _model = StateObject(wrappedValue: EPUBReaderModel(book: book, storageKey: storageKey))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.goTo(model.chapterIndex - 1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canGoPrevious)
                .help("上一章")

                Menu {
                    ForEach(Array(book.chapters.enumerated()), id: \.offset) { index, chapter in
                        Button {
                            model.goTo(index)
                        } label: {
                            if index == model.chapterIndex {
                                Label(chapter.title, systemImage: "checkmark")
                            } else {
                                Text(chapter.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(model.title(at: model.chapterIndex))
                            .lineLimit(1)
                        Image(systemName: "list.bullet")
                    }
                }
                .menuStyle(.borderlessButton)
                .frame(maxWidth: 320)

                Button {
                    model.goTo(model.chapterIndex + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!model.canGoNext)
                .help("下一章")

                Text("第 \(model.chapterIndex + 1) / \(book.chapters.count) 章")
                    .fixedSize()

                Spacer()

                if !book.warnings.isEmpty {
                    Button {
                        model.showWarnings.toggle()
                    } label: {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.orange)
                    }
                    .help("解析警告 \(book.warnings.count) 条")
                    .popover(isPresented: $model.showWarnings) {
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
                book: book,
                chapterIndex: model.chapterIndex,
                storageKey: storageKey
            )
        }
    }
}

private struct ChapterWebView: NSViewRepresentable {
    let book: EPUBBook
    let chapterIndex: Int
    let storageKey: String?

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
        Task { @MainActor in
            coordinator.sync(to: chapterIndex)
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
                sync(to: target)
            }
        } else {
            ruleListInstalled = false
            protectionFailed = true
            pendingChapterIndex = nil
        }
    }

    @MainActor
    func sync(to index: Int) {
        guard book.chapters.indices.contains(index), index != currentChapterIndex else { return }
        guard ruleListInstalled else {
            pendingChapterIndex = index
            return
        }
        loadChapter(index)
    }

    @MainActor
    private func loadChapter(_ index: Int) {
        guard book.chapters.indices.contains(index), index != currentChapterIndex else { return }
        currentChapterIndex = index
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
        let fraction = pendingRestoreFraction
        pendingRestoreFraction = 0
        guard fraction > 0.02 else { return }
        let script = "window.scrollTo(0, Math.max(0, (document.documentElement.scrollHeight - (window.innerHeight || 0)) * \(fraction)));"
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
        if navigationAction.sourceFrame.isMainFrame,
           let target = book.chapters.firstIndex(where: { $0.fileURL.standardizedFileURL.path == url.standardizedFileURL.path }),
           target != currentChapterIndex {
            // 章节内链交给 sync 统一处理，避免页面已换章而阅读器状态仍停留在旧章节。
            decisionHandler(.cancel)
            Task { @MainActor in self.sync(to: target) }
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