import SwiftUI

/// 非 PDF 打印预检状态：测量章节排版、预估页数与分辨率，并保存用户勾选的章节。
@MainActor
final class PrintPreflightModel: ObservableObject {
    @Published var measurements: [PrintChapterMeasurement] = []
    @Published var selectedURLs: Set<URL> = []
    @Published var previewURL: URL?
    @Published var thumbnails: [URL: NSImage] = [:]
    /// 缩略图生成失败（与服务未完成区分），用于显示明确失败态和重试入口。
    @Published var thumbnailFailedURLs: Set<URL> = []
    @Published var isMeasuring = false
    @Published var errorMessage: String?
    private var measureGeneration = 0
    private var hasAppliedMeasurements = false

    func thumbnail(for url: URL) -> NSImage? { thumbnails[url] }

    func previewTitle(for url: URL, tab: DocumentTab) -> String {
        guard let item = measurements.first(where: { $0.url == url }) else { return url.lastPathComponent }
        return displayTitle(for: item, tab: tab)
    }

    var selectedMeasurements: [PrintChapterMeasurement] {
        measurements.filter { selectedURLs.contains($0.url) }
    }

    var selectedPageCount: Int {
        selectedMeasurements.reduce(0) { $0 + $1.pageCount }
    }

    var totalPageCount: Int {
        measurements.reduce(0) { $0 + $1.pageCount }
    }

    func displayTitle(for measurement: PrintChapterMeasurement, tab: DocumentTab) -> String {
        if let book = tab.epub,
           let chapter = book.chapters.first(where: { $0.fileURL.standardizedFileURL == measurement.url.standardizedFileURL }) {
            return chapter.title
        }
        return measurement.title
    }

    /// 从测量结果更新状态：可解码缩略图进入预览，其余 URL 明确标为失败（可与“加载中”区分）。
    func applyMeasurements(_ result: [PrintChapterMeasurement]) {
        let validURLs = Set(result.map(\.url))
        let decoded = result.compactMap { item -> (URL, NSImage)? in
            guard let png = item.thumbnailPNG, let image = NSImage(data: png) else { return nil }
            return (item.url, image)
        }
        thumbnails = Dictionary(decoded, uniquingKeysWith: { first, _ in first })
        thumbnailFailedURLs = validURLs.subtracting(thumbnails.keys)
        let keptPreview = previewURL.flatMap { validURLs.contains($0) ? $0 : nil }
        previewURL = keptPreview ?? result.first?.url
        measurements = result
        if hasAppliedMeasurements {
            selectedURLs.formIntersection(validURLs)
        } else {
            selectedURLs = validURLs
        }
        hasAppliedMeasurements = true
    }

    func measure(tab: DocumentTab) async {
        let urls = PrintingService.printableWebURLs(for: tab)
        guard !urls.isEmpty else {
            errorMessage = "此文档没有可打印的章节。"
            return
        }
        measureGeneration += 1
        let generation = measureGeneration
        let resourceRoot = tab.epub?.rootURL ?? tab.tempDirectory
        isMeasuring = true
        errorMessage = nil
        defer { if generation == measureGeneration { isMeasuring = false } }
        do {
            let renderer = WebPrintRenderer(
                options: .init(loadTimeout: 20, snapshotTimeout: 40),
                isCancelled: { Task.isCancelled }
            )
            let result = try await renderer.measure(urls: urls, resourceRoot: resourceRoot)
            guard generation == measureGeneration, !Task.isCancelled else { return }
            applyMeasurements(result)
        } catch WebPrintRendererError.cancelled {
            return
        } catch {
            guard generation == measureGeneration, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}

/// 打印预检面板：先显示预计页数、输出分辨率与章节列表，用户勾选范围后再开始完整转换。
struct PrintPreflightView: View {
    @ObservedObject var tab: DocumentTab
    @StateObject private var model = PrintPreflightModel()
    @ObservedObject private var printing = PrintingService.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("打印预检").font(.headline)
                Spacer()
                Button("关闭") { tab.isPrintPreflightPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if model.isMeasuring {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在离线测量章节排版…").font(.callout).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
                    Text(error).font(.callout)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 16) {
                    Text("共 \(model.measurements.count) 章，预计 \(model.totalPageCount) 页")
                    Text("已选 \(model.selectedMeasurements.count) 章 / \(model.selectedPageCount) 页")
                        .foregroundColor(.accentColor)
                    Spacer()
                    if model.measurements.count > 1 {
                        Button("全选") { model.selectedURLs = Set(model.measurements.map(\.url)) }
                        Button("清空") { model.selectedURLs.removeAll() }
                    }
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                HSplitView {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(model.measurements) { item in
                                HStack(alignment: .center, spacing: 10) {
                                    Toggle(
                                        "",
                                        isOn: Binding(
                                            get: { model.selectedURLs.contains(item.url) },
                                            set: { selected in
                                                if selected { model.selectedURLs.insert(item.url) }
                                                else { model.selectedURLs.remove(item.url) }
                                            }
                                        )
                                    )
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                    if let thumbnail = model.thumbnail(for: item.url) {
                                        Image(nsImage: thumbnail)
                                            .resizable()
                                            .interpolation(.high)
                                            .aspectRatio(contentMode: .fit)
                                            .frame(width: 42, height: 56)
                                            .background(Color.white)
                                            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.secondary.opacity(0.35), lineWidth: 0.5))
                                            .shadow(radius: 0.6)
                                    } else {
                                        RoundedRectangle(cornerRadius: 2)
                                            .fill(Color.white)
                                            .frame(width: 42, height: 56)
                                            .overlay(Image(systemName: "doc").foregroundColor(.secondary))
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.displayTitle(for: item, tab: tab))
                                            .font(.callout.weight(.medium))
                                            .lineLimit(2)
                                        Text(item.pixelSpecSummary)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(model.previewURL == item.url ? Color.accentColor.opacity(0.1) : Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture { model.previewURL = item.url }
                                Divider()
                            }
                        }
                    }
                    .frame(minWidth: 320, idealWidth: 380)
                    VStack(spacing: 8) {
                        HStack {
                            Text("首页缩略预览").font(.subheadline.weight(.semibold))
                            Spacer()
                            if model.measurements.count > 1 {
                                Picker(
                                    "章节",
                                    selection: Binding(
                                        get: { model.previewURL ?? model.measurements.first?.url ?? URL(fileURLWithPath: "/") },
                                        set: { model.previewURL = $0 }
                                    )
                                ) {
                                    ForEach(model.measurements) { item in
                                        Text(model.displayTitle(for: item, tab: tab)).tag(item.url)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 160)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        if let url = model.previewURL, let thumbnail = model.thumbnail(for: url),
                           let item = model.measurements.first(where: { $0.url == url }) {
                            Image(nsImage: thumbnail)
                                .resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 340, maxHeight: 420)
                                .background(Color.white)
                                .shadow(color: Color.black.opacity(0.25), radius: 4, y: 2)
                                .padding(.horizontal, 12)
                            Text(model.previewTitle(for: url, tab: tab))
                                .font(.callout.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                            Text("首屏缩略预览 · 正式输出 \(item.dpi) DPI · 共 \(item.pageCount) 页")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Spacer(minLength: 4)
                        } else if let url = model.previewURL, model.thumbnailFailedURLs.contains(url) {
                            Spacer()
                            Image(systemName: "photo.badge.exclamationmark")
                                .font(.system(size: 34))
                                .foregroundColor(.orange)
                            Text("首页预览暂不可用").font(.callout.weight(.medium))
                            Text("缩略图生成失败（不影响正式打印）。").font(.caption).foregroundColor(.secondary)
                            Button("重试预览") { Task { await model.measure(tab: tab) } }
                            Spacer()
                        } else {
                            Spacer()
                            Text("正在生成首页预览…").font(.caption).foregroundColor(.secondary)
                            Spacer()
                        }
                    }
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(NSColor.controlBackgroundColor))
                }
                .frame(minHeight: 300)
                Divider()
                HStack {
                    if printing.isBusy {
                        ProgressView().controlSize(.small)
                        Text(printing.conversionStatus ?? "正在打印转换…").font(.caption)
                        if printing.isConversionCancellable {
                            Button("取消转换") { printing.cancelConversion() }
                        }
                    } else {
                        if let error = printing.conversionError {
                            Text("打印转换失败：\(error)").font(.caption).foregroundColor(.red).lineLimit(2)
                        } else {
                            Text("输出为 612pt 宽 PDF 页面，逐页按 144 DPI 预算光栅化。")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("预览所选") {
                            tab.isPrintPreflightPresented = false
                            printing.preview(tab: tab, chapterURLs: model.selectedMeasurements.map(\.url))
                        }
                        .disabled(model.selectedMeasurements.isEmpty)
                        Button("打印所选") {
                            tab.isPrintPreflightPresented = false
                            printing.print(tab: tab, chapterURLs: model.selectedMeasurements.map(\.url))
                        }
                        .disabled(model.selectedMeasurements.isEmpty)
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(12)
            }
        }
        .frame(minWidth: 760, idealWidth: 860, minHeight: 480, idealHeight: 600)
        .task { await model.measure(tab: tab) }
    }
}
