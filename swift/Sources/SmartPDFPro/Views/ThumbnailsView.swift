import PDFKit
import SwiftUI

struct ThumbnailsView: View {
    @ObservedObject var tab: DocumentTab
    @StateObject private var thumbnails = ThumbnailStore.shared

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(0..<tab.pageCount, id: \.self) { index in
                    PageThumbnailRow(tab: tab, index: index, thumbnails: thumbnails)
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
    @ObservedObject var thumbnails: ThumbnailStore
    let index: Int

    private var thumbnailSize: CGSize { CGSize(width: 110, height: 150) }

    var body: some View {
        Button {
            tab.goToPage(index)
        } label: {
            VStack(spacing: 4) {
                Group {
                    if let page = tab.page(at: index),
                       let image = thumbnails.image(for: page, documentID: tab.id, index: index, size: thumbnailSize) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .onAppear {
                                if let page = tab.page(at: index) {
                                    thumbnails.request(page: page, documentID: tab.id, index: index, size: thumbnailSize)
                                }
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
}
