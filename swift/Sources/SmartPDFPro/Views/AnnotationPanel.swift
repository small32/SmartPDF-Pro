import AppKit
import PDFKit
import SwiftUI

struct AnnotationPanel: View {
    @ObservedObject var tab: DocumentTab

    struct Row: Identifiable {
        let id: ObjectIdentifier
        let pageIndex: Int
        let annotation: PDFAnnotation
        let title: String
        let body: String
    }

    var rows: [Row] {
        var result: [Row] = []
        for index in 0..<tab.pageCount {
            for annotation in tab.annotations(on: index) where annotation.type != "Popup" {
                let text = annotation.contents ?? ""
                result.append(Row(
                    id: ObjectIdentifier(annotation),
                    pageIndex: index,
                    annotation: annotation,
                    title: kindTitle(annotation),
                    body: text.isEmpty ? "（无文本）" : text
                ))
            }
        }
        return result
    }

    var body: some View {
        let items = rows
        return VStack(alignment: .leading, spacing: 12) {
            Text("批注").font(.headline)
            Picker("工具", selection: $tab.tool) {
                ForEach(AnnotationTool.allCases) { tool in
                    Text(tool.title).tag(tool)
                }
            }
            .pickerStyle(.segmented)

            Divider()
            Text("共 \(items.count) 条批注").font(.headline)

            if items.isEmpty {
                Text("还没有批注。选择上方工具后在页面上操作。")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { row in
                    AnnotationRow(row: row, tab: tab)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack {
                Spacer()
                Button("完成") { tab.isAnnotationPanelPresented = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 440)
    }

    private func kindTitle(_ annotation: PDFAnnotation) -> String {
        let raw = String(describing: annotation.type).lowercased()
        if raw.contains("highlight") { return "高亮" }
        if raw.contains("underline") { return "下划线" }
        if raw.contains("strike") { return "删除线" }
        if raw.contains("freetext") { return "文本框" }
        if raw.contains("square") { return "矩形" }
        if raw.contains("ink") { return "画笔" }
        if raw.contains("text") { return "便笺" }
        return raw.isEmpty ? "批注" : raw
    }
}

private struct AnnotationRow: View {
    let row: AnnotationPanel.Row
    @ObservedObject var tab: DocumentTab

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("第 \(row.pageIndex + 1) 页 · \(row.title)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(row.body)
                    .lineLimit(3)
            }
            Spacer(minLength: 8)
            Button("前往") {
                tab.goToPage(row.pageIndex)
                tab.isAnnotationPanelPresented = false
            }
            Button("修改") { edit() }
            Button("删除") {
                let pageIndex = row.pageIndex
                let annotation = row.annotation
                tab.mutate {
                    if let page = tab.page(at: pageIndex) {
                        AnnotationWriter.remove(annotation, from: page)
                    }
                }
            }
        }
    }

    private func edit() {
        let alert = NSAlert()
        alert.messageText = "修改批注文本"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = row.annotation.contents ?? ""
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newValue = field.stringValue
        guard newValue != (row.annotation.contents ?? "") else { return }
        tab.mutate {
            row.annotation.contents = newValue
        }
    }
}
