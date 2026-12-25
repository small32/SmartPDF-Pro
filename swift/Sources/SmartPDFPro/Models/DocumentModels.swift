import AppKit
import Foundation
import Combine
import UniformTypeIdentifiers
import PDFKit

enum DocumentKind: String, Sendable {
    case pdf
    case epub
    case cbz
    case fb2
    case svg
    case xps
    case mobi
    case ofd
    case image
    case unsupported

    init(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "pdf": self = .pdf
        case "epub": self = .epub
        case "cbz", "zip": self = .cbz
        case "fb2", "fb2.zip": self = .fb2
        case "svg": self = .svg
        case "xps": self = .xps
        case "mobi", "azw3", "azw": self = .mobi
        case "ofd": self = .ofd
        case "png", "jpg", "jpeg", "gif", "tiff", "tif", "heic", "bmp": self = .image
        default: self = .unsupported
        }
    }

    var isSupported: Bool {
        self != .unsupported
    }

    var displayName: String {
        switch self {
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        case .cbz: return "CBZ"
        case .fb2: return "FB2"
        case .svg: return "SVG"
        case .xps: return "XPS"
        case .mobi: return "MOBI"
        case .ofd: return "OFD"
        case .image: return "图片"
        case .unsupported: return "不支持的格式"
        }
    }
}

enum ViewMode: String, CaseIterable, Sendable {
    case single
    case continuous

    var title: String {
        switch self {
        case .single: return "单页"
        case .continuous: return "连续显示页面"
        }
    }
}

/// 左侧 PDF 导航栏的两个标签页：书签大纲与页面缩略图。
enum SidebarTab: String, CaseIterable, Hashable, Sendable {
    case bookmarks
    case thumbnails

    var title: String {
        switch self {
        case .bookmarks: return "书签"
        case .thumbnails: return "缩略图"
        }
    }
}

enum ZoomMode: String, CaseIterable, Sendable {
    case fitWidth
    case actualSize
    case custom

    var title: String {
        switch self {
        case .fitWidth: return "适应宽度"
        case .actualSize: return "实际大小"
        case .custom: return "自定义"
        }
    }
}

enum AnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case none
    case highlight
    case underline
    case strike
    case note
    case square
    case ink
    case text

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "选择"
        case .highlight: return "高亮"
        case .underline: return "下划线"
        case .strike: return "删除线"
        case .note: return "便笺"
        case .square: return "矩形"
        case .ink: return "画笔"
        case .text: return "文本框"
        }
    }

    var pdfType: PDFAnnotationSubtype? {
        switch self {
        case .highlight: return .highlight
        case .underline: return .underline
        case .strike: return .strikeOut
        case .note: return .text
        case .square: return .square
        case .ink: return .ink
        case .text: return .freeText
        case .none: return nil
        }
    }
}

extension Notification.Name {
    static let smartPDFOpenFiles = Notification.Name("SmartPDFOpenFiles")
}

final class DocumentTab: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    @Published var title: String
    @Published var isDirty = false
    @Published var kind: DocumentKind
    @Published var pdfDocument: PDFDocument?
    @Published var webPageURL: URL?
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published var currentPageIndex: Int = 0
    @Published var viewMode: ViewMode = .continuous
    @Published var zoomMode: ZoomMode = .fitWidth
    @Published var scale: CGFloat = 1.0
    @Published var tool: AnnotationTool = .none
    @Published var selectedPages: Set<Int> = []
    @Published var selectedText: String?
    @Published var isPageManagerPresented = false
    @Published var isAnnotationPanelPresented = false
    @Published var isPresenting = false
    @Published var cropPageIndex: Int?
    @Published var tempDirectory: URL?
    /// 用户显式开启的 PDFKit 精确交互（文字选择、链接点击）。批注工具或裁剪激活时也会自动进入。
    @Published var usesInteractiveCanvas = false
    /// PDF 大纲（书签）；随文档打开或内容修订重建。
    @Published var bookmarks: [PDFBookmark] = []
    var isBookmarkPanelPresented: Bool { isSidebarPresented && sidebarTab == .bookmarks }
    @Published var isSidebarPresented = true
    @Published var sidebarTab: SidebarTab = .thumbnails
    /// 所有支持格式的左侧目录条目；PDF 使用书签/缩略图侧栏，电子书与 HTML 书籍复用目录侧栏。
    @Published var tocEntries: [EPUBTOCEntry] = []
    /// 目录当前章节与锚点；由目录侧栏和阅读器共享，避免重复状态。
    @Published var bookChapterIndex = 0
    @Published var bookAnchorFragment: String?
    @Published var bookNavigationNonce = 0
    @Published var sidebarWidth: CGFloat = Preferences.defaultSidebarWidth
    /// 侧栏宽度只在首次套用偏好时初始化；切换标签不得覆盖已打开文档各自的宽度。
    var didInitializeSidebarWidth = false

    /// 书签入口复用同一侧栏并切到书签页；再次触发关闭侧栏。
    func toggleBookmarkSidebar() {
        if isSidebarPresented && sidebarTab == .bookmarks {
            isSidebarPresented = false
        } else {
            sidebarTab = .bookmarks
            isSidebarPresented = true
        }
    }

    func toggleSidebar() {
        isSidebarPresented.toggle()
    }

    func selectBookChapter(_ index: Int, fragment: String? = nil) {
        let limit = epub?.chapters.count ?? 1
        let clamped = min(max(index, 0), max(limit - 1, 0))
        bookChapterIndex = clamped
        bookAnchorFragment = fragment
        bookNavigationNonce &+= 1
    }

    func selectTOCEntry(_ entry: EPUBTOCEntry) {
        selectBookChapter(entry.chapterIndex ?? 0, fragment: entry.fragment)
    }

    func selectSidebarTab(_ tab: SidebarTab) {
        sidebarTab = tab
        isSidebarPresented = true
    }
    /// 数字签名检测结论（未签名/已签名/未知）。已签名或未知时只读保留：
    /// 编辑入口默认拒绝，避免生成看似保留签名实则失效的文件；未知状态也不提供未签名副本。
    let signatureStatus: PDFSignatureStatus
    var hasDigitalSignatures: Bool { signatureStatus.hasSignatures }
    var signatureReasons: [String] { signatureStatus.reasons }
    var isSignatureInspectionUnknown: Bool { signatureStatus.state == .unknown }
    /// 由解析/渲染/编辑降级产生的保真报告条目（如 OFD 跳过对象、字体替代）。
    @Published var fidelityIssues: [FidelityIssue] = []
    @Published var isFidelityPanelPresented = false
    /// 全文搜索结果与面板状态。
    @Published var searchQuery = "" {
        didSet { if searchQuery != oldValue { invalidateSearchResults() } }
    }
    @Published var searchResults: [PDFSearchMatch] = []
    @Published var searchResultIndex: Int = 0
    @Published var searchError: String?
    @Published var isSearchPanelPresented = false
    @Published var isPrintPreflightPresented = false
    /// Skim 导入前待确认的差异报告与预览状态。
    @Published var pendingSkimImport: SkimImportReport?
    @Published var isSkimImportPreviewPresented = false
    /// 当前搜索命中在页文本中的选择（交互画布高亮；后台位图不直接绘制）。
    @Published var searchSelection: PDFSelection?

    private var undoStack: [Data] = []
    private var redoStack: [Data] = []
    private(set) var renderData: Data?
    /// 文档内容修订号：每次成功编辑、撤销或重做递增，供后台正文视图判断快照是否变化。
    private(set) var renderRevision = 0
    var epub: EPUBBook?
    var fb2: FB2Book?
    var mobiHTML: String?
    var printURLs: [URL] = []
    private var originalInHistory = true

    init(
        url: URL,
        title: String? = nil,
        kind: DocumentKind? = nil,
        pdfDocument: PDFDocument? = nil,
        webPageURL: URL? = nil,
        errorMessage: String? = nil,
        tempDirectory: URL? = nil,
        sourceData: Data? = nil
    ) {
        self.url = url
        let base = url.deletingPathExtension().lastPathComponent
        self.title = title ?? (base.count > 5 ? base : url.lastPathComponent)
        self.kind = kind ?? DocumentKind(pathExtension: url.pathExtension)
        self.pdfDocument = pdfDocument
        self.webPageURL = webPageURL
        self.errorMessage = errorMessage
        self.tempDirectory = tempDirectory
        let initialData = sourceData ?? pdfDocument?.dataRepresentation()
        self.renderData = initialData
        if let initialData {
            self.signatureStatus = PDFSignatureInspector.inspect(data: initialData)
        } else if let pdfDocument {
            // PDFKit 无法导出字节时无法排除签名，检测结论为未知而非未签名。
            self.signatureStatus = PDFSignatureInspector.inspect(document: pdfDocument)
        } else {
            self.signatureStatus = .unsigned
        }
        if let pdfDocument { self.bookmarks = PDFOutlineBuilder.build(from: pdfDocument) }
    }

    func pdfCopyData() throws -> Data {
        // 已签名或检测未知时保留原始字节：PDFKit 重写可能剥掉签名结构或改变字节范围。
        guard let data = signatureStatus.blocksEditing ? renderData : pdfDocument?.dataRepresentation() else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }

    func writeUnsignedCopy(to destination: URL) throws {
        // 仅已确认含签名的文档允许创建未签名副本；未知状态无法排除签名，同样拒绝。
        guard signatureStatus.state == .signed, let renderData, let provider = CGDataProvider(data: renderData as CFData),
              let source = CGPDFDocument(provider), source.numberOfPages > 0, source.allowsCopying else {
            throw CocoaError(.fileReadNoPermission)
        }
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // 只重绘页面内容流，不复制签名字段、批注或目录权限。
        for index in 1...source.numberOfPages {
            guard let page = source.page(at: index) else { throw CocoaError(.fileReadCorruptFile) }
            let size = page.getBoxRect(.cropBox).standardized.size
            var box = CGRect(origin: .zero, size: BackgroundPageRenderer.rotatedSize(size, rotation: Int(page.rotationAngle)))
            guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { throw CocoaError(.fileReadCorruptFile) }
            context.beginPage(mediaBox: &box)
            context.concatenate(page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
            context.endPage()
        }
        context.closePDF()
        let bytes = output as Data
        guard PDFDocument(data: bytes)?.pageCount == source.numberOfPages, PDFSignatureInspector.inspect(data: bytes).state == .unsigned else {
            throw CocoaError(.fileWriteUnknown)
        }
        try bytes.write(to: destination, options: .withoutOverwriting)
    }

    var activeBookmarkID: String? {
        PDFOutlineBuilder.activeBookmark(in: bookmarks, currentPage: currentPageIndex)?.id
    }

    func jumpToBookmark(_ bookmark: PDFBookmark) {
        guard let target = bookmark.pageIndex, target >= 0, target < pageCount else { return }
        goToPage(target)
    }

    /// 跳转到上一节/下一节书签（direction < 0 上一节，> 0 下一节）。
    func moveBookmark(by delta: Int) {
        if let target = PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: currentPageIndex, direction: delta) {
            jumpToBookmark(target)
        }
    }

    var pageCount: Int {
        pdfDocument?.pageCount ?? 0
    }

    var currentSearchMatch: PDFSearchMatch? {
        guard searchResults.indices.contains(searchResultIndex) else { return nil }
        return searchResults[searchResultIndex]
    }

    /// 执行全文搜索（纯 PDFKit 文本抽取），跳转到首个命中所在页并更新可复制选择。
    @discardableResult
    func performSearch(caseSensitive: Bool = false, wholeWords: Bool = false) -> Bool {
        guard let document = pdfDocument else {
            searchResults = []
            searchError = nil
            searchSelection = nil
            return false
        }
        do {
            let results = try PDFSearchService.search(
                in: document, query: searchQuery,
                options: PDFSearchOptions(caseSensitive: caseSensitive, wholeWords: wholeWords)
            )
            searchResults = results
            searchError = results.isEmpty ? "未找到匹配项" : nil
            searchResultIndex = 0
            applySearchSelection()
            return !results.isEmpty
        } catch {
            searchResults = []
            searchResultIndex = 0
            searchSelection = nil
            searchError = error.localizedDescription
            return false
        }
    }

    /// 跳到下一/上一命中（循环）；更新 currentPageIndex、选择与高亮。
    func moveSearchResult(by delta: Int) {
        guard !searchResults.isEmpty else { return }
        searchResultIndex = (searchResultIndex + delta % searchResults.count + searchResults.count) % searchResults.count
        applySearchSelection()
    }

    func selectSearchResult(at index: Int) {
        guard searchResults.indices.contains(index) else { return }
        searchResultIndex = index
        applySearchSelection()
    }

    private func applySearchSelection() {
        guard let document = pdfDocument, let match = currentSearchMatch else {
            searchSelection = nil
            return
        }
        searchSelection = PDFSearchService.selection(for: match, in: document)
        goToPage(match.pageIndex)
    }

    func clearSearch() {
        if searchQuery.isEmpty { invalidateSearchResults() }
        else { searchQuery = "" }
    }

    private func invalidateSearchResults() {
        guard !searchResults.isEmpty || searchError != nil || searchSelection != nil || searchResultIndex != 0 else { return }
        searchResults = []
        searchResultIndex = 0
        searchError = nil
        searchSelection = nil
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// 是否需要 PDFKit 交互层：显式文字/链接模式、任一绘图/文字批注工具、或裁剪模式。
    var showsInteractiveCanvas: Bool {
        usesInteractiveCanvas || tool != .none || cropPageIndex != nil
    }

    func invalidate() {
        objectWillChange.send()
    }

    private static func signatureRefusalMessage(_ status: PDFSignatureStatus) -> String {
        switch status.state {
        case .signed: return PDFSignatureInspector.signedEditMessage
        case .unknown: return PDFSignatureInspector.unknownEditMessage(reasons: status.reasons)
        case .unsigned: return "当前文档状态不允许编辑。"
        }
    }

    @discardableResult
    func mutate(_ block: () throws -> Void) -> Bool {
        guard let document = pdfDocument, !document.isEncrypted else {
            errorMessage = "无法编辑加密或受保护的文档。"
            return false
        }
        // 签名判定先于其它保护检查给出更精确的拒绝原因；未知状态同样禁止编辑。
        guard !signatureStatus.blocksEditing else {
            errorMessage = Self.signatureRefusalMessage(signatureStatus)
            return false
        }
        guard let before = renderData, document.allowsDocumentChanges else {
            errorMessage = "无法编辑加密或受保护的文档。"
            return false
        }
        let previousPageIndex = currentPageIndex
        do {
            try block()
        } catch {
            rollback(to: before, pageIndex: previousPageIndex, message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return false
        }
        guard let after = pdfDocument?.dataRepresentation(), PDFDocument(data: after) != nil else {
            rollback(to: before, pageIndex: previousPageIndex, message: "无法保存本次修改，已恢复原文档。")
            return false
        }
        undoStack.append(before)
        while undoStack.count > 1 && (undoStack.count > 100 || undoStack.reduce(0, { $0 + $1.count }) > 128 * 1024 * 1024) {
            undoStack.removeFirst()
            originalInHistory = false
        }
        redoStack.removeAll()
        refreshDocument(after)
        return true
    }

    /// 对象级编辑事务：闭包基于当前原始 PDF 数据返回新的原始字节，保存 OCG、GoTo、表单等 PDFKit
    /// 重写会丢失的结构。失败时不改动当前文档；成功后进入同一撤销/重做栈，renderData 即保真原始数据。
    @discardableResult
    func mutateRaw(_ block: (PDFDocument) throws -> Data) -> Bool {
        guard let document = pdfDocument, !document.isEncrypted else {
            errorMessage = "无法编辑加密或受保护的文档。"
            return false
        }
        guard !signatureStatus.blocksEditing else {
            errorMessage = Self.signatureRefusalMessage(signatureStatus)
            return false
        }
        guard let before = renderData, document.allowsDocumentChanges else {
            errorMessage = "无法编辑加密或受保护的文档。"
            return false
        }
        do {
            let newData = try block(document)
            guard let replacement = PDFDocument(data: newData), replacement.pageCount > 0 else {
                throw PageEditError.writeFailed
            }
            undoStack.append(before)
            while undoStack.count > 1 && (undoStack.count > 100 || undoStack.reduce(0, { $0 + $1.count }) > 128 * 1024 * 1024) {
                undoStack.removeFirst()
                originalInHistory = false
            }
            redoStack.removeAll()
            pdfDocument = replacement
            refreshDocument(newData)
            return true
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    func undo() {
        guard let before = undoStack.last, let current = renderData, let restored = PDFDocument(data: before) else { return }
        undoStack.removeLast()
        redoStack.append(current)
        pdfDocument = restored
        refreshDocument(before)
    }

    func redo() {
        guard let after = redoStack.last, let current = renderData, let restored = PDFDocument(data: after) else { return }
        redoStack.removeLast()
        undoStack.append(current)
        pdfDocument = restored
        refreshDocument(after)
    }

    private func rollback(to data: Data, pageIndex: Int, message: String) {
        pdfDocument = PDFDocument(data: data)
        currentPageIndex = pageIndex
        refreshDocument(data)
        errorMessage = message
    }

    private func refreshDocument(_ data: Data) {
        renderData = data
        renderRevision &+= 1
        isDirty = !originalInHistory || !undoStack.isEmpty
        selectedPages = selectedPages.filter { $0 < pageCount }
        selectedText = nil
        PageRenderer.shared.invalidate(documentID: id)
        clampPage()
        if let pdfDocument { bookmarks = PDFOutlineBuilder.build(from: pdfDocument) }
        // 内容修订后旧搜索命中不再可信：清空结果与选择，由用户重新搜索。
        invalidateSearchResults()
        invalidate()
    }

    func clampPage() {
        guard pageCount > 0 else {
            currentPageIndex = 0
            return
        }
        currentPageIndex = min(max(currentPageIndex, 0), pageCount - 1)
    }

    func goToPage(_ index: Int) {
        guard pageCount > 0 else { return }
        currentPageIndex = min(max(index, 0), pageCount - 1)
        invalidate()
    }

    func movePage(by delta: Int) {
        goToPage(currentPageIndex + delta)
    }

    func page(at index: Int) -> PDFPage? {
        pdfDocument?.page(at: index)
    }

    func annotations(on pageIndex: Int) -> [PDFAnnotation] {
        page(at: pageIndex)?.annotations ?? []
    }

    func cleanupTempDirectory() {
        guard let tempDirectory else { return }
        try? FileManager.default.removeItem(at: tempDirectory)
        self.tempDirectory = nil
    }
}

final class DocumentStore: ObservableObject {
    @Published var tabs: [DocumentTab] = []
    private var activeChanges: AnyCancellable?
    @Published var activeTabID: UUID? {
        didSet {
            activeChanges = activeTab?.objectWillChange.sink { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }
    @Published var recentURLs: [URL] = RecentFilesStore.shared.urls
    @Published var isUpdatePanelPresented = false

    var activeTab: DocumentTab? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    func open(urls: [URL]) {
        let valid = urls.filter {
            FileManager.default.fileExists(atPath: $0.path)
                && DocumentKind(pathExtension: $0.pathExtension).isSupported
        }
        guard !valid.isEmpty else { return }
        var newURLs: [URL] = []
        for url in valid {
            let standardized = url.standardizedFileURL
            if let existing = tabs.first(where: { $0.url.standardizedFileURL == standardized }) {
                activeTabID = existing.id
                continue
            }
            let tab = DocumentService.shared.makeTab(for: standardized)
            tabs.append(tab)
            activeTabID = tab.id
            newURLs.append(standardized)
        }
        if !newURLs.isEmpty {
            recentURLs = RecentFilesStore.shared.record(newURLs)
        }
    }

    func close(tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let tab = tabs[index]
        if tab.isDirty {
            let alert = NSAlert()
            alert.messageText = "“\(tab.title)” 有尚未保存的修改"
            alert.informativeText = "关闭后这些修改将丢失。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "放弃并关闭").hasDestructiveAction = true
            alert.alertStyle = .warning
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        PageRenderer.shared.invalidate(documentID: tab.id)
        tab.cleanupTempDirectory()
        tabs.remove(at: index)
        if activeTabID == tabID {
            let next = tabs.indices.contains(index) ? tabs[index].id : tabs.last?.id
            activeTabID = next
        }
    }

    func closeActiveTab() {
        guard let activeTabID else { return }
        close(tabID: activeTabID)
    }

    func select(tabID: UUID) {
        activeTabID = tabID
    }

    func openFilesFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ["pdf", "epub", "cbz", "zip", "png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "bmp", "svg", "fb2", "xps", "mobi", "azw3", "azw", "ofd"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK {
            open(urls: panel.urls)
        }
    }

    func clearRecent() {
        recentURLs = RecentFilesStore.shared.clear()
    }
}

final class RecentFilesStore {
    static let shared = RecentFilesStore()
    private let key = "SmartPDFPro.RecentFiles"
    private let limit = 10
    private let defaults = UserDefaults.standard

    var urls: [URL] {
        (defaults.array(forKey: key) as? [String] ?? [])
            .compactMap(URL.init(string:))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func record(_ urls: [URL]) -> [URL] {
        var current = self.urls
        for url in urls {
            current.removeAll { $0 == url }
            current.insert(url, at: 0)
        }
        let result = Array(current.prefix(limit))
        defaults.set(result.map(\.absoluteString), forKey: key)
        return result
    }

    func clear() -> [URL] {
        defaults.removeObject(forKey: key)
        return []
    }
}

enum NaturalSort {
    static func compare(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.precomposedStringWithCanonicalMapping
        let right = rhs.precomposedStringWithCanonicalMapping
        var li = left.startIndex
        var ri = right.startIndex
        while li < left.endIndex && ri < right.endIndex {
            let lc = left[li]
            let rc = right[ri]
            if lc.isNumber && rc.isNumber {
                var lnum = ""
                var rnum = ""
                while li < left.endIndex && left[li].isNumber {
                    lnum.append(left[li])
                    li = left.index(after: li)
                }
                while ri < right.endIndex && right[ri].isNumber {
                    rnum.append(right[ri])
                    ri = right.index(after: ri)
                }
                let lv = lnum.drop(while: { $0 == "0" })
                let rv = rnum.drop(while: { $0 == "0" })
                if lv.count != rv.count { return lv.count < rv.count }
                if lv != rv { return lv < rv }
            } else {
                if lc != rc { return lc < rc }
                li = left.index(after: li)
                ri = right.index(after: ri)
            }
        }
        if li != left.endIndex || ri != right.endIndex { return li == left.endIndex }
        return left.count < right.count
    }
}
