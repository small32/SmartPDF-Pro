import AppKit
import CoreGraphics
import Foundation

enum BackgroundPageRendererError: LocalizedError {
    case notPDF
    case pageOutOfRange(Int)
    case invalidTargetSize

    var errorDescription: String? {
        switch self {
        case .notPDF: return "无法把数据解析为 PDF。"
        case .pageOutOfRange(let index): return "页码 \(index + 1) 超出文档范围。"
        case .invalidTargetSize: return "目标像素尺寸无效。"
        }
    }
}

struct RenderedImage {
    let image: NSImage
    let pixelWidth: Int
    let pixelHeight: Int

    var pixels: Int { pixelWidth * pixelHeight }
}

/// 无状态后台渲染入口：只在调用线程（后台队列）使用，内部为每次调用创建局部
/// CGPDFDocument（PDFKit 的 PDFPage/PDFDocument 不跨线程，这里不接触它们）。
/// 输入是不可变 PDF 数据（DocumentTab.renderData 快照），天然线程安全。
enum BackgroundPageRenderer {
    static func renderPage(data: Data, pageIndex: Int, targetPixelSize: CGSize) throws -> RenderedImage {
        guard
            let provider = CGDataProvider(data: data as CFData),
            let document = CGPDFDocument(provider)
        else {
            throw BackgroundPageRendererError.notPDF
        }
        guard pageIndex >= 0, let page = document.page(at: pageIndex + 1) else {
            throw BackgroundPageRendererError.pageOutOfRange(pageIndex)
        }
        let cropRect = page.getBoxRect(.cropBox)
        let rotation = ((Int(page.rotationAngle) % 360) + 360) % 360
        let pageSize = rotatedSize(cropRect.size, rotation: rotation)
        guard
            pageSize.width > 0, pageSize.height > 0,
            targetPixelSize.width > 0, targetPixelSize.height > 0,
            targetPixelSize.width.isFinite, targetPixelSize.height.isFinite
        else {
            throw BackgroundPageRendererError.invalidTargetSize
        }
        let scale = min(targetPixelSize.width / pageSize.width, targetPixelSize.height / pageSize.height)
        let outWidth = max(1, Int((pageSize.width * scale).rounded()))
        let outHeight = max(1, Int((pageSize.height * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw BackgroundPageRendererError.invalidTargetSize
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
        context.scaleBy(x: scale, y: scale)
        // 用 CoreGraphics 的绘图变换统一处理 /Rotate、cropBox 原点与翻转：把旋转后的 cropBox
        // 完整映射到目标矩形（未缩放尺寸 pageSize，外层再乘 scale）。手写平移无法覆盖 180/270°
        // 且会裁剪内容。
        let targetRect = CGRect(origin: .zero, size: pageSize)
        let drawingTransform = page.getDrawingTransform(.cropBox, rect: targetRect, rotate: 0, preserveAspectRatio: true)
        context.concatenate(drawingTransform)
        context.drawPDFPage(page)
        guard let cgImage = context.makeImage() else {
            throw BackgroundPageRendererError.invalidTargetSize
        }
        return RenderedImage(image: nsImage(from: cgImage), pixelWidth: outWidth, pixelHeight: outHeight)
    }

    /// 按旋转角交换宽高。
    static func rotatedSize(_ size: CGSize, rotation: Int) -> CGSize {
        let snapped = ((rotation % 360) + 360) % 360
        return (snapped == 90 || snapped == 270)
            ? CGSize(width: size.height, height: size.width)
            : size
    }

    /// 缩略图目标像素尺寸：按显示尺寸适配页面，再按缩略图层单页像素上限压缩（2 倍视网膜档）。
    static func thumbnailTargetSize(pageBounds: CGSize, rotation: Int, displaySize: CGSize) -> CGSize {
        let bounds = PageGeometry.finiteSize(rotatedSize(PageGeometry.finiteSize(pageBounds), rotation: rotation))
        let fitScale = min(
            displaySize.width / bounds.width,
            displaySize.height / bounds.height
        )
        let zoom = PageGeometry.clampScale(
            2, for: bounds,
            maxSide: 2048,
            pixelBudget: RenderLayer.thumbnail.perPagePixelLimit
        )
        let scale = min(max(0.05, fitScale), zoom)
        return CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
    }

    /// 正文层目标像素尺寸：适配调用方给定的最大像素盒，再按正文层单页像素上限压缩（2 倍档）。
    static func contentTargetSize(pageBounds: CGSize, rotation: Int, maxPixelSize: CGSize) -> CGSize {
        let bounds = PageGeometry.finiteSize(rotatedSize(PageGeometry.finiteSize(pageBounds), rotation: rotation))
        let fitScale = min(
            maxPixelSize.width / bounds.width,
            maxPixelSize.height / bounds.height
        )
        // 最高 4px/pt：覆盖 2x Retina 下 fit-width（约 2.5px/pt）与 200% 缩放（4px/pt），
        // 单页像素上限随正文层配置提高，避免高倍率阅读被强制降采样。
        let zoom = PageGeometry.clampScale(
            4, for: bounds,
            maxSide: 8192,
            pixelBudget: RenderLayer.document.perPagePixelLimit
        )
        let scale = min(max(0.05, fitScale), zoom)
        return CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
    }

    static func nsImage(from cgImage: CGImage) -> NSImage {
        // 位图按 2 倍像素密度折算显示点数，保证视网膜屏清晰且 SwiftUI 缩放正常。
        NSImage(
            cgImage: cgImage,
            size: NSSize(width: CGFloat(cgImage.width) / 2, height: CGFloat(cgImage.height) / 2)
        )
    }


}

/// 单文档后台渲染任务。每个文档一个串行队列，队列内按优先级排序取任务
/// （高优先级先到先渲染，同优先级 FIFO），避免主线程做任何 PDFKit 渲染。
struct PageRenderJob {
    let id: Int
    let documentID: UUID
    let pageIndex: Int
    let data: Data
    let targetPixelSize: CGSize
    let priority: Int
    let completion: (RenderedImage?) -> Void
}

final class DocumentRenderWorker {
    let documentID: UUID

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: [PageRenderJob] = []
    private let render: (PageRenderJob) -> RenderedImage?

    init(
        documentID: UUID,
        render: @escaping (PageRenderJob) -> RenderedImage? = { job in
            try? BackgroundPageRenderer.renderPage(
                data: job.data,
                pageIndex: job.pageIndex,
                targetPixelSize: job.targetPixelSize
            )
        }
    ) {
        self.documentID = documentID
        self.render = render
        queue = DispatchQueue(label: "com.smartpdf.render.worker.\(documentID.uuidString)", qos: .userInitiated)
    }

    func submit(_ job: PageRenderJob) {
        lock.lock()
        pending.append(job)
        pending.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.id < rhs.id
        }
        lock.unlock()
        queue.async { [weak self] in self?.drain() }
    }

    /// 等待队列内已提交任务全部处理完（仅测试用；必须在其他线程调用）。
    func flush() {
        queue.sync {}
    }

    private func drain() {
        while let job = nextJob() {
            let result = render(job)
            job.completion(result)
        }
    }

    private func nextJob() -> PageRenderJob? {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty ? nil : pending.removeFirst()
    }
}

/// 后台渲染协调器：按文档提供串行渲染 worker，结果回调在 worker 线程触发，
/// 由调用方（存储层）负责按 generation 对账并回主线程发布。
final class BackgroundRenderingCoordinator {
    static let shared = BackgroundRenderingCoordinator()

    private let lock = NSLock()
    private var workers: [UUID: DocumentRenderWorker] = [:]
    private var nextJobID = 0

    /// 仅供测试按文档注入假渲染，避免影响其它并行测试的文档渲染。
    var renderOverride: ((UUID, PageRenderJob) -> RenderedImage?)?

    func submit(
        documentID: UUID,
        jobID: Int,
        pageIndex: Int,
        data: Data,
        targetPixelSize: CGSize,
        priority: Int,
        completion: @escaping (RenderedImage?) -> Void
    ) {
        let job = PageRenderJob(
            id: jobID,
            documentID: documentID,
            pageIndex: pageIndex,
            data: data,
            targetPixelSize: targetPixelSize,
            priority: priority,
            completion: completion
        )
        worker(for: documentID).submit(job)
    }

    /// 等待所有文档 worker 空闲（仅测试用）。
    func flush() {
        lock.lock()
        let targets = Array(workers.values)
        lock.unlock()
        for worker in targets {
            worker.flush()
        }
    }

    private func worker(for documentID: UUID) -> DocumentRenderWorker {
        lock.lock()
        if let existing = workers[documentID] {
            lock.unlock()
            return existing
        }
        let created = DocumentRenderWorker(documentID: documentID, render: { [weak self] job in
            if let override = self?.renderOverride { return override(documentID, job) }
            return try? BackgroundPageRenderer.renderPage(
                data: job.data,
                pageIndex: job.pageIndex,
                targetPixelSize: job.targetPixelSize
            )
        })
        workers[documentID] = created
        lock.unlock()
        return created
    }
}

/// 后台页面图片存储：图片只存 RenderCache（LRU 淘汰后自然不再显示，不会被二次持有），
/// 主线程查询缓存/入队请求，worker 完成后按（请求 id + generation）对账，
/// 过期结果直接丢弃；发布成功回主线程发 objectWillChange 通知视图重查缓存。
/// 正文层与缩略图层共用本实现，仅 RenderLayer 不同，缓存互相隔离。
class BackgroundPageStore: ObservableObject {
    let layer: RenderLayer

    private struct RetryState {
        let attempts: Int
        let nextAllowed: Date
    }

    private let lock = NSLock()
    private var generations: [UUID: Int] = [:]
    private var pendingIDs: [String: Int] = [:]
    private var retryStates: [String: RetryState] = [:]
    private var nextRequestID = 0
    /// false 时发布直接落在完成线程（仅测试用，避免依赖主线程 runloop）。
    var publishOnMain = true
    var retryBackoffBase: TimeInterval = 0.25
    var retryBackoffCap: TimeInterval = 4.0
    var maxAutoWakeups = 2

    init(layer: RenderLayer) {
        self.layer = layer
    }

    /// 返回缓存中的图片；未命中时默认自动发起后台请求（幂等）。
    /// 视图若需要随后以具体优先级入队，应传 `requestOnMiss: false`，避免先用默认优先级 0 占位。
    func image(
        documentID: UUID,
        data: Data,
        pageIndex: Int,
        pageBounds: CGSize,
        rotation: Int,
        size: CGSize,
        requestOnMiss: Bool = true
    ) -> NSImage? {
        let key = Self.cacheKey(
            layer: layer, documentID: documentID, pageIndex: pageIndex,
            pageBounds: pageBounds, rotation: rotation, size: size
        )
        if let cached = RenderCache.shared.image(layer: layer, key: key) {
            return cached
        }
        if requestOnMiss {
            request(
                documentID: documentID, data: data, pageIndex: pageIndex,
                pageBounds: pageBounds, rotation: rotation, size: size
            )
        }
        return nil
    }

    func request(
        documentID: UUID,
        data: Data,
        pageIndex: Int,
        pageBounds: CGSize,
        rotation: Int,
        size: CGSize,
        priority: Int = 0
    ) {
        let key = Self.cacheKey(
            layer: layer, documentID: documentID, pageIndex: pageIndex,
            pageBounds: pageBounds, rotation: rotation, size: size
        )
        let target = layer == .thumbnail
            ? BackgroundPageRenderer.thumbnailTargetSize(pageBounds: pageBounds, rotation: rotation, displaySize: size)
            : BackgroundPageRenderer.contentTargetSize(pageBounds: pageBounds, rotation: rotation, maxPixelSize: size)

        if RenderCache.shared.image(layer: layer, key: key) != nil { return }
        lock.lock()
        let generation = generations[documentID, default: 0]
        if let retry = retryStates[key], Date() < retry.nextAllowed {
            lock.unlock()
            return
        }
        if pendingIDs[key] != nil {
            lock.unlock()
            return
        }
        nextRequestID += 1
        let requestID = nextRequestID
        pendingIDs[key] = requestID
        lock.unlock()

        BackgroundRenderingCoordinator.shared.submit(
            documentID: documentID,
            jobID: requestID,
            pageIndex: pageIndex,
            data: data,
            targetPixelSize: target,
            priority: priority
        ) { [weak self] rendered in
            self?.publish(rendered, key: key, requestID: requestID, generation: generation, documentID: documentID)
        }
    }

    func invalidate(documentID: UUID) {
        let prefix = documentID.uuidString + "|"
        lock.lock()
        generations[documentID, default: 0] += 1
        for key in Array(pendingIDs.keys) where key.hasPrefix(prefix) {
            pendingIDs.removeValue(forKey: key)
        }
        for key in Array(retryStates.keys) where key.hasPrefix(prefix) {
            retryStates.removeValue(forKey: key)
        }
        lock.unlock()

        RenderCache.shared.removeAll(documentID: documentID)
        notifyObservers()
    }

    func clear() {
        lock.lock()
        // 不能直接清空 generations：默认 0 会让清空前提交的 generation 0 任务通过新鲜度检查。
        for documentID in generations.keys {
            generations[documentID, default: 0] += 1
        }
        pendingIDs.removeAll()
        retryStates.removeAll()
        lock.unlock()
        RenderCache.shared.clear()
        notifyObservers()
    }

    /// 缓存键：文档 UUID、页码、页尺寸、旋转档位、目标像素档位。
    static func cacheKey(
        layer: RenderLayer,
        documentID: UUID,
        pageIndex: Int,
        pageBounds: CGSize,
        rotation: Int,
        size: CGSize
    ) -> String {
        let snapped = ((rotation % 360) + 360) % 360
        let bounds = PageGeometry.finiteSize(pageBounds)
        let target = layer == .thumbnail
            ? BackgroundPageRenderer.thumbnailTargetSize(pageBounds: pageBounds, rotation: snapped, displaySize: size)
            : BackgroundPageRenderer.contentTargetSize(pageBounds: pageBounds, rotation: snapped, maxPixelSize: size)
        return [
            documentID.uuidString,
            layer.rawValue,
            String(pageIndex),
            "\(Int(bounds.width))x\(Int(bounds.height))",
            String(snapped),
            "\(Int(target.width))x\(Int(target.height))"
        ].joined(separator: "|")
    }

    private func publish(
        _ rendered: RenderedImage?,
        key: String,
        requestID: Int,
        generation: Int,
        documentID: UUID
    ) {
        let apply = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fresh = self.pendingIDs[key] == requestID
                && self.generations[documentID, default: 0] == generation
            guard fresh else {
                self.lock.unlock()
                return
            }
            guard let rendered else {
                // 渲染失败：按 requestID 释放占位，退避后允许同键再次请求。
                self.pendingIDs.removeValue(forKey: key)
                let attempts = min((self.retryStates[key]?.attempts ?? 0) + 1, 30)
                let delay = min(
                    self.retryBackoffBase * pow(2, Double(attempts - 1)),
                    self.retryBackoffCap
                )
                let nextAllowed = Date().addingTimeInterval(delay)
                self.retryStates[key] = RetryState(attempts: attempts, nextAllowed: nextAllowed)
                let shouldWake = attempts <= self.maxAutoWakeups
                self.lock.unlock()
                if shouldWake && self.publishOnMain {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self else { return }
                        self.lock.lock()
                        let current = self.retryStates[key]
                        let valid = self.generations[documentID, default: 0] == generation
                            && self.pendingIDs[key] == nil
                            && current?.nextAllowed == nextAllowed
                        self.lock.unlock()
                        guard valid else { return }
                        self.notifyObservers()
                    }
                }
                return
            }
            self.lock.unlock()
            // 先写缓存再清除 pendingID，避免完成回调与下一次 request 之间出现重复提交的窗口。
            RenderCache.shared.setImage(
                rendered.image, layer: self.layer, key: key, pixels: rendered.pixels
            )
            self.lock.lock()
            let stillFresh = self.pendingIDs[key] == requestID
                && self.generations[documentID, default: 0] == generation
            if stillFresh {
                self.pendingIDs.removeValue(forKey: key)
                self.retryStates.removeValue(forKey: key)
            }
            self.lock.unlock()
            guard stillFresh else { return }
            self.notifyObservers()
        }
        if publishOnMain && !Thread.isMainThread {
            DispatchQueue.main.async(execute: apply)
        } else {
            apply()
        }
    }

    private func notifyObservers() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }
}

final class ThumbnailStore: BackgroundPageStore {
    static let shared = ThumbnailStore()

    init() {
        super.init(layer: .thumbnail)
    }
}

/// 正文层存储：后台渲染整页图像，供默认主阅读区的虚拟化页面条、演示、打印与预览读取；PDFKit 仅在精确交互时使用。
final class ContentPageStore: BackgroundPageStore {
    static let shared = ContentPageStore()

    init() {
        super.init(layer: .document)
    }
}