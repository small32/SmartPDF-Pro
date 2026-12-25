import AppKit
import Combine
import Foundation
import PDFKit

@MainActor
final class PrintingService: ObservableObject {
    static let shared = PrintingService()

    /// 转换或打印进行中；更新器等外部逻辑据此阻止安装/退出。
    @Published private(set) var isBusy = false
    /// 状态栏文案：转换阶段/进度描述，空闲时为 nil。
    @Published private(set) var conversionStatus: String?
    /// 转换进度 0...1，无转换进行时为 nil。
    @Published private(set) var conversionProgress: Double?
    /// 当前转换是否可取消。
    @Published private(set) var isConversionCancellable = false
    /// 最近一次转换失败原因；新一轮转换或正常清理时清空。
    @Published private(set) var conversionError: String?

    private var activeOperation: NSPrintOperation?
    private(set) var previewWindow: NSWindow?
    private(set) var previewView: PDFView?
    private var previewController: NSWindowController?
    private var conversionTask: Task<Void, Never>?
    private var conversionState = PrintConversionState()
    /// 每次转换递增；旧任务的回调/清理据此作废，避免与新一轮转换互相踩状态。
    private var conversionGeneration = 0
    let tempStore = PrintTemporaryStore()
    private(set) var previewTempURL: URL?
    private var previewCloseObserver: NSObjectProtocol?

    // MARK: - 打印

    /// 按预检中勾选的章节打印/预览（非 PDF）。
    func print(tab: DocumentTab, chapterURLs: [URL]) {
        guard !isBusy else {
            let alert = NSAlert()
            alert.messageText = "已有打印操作正在进行"
            alert.runModal()
            return
        }
        guard tab.pdfDocument == nil else { print(tab: tab); return }
        let urls = chapterURLs.filter(\.isFileURL)
        guard !urls.isEmpty else { return }
        beginWebConversion(tab: tab, urls: urls, showPrintPanel: true)
    }

    func preview(tab: DocumentTab, chapterURLs: [URL]) {
        guard !isBusy else { return }
        guard tab.pdfDocument == nil else { preview(tab: tab); return }
        let urls = chapterURLs.filter(\.isFileURL)
        guard !urls.isEmpty else { return }
        beginWebConversion(tab: tab, urls: urls, showPrintPanel: false)
    }

    func print(tab: DocumentTab) {
        guard !isBusy else {
            let alert = NSAlert()
            alert.messageText = "已有打印操作正在进行"
            alert.runModal()
            return
        }
        if let document = tab.pdfDocument {
            runPrintOperation(document: document)
            return
        }
        let urls = Self.printableWebURLs(for: tab)
        guard !urls.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "此格式暂不支持直接打印"
            alert.runModal()
            return
        }
        beginWebConversion(tab: tab, urls: urls, showPrintPanel: true)
    }

    /// 打印预览：PDF 直接自建 PDFView 窗口；非 PDF 先转换再预览临时 PDF。
    func preview(tab: DocumentTab) {
        if isBusy {
            let alert = NSAlert()
            alert.messageText = "已有打印操作正在进行"
            alert.runModal()
            return
        }
        if let document = tab.pdfDocument {
            showPreview(document: document, title: tab.title, tempURL: nil)
            return
        }
        let urls = Self.printableWebURLs(for: tab)
        guard !urls.isEmpty else { return }
        beginWebConversion(tab: tab, urls: urls, showPrintPanel: false)
    }

    func closePreview() {
        previewWindow?.close()
        if let observer = previewCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            previewCloseObserver = nil
        }
        previewWindow = nil
        previewView = nil
        previewController = nil
        previewTempURL = nil
        conversionError = nil
        if !isBusy { tempStore.cleanup() }
    }

    /// 取消正在进行的转换；打印面板已弹出后不再有效。
    func cancelConversion() {
        guard conversionState.isCancellable else { return }
        conversionState.cancel()
        publishConversionState()
    }

    // MARK: - 转换流水线

    static func printableWebURLs(for tab: DocumentTab) -> [URL] {
        if !tab.printURLs.isEmpty { return tab.printURLs }
        // 兼容单章节 EPUB：printURLs 尚未由文档服务填充时退回当前显示章节。
        return tab.webPageURL.map { [$0] } ?? []
    }

    func beginWebConversion(tab: DocumentTab, urls: [URL], showPrintPanel: Bool) {
        closePreview()
        conversionState.cancel()
        conversionTask?.cancel()
        // 旧任务可能仍在向旧目录写 PDF；直接删除旧目录，避免新旧写入器共用同一 print.pdf。
        tempStore.cleanup()
        conversionGeneration += 1
        let generation = conversionGeneration
        conversionState = PrintConversionState()
        conversionState.beginPreparing()
        conversionError = nil
        publishConversionState()
        isBusy = true
        conversionTask = Task { [weak self] in
            await self?.convertAndDeliver(tab: tab, urls: urls, showPrintPanel: showPrintPanel, generation: generation)
        }
    }

    private func convertAndDeliver(tab: DocumentTab, urls: [URL], showPrintPanel: Bool, generation: Int) async {
        func isStale() -> Bool { generation != conversionGeneration }
        guard !isStale() else { return }
        do {
            let pdfURL = try tempStore.fileURL("print.pdf")
            let writer = try PrintPDFWriter(url: pdfURL)
            defer { writer.abort() }
            let renderer = WebPrintRenderer(isCancelled: { [weak self] in
                guard let self else { return true }
                return generation != self.conversionGeneration || self.conversionState.phase == .cancelled
            })
            try await renderer.render(urls: urls, resourceRoot: tab.tempDirectory) { completed, total in
                guard !isStale() else { return }
                self.conversionState.beginConverting(totalPages: total)
                self.conversionState.setCompleted(completed)
                self.publishConversionState()
            } onPage: { page in
                try writer.append(page)
            }
            guard !isStale() else { return }
            guard conversionState.phase != .cancelled else {
                writer.abort()
                cleanupAfterConversion()
                return
            }
            try writer.finish()
            guard !isStale() else { return }
            guard conversionState.phase != .cancelled else {
                cleanupAfterConversion()
                return
            }
            guard let document = PDFDocument(url: pdfURL), document.pageCount > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if showPrintPanel {
                conversionState.finish()
                publishConversionState()
                runPrintOperation(document: document) { [weak self] in
                    self?.tempStore.cleanup()
                }
            } else {
                conversionState.finish()
                publishConversionState()
                showPreview(document: document, title: tab.title, tempURL: pdfURL)
                isBusy = false
            }
        } catch is CancellationError {
            guard !isStale() else { return }
            cleanupAfterConversion()
        } catch WebPrintRendererError.cancelled {
            guard !isStale() else { return }
            cleanupAfterConversion()
        } catch {
            guard !isStale() else { return }
            tempStore.cleanup()
            conversionState.fail(error.localizedDescription)
            conversionError = error.localizedDescription
            publishConversionState()
            isBusy = false
        }
    }

    private func cleanupAfterConversion() {
        tempStore.cleanup()
        conversionState.cancel()
        conversionError = nil
        publishConversionState()
        isBusy = false
    }

    private func publishConversionState() {
        conversionProgress = conversionState.progress
        isConversionCancellable = conversionState.isCancellable
        switch conversionState.phase {
        case .preparing:
            conversionStatus = "正在准备可打印内容…"
        case .converting:
            let total = conversionState.totalPages
            conversionStatus = total > 0
                ? "正在转换可打印内容（\(conversionState.completedPages)/\(total) 章）…"
                : "正在转换可打印内容…"
        default:
            conversionStatus = nil
        }
    }

    // MARK: - 打印操作与预览窗口

    private func runPrintOperation(document: PDFDocument, cleanup: (() -> Void)? = nil) {
        isBusy = true
        let printInfo = NSPrintInfo.shared
        guard let operation = document.printOperation(
            for: printInfo,
            scalingMode: .pageScaleToFit,
            autoRotate: true
        ) else {
            isBusy = false
            cleanup?()
            return
        }
        operation.canSpawnSeparateThread = false
        activeOperation = operation
        operation.run()
        activeOperation = nil
        isBusy = false
        cleanup?()
    }

    func showPreview(document: PDFDocument, title: String, tempURL: URL?) {
        let windowTitle = "打印预览 — \(title)"
        if let previewWindow, previewWindow.isVisible, let previewView {
            replacePreviewTempURL(tempURL)
            previewView.document = document
            previewWindow.title = windowTitle
            previewWindow.makeKeyAndOrderFront(nil)
            return
        }
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 720))
        view.document = document
        view.autoScales = true
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = windowTitle
        window.contentView = view
        window.center()
        let controller = NSWindowController(window: window)
        controller.showWindow(nil)
        previewWindow = window
        previewView = view
        previewController = controller
        replacePreviewTempURL(tempURL)
        if let previous = previewCloseObserver {
            NotificationCenter.default.removeObserver(previous)
        }
        // 用户点击窗口红色关闭按钮时也要立即清理非 PDF 预览的临时 PDF。
        previewCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] notification in
            guard let closedWindow = notification.object as? NSWindow else { return }
            Task { @MainActor [weak self] in
                guard let self, self.previewWindow === closedWindow else { return }
                self.previewWindowDidClose()
            }
        }
    }

    private func replacePreviewTempURL(_ newURL: URL?) {
        defer { previewTempURL = newURL }
        guard let oldURL = previewTempURL, oldURL != newURL else { return }
        guard let storeDirectory = tempStore.directory else { return }
        let prefix = storeDirectory.path.hasSuffix("/") ? storeDirectory.path : storeDirectory.path + "/"
        guard oldURL.path.hasPrefix(prefix) else { return }
        if let newURL, newURL.path.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: oldURL)
        } else {
            tempStore.cleanup()
        }
    }

    private func previewWindowDidClose() {
        if let observer = previewCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            previewCloseObserver = nil
        }
        previewWindow = nil
        previewView = nil
        previewController = nil
        previewTempURL = nil
        if !isBusy { tempStore.cleanup() }
    }
}