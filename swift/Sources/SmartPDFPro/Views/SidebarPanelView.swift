import AppKit
import SwiftUI

/// 左侧导航侧栏：单次占位、书签/缩略图标签页共享宽度，最多占窗口三分之一。
struct SidebarPanelView: View {
    @ObservedObject var tab: DocumentTab
    let maxWidth: CGFloat

    static let minimumWidth: CGFloat = 124

    static func widthLimit(windowWidth: CGFloat) -> CGFloat {
        max(0, floor(windowWidth / 3))
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("侧栏内容", selection: Binding(
                get: { tab.sidebarTab },
                set: { tab.selectSidebarTab($0) }
            )) {
                ForEach(SidebarTab.allCases, id: \.self) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 6)
            Divider()
            switch tab.sidebarTab {
            case .bookmarks:
                BookmarkOutlineView(tab: tab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .thumbnails:
                ThumbnailsView(tab: tab, maxWidth: maxWidth)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
        .clipped()
    }
}

/// 侧栏收起时保留两个标签入口，与原先“书签”按钮功能一致，也可直接打开缩略图。
struct SidebarCollapsedStrip: View {
    @ObservedObject var tab: DocumentTab

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 8)
            Button {
                tab.selectSidebarTab(.bookmarks)
            } label: {
                VStack(spacing: 5) {
                    Image(systemName: "bookmark")
                    Text("书签").font(.caption)
                }
                .frame(maxWidth: .infinity)
            }
            .help("打开书签标签页")
            Button {
                tab.selectSidebarTab(.thumbnails)
            } label: {
                VStack(spacing: 5) {
                    Image(systemName: "square.grid.2x2")
                    Text("缩略图").font(.caption)
                }
                .frame(maxWidth: .infinity)
            }
            .help("打开缩略图标签页")
            Spacer()
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 5)
        .background(Color(NSColor.controlBackgroundColor))
    }
}
