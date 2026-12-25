import AppKit
import PDFKit

/// 带批注页面的主线程合成缓存。
///
/// CGPDFDocument 不绘制 PDF 批注，因此默认后台阅读路径对**无批注页**使用正文层 LRU 的 CG 图像；
/// 页面一旦包含批注（含 Square/Text/Highlight/Ink、Skim 导入与 PDFKit 编辑结果），改由 PDFKit
/// 在主线程把页面与批注外观一起栅格化并缓存为合成图。缓存键包含文档修订号，编辑/撤销/重做后
/// 自动失效；NSCache 按条数与字节成本淘汰，不改动后台正文层 LRU 的预算语义。
final class AnnotatedPageRenderer {
    static let shared = AnnotatedPageRenderer()

    private let cache = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var documentKeys: [String: UUID] = [:]

    init() {
        cache.countLimit = 8
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    static func cacheKey(documentID: UUID, revision: Int, pageIndex: Int, pixelWidth: Int, pixelHeight: Int) -> String {
        "\(documentID.uuidString)|\(revision)|\(pageIndex)|\(pixelWidth)x\(pixelHeight)"
    }

    /// 把 PDFPage（含其批注外观）绘制到指定物理像素尺寸的 RGBA 位图，并按当前文档修订缓存。
    @MainActor
    func image(documentID: UUID, revision: Int, pageIndex: Int, page: PDFPage, pixelSize: CGSize) -> NSImage? {
        let width = max(1, Int(pixelSize.width.rounded(.up)))
        let height = max(1, Int(pixelSize.height.rounded(.up)))
        guard width <= 16_384, height <= 16_384 else { return nil }
        let key = Self.cacheKey(documentID: documentID, revision: revision, pageIndex: pageIndex, pixelWidth: width, pixelHeight: height)
        if let cached = cache.object(forKey: key as NSString) { return cached }

        let bounds = PageGeometry.finiteSize(page.bounds(for: .cropBox).size)
        let rotation = ((Int(page.rotation) % 360) + 360) % 360
        let displayed = BackgroundPageRenderer.rotatedSize(bounds, rotation: rotation)
        guard displayed.width > 0, displayed.height > 0 else { return nil }
        let scale = min(CGFloat(width) / displayed.width, CGFloat(height) / displayed.height)
        guard scale.isFinite, scale > 0,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        // PDFPage.draw 由 PDFKit 处理 /Rotate、cropBox 与批注外观流（PDFKit 只可在主线程使用）。
        page.draw(with: .cropBox, to: context)
        guard let cgImage = context.makeImage() else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        lock.lock()
        documentKeys[key] = documentID
        cache.setObject(image, forKey: key as NSString, cost: width * height * 4)
        lock.unlock()
        return image
    }

    func removeAll(documentID: UUID) {
        lock.lock()
        for key in documentKeys where key.value == documentID {
            documentKeys.removeValue(forKey: key.key)
            cache.removeObject(forKey: key.key as NSString)
        }
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        documentKeys.removeAll()
        cache.removeAllObjects()
        lock.unlock()
    }
}

extension AnnotatedPageRenderer {
    nonisolated static func isAnnotated(_ page: PDFPage) -> Bool {
        !page.annotations.isEmpty
    }
}
