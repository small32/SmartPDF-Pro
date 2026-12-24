import SwiftUI

struct BookReaderView: View {
    let tab: DocumentTab

    var body: some View {
        if let book = tab.epub {
            EPUBReaderView(book: book, storageKey: tab.url.absoluteString)
        } else if let book = tab.fb2 {
            FB2ReaderView(book: book, storageKey: tab.url.absoluteString)
        } else if let html = tab.mobiHTML {
            OfflineBookWebView(html: html, storageKey: tab.url.absoluteString)
        }
    }
}
