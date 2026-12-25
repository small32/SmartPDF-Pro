import AppKit
import SwiftUI

/// 左侧导航侧栏：单次占位、书签/缩略图标签页共享宽度。
struct SidebarPanelView: View {
    @ObservedObject var tab: DocumentTab
    let maxWidth: CGFloat

    static let minimumWidth: CGFloat = Preferences.sidebarWidthRange.lowerBound
    static let maximumWidth: CGFloat = Preferences.sidebarWidthRange.upperBound
    static let readerMinimumWidth: CGFloat = 500
    static let dividerWidth: CGFloat = 1
    static let collapsedWidth: CGFloat = 28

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

/// 电子书/HTML 书籍左侧目录：直接复用 PDF 侧栏的 NSSplitView 宽度、拖动保存与折叠策略。
struct DocumentTOCView: View {
    @ObservedObject var tab: DocumentTab

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("目录").font(.headline)
                Spacer()
                Button { tab.toggleSidebar() } label: {
                    Image(systemName: "sidebar.left")
                }
                .buttonStyle(.plain)
                .help("隐藏目录侧栏")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(tab.tocEntries) { entry in
                        EPUBTOCEntryRow(tab: tab, entry: entry, depth: 0)
                    }
                }
                .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(NSColor.controlBackgroundColor))
        .clipped()
    }
}

private struct EPUBTOCEntryRow: View {
    @ObservedObject var tab: DocumentTab
    let entry: EPUBTOCEntry
    let depth: Int
    private final class ExpansionState: ObservableObject { @Published var value = true }
    @StateObject private var expansion = ExpansionState()

    private var isActive: Bool {
        guard let index = entry.chapterIndex, index == tab.bookChapterIndex else { return false }
        if let fragment = entry.fragment { return tab.bookAnchorFragment == fragment }
        return tab.bookAnchorFragment == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                if entry.children.isEmpty {
                    Spacer().frame(width: 16)
                } else {
                    Button { expansion.value.toggle() } label: {
                        Image(systemName: expansion.value ? "chevron.down" : "chevron.right")
                            .frame(width: 16)
                    }
                    .buttonStyle(.plain)
                    .help(expansion.value ? "折叠子目录" : "展开子目录")
                }
                Button {
                    if let index = entry.chapterIndex {
                        tab.selectTOCEntry(entry)
                    }
                } label: {
                    Text(entry.title)
                        .font(isActive ? .callout.bold() : .callout)
                        .foregroundColor(isActive ? .accentColor : .primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help(entry.title)
            }
            .padding(.leading, CGFloat(depth) * 12)
            .padding(.vertical, 3)
            .padding(.horizontal, 4)
            .background(isActive ? Color.accentColor.opacity(0.12) : Color.clear)
            .cornerRadius(4)
            if expansion.value && !entry.children.isEmpty {
                ForEach(entry.children) { child in
                    EPUBTOCEntryRow(tab: tab, entry: child, depth: depth + 1)
                }
            }
        }
    }
}

/// 侧栏收起时保留入口，与原先“书签”按钮功能一致，也可直接打开缩略图或 EPUB 目录。
struct SidebarCollapsedStrip: View {
    @ObservedObject var tab: DocumentTab

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 8)
            if tab.pdfDocument == nil && !tab.tocEntries.isEmpty {
                Button {
                    tab.toggleSidebar()
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "list.bullet")
                        Text("目录").font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                }
                .help("打开目录侧栏")
            } else {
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
            }
            Spacer()
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 5)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

/// 按真实 NSSplitView 分栏位置回写与恢复侧栏宽度，用户可继续拖动分隔条。
struct SidebarSplitView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab
    @EnvironmentObject var store: DocumentStore
    var preferences: Preferences = .shared
    let hasSidebar: Bool
    let sidebar: AnyView
    let detail: AnyView

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab, hasSidebar: hasSidebar, preferences: preferences) }

    func makeNSView(context: Context) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = context.coordinator
        let left = NSHostingView(rootView: AnyView(sidebar.environmentObject(store)))
        let right = NSHostingView(rootView: AnyView(detail.environmentObject(store)))
        if hasSidebar { split.addArrangedSubview(left) }
        split.addArrangedSubview(right)
        context.coordinator.split = split
        context.coordinator.leftHost = left
        context.coordinator.rightHost = right
        context.coordinator.lastExpanded = context.coordinator.isExpanded
        context.coordinator.lastDocumentID = tab.id
        return split
    }

    func updateNSView(_ split: NSSplitView, context: Context) {
        let coordinator = context.coordinator
        let previousExpanded = coordinator.lastExpanded
        let previousDocumentID = coordinator.lastDocumentID
        coordinator.tab = tab
        coordinator.hasSidebar = hasSidebar
        coordinator.preferences = preferences
        coordinator.lastExpanded = coordinator.isExpanded
        coordinator.lastDocumentID = tab.id
        coordinator.leftHost?.rootView = AnyView(sidebar.environmentObject(store))
        coordinator.rightHost?.rootView = AnyView(detail.environmentObject(store))
        if let left = coordinator.leftHost {
            let hasLeft = split.arrangedSubviews.contains(left)
            if hasSidebar && !hasLeft {
                split.insertArrangedSubview(left, at: 0)
            } else if !hasSidebar && hasLeft {
                split.removeArrangedSubview(left)
                left.removeFromSuperview()
            }
        }
        guard split.bounds.width > 0 else { return }
        coordinator.recordSplitWidth(split)
        split.layoutSubtreeIfNeeded()
        if !coordinator.didRestoreInitialPosition {
            coordinator.didRestoreInitialPosition = true
            if coordinator.isExpanded { coordinator.restoreSidebarPosition() }
        } else if previousDocumentID != tab.id && coordinator.isExpanded {
            coordinator.restoreSidebarPosition()
        } else if !previousExpanded && coordinator.isExpanded {
            coordinator.restoreSidebarPosition()
        } else if previousExpanded && !coordinator.isExpanded && hasSidebar {
            coordinator.collapseSidebar()
        }
        coordinator.recordSplitWidth(split)
    }

    final class Coordinator: NSObject, NSSplitViewDelegate {
        var tab: DocumentTab
        var hasSidebar: Bool
        var preferences: Preferences
        var lastExpanded: Bool
        var lastDocumentID: UUID
        var didRestoreInitialPosition = false
        private var isApplyingInternalPosition = false
        private var lastSplitWidth: CGFloat = 0
        weak var split: NSSplitView?
        var leftHost: NSHostingView<AnyView>?
        var rightHost: NSHostingView<AnyView>?

        init(tab: DocumentTab, hasSidebar: Bool, preferences: Preferences) {
            self.tab = tab
            self.hasSidebar = hasSidebar
            self.preferences = preferences
            self.lastExpanded = hasSidebar && tab.isSidebarPresented
            self.lastDocumentID = tab.id
        }

        var isExpanded: Bool { hasSidebar && tab.isSidebarPresented }

        private func sidebarMaxWidth(in split: NSSplitView) -> CGFloat {
            let total = split.bounds.width
            let readerMin = min(SidebarPanelView.readerMinimumWidth,
                                max(0, total - SidebarPanelView.maximumWidth - SidebarPanelView.dividerWidth))
            return min(SidebarPanelView.maximumWidth,
                       max(SidebarPanelView.minimumWidth, total - readerMin - split.dividerThickness))
        }

        private func dividerBounds(in split: NSSplitView) -> (lower: CGFloat, upper: CGFloat) {
            isExpanded ? (SidebarPanelView.minimumWidth, sidebarMaxWidth(in: split))
                       : (SidebarPanelView.collapsedWidth, SidebarPanelView.collapsedWidth)
        }

        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            guard dividerIndex == 0 else { return proposedMinimumPosition }
            return max(proposedMinimumPosition, dividerBounds(in: splitView).lower)
        }

        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            guard dividerIndex == 0 else { return proposedMaximumPosition }
            return min(proposedMaximumPosition, dividerBounds(in: splitView).upper)
        }

        func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            guard dividerIndex == 0 else { return proposedPosition }
            let bounds = dividerBounds(in: splitView)
            return min(max(proposedPosition, bounds.lower), bounds.upper)
        }

        func splitView(_ split: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
            guard split.bounds.width > 0, split.arrangedSubviews.count == 2 else {
                split.adjustSubviews()
                return
            }
            isApplyingInternalPosition = true
            defer { isApplyingInternalPosition = false }
            let bounds = dividerBounds(in: split)
            let width = min(max(tab.sidebarWidth, bounds.lower), bounds.upper)
            let offset = width + split.dividerThickness
            split.arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: width, height: split.bounds.height)
            split.arrangedSubviews[1].frame = NSRect(x: offset, y: 0, width: max(0, split.bounds.width - offset), height: split.bounds.height)
            didRestoreInitialPosition = true
            recordSplitWidth(split)
        }

        func recordSplitWidth(_ split: NSSplitView) {
            if split.bounds.width > 0 { lastSplitWidth = split.bounds.width }
        }

        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let split = notification.object as? NSSplitView else { return }
            let currentSplitWidth = split.bounds.width
            let splitResized = lastSplitWidth > 0 && abs(currentSplitWidth - lastSplitWidth) > 0.5
            recordSplitWidth(split)
            guard split.arrangedSubviews.count == 2,
                  split.arrangedSubviews[0] === leftHost,
                  isExpanded,
                  didRestoreInitialPosition,
                  !isApplyingInternalPosition,
                  !splitResized else { return }
            let bounds = dividerBounds(in: split)
            let width = min(max(split.arrangedSubviews[0].frame.width, bounds.lower), bounds.upper)
            guard abs(tab.sidebarWidth - width) > 0.5 else { return }
            tab.sidebarWidth = width
            preferences.saveSidebarWidth(width)
        }

        func restoreSidebarPosition() {
            guard let split, split.arrangedSubviews.count == 2 else { return }
            let bounds = dividerBounds(in: split)
            isApplyingInternalPosition = true
            defer { isApplyingInternalPosition = false }
            split.setPosition(min(max(tab.sidebarWidth, bounds.lower), bounds.upper), ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
        }

        func collapseSidebar() {
            guard let split, split.arrangedSubviews.count == 2 else { return }
            isApplyingInternalPosition = true
            defer { isApplyingInternalPosition = false }
            split.setPosition(SidebarPanelView.collapsedWidth, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
        }
    }
}
