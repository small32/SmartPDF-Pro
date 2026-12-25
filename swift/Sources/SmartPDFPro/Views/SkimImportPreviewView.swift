import AppKit
import PDFKit
import SwiftUI

/// Skim 导入前预览状态：保存逐条勾选、当前预览页与导入结果。
@MainActor
final class SkimImportPreviewModel: ObservableObject {
    let report: SkimImportReport
    @Published var selectedIDs: Set<UUID>
    @Published var previewPageIndex: Int = 0

    init(report: SkimImportReport) {
        self.report = report
        self.selectedIDs = Set(report.annotations.map(\.id))
        self.previewPageIndex = availablePages.first ?? 0
    }

    var selectedAnnotations: [SkimAnnotation] {
        report.annotations.filter { selectedIDs.contains($0.id) }
    }

    var availablePages: [Int] {
        Array(Set(report.annotations.map(\.pageIndex)).union(report.issues.compactMap(\.pageIndex))).sorted()
    }

    func annotations(on page: Int) -> [SkimAnnotation] {
        report.annotations.filter { $0.pageIndex == page }
    }

    func issues(on page: Int) -> [SkimImportIssue] {
        report.issues.filter { $0.pageIndex == page }
    }

    func shortDescription(for item: SkimAnnotation) -> String {
        let typeName: String
        switch item.type {
        case .note: typeName = "便笺"
        case .square: typeName = "矩形"
        case .text: typeName = "文本框"
        case .highlight: typeName = "高亮（\(item.quads.count) 行）"
        case .underline: typeName = "下划线（\(item.quads.count) 行）"
        case .strike: typeName = "删除线（\(item.quads.count) 行）"
        case .ink: typeName = "画笔（\(item.strokes.count) 笔）"
        }
        let text = item.contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? typeName : "\(typeName)：\(text.prefix(48))"
    }
}

/// 原位叠层预览：把 PDF 页与待导入 Skim 批注的矩形/四边形/笔画按 PDF 原始坐标叠加绘制，
/// 便于写入撤销栈前核对位置、颜色与多行高亮顺序。
struct SkimOverlayPageView: NSViewRepresentable {
    let page: PDFPage?
    let annotations: [SkimAnnotation]

    func makeNSView(context: Context) -> SkimOverlayNSView {
        SkimOverlayNSView(page: page, annotations: annotations)
    }

    func updateNSView(_ nsView: SkimOverlayNSView, context: Context) {
        nsView.page = page
        nsView.annotations = annotations
        nsView.needsDisplay = true
    }
}

final class SkimOverlayNSView: NSView {
    var page: PDFPage?
    var annotations: [SkimAnnotation] {
        didSet { needsDisplay = true }
    }

    init(page: PDFPage?, annotations: [SkimAnnotation]) {
        self.page = page
        self.annotations = annotations
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(rect: dirtyRect).fill()
        guard let page else { return }
        let cropBox = page.bounds(for: .cropBox)
        let box = PageGeometry.finiteSize(cropBox.size)
        guard box.width > 0, box.height > 0 else { return }
        let rotation = ((Int(page.rotation) % 360) + 360) % 360
        let displayedWidth = rotation % 180 == 0 ? box.width : box.height
        let displayedHeight = rotation % 180 == 0 ? box.height : box.width
        let scale = min((bounds.width - 24) / displayedWidth, (bounds.height - 24) / displayedHeight)
        guard scale.isFinite, scale > 0 else { return }
        let drawnWidth = displayedWidth * scale
        let drawnHeight = displayedHeight * scale
        let origin = CGPoint(x: (bounds.width - drawnWidth) / 2, y: (bounds.height - drawnHeight) / 2)
        let pageRect = CGRect(origin: origin, size: CGSize(width: drawnWidth, height: drawnHeight))
        NSColor.white.setFill()
        NSBezierPath(rect: pageRect).fill()

        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        context.restoreGState()

        // PDFKit 按 /Rotate 与 cropBox 原点旋转批注外观；叠层使用同一变换才能与导入结果重合。
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -cropBox.minX, y: -cropBox.minY)
        switch rotation {
        case 90:
            context.translateBy(x: 0, y: box.width)
            context.rotate(by: -.pi / 2)
        case 180:
            context.translateBy(x: box.width, y: box.height)
            context.rotate(by: .pi)
        case 270:
            context.translateBy(x: box.height, y: 0)
            context.rotate(by: .pi / 2)
        default:
            break
        }
        for item in annotations {
            let color = item.color ?? NSColor.orange
            let cg = color.cgColor
            context.setStrokeColor(cg)
            context.setFillColor(cg.copy(alpha: 0.22) ?? cg)
            context.setLineWidth(max(1, 1.5 / scale))
            switch item.type {
            case .square, .note:
                context.addRect(item.bounds)
                context.drawPath(using: .fillStroke)
                if item.type == .note {
                    let side = min(item.bounds.width, item.bounds.height)
                    context.addRect(CGRect(x: item.bounds.minX, y: item.bounds.maxY - side, width: side, height: side))
                    context.strokePath()
                }
            case .highlight, .underline, .strike:
                for quad in item.quads where quad.count == 4 {
                    let path = CGMutablePath()
                    path.move(to: quad[0])
                    for point in quad.dropFirst() { path.addLine(to: point) }
                    path.closeSubpath()
                    context.addPath(path)
                    if item.type == .highlight { context.drawPath(using: .fillStroke) }
                    else { context.strokePath() }
                }
            case .ink:
                for stroke in item.strokes where stroke.count >= 2 {
                    let path = CGMutablePath()
                    path.move(to: stroke[0])
                    for point in stroke.dropFirst() { path.addLine(to: point) }
                    context.addPath(path)
                    context.strokePath()
                }
            case .text:
                context.addRect(item.bounds)
                context.strokePath()
            }
        }
        context.restoreGState()
    }
}

/// Skim 导入前确认面板：逐条勾选、原位叠层预览与跳过项差异报告。
struct SkimImportPreviewView: View {
    @ObservedObject var tab: DocumentTab
    let report: SkimImportReport
    @ObservedObject private var model: SkimImportPreviewModel
    @ObservedObject private var printing = PrintingService.shared

    init(tab: DocumentTab, report: SkimImportReport) {
        self.tab = tab
        self.report = report
        self._model = ObservedObject(wrappedValue: SkimImportPreviewModel(report: report))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Skim 导入预览").font(.headline)
                Spacer()
                Text(report.summary).font(.caption).foregroundColor(.secondary)
                Button("取消") { tab.isSkimImportPreviewPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("逐条核对").font(.subheadline.weight(.semibold))
                        Spacer()
                        Button("全选") { model.selectedIDs = Set(report.annotations.map(\.id)) }
                        Button("清空") { model.selectedIDs.removeAll() }
                    }
                    .font(.caption)
                    .padding(8)
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(report.annotations) { item in
                                HStack(alignment: .top, spacing: 8) {
                                    Toggle(
                                        "",
                                        isOn: Binding(
                                            get: { model.selectedIDs.contains(item.id) },
                                            set: { on in
                                                if on { model.selectedIDs.insert(item.id) }
                                                else { model.selectedIDs.remove(item.id) }
                                            }
                                        )
                                    )
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("第 \(item.pageIndex + 1) 页 · \(model.shortDescription(for: item))")
                                            .font(.caption)
                                            .lineLimit(2)
                                        Text(String(format: "位置 (%.0f, %.0f) %.0f×%.0f", item.bounds.minX, item.bounds.minY, item.bounds.width, item.bounds.height))
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                                .onTapGesture { model.previewPageIndex = item.pageIndex }
                                Divider()
                            }
                            if !report.issues.isEmpty {
                                Text("被跳过 / 不兼容的笔记").font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10).padding(.top, 8)
                                ForEach(report.issues) { issue in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(issue.pageLabel) · \(issue.type)").font(.caption)
                                        Text(issue.reason).font(.caption2).foregroundColor(.orange)
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if let page = issue.pageIndex { model.previewPageIndex = page }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(minWidth: 300, idealWidth: 360)
                VStack(spacing: 0) {
                    HStack {
                        Text("原位叠层预览").font(.subheadline.weight(.semibold))
                        Spacer()
                        if model.availablePages.count > 1 {
                            Picker("页", selection: $model.previewPageIndex) {
                                ForEach(model.availablePages, id: \.self) { page in
                                    Text("第 \(page + 1) 页").tag(page)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 220)
                        }
                    }
                    .padding(8)
                    Divider()
                    SkimOverlayPageView(
                        page: tab.page(at: model.previewPageIndex),
                        annotations: model.annotations(on: model.previewPageIndex)
                    )
                    .frame(minWidth: 420, minHeight: 420)
                }
                .frame(minWidth: 440, idealWidth: 560)
            }
            Divider()
            HStack {
                if printing.isBusy { Text("正在打印转换…").font(.caption) }
                Spacer()
                Text("将导入 \(model.selectedAnnotations.count) 条，可通过“撤销”恢复。")
                    .font(.caption).foregroundColor(.secondary)
                Button("导入所选") {
                    let selected = model.selectedAnnotations
                    guard let document = tab.pdfDocument, !selected.isEmpty else { return }
                    do {
                        try SkimImporter.validate(selected, for: document)
                        if tab.mutate({ AnnotationWriter.importSkim(selected, into: document) }) {
                            let deselected = report.annotations.count - selected.count
                            var notice = "已导入 \(selected.count) 条 Skim 批注；跳过 \(report.skippedCount) 条"
                            if deselected > 0 { notice += "；未勾选 \(deselected) 条" }
                            tab.notice = notice + "。"
                            tab.pendingSkimImport = nil
                            tab.isSkimImportPreviewPresented = false
                        }
                    } catch {
                        tab.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    }
                }
                .disabled(model.selectedAnnotations.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 840, idealWidth: 980, minHeight: 560, idealHeight: 660)
    }
}
