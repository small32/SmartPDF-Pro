import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AppCommands: Commands {
    @ObservedObject var store: DocumentStore
    @ObservedObject private var preferences = Preferences.shared
    @ObservedObject private var updates = UpdateService.shared

    private var updateCommandTitle: String {
        if updates.isDownloading { return "查看下载进度…" }
        if updates.stagedPackage != nil { return "更新已就绪…" }
        return "检查更新…"
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("打开…") { openFiles() }
                .keyboardShortcut("o", modifiers: .command)
            Menu("最近打开") {
                if store.recentURLs.isEmpty {
                    Text("无最近文件").disabled(true)
                } else {
                    ForEach(store.recentURLs, id: \.self) { url in
                        Button(url.lastPathComponent) { store.open(urls: [url]) }
                    }
                    Divider()
                    Button("清除最近记录") { store.clearRecent() }
                }
            }
            Divider()
            Button("关闭当前文档") { store.closeActiveTab() }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(store.activeTab == nil)
        }

        CommandGroup(replacing: .undoRedo) {
            Button("撤销") { store.activeTab?.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(store.activeTab?.canUndo != true)
            Button("重做") { store.activeTab?.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(store.activeTab?.canRedo != true)
        }

        CommandGroup(after: .saveItem) {
            Button("打印…") { printActive() }
                .keyboardShortcut("p", modifiers: .command)
            Button("打印预检…") { store.activeTab?.isPrintPreflightPresented = true }
                .disabled(store.activeTab?.pdfDocument != nil || PrintingService.printableWebURLs(for: store.activeTab ?? DocumentTab(url: URL(fileURLWithPath: "/tmp/empty"))).isEmpty)
            Button("打印预览…") { previewActive() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("关闭打印预览") { PrintingService.shared.closePreview() }
            Button("另存为 PDF 副本…") { saveCopy() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(store.activeTab?.pdfDocument == nil)
            Button("创建未签名编辑副本…") { createUnsignedCopy() }
                .disabled(store.activeTab?.hasDigitalSignatures != true)
        }

        CommandMenu("页面") {
            Button("查找…") { store.activeTab?.isSearchPanelPresented = true }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(store.activeTab?.pdfDocument == nil)
            Button("查找下一处") { store.activeTab?.moveSearchResult(by: 1) }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(store.activeTab?.searchResults.isEmpty ?? true)
            Button("查找上一处") { store.activeTab?.moveSearchResult(by: -1) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(store.activeTab?.searchResults.isEmpty ?? true)
            Divider()
            Button("管理页面…") { store.activeTab?.isPageManagerPresented = true }
                .disabled(store.activeTab?.pdfDocument == nil)
            Divider()
            Button("下一页") { store.activeTab?.movePage(by: 1) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button("上一页") { store.activeTab?.movePage(by: -1) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Divider()
            Button(store.activeTab?.pdfDocument == nil && !(store.activeTab?.tocEntries.isEmpty ?? true)
                   ? "显示/隐藏目录侧栏" : "显示/隐藏书签侧栏") {
                if let tab = store.activeTab, tab.pdfDocument == nil, !tab.tocEntries.isEmpty {
                    tab.toggleSidebar()
                } else {
                    store.activeTab?.toggleBookmarkSidebar()
                }
            }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(store.activeTab?.pdfDocument == nil && (store.activeTab?.tocEntries.isEmpty ?? true))
            Button("下一书签") { store.activeTab?.moveBookmark(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled(store.activeTab?.bookmarks.isEmpty ?? true)
            Button("上一书签") { store.activeTab?.moveBookmark(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled(store.activeTab?.bookmarks.isEmpty ?? true)
            Divider()
            Button("首页") { store.activeTab?.goToPage(0) }
                .keyboardShortcut(.home, modifiers: [])
            Button("末页") { store.activeTab?.goToPage((store.activeTab?.pageCount ?? 1) - 1) }
                .keyboardShortcut(.end, modifiers: [])
        }

        CommandMenu("视图") {
            Picker("显示模式", selection: viewModeBinding) {
                ForEach(ViewMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Divider()
            Button("保真报告…") { store.activeTab?.isFidelityPanelPresented = true }
                .disabled(store.activeTab?.fidelityIssues.isEmpty ?? true)
            Divider()
            Button("统一页宽") { setViewMode(.continuous, zoom: .fitWidth) }
            Button("适应宽度") { setZoomMode(.fitWidth) }
            Button("实际大小") { setActualSize() }
                .keyboardShortcut("0", modifiers: .command)
            Button("放大") { zoom(by: 1.2) }
                .keyboardShortcut("+", modifiers: .command)
            Button("缩小") { zoom(by: 1 / 1.2) }
                .keyboardShortcut("-", modifiers: .command)
            Divider()
            Menu("缩放预设") {
                ForEach(Preferences.zoomPresets, id: \.self) { factor in
                    Button("\(Int((factor * 100).rounded()))%") { setZoom(factor) }
                }
            }
            Button("还原视图设置") { resetViewSettings() }
            Divider()
            Button("演示模式") { store.activeTab?.isPresenting.toggle() }
                .disabled(store.activeTab?.pdfDocument == nil)
            Button(store.activeTab?.showsInteractiveCanvas == true ? "退出精确交互（文字/链接）" : "精确交互（文字/链接）") {
                guard let tab = store.activeTab else { return }
                if tab.showsInteractiveCanvas {
                    tab.usesInteractiveCanvas = false
                    if tab.tool != .none { tab.tool = .none }
                } else {
                    tab.usesInteractiveCanvas = true
                }
            }
            .disabled(store.activeTab?.pdfDocument == nil)
        }

        CommandMenu("批注") {
            Button("显示批注面板") { store.activeTab?.isAnnotationPanelPresented = true }
            Button("复制选中文字") {
                guard let text = store.activeTab?.selectedText, !text.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            Divider()
            ForEach(AnnotationTool.allCases) { tool in
                Button(tool.title) { store.activeTab?.tool = tool }
            }
            Divider()
            Button("导入 Skim 批注…") { importSkim() }
        }

        CommandGroup(after: .appInfo) {
            Button(updateCommandTitle) {
                store.isUpdatePanelPresented = true
                Task { await updates.check() }
            }
            .disabled(updates.isInstalling)
        }
    }

    private func openFiles() {
        store.openFilesFromPanel()
    }

    /// 菜单读取当前文档；没有打开文档时显示并编辑已保存偏好。
    private var viewModeBinding: Binding<ViewMode> {
        Binding(
            get: { store.activeTab?.viewMode ?? preferences.viewMode },
            set: { setViewMode($0) }
        )
    }

    private func zoom(by factor: CGFloat) {
        let current = store.activeTab?.scale ?? preferences.customScale
        setZoom(current * factor)
    }

    private func setViewMode(_ mode: ViewMode, zoom: ZoomMode? = nil) {
        if let tab = store.activeTab {
            tab.viewMode = mode
            if let zoom { tab.zoomMode = zoom }
            preferences.saveViewSettings(from: tab)
            tab.invalidate()
        } else {
            preferences.viewMode = mode
            if let zoom { preferences.zoomMode = zoom }
        }
    }

    private func setZoomMode(_ mode: ZoomMode) {
        if let tab = store.activeTab {
            tab.zoomMode = mode
            if mode == .custom { tab.scale = Preferences.normalizeScale(preferences.customScale) }
            preferences.saveViewSettings(from: tab)
            tab.invalidate()
        } else {
            preferences.zoomMode = mode
        }
    }

    private func setActualSize() {
        if let tab = store.activeTab {
            tab.zoomMode = .actualSize
            tab.scale = 1.0
            preferences.saveViewSettings(from: tab)
            tab.invalidate()
        } else {
            preferences.zoomMode = .actualSize
            preferences.customScale = 1.0
        }
    }

    private func setZoom(_ value: CGFloat) {
        let scale = Preferences.normalizeScale(value)
        if let tab = store.activeTab {
            tab.zoomMode = .custom
            tab.scale = scale
            preferences.saveViewSettings(from: tab)
            tab.invalidate()
        } else {
            preferences.zoomMode = .custom
            preferences.customScale = scale
        }
    }

    private func resetViewSettings() {
        preferences.resetViewSettings(to: store.activeTab)
    }

    private func createUnsignedCopy() {
        guard let tab = store.activeTab, tab.hasDigitalSignatures else { return }
        let alert = NSAlert()
        alert.messageText = "创建未签名编辑副本？"
        alert.informativeText = "新文件仅重绘页面正文，不保留数字签名、表单、批注、链接和书签。页面上可能仍有印章图像，它不代表有效签名。原文件保持不变，请选择未使用的文件名。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "创建未签名副本")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = tab.url.deletingPathExtension().lastPathComponent + " 未签名副本.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try tab.writeUnsignedCopy(to: url)
            store.open(urls: [url])
        } catch {
            tab.errorMessage = "未签名副本创建失败：\(error.localizedDescription)"
        }
    }

    private func saveCopy() {
        guard let tab = store.activeTab, tab.pdfDocument != nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = tab.url.deletingPathExtension().lastPathComponent + " 副本.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !store.tabs.contains(where: { $0.url.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }) else {
            tab.errorMessage = "不能覆盖正在阅读的文件，请选择其他名称。"
            return
        }
        do {
            let data = try tab.pdfCopyData()
            try data.write(to: url, options: .atomic)
            tab.errorMessage = nil
            tab.notice = tab.isDirty ? "已保存副本，原文档仍有未保存的修改。" : "已保存 PDF 副本。"
        } catch {
            tab.errorMessage = "保存 PDF 副本失败：\(error.localizedDescription)"
        }
    }

    private func printActive() {
        guard let tab = store.activeTab else { return }
        PrintingService.shared.print(tab: tab)
    }

    private func previewActive() {
        guard let tab = store.activeTab else { return }
        PrintingService.shared.preview(tab: tab)
    }

    private func importSkim() {
        guard let tab = store.activeTab, tab.pdfDocument != nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "skim") ?? .data]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = SkimImporter.report(from: url)
        guard let document = tab.pdfDocument else { return }
        guard !report.annotations.isEmpty else {
            tab.errorMessage = report.summary
            return
        }
        // 先进入导入前原位叠层预览与差异报告，用户勾选后才写入文档与撤销栈。
        tab.pendingSkimImport = report
        tab.isSkimImportPreviewPresented = true
    }
}
