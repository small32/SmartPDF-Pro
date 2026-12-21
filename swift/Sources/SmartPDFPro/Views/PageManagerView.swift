import AppKit
import PDFKit
import SwiftUI

struct PageManagerView: View {
    @ObservedObject var tab: DocumentTab

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("管理页面").font(.headline)
            Text("已选 \(tab.selectedPages.count) 页 / 共 \(tab.pageCount) 页")
                .font(.caption)
                .foregroundColor(.secondary)

            List(selection: $tab.selectedPages) {
                ForEach(0..<tab.pageCount, id: \.self) { index in
                    HStack {
                        Text("第 \(index + 1) 页")
                        Spacer()
                        if let page = tab.page(at: index) {
                            Text("\(Int(page.bounds(for: .cropBox).width)) × \(Int(page.bounds(for: .cropBox).height)) pt")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("\(page.rotation)°")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tag(index)
                }
            }
            .frame(minHeight: 260)

            HStack {
                Button("旋转 90°") { rotateSelected() }
                Button("删除") { deleteSelected() }
                Button("提取为 PDF") { extractSelected() }
                Button("合并 PDF 到末尾") { mergePDF() }
                Button("裁剪指定页") { beginCrop() }
            }

            HStack {
                Spacer()
                Button("完成") { finish() }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 620, height: 480)
    }

    private var selectedIndices: [Int] {
        tab.selectedPages.sorted()
    }

    private func beginCrop() {
        guard let index = tab.selectedPages.sorted().first else {
            tab.errorMessage = "请先选择一页。"
            return
        }
        tab.cropPageIndex = index
        tab.goToPage(index)
        tab.errorMessage = "正在裁剪第 \(index + 1) 页：在页面拖出需要保留的区域。"
        DispatchQueue.main.async {
            self.tab.isPageManagerPresented = false
        }
    }

    private func finish() {
        tab.cropPageIndex = nil
        tab.isPageManagerPresented = false
    }

    private func rotateSelected() {
        guard let doc = tab.pdfDocument else { return }
        tab.mutate {
            for index in selectedIndices {
                guard let page = doc.page(at: index) else { continue }
                page.rotation = CGFloat((PageGeometry.snappedRotation(Int(page.rotation)) + 90) % 360)
            }
        }
    }

    private func deleteSelected() {
        guard let doc = tab.pdfDocument else { return }
        let remaining = doc.pageCount - tab.selectedPages.count
        guard remaining >= 1 else {
            tab.errorMessage = "至少需要保留一页。"
            return
        }
        tab.mutate {
            for index in selectedIndices.reversed() {
                doc.removePage(at: index)
            }
        }
        tab.selectedPages.removeAll()
        tab.clampPage()
    }

    private func extractSelected() {
        guard let doc = tab.pdfDocument else { return }
        let panel = NSSavePanel()
        panel.allowedFileTypes = ["pdf"]
        panel.nameFieldStringValue = "提取页面.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let output = PDFDocument()
        for (offset, index) in selectedIndices.enumerated() {
            guard let page = doc.page(at: index) else { continue }
            output.insert(page, at: offset)
        }
        if !output.write(to: url) {
            tab.errorMessage = "提取页面失败。"
        }
    }

    private func mergePDF() {
        guard let doc = tab.pdfDocument else { return }
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["pdf"]
        guard panel.runModal() == .OK, let url = panel.url, let other = PDFDocument(url: url) else { return }
        guard !other.isEncrypted || other.isUnlocked else {
            tab.errorMessage = "无法合并加密或受保护的 PDF。"
            return
        }
        tab.mutate {
            for index in 0..<other.pageCount {
                guard let page = other.page(at: index) else { continue }
                doc.insert(page, at: doc.pageCount)
            }
        }
    }
}
