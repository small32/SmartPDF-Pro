import QuickLook
import QuickLookUI
import SwiftUI

struct QuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.previewItem = url as QLPreviewItem
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if let current = view.previewItem as? URL, current != url {
            view.previewItem = url as QLPreviewItem
        }
    }
}
