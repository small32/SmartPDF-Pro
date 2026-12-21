import AppKit
import SwiftUI

struct KeyCatchingView: NSViewRepresentable {
    let onKey: (NSEvent) -> Void

    func makeNSView(context: Context) -> KeyCatcherNSView {
        let view = KeyCatcherNSView()
        view.onKey = onKey
        return view
    }

    func updateNSView(_ view: KeyCatcherNSView, context: Context) {
        view.onKey = onKey
    }
}

final class KeyCatcherNSView: NSView {
    var onKey: ((NSEvent) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        onKey?(event)
    }
}
