import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: DocumentStore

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
        .sheet(isPresented: $store.isUpdatePanelPresented) {
            UpdateView()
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
                        Text(tab.title)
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
            HSplitView {
                if tab.pdfDocument != nil {
                    ThumbnailsView(tab: tab)
                }
                ZStack(alignment: .topLeading) {
                    documentContent(for: tab)
                    if let error = tab.errorMessage {
                        VStack {
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.white)
                                .padding(8)
                                .background(Color.red.opacity(0.8))
                                .cornerRadius(4)
                            Spacer()
                        }
                        .padding(10)
                    }
                }
                .frame(minWidth: 500)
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
            PDFCanvasView(tab: tab)
        } else if let url = tab.webPageURL {
            if tab.kind == .epub || tab.kind == .svg || tab.kind == .fb2 {
                WebView(url: url)
            } else {
                QuickLookView(url: url)
            }
        } else {
            Text(tab.errorMessage ?? "无法打开此文档")
                .foregroundColor(.secondary)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 16) {
            if let tab = store.activeTab {
                Text("\(tab.currentPageIndex + 1) / \(max(tab.pageCount, 1))")
                Text(tab.kind.displayName)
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
                Text(tab.zoomMode.title)
                Slider(value: Binding(
                    get: { tab.scale },
                    set: { tab.scale = $0; tab.zoomMode = .custom; tab.invalidate() }
                ), in: 0.25...6.0)
                .frame(width: 160)
            } else {
                Text("就绪")
            }
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    private func presentationOverlay(tab: DocumentTab) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if tab.pdfDocument != nil {
                PDFCanvasView(tab: tab)
            }
            KeyCatchingView { event in
                switch event.keyCode {
                case 53:
                    tab.isPresenting = false
                case 47 where event.modifierFlags.contains(.command):
                    tab.isPresenting = false
                case 123, 126, 116, 115:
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
