import AppKit
import Foundation
import PDFKit

@MainActor
final class PrintingService: NSObject {
    static let shared = PrintingService()

    private var inProgress = false
    private var activeOperation: NSPrintOperation?
    private var previewWindow: NSWindow?
    private var previewController: NSWindowController?

    func print(tab: DocumentTab) {
        guard !inProgress else {
            let alert = NSAlert()
            alert.messageText = "已有打印操作正在进行"
            alert.runModal()
            return
        }
        guard let document = tab.pdfDocument else {
            let alert = NSAlert()
            alert.messageText = "此格式暂不支持直接打印"
            alert.runModal()
            return
        }

        let printInfo = NSPrintInfo.shared
        guard let operation = document.printOperation(
            for: printInfo,
            scalingMode: .pageScaleToFit,
            autoRotate: true
        ) else { return }
        operation.canSpawnSeparateThread = false
        activeOperation = operation
        inProgress = true

        if let window = NSApp.keyWindow {
            operation.runOperationModal(
                for: window,
                delegate: self,
                didRun: #selector(printOperationDidRun(_:success:contextInfo:)),
                contextInfo: nil
            )
        } else {
            operation.run()
            finish()
        }
    }

    func preview(tab: DocumentTab) {
        guard let document = tab.pdfDocument else { return }
        if let previewWindow, previewWindow.isVisible {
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
        window.title = "打印预览 — \(tab.title)"
        window.contentView = view
        window.center()
        let controller = NSWindowController(window: window)
        controller.showWindow(nil)
        previewWindow = window
        previewController = controller
    }

    func closePreview() {
        previewWindow?.close()
        previewWindow = nil
        previewController = nil
    }

    @objc nonisolated func printOperationDidRun(
        _ printOperation: NSPrintOperation,
        success: Bool,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        Task { @MainActor in
            PrintingService.shared.finish()
        }
    }

    private func finish() {
        inProgress = false
        activeOperation = nil
    }
}
