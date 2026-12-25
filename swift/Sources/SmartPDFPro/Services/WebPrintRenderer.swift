import AppKit
import Foundation
import WebKit

/// 打印预检的单章排版估算：不像素化，仅测量内容高度、预计页数与逐页输出分辨率。
struct PrintChapterMeasurement: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    let contentHeightPt: CGFloat
    let pageCount: Int
    let scale: CGFloat
    let pixelWidth: Int
    /// 最高一页的像素高度（兼容旧调用）；逐页真实高度见 `pagePixelHeights`。
    let pixelHeight: Int
    /// 与 `pageCount` 对齐的逐页输出像素高度；最后一页常短于整页高度。
    let pagePixelHeights: [Int]
    /// 首屏真实排版快照（PNG），供打印预检面板展示首页缩略图；测量失败时可为 nil，不影响页数估算。
    let thumbnailPNG: Data?

    var dpi: Int { Int((scale * 72).rounded()) }
    /// 预检列表使用：逐页高度一致时写“每页”，否则明确给出整页与末页各自像素高度。
    var pixelSpecSummary: String {
        let unique = Set(pagePixelHeights)
        if unique.count <= 1 {
            return "\(pageCount) 页 · \(dpi) DPI · 每页 \(pixelWidth)×\(pagePixelHeights.first ?? pixelHeight) 像素"
        }
        let heights = pagePixelHeights.map(String.init).joined(separator: "/")
        return "\(pageCount) 页 · \(dpi) DPI · 各页 \(pixelWidth)×[\(heights)] 像素"
    }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

enum WebPrintRendererError: LocalizedError {
    case cancelled
    case timedOut
    case loadFailed(String)
    case snapshotFailed(String)
    case noPages

    var errorDescription: String? {
        switch self {
        case .cancelled: return "打印转换已取消。"
        case .timedOut: return "打印转换超时。"
        case .loadFailed(let reason): return "网页内容加载失败：\(reason)"
        case .snapshotFailed(let reason): return "网页内容快照失败：\(reason)"
        case .noPages: return "网页内容为空，无法生成打印页。"
        }
    }
}

/// 用 WKWebView 把 Web 内容（EPUB 章节 / FB2 / SVG / 已解包 HTML）离线渲染为可打印位图页。
/// - 全程在主线程运行（WebKit 要求），页面间让出执行权保持 UI 响应；
/// - http/https 一律拒绝，保证离线；file 资源经 loadFileURL 授权访问；
/// - 按页高把长内容分成视口图块，逐页快照；像素预算按每页尺寸计算，长章节不会被整章降采样。
@MainActor
final class WebPrintRenderer: NSObject {
    struct Options {
        /// 页面宽度 pt（同时作为 WebView 布局宽度）。
        var pageWidthPt: CGFloat = 612
        /// 输出页高 pt，超过即切片分页。
        var pageHeightPt: CGFloat = 792
        /// 常规栅格化比例（144 DPI），超预算时自动降采样。
        var scaleFactor: CGFloat = 2.0
        var loadTimeout: TimeInterval = 30
        var snapshotTimeout: TimeInterval = 60
    }

    private let options: Options
    private let isCancelled: () -> Bool

    init(options: Options = Options(), isCancelled: @escaping () -> Bool = { false }) {
        self.options = options
        self.isCancelled = isCancelled
        super.init()
    }

    /// 依次渲染每个 URL，逐页交给 onPage 写出后立即释放位图；完成后回调 (已完成章节数, 总章节数)。
    func render(
        urls: [URL],
        resourceRoot: URL?,
        onProgress: ((Int, Int) -> Void)? = nil,
        onPage: (PrintBitmapPage) throws -> Void
    ) async throws {
        let fileURLs = urls.filter { $0.isFileURL }
        guard !fileURLs.isEmpty else { throw WebPrintRendererError.noPages }
        var produced = 0
        for (index, url) in fileURLs.enumerated() {
            if isCancelled() { throw WebPrintRendererError.cancelled }
            try await render(url: url, resourceRoot: resourceRoot) { page in
                try onPage(page)
                produced += 1
            }
            onProgress?(index + 1, fileURLs.count)
            // 让出主线程，避免长转换冻结 UI。
            await Task.yield()
        }
        guard produced > 0 else { throw WebPrintRendererError.noPages }
    }

    /// 排版预检：只加载并测量各章节的内容高度与逐页输出分辨率，不生成整章位图。
    func measure(
        urls: [URL],
        resourceRoot: URL?,
        onProgress: ((Int, Int) -> Void)? = nil
    ) async throws -> [PrintChapterMeasurement] {
        let fileURLs = urls.filter { $0.isFileURL }
        guard !fileURLs.isEmpty else { throw WebPrintRendererError.noPages }
        var result: [PrintChapterMeasurement] = []
        result.reserveCapacity(fileURLs.count)
        for (index, url) in fileURLs.enumerated() {
            if isCancelled() { throw WebPrintRendererError.cancelled }
            let (loadURL, accessRoot) = try resolvedLoadURLAndRoot(url: url, resourceRoot: resourceRoot)
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            if let ruleList = await offlineRuleList() {
                configuration.userContentController.add(ruleList)
            } else {
                throw WebPrintRendererError.loadFailed("无法启用离线打印保护")
            }
            let webView = WKWebView(
                frame: CGRect(x: 0, y: 0, width: options.pageWidthPt, height: options.pageHeightPt),
                configuration: configuration
            )
            let navigation = NavigationProbe()
            webView.navigationDelegate = navigation
            defer { webView.navigationDelegate = nil }
            try await watch(timeout: options.loadTimeout) { completion in
                navigation.onDone = completion
                webView.loadFileURL(loadURL, allowingReadAccessTo: accessRoot)
            }
            let measured: Double? = try await watch(timeout: options.loadTimeout) { completion in
                webView.evaluateJavaScript(
                    "(function(){var d=document.documentElement,b=document.body;return Math.max(d?d.scrollHeight:0,d?d.offsetHeight:0,b?b.scrollHeight:0,b?b.offsetHeight:0);})()"
                ) { value, _ in completion(.success(value as? Double)) }
            }
            let contentHeight = measured.map { CGFloat($0) } ?? 0
            guard contentHeight.isFinite, contentHeight > 0 else {
                throw WebPrintRendererError.noPages
            }
            let heights = PrintPagination.sliceHeights(totalHeight: contentHeight, pageHeight: options.pageHeightPt)
            let scale = PrintPixelBudget.clampedScale(
                widthPt: options.pageWidthPt,
                heightPt: heights.max() ?? options.pageHeightPt,
                requested: options.scaleFactor
            )
            let pixelWidth = Int((options.pageWidthPt * scale).rounded(.up))
            let pixelHeight = Int(((heights.max() ?? options.pageHeightPt) * scale).rounded(.up))
            // 与正式 render 相同：每页按自身切片高度计算输出像素高度，不能把最高页尺寸当成“每页”。
            let pagePixelHeights = heights.map { slice -> Int in
                let sliceScale = PrintPixelBudget.clampedScale(
                    widthPt: options.pageWidthPt, heightPt: slice, requested: options.scaleFactor
                )
                return max(1, Int((slice * sliceScale).rounded(.up)))
            }
            // 与正式 render 相同：先按测得的内容总高度扩展 WebView 再抓首屏，
            // 使 vh / position: fixed / sticky 章节的缩略图与打印首面走同一条排版路径。
            webView.frame = CGRect(x: 0, y: 0, width: options.pageWidthPt, height: contentHeight)
            await Task.yield()
            // 只抓首屏可见页的缩略图，不生成整章位图：用户可先看到真实排版样式再决定打印范围。
            let snapshotConfig = WKSnapshotConfiguration()
            snapshotConfig.rect = CGRect(
                x: 0, y: 0, width: options.pageWidthPt,
                height: min(contentHeight, options.pageHeightPt)
            )
            snapshotConfig.snapshotWidth = NSNumber(value: 240.0)
            var thumbnailPNG: Data?
            if let snapshot = try? await watch(timeout: options.snapshotTimeout, { completion in
                webView.takeSnapshot(with: snapshotConfig) { image, error in
                    if let image {
                        completion(.success(image))
                    } else {
                        completion(.failure(WebPrintRendererError.snapshotFailed(error?.localizedDescription ?? "缩略图失败")))
                    }
                }
            }) as NSImage,
               let tiff = snapshot.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data: tiff),
               let png = bitmap.representation(using: .png, properties: [:]) {
                thumbnailPNG = png
            }
            result.append(PrintChapterMeasurement(
                url: url, contentHeightPt: contentHeight, pageCount: heights.count,
                scale: scale, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                pagePixelHeights: pagePixelHeights, thumbnailPNG: thumbnailPNG
            ))
            onProgress?(index + 1, fileURLs.count)
            await Task.yield()
        }
        return result
    }

    // MARK: - 单页渲染

    private func render(
        url: URL,
        resourceRoot: URL?,
        onPage: (PrintBitmapPage) throws -> Void
    ) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // 离线：http/https 由内容拦截规则阻断（原生 scheme 不可注册自定义 handler，会抛 NSException）。
        if let ruleList = await offlineRuleList() {
            configuration.userContentController.add(ruleList)
        } else {
            throw WebPrintRendererError.loadFailed("无法启用离线打印保护")
        }

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: options.pageWidthPt, height: options.pageHeightPt), configuration: configuration)
        let probe = NavigationProbe()
        webView.navigationDelegate = probe
        let (loadURL, accessRoot) = try resolvedLoadURLAndRoot(url: url, resourceRoot: resourceRoot)
        // WKWebView 的 navigationDelegate 为弱引用；跨 await 必须持有 webView/probe 防止提前释放。
        let keepAlive: [NSObject] = [webView, probe]
        webView.loadFileURL(loadURL, allowingReadAccessTo: accessRoot)
        defer { withExtendedLifetime(keepAlive) {} }
        _ = try await watch(timeout: options.loadTimeout) { completion in
            probe.onDone = { result in completion(result) }
        }

        // 量出内容实际高度（布局宽度固定为 pageWidthPt）。
        var contentHeight = options.pageHeightPt
        let measured: Double? = (try? await watch(timeout: options.loadTimeout) { completion in
            webView.evaluateJavaScript(
                "(function(){var d=document.documentElement,b=document.body;return Math.max(d?d.scrollHeight:0,d?d.offsetHeight:0,b?b.scrollHeight:0,b?b.offsetHeight:0);})()"
            ) { value, _ in
                completion(.success(value as? Double))
            }
        }) ?? nil
        if let measured, measured > 0 {
            contentHeight = CGFloat(measured)
        }

        let sliceHeights = PrintPagination.sliceHeights(totalHeight: contentHeight, pageHeight: options.pageHeightPt)
        guard !sliceHeights.isEmpty else { throw WebPrintRendererError.noPages }
        // WKWebView 的 frame 覆盖整章内容，rect 定位到每一页；每个图块独立按页预算计算缩放，
        // 因此正常长度章节仍以 scaleFactor（默认 144 DPI）输出，不会因整章超高被压到低 DPI。
        webView.frame = CGRect(x: 0, y: 0, width: options.pageWidthPt, height: contentHeight)
        await Task.yield()

        var offsetY: CGFloat = 0
        for sliceHeight in sliceHeights {
            if isCancelled() { throw WebPrintRendererError.cancelled }
            let scale = PrintPixelBudget.clampedScale(
                widthPt: options.pageWidthPt,
                heightPt: sliceHeight,
                requested: options.scaleFactor
            )
            guard scale > 0 else { throw WebPrintRendererError.snapshotFailed("缩放比例无效") }

            let snapshotConfig = WKSnapshotConfiguration()
            snapshotConfig.rect = CGRect(x: 0, y: offsetY, width: options.pageWidthPt, height: sliceHeight)
            // snapshotWidth 控制返回位图的宽度（pt）；按本页目标像素宽度请求足够清晰的源图。
            snapshotConfig.snapshotWidth = NSNumber(value: Double(options.pageWidthPt * scale))
            var snapshotImage: NSImage? = try await watch(timeout: options.snapshotTimeout) { completion in
                webView.takeSnapshot(with: snapshotConfig) { snapshot, error in
                    if let snapshot {
                        completion(.success(snapshot))
                    } else {
                        completion(.failure(WebPrintRendererError.snapshotFailed(error?.localizedDescription ?? "未知错误")))
                    }
                }
            }
            // 打印页尺寸由布局参数决定，而不是快照返回的带小数/密度的 image.size：
            // 每页 MediaBox 宽度精确等于纸张宽度，高度等于该页图块高度。
            let sizePt = CGSize(width: options.pageWidthPt, height: sliceHeight)
            try autoreleasepool {
                guard let image = snapshotImage,
                      let bitmap = pixelImage(from: image, scale: scale, fallbackSizePt: sizePt) else {
                    throw WebPrintRendererError.snapshotFailed("位图转换失败")
                }
                let page = PrintBitmapPage(image: bitmap.image, boundsPt: CGRect(origin: .zero, size: sizePt))
                try onPage(page)
            }
            snapshotImage = nil
            offsetY += sliceHeight
            // 每页之间让出主线程，长章节转换时界面与取消按钮保持响应。
            await Task.yield()
        }
    }

    // MARK: - 位图与切片

    private func pixelImage(from image: NSImage, scale: CGFloat, fallbackSizePt: CGSize) -> (image: CGImage, sizePt: CGSize)? {
        let pixelWidth = max(1, Int((fallbackSizePt.width * scale).rounded(.up)))
        let pixelHeight = max(1, Int((fallbackSizePt.height * scale).rounded(.up)))
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return nil }
        return (cgImage, CGSize(width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale))
    }

    /// 统一解析 /var → /private/var 等符号链接，避免目录枚举结果与临时目录根前缀不一致
    /// 导致 WebKit 报 "outside the sandbox"；同时验证文件确实位于授权根内。
    private func resolvedLoadURLAndRoot(url: URL, resourceRoot: URL?) throws -> (URL, URL) {
        let loadURL = url.resolvingSymlinksInPath().standardizedFileURL
        let accessRoot = (resourceRoot ?? url.deletingLastPathComponent()).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = accessRoot.path.hasSuffix("/") ? accessRoot.path : accessRoot.path + "/"
        guard loadURL.path.hasPrefix(rootPrefix) || loadURL.path == accessRoot.path else {
            throw WebPrintRendererError.loadFailed("待打印文件不在允许的文档目录内")
        }
        return (loadURL, accessRoot)
    }

    // MARK: - 超时/取消看门狗

    private func watch<T>(timeout: TimeInterval, _ begin: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            var resumed = false
            var timer: Timer?
            let finish: (Result<T, Error>) -> Void = { result in
                guard !resumed else { return }
                resumed = true
                timer?.invalidate()
                continuation.resume(with: result)
            }
            let start = CFAbsoluteTimeGetCurrent()
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                if self.isCancelled() {
                    finish(.failure(WebPrintRendererError.cancelled))
                } else if CFAbsoluteTimeGetCurrent() - start > timeout {
                    finish(.failure(WebPrintRendererError.timedOut))
                }
            }
            begin { result in finish(result) }
        }
    }

    // MARK: - 离线内容规则

    private static let offlineRulesJSON = """
    [{"trigger":{"url-filter":"^https?://","resource-types":["document","image","style-sheet","script","font","media","fetch","websocket","other"]},"action":{"type":"block"}}]
    """

    private static var offlineRuleListTask: Task<WKContentRuleList?, Never>?

    static func sharedOfflineRuleList() async -> WKContentRuleList? {
        if let task = offlineRuleListTask { return await task.value }
        let task = Task<WKContentRuleList?, Never> {
            guard let store = WKContentRuleListStore.default() else { return nil }
            let identifier = "SmartPDFPro-Offline-v1"
            if let existing = try? await store.contentRuleList(forIdentifier: identifier) {
                return existing
            }
            return try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: offlineRulesJSON)
        }
        offlineRuleListTask = task
        let result = await task.value
        if result == nil { offlineRuleListTask = nil }
        return result
    }

    private func offlineRuleList() async -> WKContentRuleList? {
        await Self.sharedOfflineRuleList()
    }
}

private final class NavigationProbe: NSObject, WKNavigationDelegate {
    var onDone: ((Result<Void, Error>) -> Void)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let done = onDone
        onDone = nil
        done?(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let done = onDone
        onDone = nil
        done?(.failure(WebPrintRendererError.loadFailed(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let done = onDone
        onDone = nil
        done?(.failure(WebPrintRendererError.loadFailed(error.localizedDescription)))
    }
}