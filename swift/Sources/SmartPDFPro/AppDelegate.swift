import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: DocumentStore? {
        didSet {
            if pendingUpdateNotice, let store {
                pendingUpdateNotice = false
                store.isUpdatePanelPresented = true
            }
        }
    }
    private var pendingUpdateNotice = false
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 只登记待确认；真正的就绪信号由主窗口首帧探针（LaunchConfirmationProbe）发出。
        LaunchConfirmation.shared.arm()
        // 回收异常退出安装器遗留的已确认备份；安装器仍存活时保留给其完成回滚或清理。
        UpdateInstaller.recoverInterruptedInstallations()
        UpdateService.cleanStaleStagedArchives()
        scheduleAutomaticUpdateCheck()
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
            guard let self, let tab = self.store?.activeTab,
                  tab.pdfDocument != nil, NSApp.modalWindow == nil else { return event }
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

    private func scheduleAutomaticUpdateCheck() {
        guard Preferences.shared.checksForUpdatesAtLaunch else { return }
        Task { @MainActor [weak self] in
            let service = UpdateService.shared
            service.onAutomaticUpdateFound = { [weak self] in
                guard let self else { return }
                if let store = self.store {
                    store.isUpdatePanelPresented = true
                } else {
                    self.pendingUpdateNotice = true
                }
            }
            service.hasUnsavedDocuments = { [weak self] in
                self?.store?.tabs.contains(where: \.isDirty) ?? false
            }
            service.isPrintingBusy = { PrintingService.shared.isBusy }
            await service.check(automatic: true)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        NotificationCenter.default.post(name: .smartPDFOpenFiles, object: urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 新版已确认启动且安装事务完成：旧实例必须立即让出，不再走未保存文档或普通关闭拦截。
        if UpdateService.shared.isRestartingAfterUpdate { return .terminateNow }
        // 安装事务（原子交换 + 新版启动确认）不可被 ⌘Q 打断，否则可能留下未确认的新版与备份。
        guard !UpdateService.shared.isInstalling else { return .terminateCancel }
        let hasUnsaved = store?.tabs.contains(where: \.isDirty) ?? false
        guard hasUnsaved else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "有文档尚未保存"
        alert.informativeText = "退出后未保存的批注和页面修改将丢失。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "放弃并退出").hasDestructiveAction = true
        alert.alertStyle = .warning
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.tabs.forEach { $0.cleanupTempDirectory() }
    }
}
