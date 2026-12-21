import AppKit
import Foundation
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

    private var undoStack: [Data] = []
    private var redoStack: [Data] = []
    private var savedSnapshot: Data?

    init(
        url: URL,
        title: String? = nil,
        kind: DocumentKind? = nil,
        pdfDocument: PDFDocument? = nil,
        webPageURL: URL? = nil,
        errorMessage: String? = nil,
        tempDirectory: URL? = nil
    ) {
        self.url = url
        let base = url.deletingPathExtension().lastPathComponent
        self.title = title ?? (base.count > 5 ? base : url.lastPathComponent)
        self.kind = kind ?? DocumentKind(pathExtension: url.pathExtension)
        self.pdfDocument = pdfDocument
        self.webPageURL = webPageURL
        self.errorMessage = errorMessage
        self.tempDirectory = tempDirectory
        self.savedSnapshot = self.pdfDocument?.dataRepresentation()
    }

    var pageCount: Int {
        pdfDocument?.pageCount ?? 0
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func invalidate() {
        refreshDirty()
        objectWillChange.send()
    }

    func markSaved() {
        savedSnapshot = snapshot()
        refreshDirty()
    }

    private func refreshDirty() {
        isDirty = snapshot() != savedSnapshot
    }

    func snapshot() -> Data? {
        pdfDocument?.dataRepresentation()
    }

    func mutate(_ block: () -> Void) {
        guard let before = snapshot() else { return }
        block()
        undoStack.append(before)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        PageRenderer.shared.invalidate(documentID: id)
        ThumbnailStore.shared.invalidate(documentID: id)
        invalidate()
    }

    func undo() {
        guard let before = undoStack.popLast(), let current = snapshot() else { return }
        redoStack.append(current)
        pdfDocument = PDFDocument(data: before)
        PageRenderer.shared.invalidate(documentID: id)
        ThumbnailStore.shared.invalidate(documentID: id)
        clampPage()
        invalidate()
    }

    func redo() {
        guard let after = redoStack.popLast(), let current = snapshot() else { return }
        undoStack.append(current)
        pdfDocument = PDFDocument(data: after)
        PageRenderer.shared.invalidate(documentID: id)
        ThumbnailStore.shared.invalidate(documentID: id)
        clampPage()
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
    }
}

final class DocumentStore: ObservableObject {
    @Published var tabs: [DocumentTab] = []
    @Published var activeTabID: UUID?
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
            alert.addButton(withTitle: "放弃并关闭")
            alert.addButton(withTitle: "取消")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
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
        panel.allowedFileTypes = ["pdf", "epub", "cbz", "png", "jpg", "jpeg", "gif", "tiff", "heic", "svg", "fb2", "xps", "mobi", "ofd"]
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
                let lv = Int(lnum) ?? 0
                let rv = Int(rnum) ?? 0
                if lv != rv { return lv < rv }
            } else {
                if lc != rc { return lc < rc }
                li = left.index(after: li)
                ri = right.index(after: ri)
            }
        }
        return left.count < right.count
    }
}
