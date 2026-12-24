import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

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
                Button("移至指定页码") { moveSelected() }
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

    /// 编辑前预检：失败时写入 errorMessage 并返回 nil，避免把失败编辑压入撤销栈。
    private func prepare(_ doc: PDFDocument, pages: [Int], extra: (([Int]) throws -> Void)? = nil) -> [Int]? {
        do {
            let indices = try PageEditService.normalizedIndices(pages, pageCount: doc.pageCount)
            try PageEditService.validatePageAssembly(doc)
            try extra?(indices)
            return indices
        } catch {
            tab.errorMessage = error.localizedDescription
            return nil
        }
    }

    private func rotateSelected() {
        guard let doc = tab.pdfDocument else { return }
        let indices = selectedIndices
        guard let data = tab.renderData, prepare(doc, pages: indices) != nil else { return }
        tab.mutateRaw { _ in try PageEditService.rotateRaw(data, pages: indices) }
    }

    private func moveSelected() {
        guard let doc = tab.pdfDocument else { return }
        let indices = selectedIndices
        guard !indices.isEmpty else {
            tab.errorMessage = PageEditError.noPagesSelected.localizedDescription
            return
        }
        let alert = NSAlert()
        alert.messageText = "移至指定页码"
        alert.informativeText = "输入目标页码（1 至 \(doc.pageCount)），选中的 \(indices.count) 页将保持相对顺序整体移到该位置。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = "1"
        alert.accessoryView = field
        alert.addButton(withTitle: "移动")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let input = Int(field.stringValue.trimmingCharacters(in: .whitespaces)),
              (1...doc.pageCount).contains(input) else {
            tab.errorMessage = "请输入 1 至 \(doc.pageCount) 之间的页码。"
            return
        }
        let finalStart = input - 1
        guard prepare(doc, pages: indices, extra: { _ in
            guard finalStart >= 0, finalStart <= doc.pageCount - indices.count else {
                throw PageEditError.invalidTargetIndex(finalStart)
            }
        }) != nil else { return }
        guard let data = tab.renderData else { return }
        if tab.mutateRaw({ _ in try PageEditService.moveRaw(data, pages: indices, finalStartIndex: finalStart) }) {
            tab.selectedPages.removeAll()
            tab.clampPage()
        }
    }

    private func deleteSelected() {
        guard let doc = tab.pdfDocument else { return }
        let indices = selectedIndices
        guard prepare(doc, pages: indices, extra: { _ in
            guard doc.pageCount - indices.count >= 1 else { throw PageEditError.mustKeepOnePage }
        }) != nil else { return }
        guard let data = tab.renderData else { return }
        if tab.mutateRaw({ _ in try PageEditService.deleteRaw(data, pages: indices) }) {
            tab.selectedPages.removeAll()
            tab.clampPage()
        }
    }

    private func extractSelected() {
        guard let doc = tab.pdfDocument else { return }
        let indices = selectedIndices
        do {
            _ = try PageEditService.normalizedIndices(indices, pageCount: doc.pageCount)
            try PageEditService.validateExtraction(doc)
        } catch {
            tab.errorMessage = error.localizedDescription
            return
        }
        guard let sourceData = tab.renderData else { return }
        let output: Data
        do {
            // 写出原始对象图（含 OCG 定义/标记内容、AcroForm 与重映射后的 GoTo），而非 PDFKit 压平结果。
            output = try PageEditService.extractData(from: sourceData, pages: indices)
        } catch {
            tab.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "提取页面.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try output.write(to: url, options: .atomic)
        } catch {
            tab.errorMessage = PageEditError.writeFailed.localizedDescription
            return
        }
        tab.notice = "已提取 \(indices.count) 页。"
    }

    private func mergePDF() {
        guard let doc = tab.pdfDocument else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let other = PDFDocument(url: url) else {
            tab.errorMessage = "无法打开所选的 PDF 文件。"
            return
        }
        do {
            try PageEditService.validateMerge(target: doc, source: other)
            let sourceData = try Data(contentsOf: url)
            guard let targetData = tab.renderData else { return }
            tab.mutateRaw { _ in try PageEditService.mergeRaw(targetData: targetData, sourceData: sourceData) }
        } catch {
            tab.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}