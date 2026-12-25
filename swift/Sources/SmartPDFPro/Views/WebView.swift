import SwiftUI

struct BookReaderView: View {
    let tab: DocumentTab

    var body: some View {
        if let book = tab.epub {
            EPUBReaderView(tab: tab, book: book)
        } else if let book = tab.fb2 {
            FB2ReaderView(book: book, storageKey: tab.url.absoluteString,
                          targetFragment: tab.bookAnchorFragment, navigationNonce: tab.bookNavigationNonce)
        } else if let html = tab.mobiHTML {
            OfflineBookWebView(html: html, storageKey: tab.url.absoluteString,
                               targetFragment: tab.bookAnchorFragment, navigationNonce: tab.bookNavigationNonce)
        }
    }
}
