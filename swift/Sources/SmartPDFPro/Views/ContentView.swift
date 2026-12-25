import SwiftUI

struct ContentView: View {
    var preferences: Preferences = .shared
    @EnvironmentObject var store: DocumentStore
    @ObservedObject private var printing = PrintingService.shared

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            mainArea
            Divider()
            statusBar
        }
        .background(Color(NSColor.windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: .smartPDFOpenFiles)) { note in
            if let urls = note.object as? [URL] {
                store.open(urls: urls)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.activeTab?.isAnnotationPanelPresented ?? false },
            set: { store.activeTab?.isAnnotationPanelPresented = $0 }
        )) {
            if let tab = store.activeTab {
                AnnotationPanel(tab: tab)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.activeTab?.isPageManagerPresented ?? false },
            set: { store.activeTab?.isPageManagerPresented = $0 }
        )) {
            if let tab = store.activeTab {
                PageManagerView(tab: tab)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.activeTab?.isFidelityPanelPresented ?? false },
            set: { store.activeTab?.isFidelityPanelPresented = $0 }
        )) {
            if let tab = store.activeTab {
                FidelityReportView(tab: tab)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.activeTab?.isSearchPanelPresented ?? false },
            set: { store.activeTab?.isSearchPanelPresented = $0 }
        )) {
            if let tab = store.activeTab {
                SearchPanelView(tab: tab)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.activeTab?.isPrintPreflightPresented ?? false },
            set: { store.activeTab?.isPrintPreflightPresented = $0 }
        )) {
            if let tab = store.activeTab {
                PrintPreflightView(tab: tab)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.activeTab?.isSkimImportPreviewPresented ?? false },
            set: { store.activeTab?.isSkimImportPreviewPresented = $0 }
        )) {
            if let tab = store.activeTab, let report = tab.pendingSkimImport {
                SkimImportPreviewView(tab: tab, report: report)
            }
        }
        .sheet(isPresented: $store.isUpdatePanelPresented) {
            UpdateView(service: .shared)
                .environmentObject(store)
        }
        .overlay {
            if let tab = store.activeTab, tab.isPresenting {
                presentationOverlay(tab: tab)
            }
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(store.tabs) { tab in
                HStack(spacing: 6) {
                    Button {
                        store.select(tabID: tab.id)
                    } label: {
                        Text(tab.isDirty ? "\(tab.title) · 已修改" : tab.title)
                            .lineLimit(1)
                            .frame(maxWidth: 180)
                    }
                    .buttonStyle(.plain)
                    Button {
                        store.close(tabID: tab.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(tab.id == store.activeTabID ? Color.accentColor.opacity(0.18) : Color.clear)
                .cornerRadius(5)
            }
            Button {
                store.openFilesFromPanel()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            Spacer()
        }
        .frame(height: 36)
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var mainArea: some View {
        if let tab = store.activeTab {
            if let cropPage = tab.cropPageIndex {
                VStack(spacing: 6) {
                    Text("正在裁剪第 \(cropPage + 1) 页：在页面拖出需要保留的区域。")
                        .font(.caption)
                        .foregroundColor(.orange)
                    Button("取消裁剪") {
                        tab.cropPageIndex = nil
                        tab.errorMessage = nil
                    }
                }
                .frame(height: 44)
            }
            GeometryReader { geometry in
                let maxSidebarWidth = SidebarPanelView.maximumWidth
                SidebarSplitView(
                    tab: tab,
                    preferences: preferences,
                    hasSidebar: tab.pdfDocument != nil || !tab.tocEntries.isEmpty,
                    sidebar: AnyView(Group {
                        if tab.pdfDocument != nil {
                            if tab.isSidebarPresented {
                                SidebarPanelView(tab: tab, maxWidth: maxSidebarWidth)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                SidebarCollapsedStrip(tab: tab)
                                    .frame(width: SidebarPanelView.collapsedWidth)
                            }
                        } else if !tab.tocEntries.isEmpty {
                            if tab.isSidebarPresented {
                                DocumentTOCView(tab: tab)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                SidebarCollapsedStrip(tab: tab)
                                    .frame(width: SidebarPanelView.collapsedWidth)
                            }
                        }
                    }),
                    detail: AnyView(ZStack(alignment: .topLeading) {
                        documentContent(for: tab)
                            .id(tab.id)
                        if let message = tab.errorMessage ?? tab.notice, tab.pdfDocument != nil || tab.webPageURL != nil {
                            HStack {
                                Text(message).textSelection(.enabled)
                                Button {
                                    if tab.errorMessage != nil { tab.errorMessage = nil } else { tab.notice = nil }
                                } label: { Label("关闭提示", systemImage: "xmark") }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.plain)
                            }
                            .font(.callout)
                            .padding(10)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .padding(10)
                        }
                    }
                    .frame(minWidth: min(SidebarPanelView.readerMinimumWidth, max(0, geometry.size.width - maxSidebarWidth - SidebarPanelView.dividerWidth)),
                           maxWidth: .infinity, maxHeight: .infinity))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 56))
                    .foregroundColor(.secondary)
                Text("打开一个 PDF、EPUB、CBZ 或图片开始阅读")
                    .font(.title3)
                Button("打开…") { store.openFilesFromPanel() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func documentContent(for tab: DocumentTab) -> some View {
        if tab.pdfDocument != nil {
            if tab.showsInteractiveCanvas {
                PDFCanvasView(tab: tab)
            } else {
                // 主阅读路径：后台 CGPDFDocument 按页渲染，正文层 LRU 缓存供虚拟化页面条显示。
                BackgroundPDFReaderView(tab: tab)
            }
        } else if tab.epub != nil || tab.fb2 != nil || tab.mobiHTML != nil {
            BookReaderView(tab: tab).id(tab.id)
        } else if let url = tab.webPageURL {
            QuickLookView(url: url)
        } else {
            Text(tab.errorMessage ?? "无法打开此文档")
                .foregroundColor(.secondary)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 16) {
            if let tab = store.activeTab, tab.pdfDocument != nil {
                Text("\(tab.currentPageIndex + 1) / \(max(tab.pageCount, 1))")
                Text(tab.kind.displayName)
                Picker("显示", selection: Binding(
                    get: { tab.viewMode },
                    set: { tab.viewMode = $0; preferences.saveViewSettings(from: tab); tab.invalidate() }
                )) {
                    ForEach(ViewMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .frame(width: 134)
                Text(tab.zoomMode.title)
                Menu("缩放预设") {
                    ForEach(Preferences.zoomPresets, id: \.self) { factor in
                        Button("\(Int((factor * 100).rounded()))%") {
                            tab.zoomMode = .custom
                            tab.scale = factor
                            preferences.saveViewSettings(from: tab)
                            tab.invalidate()
                        }
                    }
                }
                Picker("工具", selection: Binding(
                    get: { tab.tool },
                    set: { tab.tool = $0 }
                )) {
                    ForEach(AnnotationTool.allCases) { tool in
                        Text(tool.title).tag(tool)
                    }
                }
                .frame(width: 120)
                Button("撤销") { tab.undo() }.disabled(!tab.canUndo)
                Button("重做") { tab.redo() }.disabled(!tab.canRedo)
                Button("演示") { tab.isPresenting = true }
                Button(tab.isSidebarPresented ? "隐藏侧栏" : "侧栏") {
                    tab.toggleSidebar()
                }
                .help("显示或隐藏左侧书签/缩略图/目录侧栏")
                Button("搜索") { tab.isSearchPanelPresented = true }
                    .help("在文档内查找文字（⌘F）")
                if !tab.fidelityIssues.isEmpty {
                    Button("保真报告 \(tab.fidelityIssues.count)") {
                        tab.isFidelityPanelPresented = true
                    }
                    .foregroundColor(.orange)
                    .help("查看解析或渲染时被跳过/降级的对象，并可跳转到对应页核对")
                }
                Button(tab.showsInteractiveCanvas ? "退出精确交互" : "文字/链接") {
                    if tab.showsInteractiveCanvas {
                        tab.usesInteractiveCanvas = false
                        if tab.tool != .none { tab.tool = .none }
                    } else {
                        tab.usesInteractiveCanvas = true
                    }
                }
                .help("精确交互模式由 PDFKit 提供文字选择、复制与链接点击；默认阅读由后台渲染")
                Slider(value: Binding(
                    get: { tab.scale },
                    set: { tab.scale = $0; tab.zoomMode = .custom; preferences.saveViewSettings(from: tab); tab.invalidate() }
                ), in: Preferences.customScaleRange)
                .frame(width: 160)
            } else if let tab = store.activeTab {
                Text(tab.kind.displayName)
                if let book = tab.epub { Text("共 \(book.chapters.count) 章") }
                if !tab.tocEntries.isEmpty {
                    Button(tab.isSidebarPresented ? "隐藏目录" : "目录") {
                        tab.toggleSidebar()
                    }
                    .help("显示或隐藏左侧目录")
                }
                if let book = tab.fb2 { Text(book.title) }
                if !PrintingService.printableWebURLs(for: tab).isEmpty {
                    Button("打印预检") { tab.isPrintPreflightPresented = true }
                        .help("查看预计页数、分辨率并选择要打印的章节")
                }
            } else {
                Text("就绪")
            }
            Spacer()
            if let status = printing.conversionStatus {
                if let progress = printing.conversionProgress {
                    ProgressView(value: progress)
                        .frame(width: 90)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(status).lineLimit(1)
                if printing.isConversionCancellable {
                    Button("取消转换") { printing.cancelConversion() }
                        .keyboardShortcut(.cancelAction)
                }
            } else if printing.isBusy {
                ProgressView().controlSize(.small)
                Text("正在打印…")
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    private func presentationOverlay(tab: DocumentTab) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if tab.pdfDocument != nil {
                if let page = tab.page(at: tab.currentPageIndex), !page.annotations.isEmpty {
                    PDFCanvasView(tab: tab)
                        .background(Color.black)
                } else {
                    PresentationPageView(tab: tab)
                }
            }
            KeyCatchingView { event in
                switch event.keyCode {
                case 53:
                    tab.isPresenting = false
                case 44 where event.modifierFlags.contains(.command):
                    tab.isPresenting = false
                case 115:
                    tab.goToPage(0)
                case 119:
                    tab.goToPage(tab.pageCount - 1)
                case 123, 126, 116:
                    tab.movePage(by: -1)
                case 124, 125, 121, 49:
                    tab.movePage(by: 1)
                default:
                    break
                }
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
        }
    }
}
