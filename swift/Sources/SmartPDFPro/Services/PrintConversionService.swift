import AppKit
import CoreGraphics
import Foundation
import PDFKit

// MARK: - 像素预算（纯逻辑，可单测）

/// 打印栅格化像素预算：单边不超过 maxSide px，总像素不超过 maxPixels。
/// 算法与 Rust 版 clamp_render_scale 对齐：先按最长边收缩，再用二分找满足总像素预算的缩放。
enum PrintPixelBudget {
    static let defaultMaxSide = 8192
    static let defaultMaxPixels = 16_000_000
    /// 常规页面 144 DPI。
    static let defaultScale: CGFloat = 2.0
    private static let fallbackPageSize = CGSize(width: 612, height: 792)

    static func finitePageSize(_ size: CGSize) -> CGSize {
        if size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 {
            return size
        }
        return fallbackPageSize
    }

    /// 位图像素尺寸：ceil(pt * scale)。
    static func pixelSize(for size: CGSize, scale: CGFloat) -> CGSize {
        let safe = finitePageSize(size)
        return CGSize(
            width: (safe.width * scale).rounded(.up),
            height: (safe.height * scale).rounded(.up)
        )
    }

    /// 总像素预算判定，与 Rust fits 闭包一致（每边多留 2px 余量）。
    static func fits(widthPt: CGFloat, heightPt: CGFloat, scale: CGFloat, maxPixels: Int = defaultMaxPixels) -> Bool {
        let safe = finitePageSize(CGSize(width: widthPt, height: heightPt))
        let w = abs(safe.width)
        let h = abs(safe.height)
        guard w.isFinite, h.isFinite else { return false }
        let pixels = ((w * scale).rounded(.up) + 2) * ((h * scale).rounded(.up) + 2)
        return pixels <= Double(maxPixels)
    }

    /// 将 requested 缩放收缩到同时满足单边与总像素预算。
    static func clampedScale(
        widthPt: CGFloat,
        heightPt: CGFloat,
        requested: CGFloat = defaultScale,
        maxSide: Int = defaultMaxSide,
        maxPixels: Int = defaultMaxPixels
    ) -> CGFloat {
        let safe = finitePageSize(CGSize(width: widthPt, height: heightPt))
        let w = abs(safe.width)
        let h = abs(safe.height)
        let longest = max(w, h)
        let safeRequested = (requested.isFinite && requested > 0) ? requested : defaultScale
        guard longest > 0, longest.isFinite else {
            return safeRequested
        }
        let safeSide = Double(max(maxSide - 2, 1))
        var scale = min(Double(safeRequested), safeSide / Double(longest))
        let fitsScale: (Double) -> Bool = { s in
            let pixels = ((w * CGFloat(s)).rounded(.up) + 2) * ((h * CGFloat(s)).rounded(.up) + 2)
            return pixels <= Double(maxPixels)
        }
        if fitsScale(scale) {
            return CGFloat(scale)
        }
        var low = 0.0
        var high = scale
        for _ in 0..<24 {
            let guess = (low + high) * 0.5
            if fitsScale(guess) {
                low = guess
            } else {
                high = guess
            }
        }
        return CGFloat(low)
    }
}

// MARK: - 分页切片（纯逻辑，可单测）

/// 把超长 Web 内容按固定页高切成多页；每页保持内容宽度。
enum PrintPagination {
    static func sliceHeights(totalHeight: CGFloat, pageHeight: CGFloat) -> [CGFloat] {
        let total = totalHeight.isFinite && totalHeight > 0 ? totalHeight : 0
        let page = pageHeight.isFinite && pageHeight > 0 ? pageHeight : max(total, 1)
        guard total > 0 else { return [] }
        var heights: [CGFloat] = []
        var remaining = total
        while remaining > 0 {
            let slice = min(remaining, page)
            heights.append(slice)
            remaining -= slice
        }
        return heights
    }

    /// 内容尺寸 (width x contentHeight) 切成 pageWidth x pageHeight 的页面矩形列表（左上角原点）。
    static func pageRects(contentSize: CGSize, pageWidth: CGFloat, pageHeight: CGFloat) -> [CGRect] {
        let widths = pageWidth.isFinite && pageWidth > 0 ? pageWidth : contentSize.width
        let heights = sliceHeights(totalHeight: contentSize.height, pageHeight: pageHeight)
        return heights.enumerated().map { index, height in
            CGRect(x: 0, y: CGFloat(index) * pageHeight, width: widths, height: height)
        }
    }
}

// MARK: - 取消/进度状态机（纯逻辑，可单测）

struct PrintConversionState: Equatable {
    enum Phase: Equatable {
        case idle
        case preparing
        case converting
        case finished
        case cancelled
        case failed
    }

    private(set) var phase: Phase = .idle
    private(set) var completedPages = 0
    private(set) var totalPages = 0
    private(set) var failureReason: String?

    var isBusy: Bool { phase == .preparing || phase == .converting }
    var isCancellable: Bool { isBusy }

    var progress: Double? {
        switch phase {
        case .converting where totalPages > 0:
            return min(1.0, Double(completedPages) / Double(totalPages))
        case .preparing:
            return 0
        default:
            return nil
        }
    }

    mutating func beginPreparing() {
        guard phase == .idle else { return }
        phase = .preparing
        completedPages = 0
        totalPages = 0
        failureReason = nil
    }

    mutating func beginConverting(totalPages: Int) {
        guard isBusy else { return }
        phase = .converting
        self.totalPages = max(0, totalPages)
        completedPages = min(completedPages, self.totalPages)
    }

    mutating func advance(by delta: Int = 1) {
        guard phase == .converting else { return }
        completedPages = min(completedPages + max(delta, 0), max(totalPages, completedPages))
    }

    mutating func setCompleted(_ completed: Int) {
        guard phase == .converting else { return }
        completedPages = min(max(completed, 0), max(totalPages, completed))
    }

    mutating func cancel() {
        guard isBusy else { return }
        phase = .cancelled
    }

    mutating func finish() {
        guard isBusy else { return }
        phase = .finished
    }

    mutating func fail(_ reason: String) {
        guard isBusy else { return }
        phase = .failed
        failureReason = reason
    }
}

// MARK: - 位图页 → 临时 PDF

struct PrintBitmapPage {
    let image: CGImage
    /// 页面在 PDF 中的原始 pt 尺寸（左上角原点）。
    let boundsPt: CGRect
}

/// 按页把位图写入 PDF 文件：调用方每页绘制完即可释放 CGImage，避免累积整本位图。
final class PrintPDFWriter {
    private let context: CGContext
    private(set) var pageCount = 0
    private var isClosed = false

    init(url: URL) throws {
        guard let context = CGContext(url as CFURL, mediaBox: nil, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        self.context = context
    }

    func append(_ bitmap: PrintBitmapPage) throws {
        guard !isClosed else { throw CocoaError(.fileWriteUnknown) }
        let bounds = bitmap.boundsPt
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let mediaBox = CGRect(origin: .zero, size: bounds.size)
        let boxData = withUnsafeBytes(of: mediaBox) { raw in
            Data(bytes: raw.baseAddress!, count: raw.count) as CFData
        }
        context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        context.draw(bitmap.image, in: mediaBox)
        context.endPDFPage()
        pageCount += 1
    }

    func finish() throws {
        guard !isClosed else { return }
        isClosed = true
        context.closePDF()
        guard pageCount > 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    func abort() {
        guard !isClosed else { return }
        isClosed = true
        context.closePDF()
    }
}

// MARK: - 临时目录生命周期（成功/失败/取消统一清理）

/// 管理一次转换的临时目录：懒创建、统一删除，重复 cleanup 不报错。
final class PrintTemporaryStore {
    private let baseDirectory: URL
    private(set) var directory: URL?

    init(baseDirectory: URL? = nil) {
        self.baseDirectory = baseDirectory ?? FileManager.default.temporaryDirectory
    }

    /// 创建（或复用）本次转换的临时目录。
    @discardableResult
    func makeDirectory() throws -> URL {
        if let directory { return directory }
        let name = "SmartPDFPrint-\(UUID().uuidString)"
        let url = baseDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directory = url
        return url
    }

    func fileURL(_ name: String) throws -> URL {
        try makeDirectory().appendingPathComponent(name)
    }

    /// 删除临时目录；幂等，不抛出。
    func cleanup() {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
        self.directory = nil
    }
}