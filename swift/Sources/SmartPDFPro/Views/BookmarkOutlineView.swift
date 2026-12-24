import SwiftUI

/// PDF 大纲书签侧栏：按层级显示标题与目标页，点击跳转，当前所在章节高亮。
struct BookmarkOutlineView: View {
    @ObservedObject var tab: DocumentTab

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("书签").font(.headline)
                Spacer()
                Button {
                    tab.isBookmarkPanelPresented = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("关闭书签面板")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
            if tab.bookmarks.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bookmark")
                        .foregroundColor(.secondary)
                    Text("此文档没有书签")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NSTableViewOutlineView(tab: tab)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
    }
}

private struct NSTableViewOutlineView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let table = NSOutlineView(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("bookmark"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.outlineTableColumn = column
        table.headerView = nil
        table.indentationPerLevel = 14
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 0, height: 2)
        if #available(macOS 12.0, *) {
            table.style = .sourceList
        } else {
            table.selectionHighlightStyle = .sourceList
        }
        table.allowsMultipleSelection = false
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        scroll.documentView = table
        context.coordinator.table = table
        context.coordinator.reload()
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.tab = tab
        guard let table = scrollView.documentView as? NSOutlineView else { return }
        // 仅在书签树或高亮项变化时重载，避免随页码滚动反复重建。
        let signature = Self.signature(of: tab.bookmarks)
        if signature != context.coordinator.signature {
            context.coordinator.signature = signature
            table.reloadData()
            context.coordinator.expandAll(table)
        }
        let active = tab.activeBookmarkID
        if active != context.coordinator.selectedID {
            context.coordinator.selectedID = active
            if let id = active, let item = context.coordinator.item(forID: id) {
                let row = table.row(forItem: item)
                if row >= 0, table.selectedRow != row {
                    context.coordinator.selectRowProgrammatically(row, in: table)
                    table.scrollRowToVisible(row)
                }
            }
        }
    }

    private static func signature(of bookmarks: [PDFBookmark]) -> [String] {
        PDFOutlineBuilder.flatten(bookmarks).map { "\($0.id)|\($0.pageIndex ?? -1)|\($0.title)" }
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        weak var tab: DocumentTab?
        weak var table: NSOutlineView?
        var signature: [String] = []
        var selectedID: String?
        private var itemsByID: [String: BookmarkWrapper] = [:]

        init(tab: DocumentTab) { self.tab = tab }

        func reload() {
            itemsByID.removeAll()
            signature = Self.signature(for: tab?.bookmarks ?? [])
            table?.reloadData()
            expandAll(table)
        }

        func expandAll(_ table: NSOutlineView?) {
            guard let table else { return }
            for item in itemsByID.values { table.expandItem(item) }
        }

        func item(forID id: String) -> BookmarkWrapper? { itemsByID[id] }

        static func signature(for bookmarks: [PDFBookmark]) -> [String] {
            PDFOutlineBuilder.flatten(bookmarks).map { "\($0.id)|\($0.pageIndex ?? -1)|\($0.title)" }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if let wrapper = item as? BookmarkWrapper { return wrapper.bookmark.children.count }
            return tab?.bookmarks.count ?? 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let wrapper = item as? BookmarkWrapper {
                let child = wrapper.bookmark.children[index]
                return wrapperOrCreate(child)
            }
            let root = tab?.bookmarks ?? []
            return wrapperOrCreate(root[index])
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? BookmarkWrapper)?.bookmark.hasChildren ?? false
        }

        private func wrapperOrCreate(_ bookmark: PDFBookmark) -> BookmarkWrapper {
            if let existing = itemsByID[bookmark.id] { return existing }
            let wrapper = BookmarkWrapper(bookmark: bookmark)
            itemsByID[bookmark.id] = wrapper
            return wrapper
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let wrapper = item as? BookmarkWrapper else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("BookmarkCell")
            let cell: NSTableCellView
            if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = identifier
                let text = NSTextField(labelWithString: "")
                text.translatesAutoresizingMaskIntoConstraints = false
                text.lineBreakMode = .byTruncatingTail
                text.font = NSFont.systemFont(ofSize: 12)
                cell.addSubview(text)
                cell.textField = text
                NSLayoutConstraint.activate([
                    text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            let page = wrapper.bookmark.pageIndex.map { "（第 \($0 + 1) 页）" } ?? ""
            cell.textField?.stringValue = wrapper.bookmark.title + page
            cell.textField?.toolTip = page.isEmpty ? wrapper.bookmark.title : "\(wrapper.bookmark.title) \(page)"
            return cell
        }

        private var isSyncingSelection = false

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let table = notification.object as? NSOutlineView else { return }
            let row = table.selectedRow
            guard row >= 0, let wrapper = table.item(atRow: row) as? BookmarkWrapper else { return }
            tab?.jumpToBookmark(wrapper.bookmark)
        }

        /// 程序化高亮当前章节时屏蔽选择回调，避免“因滚动更新高亮”被误当成用户跳转。
        func selectRowProgrammatically(_ row: Int, in table: NSOutlineView) {
            isSyncingSelection = true
            defer { isSyncingSelection = false }
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }
}

final class BookmarkWrapper: NSObject {
    let bookmark: PDFBookmark
    init(bookmark: PDFBookmark) { self.bookmark = bookmark }
}
