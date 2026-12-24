import PDFKit
import SwiftUI

struct ThumbnailsView: View {
    @ObservedObject var tab: DocumentTab
    @StateObject private var thumbnails = ThumbnailStore.shared

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(0..<tab.pageCount, id: \.self) { index in
                    PageThumbnailRow(tab: tab, thumbnails: thumbnails, index: index)
                }
            }
            .padding(10)
        }
        .frame(width: 150)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

private struct PageThumbnailRow: View {
    @ObservedObject var tab: DocumentTab
    @ObservedObject var thumbnails: BackgroundPageStore
    let index: Int

    private var thumbnailSize: CGSize { CGSize(width: 110, height: 150) }

    /// 当前页及其相邻页优先渲染，其余按距当前页远近排队。
    private func priority(for target: Int) -> Int {
        let distance = abs(target - tab.currentPageIndex)
        switch distance {
        case 0: return 100
        case 1: return 90
        case 2: return 80
        default: return max(0, 50 - distance)
        }
    }

    var body: some View {
        Button {
            tab.goToPage(index)
        } label: {
            VStack(spacing: 4) {
                Group {
                    if let page = tab.page(at: index), let data = tab.renderData,
                       let image = thumbnails.image(
                        documentID: tab.id,
                        data: data,
                        pageIndex: index,
                        pageBounds: page.bounds(for: .cropBox).size,
                        rotation: Int(page.rotation),
                        size: thumbnailSize,
                        requestOnMiss: false
                       ) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .onAppear {
                                requestIfNeeded()
                            }
                    }
                }
                .frame(width: 110, height: 150)
                .background(Color.white)
                .cornerRadius(3)
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(index == tab.currentPageIndex ? Color.accentColor : Color.gray.opacity(0.3),
                                lineWidth: index == tab.currentPageIndex ? 2 : 1)
                )
                Text("\(index + 1)")
                    .font(.caption)
                    .foregroundColor(index == tab.currentPageIndex ? .accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func requestIfNeeded() {
        guard let page = tab.page(at: index), let data = tab.renderData else { return }
        thumbnails.request(
            documentID: tab.id,
            data: data,
            pageIndex: index,
            pageBounds: page.bounds(for: .cropBox).size,
            rotation: Int(page.rotation),
            size: thumbnailSize,
            priority: priority(for: index)
        )
    }
}