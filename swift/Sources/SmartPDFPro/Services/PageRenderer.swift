import Foundation

/// 渲染门面：文档变更后统一失效两层缓存、批注合成缓存与全部后台渲染请求。
/// 实际渲染由 BackgroundPageRenderer（CGPDFDocument，后台队列）完成，
/// 有批注页由 AnnotatedPageRenderer 在主线程合成 PDFKit 外观。
final class PageRenderer {
    static let shared = PageRenderer()

    private init() {}

    func invalidate(documentID: UUID) {
        RenderCache.shared.removeAll(documentID: documentID)
        ThumbnailStore.shared.invalidate(documentID: documentID)
        ContentPageStore.shared.invalidate(documentID: documentID)
        AnnotatedPageRenderer.shared.removeAll(documentID: documentID)
    }

    func clear() {
        RenderCache.shared.clear()
        ThumbnailStore.shared.clear()
        ContentPageStore.shared.clear()
        AnnotatedPageRenderer.shared.removeAll()
    }
}