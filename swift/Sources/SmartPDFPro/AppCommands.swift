import AppKit
import SwiftUI

struct AppCommands: Commands {
    let store: DocumentStore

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
            Button("撤销") { store.activeTab?.undo() }
                .keyboardShortcut("z", modifiers: .command)
            Button("重做") { store.activeTab?.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            Divider()
            Button("关闭当前文档") { store.closeActiveTab() }
                .keyboardShortcut("w", modifiers: .command)
        }

        CommandGroup(after: .saveItem) {
            Button("打印…") { printActive() }
                .keyboardShortcut("p", modifiers: .command)
            Button("打印预览…") { previewActive() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("关闭打印预览") { PrintingService.shared.closePreview() }
            Button("另存为 PDF 副本…") { saveCopy() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
        }

        CommandMenu("页面") {
            Button("管理页面…") { store.activeTab?.isPageManagerPresented = true }
            Divider()
            Button("下一页") { store.activeTab?.movePage(by: 1) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button("上一页") { store.activeTab?.movePage(by: -1) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("首页") { store.activeTab?.goToPage(0) }
                .keyboardShortcut(.home, modifiers: [])
            Button("末页") { store.activeTab?.goToPage((store.activeTab?.pageCount ?? 1) - 1) }
                .keyboardShortcut(.end, modifiers: [])
        }

        CommandMenu("视图") {
            Picker("显示模式", selection: Binding(
                get: { store.activeTab?.viewMode ?? .continuous },
                set: { store.activeTab?.viewMode = $0 }
            )) {
                ForEach(ViewMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Divider()
            Button("统一页宽") {
                store.activeTab?.viewMode = .continuous
                store.activeTab?.zoomMode = .fitWidth
                store.activeTab?.invalidate()
            }
            Button("适应宽度") {
                store.activeTab?.zoomMode = .fitWidth
                store.activeTab?.invalidate()
            }
            Button("实际大小") {
                store.activeTab?.zoomMode = .actualSize
                store.activeTab?.scale = 1.0
                store.activeTab?.invalidate()
            }
            .keyboardShortcut("0", modifiers: .command)
            Button("放大") { zoom(by: 1.2) }
                .keyboardShortcut("+", modifiers: .command)
            Button("缩小") { zoom(by: 1 / 1.2) }
                .keyboardShortcut("-", modifiers: .command)
            Divider()
            Menu("缩放预设") {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { factor in
                    Button("\(Int(factor * 100))%") { setZoom(factor) }
                }
            }
            Divider()
            Button("演示模式") { store.activeTab?.isPresenting.toggle() }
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

        CommandGroup(after: .help) {
            Button("检查更新…") { store.isUpdatePanelPresented = true }
        }
    }

    private func openFiles() {
        store.openFilesFromPanel()
    }

    private func zoom(by factor: CGFloat) {
        guard let tab = store.activeTab else { return }
        setZoom(tab.scale * factor)
    }

    private func setZoom(_ value: CGFloat) {
        guard let tab = store.activeTab else { return }
        tab.zoomMode = .custom
        tab.scale = min(max(value, 0.25), 6.0)
        tab.invalidate()
    }

    private func saveCopy() {
        guard let tab = store.activeTab, let document = tab.pdfDocument else { return }
        let panel = NSSavePanel()
        panel.allowedFileTypes = ["pdf"]
        panel.nameFieldStringValue = tab.url.deletingPathExtension().lastPathComponent + " 副本.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if document.write(to: url) {
            tab.errorMessage = "已保存 PDF 副本；原文档仍处于未保存状态。"
        } else {
            tab.errorMessage = "保存 PDF 副本失败。"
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
        panel.allowedFileTypes = ["skim"]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let annotations = SkimImporter.annotations(from: url)
        guard !annotations.isEmpty else {
            tab.errorMessage = "未从 Skim 文件中读取到可导入的批注。"
            return
        }
        tab.mutate {
            AnnotationWriter.importSkim(annotations, into: tab.pdfDocument!)
        }
    }
}
