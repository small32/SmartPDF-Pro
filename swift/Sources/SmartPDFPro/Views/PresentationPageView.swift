import SwiftUI

/// 演示/放映用单页视图（正式 F5 使用）：黑底、单页适应窗口。
/// 页面由正文层后台渲染（CGPDFDocument + RenderCache 正文层缓存），
/// 输入为 `tab.renderData` 快照，每次修改/撤销后自动更新，无重复序列化。
///
/// 已知限制：CG 渲染不包含 PDF 批注（批注由 PDFKit 维护，CGPDFDocument
/// 拿不到）；需要批注时请回退 PDFView 单页。
struct PresentationPageView: View {
    /// 让 contentTargetSize 在演示全屏下可达正文层 4px/pt 上限（Letter 为 2448×3168）。
    static let maxPixelSize = CGSize(width: 4096, height: 4096)

    @ObservedObject var tab: DocumentTab
    @ObservedObject private var contentStore = ContentPageStore.shared

    var body: some View {
        ZStack {
            Color.black
            if let page = tab.page(at: tab.currentPageIndex), let data = tab.renderData,
               let image = contentStore.image(
                documentID: tab.id,
                data: data,
                pageIndex: tab.currentPageIndex,
                pageBounds: page.bounds(for: .cropBox).size,
                rotation: Int(page.rotation),
                size: Self.maxPixelSize
               ) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else if tab.pageCount > 0 {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }
}