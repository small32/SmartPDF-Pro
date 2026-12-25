import AppKit
import Combine
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

/// 生成测试 PDF：可指定页尺寸/数量/旋转，并可用 draw 回调画内容。
private func makeTestPDF(
    pageCount: Int,
    pageWidth: CGFloat = 200,
    pageHeight: CGFloat = 100,
    rotation: Int = 0,
    draw: ((CGContext, CGRect) -> Void)? = nil
) throws -> Data {
    let mutable = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: mutable))
    var box = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
    let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
    for _ in 0..<pageCount {
        pdf.beginPDFPage(nil)
        draw?(pdf, box)
        pdf.endPDFPage()
    }
    pdf.closePDF()
    var data = mutable as Data
    if rotation != 0 {
        let document = try #require(PDFDocument(data: data))
        for index in 0..<pageCount {
            document.page(at: index)?.rotation = Int(rotation)
        }
        data = try #require(document.dataRepresentation())
    }
    return data
}

/// 把 CGImage 画进自有位图后采样：bytes 第 0 行对应显示底部（上下文 y 向上）。
private func redQuadrants(of image: CGImage) -> (bottomLeft: Bool, bottomRight: Bool, topLeft: Bool, topRight: Bool) {
    let width = image.width
    let height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let context = CGContext(
        data: &bytes, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

    func isRed(_ x: Int, _ y: Int) -> Bool {
        let index = (y * width + x) * 4
        return bytes[index] > 200 && bytes[index + 1] < 90 && bytes[index + 2] < 90
    }

    func quadrantRed(xRange: Range<Int>, yRange: Range<Int>) -> Bool {
        for y in yRange where y % 3 == 0 {
            for x in xRange where x % 3 == 0 {
                if isRed(x, y) {
                    return true
                }
            }
        }
        return false
    }

    let midX = width / 2
    let midY = height / 2
    return (
        bottomLeft: quadrantRed(xRange: 0..<midX, yRange: midY..<height),
        bottomRight: quadrantRed(xRange: midX..<width, yRange: midY..<height),
        topLeft: quadrantRed(xRange: 0..<midX, yRange: 0..<midY),
        topRight: quadrantRed(xRange: midX..<width, yRange: 0..<midY)
    )
}

/// 红方块画在 PDF 原点（用户坐标左下）。
private let drawRedSquare: (CGContext, CGRect) -> Void = { context, _ in
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 50, height: 50))
}

@Suite("后台页面渲染", .serialized)
struct BackgroundRenderTests {
    @Test func renderPageRunsOnCallingThreadAndMatchesTarget() throws {
        let data = try makeTestPDF(pageCount: 1, draw: drawRedSquare)
        var renderedOnMain = true
        var result: RenderedImage?
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            renderedOnMain = Thread.isMainThread
            result = try? BackgroundPageRenderer.renderPage(
                data: data, pageIndex: 0, targetPixelSize: CGSize(width: 400, height: 200)
            )
            semaphore.signal()
        }
        semaphore.wait()
        #expect(!renderedOnMain)
        let rendered = try #require(result)
        #expect(rendered.pixelWidth == 400)
        #expect(rendered.pixelHeight == 200)
        let quadrants = redQuadrants(of: try resultImage(rendered))
        #expect(quadrants.bottomLeft)
        #expect(!quadrants.bottomRight && !quadrants.topLeft && !quadrants.topRight)
    }

    /// 直接取 RenderedImage 内嵌 CGImage 的采样辅助。
    private func resultImage(_ rendered: RenderedImage) throws -> CGImage {
        try #require(rendered.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    @Test func rotationSwapsDimensionsAndMovesContent() throws {
        let upright = try makeTestPDF(pageCount: 1, draw: drawRedSquare)
        let rotated = try makeTestPDF(pageCount: 1, rotation: 90, draw: drawRedSquare)

        let plain = try #require(
            try? BackgroundPageRenderer.renderPage(data: upright, pageIndex: 0, targetPixelSize: CGSize(width: 400, height: 200))
        )
        let turned = try #require(
            try? BackgroundPageRenderer.renderPage(data: rotated, pageIndex: 0, targetPixelSize: CGSize(width: 400, height: 200))
        )
        // 200×100 横页旋转 90° 后显示尺寸 100×200，等比适配进 400×200 目标得到 100×200。
        #expect(plain.pixelWidth == 400 && plain.pixelHeight == 200)
        #expect(turned.pixelWidth == 100 && turned.pixelHeight == 200)

        let plainRed = redQuadrants(of: try resultImage(plain))
        let turnedRed = redQuadrants(of: try resultImage(turned))
        // PDF 原点的红方块（用户坐标左下）在无旋转时落在输出左下。
        #expect(plainRed.bottomLeft)
        #expect(!plainRed.bottomRight && !plainRed.topLeft && !plainRed.topRight)
        // 旋转 90° 后方块必须离开左下角，落到相邻角之一。
        #expect(!turnedRed.bottomLeft)
        #expect(turnedRed.topLeft || turnedRed.topRight || turnedRed.bottomRight)
    }

    @Test func allRotationAnglesRenderCompleteUprightQuadrants() throws {
        // PDF 用户坐标（y 向上）四个象限：左下红、右下绿、左上蓝、右上黄。
        let drawQuadrants: (CGContext, CGRect) -> Void = { context, _ in
            func fill(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ rect: CGRect) {
                context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
                context.fill(rect)
            }
            fill(1, 0, 0, CGRect(x: 0, y: 0, width: 100, height: 50))
            fill(0, 1, 0, CGRect(x: 100, y: 0, width: 100, height: 50))
            fill(0, 0, 1, CGRect(x: 0, y: 50, width: 100, height: 50))
            fill(1, 1, 0, CGRect(x: 100, y: 50, width: 100, height: 50))
        }
        struct QuadrantNames {
            let bottomLeft: String
            let bottomRight: String
            let topLeft: String
            let topRight: String
        }
        func dominantNames(of image: CGImage) -> QuadrantNames {
            let width = image.width, height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let ctx = CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            func classify(x: Int, y: Int) -> String {
                let i = (y * width + x) * 4
                let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
                if r > 180 && g < 100 && b < 100 { return "red" }
                if g > 180 && r < 100 && b < 100 { return "green" }
                if b > 180 && r < 100 && g < 100 { return "blue" }
                if r > 180 && g > 180 && b < 100 { return "yellow" }
                return "other(\(r),\(g),\(b))"
            }
            func dominant(xRange: Range<Int>, yRange: Range<Int>) -> String {
                var counts: [String: Int] = [:]
                for y in stride(from: yRange.lowerBound + 3, to: yRange.upperBound - 3, by: 4) {
                    for x in stride(from: xRange.lowerBound + 3, to: xRange.upperBound - 3, by: 4) {
                        counts[classify(x: x, y: y), default: 0] += 1
                    }
                }
                return counts.max { $0.value < $1.value }?.key ?? "empty"
            }
            let midX = width / 2, midY = height / 2
            return QuadrantNames(
                bottomLeft: dominant(xRange: 0..<midX, yRange: midY..<height),
                bottomRight: dominant(xRange: midX..<width, yRange: midY..<height),
                topLeft: dominant(xRange: 0..<midX, yRange: 0..<midY),
                topRight: dominant(xRange: midX..<width, yRange: 0..<midY)
            )
        }
        let expected: [Int: QuadrantNames] = [
            0: QuadrantNames(bottomLeft: "red", bottomRight: "green", topLeft: "blue", topRight: "yellow"),
            90: QuadrantNames(bottomLeft: "green", bottomRight: "yellow", topLeft: "red", topRight: "blue"),
            180: QuadrantNames(bottomLeft: "yellow", bottomRight: "blue", topLeft: "green", topRight: "red"),
            270: QuadrantNames(bottomLeft: "blue", bottomRight: "red", topLeft: "yellow", topRight: "green")
        ]
        for angle in [0, 90, 180, 270] {
            let data = try makeTestPDF(pageCount: 1, rotation: angle, draw: drawQuadrants)
            // 每 PDF 点 2 像素；旋转 90/270 后横页变为竖页，交换目标宽高。
            let target = angle % 180 == 0 ? CGSize(width: 400, height: 200) : CGSize(width: 200, height: 400)
            let rendered = try BackgroundPageRenderer.renderPage(data: data, pageIndex: 0, targetPixelSize: target)
            #expect(rendered.pixelWidth == Int(target.width) && rendered.pixelHeight == Int(target.height))
            let actual = dominantNames(of: try resultImage(rendered))
            let want = try #require(expected[angle])
            #expect(actual.bottomLeft == want.bottomLeft, "angle \(angle): got \(actual)")
            #expect(actual.bottomRight == want.bottomRight, "angle \(angle): got \(actual)")
            #expect(actual.topLeft == want.topLeft, "angle \(angle): got \(actual)")
            #expect(actual.topRight == want.topRight, "angle \(angle): got \(actual)")
        }
    }

    @Test func invalidInputThrowsReadableError() throws {
        #expect(throws: BackgroundPageRendererError.self) {
            _ = try BackgroundPageRenderer.renderPage(
                data: Data("not a pdf".utf8), pageIndex: 0, targetPixelSize: CGSize(width: 10, height: 10)
            )
        }
        let data = try makeTestPDF(pageCount: 1)
        #expect(throws: BackgroundPageRendererError.self) {
            _ = try BackgroundPageRenderer.renderPage(data: data, pageIndex: 5, targetPixelSize: CGSize(width: 10, height: 10))
        }
    }

    @Test func workerHonorsPriorityOrder() {
        let lock = NSLock()
        var order: [Int] = []
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        var firstJobSeen = false

        let worker = DocumentRenderWorker(documentID: UUID()) { job in
            lock.lock()
            if !firstJobSeen {
                firstJobSeen = true
                lock.unlock()
                started.signal()
                gate.wait()
            } else {
                order.append(job.pageIndex)
                lock.unlock()
            }
            return RenderedImage(image: NSImage(), pixelWidth: 1, pixelHeight: 1)
        }
        worker.submit(PageRenderJob(id: 1, documentID: worker.documentID, pageIndex: 5, data: Data(), targetPixelSize: CGSize(width: 1, height: 1), priority: 0) { _ in })
        // 等待第一个任务真正开始渲染（阻塞在 gate 上），再追加高低优先级任务。
        started.wait()
        worker.submit(PageRenderJob(id: 2, documentID: worker.documentID, pageIndex: 3, data: Data(), targetPixelSize: CGSize(width: 1, height: 1), priority: 100) { _ in })
        worker.submit(PageRenderJob(id: 3, documentID: worker.documentID, pageIndex: 7, data: Data(), targetPixelSize: CGSize(width: 1, height: 1), priority: 50) { _ in })
        gate.signal()
        worker.flush()
        // 高优先级 page 3 先于低优先级 page 7。
        #expect(order == [3, 7])
    }

    @MainActor @Test func storePublishesMatchingGenerationAndDiscardsStale() throws {
        let data = try makeTestPDF(pageCount: 1)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .thumbnail)
        store.publishOnMain = false
        let key = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: documentID, pageIndex: 0,
            pageBounds: CGSize(width: 595, height: 842), rotation: 0,
            size: CGSize(width: 110, height: 150)
        )
        defer { RenderCache.shared.removeAll(documentID: documentID) }

        store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: CGSize(width: 595, height: 842), rotation: 0, size: CGSize(width: 110, height: 150))
        BackgroundRenderingCoordinator.shared.flush()
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) != nil)

        // 请求后、渲染完成前失效：结果按 generation 过期，不得写入缓存。
        store.invalidate(documentID: documentID)
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) == nil)
        store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: CGSize(width: 595, height: 842), rotation: 0, size: CGSize(width: 110, height: 150))
        store.invalidate(documentID: documentID)
        BackgroundRenderingCoordinator.shared.flush()
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) == nil)
    }

    static let sharedRenderOverrideLock = NSLock()

    @MainActor @Test func storeDeduplicatesIdenticalRequests() throws {
        let data = try makeTestPDF(pageCount: 1)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .document)
        store.publishOnMain = false
        let lock = NSLock()
        var jobCount = 0
        // 让首个 worker 保持等待，确保三次请求都进入去重判断后再释放，避免被其他并行测试的缓存淘汰干扰。
        let release = DispatchSemaphore(value: 0)
        Self.sharedRenderOverrideLock.lock()
        defer {
            for _ in 0..<3 { release.signal() }
            BackgroundRenderingCoordinator.shared.renderOverride = nil
            Self.sharedRenderOverrideLock.unlock()
        }
        BackgroundRenderingCoordinator.shared.renderOverride = { targetDocument, job in
            guard targetDocument == documentID else {
                return try? BackgroundPageRenderer.renderPage(
                    data: job.data, pageIndex: job.pageIndex, targetPixelSize: job.targetPixelSize
                )
            }
            lock.lock()
            jobCount += 1
            lock.unlock()
            release.wait()
            return RenderedImage(image: NSImage(size: NSSize(width: 8, height: 8)), pixelWidth: 8, pixelHeight: 8)
        }

        let bounds = CGSize(width: 595, height: 842)
        let size = CGSize(width: 760, height: 1080)
        store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: bounds, rotation: 0, size: size)
        store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: bounds, rotation: 0, size: size)
        store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: bounds, rotation: 0, size: size)
        for _ in 0..<3 { release.signal() }
        BackgroundRenderingCoordinator.shared.flush()
        #expect(jobCount == 1)
        RenderCache.shared.removeAll(documentID: documentID)
    }

    @MainActor @Test func contentLayerUsesDocumentBudgetIndependently() throws {
        let data = try makeTestPDF(pageCount: 1, pageWidth: 200, pageHeight: 100, draw: drawRedSquare)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .document)
        store.publishOnMain = false
        defer { RenderCache.shared.removeAll(documentID: documentID) }

        // 200×100 页面、最大 760×1080 像素盒 → 目标 400×200（2 倍档）。
        let image = store.image(documentID: documentID, data: data, pageIndex: 0, pageBounds: CGSize(width: 200, height: 100), rotation: 0, size: CGSize(width: 760, height: 1080))
        #expect(image == nil) // 首次请求异步，本次返回 nil
        BackgroundRenderingCoordinator.shared.flush()
        let key = BackgroundPageStore.cacheKey(
            layer: .document, documentID: documentID, pageIndex: 0,
            pageBounds: CGSize(width: 200, height: 100), rotation: 0,
            size: CGSize(width: 760, height: 1080)
        )
        let cached = RenderCache.shared.image(layer: .document, key: key)
        #expect(cached != nil)
        #expect(RenderCache.shared.stats(layer: .document).usedPixels >= 400 * 200)
    }

    @MainActor @Test func failedRenderReleasesPendingIDAndRetriesAfterBackoff() throws {
        let data = try makeTestPDF(pageCount: 2)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .thumbnail)
        store.publishOnMain = false
        store.retryBackoffBase = 0.03
        store.retryBackoffCap = 0.12
        let lock = NSLock()
        var attempts = 0

        Self.sharedRenderOverrideLock.lock()
        defer {
            BackgroundRenderingCoordinator.shared.renderOverride = nil
            Self.sharedRenderOverrideLock.unlock()
            RenderCache.shared.removeAll(documentID: documentID)
        }
        BackgroundRenderingCoordinator.shared.renderOverride = { targetDocument, job in
            guard targetDocument == documentID, job.pageIndex == 0 else {
                return try? BackgroundPageRenderer.renderPage(
                    data: job.data, pageIndex: job.pageIndex, targetPixelSize: job.targetPixelSize
                )
            }
            lock.lock()
            attempts += 1
            let current = attempts
            lock.unlock()
            guard current == 1 else {
                return RenderedImage(image: NSImage(size: NSSize(width: 8, height: 8)), pixelWidth: 8, pixelHeight: 8)
            }
            return nil
        }

        let bounds = CGSize(width: 200, height: 100)
        let size = CGSize(width: 110, height: 150)
        func requestPage(_ index: Int) {
            store.request(documentID: documentID, data: data, pageIndex: index, pageBounds: bounds, rotation: 0, size: size)
            BackgroundRenderingCoordinator.shared.flush()
        }
        let key = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: documentID, pageIndex: 0,
            pageBounds: bounds, rotation: 0, size: size
        )
        let otherKey = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: documentID, pageIndex: 1,
            pageBounds: bounds, rotation: 0, size: size
        )

        requestPage(0)
        #expect(attempts == 1)
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) == nil)

        // 退避窗口内同键重复请求不得触发重试风暴。
        for _ in 0..<8 { requestPage(0) }
        #expect(attempts == 1)
        // 同文档其他键的渲染不受影响。
        requestPage(1)
        #expect(RenderCache.shared.image(layer: .thumbnail, key: otherKey) != nil)

        Thread.sleep(forTimeInterval: 0.06)
        requestPage(0)
        #expect(attempts == 2)
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) != nil)
    }

    @MainActor @Test func consecutiveFailuresBackOffExponentiallyUpToCap() throws {
        let data = try makeTestPDF(pageCount: 1)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .document)
        store.publishOnMain = false
        store.retryBackoffBase = 0.03
        store.retryBackoffCap = 0.12
        let lock = NSLock()
        var attempts = 0

        Self.sharedRenderOverrideLock.lock()
        defer {
            BackgroundRenderingCoordinator.shared.renderOverride = nil
            Self.sharedRenderOverrideLock.unlock()
            RenderCache.shared.removeAll(documentID: documentID)
        }
        BackgroundRenderingCoordinator.shared.renderOverride = { targetDocument, job in
            guard targetDocument == documentID else {
                return try? BackgroundPageRenderer.renderPage(
                    data: job.data, pageIndex: job.pageIndex, targetPixelSize: job.targetPixelSize
                )
            }
            lock.lock()
            attempts += 1
            lock.unlock()
            return nil
        }

        let bounds = CGSize(width: 200, height: 100)
        let size = CGSize(width: 760, height: 1080)
        func hit() {
            store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: bounds, rotation: 0, size: size)
            BackgroundRenderingCoordinator.shared.flush()
        }

        hit()
        #expect(attempts == 1)
        for _ in 0..<6 { hit() }
        #expect(attempts == 1)

        Thread.sleep(forTimeInterval: 0.06)
        hit()
        #expect(attempts == 2)
        for _ in 0..<6 { hit() }
        #expect(attempts == 2)

        Thread.sleep(forTimeInterval: 0.09)
        hit()
        #expect(attempts == 3)
        for _ in 0..<6 { hit() }
        #expect(attempts == 3)

        // 退避达到上限后仍可继续重试。
        Thread.sleep(forTimeInterval: 0.15)
        hit()
        #expect(attempts == 4)
    }

    @MainActor private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    @MainActor @Test func failureAutoWakeupsAreCappedAndInteractionStillRetries() async throws {
        let data = try makeTestPDF(pageCount: 1)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .thumbnail)
        store.publishOnMain = true
        store.retryBackoffBase = 0.02
        store.retryBackoffCap = 0.02
        store.maxAutoWakeups = 2
        var notifications = 0
        let cancellable = store.objectWillChange.sink { notifications += 1 }
        defer {
            cancellable.cancel()
            BackgroundRenderingCoordinator.shared.renderOverride = nil
            RenderCache.shared.removeAll(documentID: documentID)
        }
        var attempts = 0
        let lock = NSLock()
        BackgroundRenderingCoordinator.shared.renderOverride = { targetDocument, job in
            guard targetDocument == documentID else {
                return try? BackgroundPageRenderer.renderPage(
                    data: job.data, pageIndex: job.pageIndex, targetPixelSize: job.targetPixelSize
                )
            }
            lock.lock()
            attempts += 1
            lock.unlock()
            return nil
        }

        let bounds = CGSize(width: 200, height: 100)
        let size = CGSize(width: 110, height: 150)
        func failOnce() {
            store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: bounds, rotation: 0, size: size)
            BackgroundRenderingCoordinator.shared.flush()
        }
        func currentAttempts() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return attempts
        }
        func failOnceAfterBackoff(reaching expectedAttempts: Int) async {
            for _ in 0..<100 {
                failOnce()
                if currentAttempts() >= expectedAttempts { return }
                if await waitUntil({ currentAttempts() >= expectedAttempts }, timeout: 0.05) { return }
            }
            Issue.record("退避后未能在期限内重试")
        }

        failOnce()
        #expect(await waitUntil({ notifications == 1 }))
        #expect(notifications == 1)
        #expect(currentAttempts() == 1)

        await failOnceAfterBackoff(reaching: 2)
        #expect(await waitUntil({ notifications == 2 }))
        #expect(notifications == 2)
        #expect(currentAttempts() == 2)

        // 永久失败时不再无限自动唤醒，但后续正常交互仍可发起重试。
        await failOnceAfterBackoff(reaching: 3)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(notifications == 2)
        #expect(currentAttempts() == 3)
        await failOnceAfterBackoff(reaching: 4)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(notifications == 2)
        #expect(currentAttempts() == 4)
    }

    @MainActor @Test func invalidatedFailureWakeupDoesNotNotify() async throws {
        let data = try makeTestPDF(pageCount: 1)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .thumbnail)
        store.publishOnMain = true
        store.retryBackoffBase = 0.08
        store.retryBackoffCap = 0.08
        var notifications = 0
        let cancellable = store.objectWillChange.sink { notifications += 1 }
        defer {
            cancellable.cancel()
            BackgroundRenderingCoordinator.shared.renderOverride = nil
            RenderCache.shared.removeAll(documentID: documentID)
        }
        BackgroundRenderingCoordinator.shared.renderOverride = { targetDocument, job in
            guard targetDocument == documentID else {
                return try? BackgroundPageRenderer.renderPage(
                    data: job.data, pageIndex: job.pageIndex, targetPixelSize: job.targetPixelSize
                )
            }
            return nil
        }

        store.request(documentID: documentID, data: data, pageIndex: 0,
                      pageBounds: CGSize(width: 200, height: 100), rotation: 0,
                      size: CGSize(width: 110, height: 150))
        BackgroundRenderingCoordinator.shared.flush()
        store.invalidate(documentID: documentID)
        let baseline = notifications
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(notifications == baseline)
    }

    @Test func fiveHundredPageThumbnailsDoNotBlockMainThread() throws {
        let data = try makeTestPDF(pageCount: 500, pageWidth: 100, pageHeight: 140)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .thumbnail)
        store.publishOnMain = false
        let bounds = CGSize(width: 100, height: 140)
        let size = CGSize(width: 110, height: 150)
        defer { RenderCache.shared.removeAll(documentID: documentID) }

        let start = DispatchTime.now()
        for index in 0..<500 {
            store.request(documentID: documentID, data: data, pageIndex: index, pageBounds: bounds, rotation: 0, size: size)
        }
        let enqueueElapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        // 主线程只做入队：500 次请求必须远快于渲染耗时。
        #expect(enqueueElapsed < 2.0)

        let renderStart = DispatchTime.now()
        BackgroundRenderingCoordinator.shared.flush()
        let renderElapsed = Double(DispatchTime.now().uptimeNanoseconds - renderStart.uptimeNanoseconds) / 1e9
        let published = (0..<500).filter { index in
            let key = BackgroundPageStore.cacheKey(
                layer: .thumbnail, documentID: documentID, pageIndex: index,
                pageBounds: bounds, rotation: 0, size: size
            )
            return RenderCache.shared.image(layer: .thumbnail, key: key) != nil
        }.count
        // 缩略图层条数上限 16，500 页全部渲染后仅保留最近 16 条，但渲染必须全部完成。
        #expect(published <= 16)
        print("[BackgroundRenderTests] 500 页入队耗时 \(String(format: "%.3f", enqueueElapsed))s，后台渲染总耗时 \(String(format: "%.3f", renderElapsed))s，缓存保留 \(published) 条")
    }

    @Test func targetSizesRespectPerPageBudgetForOversizedPages() {
        for bounds in [CGSize(width: 14_400, height: 14_400), CGSize(width: 100_000, height: 100_000)] {
            let thumbnail = BackgroundPageRenderer.thumbnailTargetSize(
                pageBounds: bounds, rotation: 0, displaySize: CGSize(width: 110, height: 150)
            )
            #expect(Int(thumbnail.width) * Int(thumbnail.height) <= RenderLayer.thumbnail.perPagePixelLimit)
            #expect(max(thumbnail.width, thumbnail.height) <= 2048)
            let content = BackgroundPageRenderer.contentTargetSize(
                pageBounds: bounds, rotation: 0, maxPixelSize: CGSize(width: 4096, height: 4096)
            )
            #expect(Int(content.width) * Int(content.height) <= RenderLayer.document.perPagePixelLimit)
            #expect(max(content.width, content.height) <= 8192)
        }
    }

    @Test func annotatedPixelSizeIsBoundedByDocumentBudget() {
        let huge = PDFReaderRequestPlanner.annotatedPixelSize(
            pageBounds: CGSize(width: 100_000, height: 100_000), rotation: 0,
            displayPixelSize: CGSize(width: 200_000, height: 200_000)
        )
        #expect(Int(huge.width) * Int(huge.height) <= RenderLayer.document.perPagePixelLimit)
        #expect(max(huge.width, huge.height) <= 8192)
        let normal = PDFReaderRequestPlanner.annotatedPixelSize(
            pageBounds: CGSize(width: 612, height: 792), rotation: 0,
            displayPixelSize: CGSize(width: 1504, height: 1946)
        )
        #expect(abs(normal.width - 1504) <= 2 && abs(normal.height - 1946) <= 2)
    }

    @MainActor @Test func clearInvalidatesInFlightGenerationZeroJobs() throws {
        let data = try makeTestPDF(pageCount: 1)
        let documentID = UUID()
        let store = BackgroundPageStore(layer: .thumbnail)
        store.publishOnMain = false
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let bounds = CGSize(width: 200, height: 100)
        let size = CGSize(width: 110, height: 150)
        let key = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: documentID, pageIndex: 0,
            pageBounds: bounds, rotation: 0, size: size
        )
        defer {
            BackgroundRenderingCoordinator.shared.renderOverride = nil
            RenderCache.shared.removeAll(documentID: documentID)
        }
        Self.sharedRenderOverrideLock.lock()
        defer { Self.sharedRenderOverrideLock.unlock() }
        BackgroundRenderingCoordinator.shared.renderOverride = { targetDocument, job in
            guard targetDocument == documentID else {
                return try? BackgroundPageRenderer.renderPage(
                    data: job.data, pageIndex: job.pageIndex, targetPixelSize: job.targetPixelSize
                )
            }
            started.signal()
            release.wait()
            return RenderedImage(image: NSImage(size: NSSize(width: 8, height: 8)), pixelWidth: 8, pixelHeight: 8)
        }

        store.request(documentID: documentID, data: data, pageIndex: 0, pageBounds: bounds, rotation: 0, size: size)
        #expect(started.wait(timeout: .now() + 5) == .success)
        store.clear()
        release.signal()
        BackgroundRenderingCoordinator.shared.flush()
        #expect(RenderCache.shared.image(layer: .thumbnail, key: key) == nil)
    }

    private func makeURLLinkPDF(url: String) throws -> (PDFDocument, Data) {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        pdf.beginPDFPage(nil)
        pdf.endPDFPage()
        pdf.closePDF()
        let document = try #require(PDFDocument(data: data as Data))
        let link = PDFAnnotation(
            bounds: NSRect(x: 50, y: 50, width: 80, height: 40), forType: .link, withProperties: nil
        )
        link.action = PDFActionURL(url: try #require(URL(string: url)))
        document.page(at: 0)?.addAnnotation(link)
        return (document, try #require(document.dataRepresentation()))
    }

    @MainActor @Test func externalLinkPolicyRejectsUnsafeSchemes() throws {
        for value in ["https://example.com/a", "http://example.com", "mailto:user@example.com"] {
            #expect(PDFReaderLinkOverlay.isAllowedExternalURL(try #require(URL(string: value))), "\(value)")
        }
        for value in ["file:///etc/passwd", "javascript:alert(1)", "ftp://example.com/a", "custom://payload", "https://", "mailto:"] {
            #expect(!PDFReaderLinkOverlay.isAllowedExternalURL(try #require(URL(string: value))), "\(value)")
        }

        let (document, data) = try makeURLLinkPDF(url: "file:///etc/passwd")
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/unsafe-link.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        tab.viewMode = .single
        tab.zoomMode = .actualSize
        let view = BackgroundPDFReaderNSView(frame: CGRect(x: 0, y: 0, width: 800, height: 1000))
        let coordinator = BackgroundPDFReaderView.Coordinator(tab: tab)
        coordinator.attach(to: view)
        defer { coordinator.detach() }
        view.layoutSubtreeIfNeeded()
        coordinator.viewDidResize()
        let page = try #require(tab.page(at: 0))
        let frame = PDFReaderLayoutEngine.makeLayout(
            pages: [(page.bounds(for: .cropBox).size, 0)], viewMode: .single, zoomMode: .actualSize,
            customScale: 1, currentPage: 0, viewport: CGSize(width: 800, height: 1000)
        ).frames[0]
        let rect = PDFReaderLinkOverlay.displayRect(
            for: NSRect(x: 50, y: 50, width: 80, height: 40), page: page, frame: frame
        )
        let center = NSPoint(x: rect.midX, y: rect.midY)
        #expect(PDFReaderLinkOverlay.link(at: center, page: page, frame: frame) == nil)
        #expect(!coordinator.handleLinkClick(at: center))
    }
}