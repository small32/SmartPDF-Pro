import AppKit
import SwiftUI

/// 不可见于界面的首帧探针：主窗口真实绘制出第一帧（且窗口可见）后回调一次。
struct LaunchConfirmationProbe: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FirstFrameProbeView {
        let view = FirstFrameProbeView()
        view.onFirstFrame = { LaunchConfirmation.shared.firstFramePresented() }
        context.coordinator.view = view
        return view
    }

    func updateNSView(_ nsView: FirstFrameProbeView, context: Context) {
        context.coordinator.view = nsView
    }

    static func dismantleNSView(_ nsView: FirstFrameProbeView, coordinator: Coordinator) {
        nsView.stopObserving()
    }

    final class Coordinator {
        weak var view: FirstFrameProbeView?
    }
}

@MainActor
final class FirstFrameProbeView: NSView {
    var onFirstFrame: (() -> Void)?
    private var signaled = false
    private var frameGeneration: UInt64 = 0
    private var occlusionObserver: NSObjectProtocol?

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        signaled = false
        frameGeneration += 1
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.windowBecameVisible() }
        }
        needsDisplay = true
    }

    private func windowBecameVisible() {
        guard !signaled, let window, window.isVisible, window.occlusionState.contains(.visible) else { return }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !signaled, let window, window.isVisible,
              window.occlusionState.contains(.visible) else { return }
        signaled = true
        frameGeneration += 1
        let generation = frameGeneration
        // 下一轮主运行循环：此时本轮 Core Animation 事务已提交，首帧已呈现到窗口。
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, self.frameGeneration == generation else { return }
            guard let window, self.window === window, window.isVisible,
                  window.occlusionState.contains(.visible) else {
                self.signaled = false
                return
            }
            self.onFirstFrame?()
        }
    }

    func stopObserving() {
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
    }

    deinit {
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }
}
