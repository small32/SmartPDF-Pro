import AppKit
import PDFKit
import SwiftUI

struct AnnotationPanel: View {
    @ObservedObject var tab: DocumentTab

    private struct Row: Identifiable {
        let id: ObjectIdentifier
        let pageIndex: Int
        let annotation: PDFAnnotation
    }

    private var rows: [Row] {
        (0..<tab.pageCount).flatMap { index in
            tab.annotations(on: index).map { Row(id: ObjectIdentifier($0), pageIndex: index, annotation: $0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("批注").font(.headline)
            Picker("工具", selection: $tab.tool) {
                ForEach(AnnotationTool.allCases) { tool in
                    Text(tool.title).tag(tool)
                }
            }
            .pickerStyle(.segmented)

            Divider()

            Text("共 \(rows.count) 条批注").font(.headline)

            if rows.isEmpty {
                Text("还没有批注。选择上方工具后在页面上操作。")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(rows) { row in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("第 \(row.pageIndex + 1) 页 · \(kindTitle(row.annotation))")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text(bodyText(row.annotation))
                                    .lineLimit(3)
                            }
                            Spacer(minLength: 8)
                            Button("前往") {
                                tab.goToPage(row.pageIndex)
                                tab.isAnnotationPanelPresented = false
                            }
                            Button("修改") { edit(row.annotation) }
                            Button("删除") {
                                let pageIndex = row.pageIndex
                                let annotation = row.annotation
                                tab.mutate {
                                    tab.page(at: pageIndex)?.remove(annotation)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack {
                Text("第 \(tab.currentPageIndex + 1) 页有 \(tab.annotations(on: tab.currentPageIndex).count) 条批注")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("完成") { tab.isAnnotationPanelPresented = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 440)
    }

    private func bodyText(_ annotation: PDFAnnotation) -> String {
        let text = annotation.contents ?? ""
        return text.isEmpty ? "（无文本）" : text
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

    private func edit(_ annotation: PDFAnnotation) {
        let alert = NSAlert()
        alert.messageText = "修改批注文本"
        alert.informativeText = "该修改可以撤销。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = annotation.contents ?? ""
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newValue = field.stringValue
        guard newValue != (annotation.contents ?? "") else { return }
        tab.mutate {
            annotation.contents = newValue
        }
    }
}
