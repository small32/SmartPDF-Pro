import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: DocumentStore?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let urls = CommandLine.arguments.dropFirst()
            .map { URL(fileURLWithPath: $0) }
            .filter {
                FileManager.default.fileExists(atPath: $0.path)
                    && DocumentKind(pathExtension: $0.pathExtension).isSupported
            }
        if !urls.isEmpty {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .smartPDFOpenFiles, object: urls)
            }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let tab = self.store?.activeTab else { return event }
            switch event.keyCode {
            case 96: // F5
                tab.isPresenting = true
                return nil
            case 116: // PageUp
                tab.movePage(by: -1)
                return nil
            case 121: // PageDown
                tab.movePage(by: 1)
                return nil
            default:
                return event
            }
        }
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        NotificationCenter.default.post(name: .smartPDFOpenFiles, object: urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let hasUnsaved = store?.tabs.contains(where: \.isDirty) ?? false
        guard hasUnsaved else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "有文档尚未保存"
        alert.informativeText = "退出后未保存的批注和页面修改将丢失。"
        alert.addButton(withTitle: "放弃并退出")
        alert.addButton(withTitle: "取消")
        alert.alertStyle = .warning
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}
