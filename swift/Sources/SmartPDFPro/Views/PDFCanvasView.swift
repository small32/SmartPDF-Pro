import AppKit
import PDFKit
import SwiftUI

struct PDFCanvasView: NSViewRepresentable {
    @ObservedObject var tab: DocumentTab

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab)
    }

    func makeNSView(context: Context) -> AnnotatablePDFView {
        let view = AnnotatablePDFView()
        view.document = tab.pdfDocument
        view.autoScales = false
        view.displaysRTL = false
        view.backgroundColor = .windowBackgroundColor
        view.coordinator = context.coordinator
        view.tab = tab
        context.coordinator.view = view
        return view
    }

    func updateNSView(_ view: AnnotatablePDFView, context: Context) {
        view.tab = tab
        context.coordinator.view = view
        if view.document !== tab.pdfDocument {
            view.document = tab.pdfDocument
        }
        view.displayMode = tab.viewMode == .single ? .singlePage : .singlePageContinuous
        view.tool = tab.tool
        view.fitWidth = tab.zoomMode == .fitWidth
        view.minScaleFactor = 0.25
        view.maxScaleFactor = 6.0

        switch tab.zoomMode {
        case .fitWidth:
            view.applyFitWidth()
        case .actualSize:
            if abs(view.scaleFactor - 1.0) > 0.001 {
                view.scaleFactor = 1.0
            }
        case .custom:
            if abs(view.scaleFactor - tab.scale) > 0.001 {
                view.scaleFactor = tab.scale
            }
        }

        if let page = tab.page(at: tab.currentPageIndex), view.currentPage !== page {
            view.go(to: page)
            view.applyFitWidthIfNeeded()
        }
    }
}

extension PDFCanvasView {
    final class Coordinator {
        private weak var tab: DocumentTab?
        weak var view: AnnotatablePDFView?
        private var observers: [NSObjectProtocol] = []

        init(tab: DocumentTab) {
            self.tab = tab
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: .PDFViewPageChanged, object: nil, queue: .main) { [weak self] note in
                guard let self, let observedView = note.object as? PDFView, observedView === self.view else { return }
                guard let document = observedView.document, let page = observedView.currentPage else { return }
                let index = (0..<document.pageCount).first { document.page(at: $0) === page } ?? NSNotFound
                if index != NSNotFound, self.tab?.currentPageIndex != index {
                    self.tab?.currentPageIndex = index
                }
            })
            observers.append(center.addObserver(forName: .PDFViewSelectionChanged, object: nil, queue: .main) { [weak self] note in
                guard let self, let observedView = note.object as? PDFView, observedView === self.view else { return }
                self.tab?.selectedText = observedView.currentSelection?.string
                self.tab?.objectWillChange.send()
            })
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }
    }
}

final class AnnotatablePDFView: PDFView {
    weak var coordinator: PDFCanvasView.Coordinator?
    weak var tab: DocumentTab?
    var tool: AnnotationTool = .none
    var fitWidth = true

    private var dragStart: NSPoint?
    private var dragPoints: [NSPoint] = []
    private weak var dragPage: PDFPage?
    private var cropStart: NSPoint?
    private weak var cropPage: PDFPage?

    override func layout() {
        super.layout()
        applyFitWidthIfNeeded()
    }

    func applyFitWidth() {
        guard let page = currentPage ?? document?.page(at: 0) else { return }
        let bounds = page.bounds(for: .cropBox)
        guard bounds.width > 0, frame.width > 24 else { return }
        let rotatedWidth = Int(page.rotation) % 180 == 0 ? bounds.width : bounds.height
        guard rotatedWidth > 0 else { return }
        let target = min(max((frame.width - 24) / rotatedWidth, minScaleFactor), maxScaleFactor)
        if abs(scaleFactor - target) > 0.001 {
            scaleFactor = target
        }
    }

    func applyFitWidthIfNeeded() {
        if fitWidth { applyFitWidth() }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let cropIndex = tab?.cropPageIndex, let page = tab?.page(at: cropIndex) {
            cropPage = page
            cropStart = convert(point, to: page)
            dragStart = cropStart
            return
        }
        guard let page = page(for: point, nearest: true) else {
            super.mouseDown(with: event)
            return
        }

        let pagePoint = convert(point, to: page)
        switch tool {
        case .note:
            mutate { AnnotationWriter.addNote(at: pagePoint, on: page) }
        case .square, .text, .ink:
            dragPage = page
            dragStart = pagePoint
            dragPoints = [pagePoint]
        case .highlight, .underline, .strike, .none:
            super.mouseDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if cropStart != nil { return }
        guard tool == .square || tool == .text || tool == .ink else {
            super.mouseDragged(with: event)
            return
        }
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard let activePage = dragPage, let current = page(for: viewPoint, nearest: true), current === activePage else { return }
        let pagePoint = convert(viewPoint, to: activePage)
        dragPoints.append(pagePoint)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if let start = cropStart, let page = cropPage {
            let viewPoint = convert(event.locationInWindow, from: nil)
            let end = convert(viewPoint, to: page)
            let rect = NSRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(start.x - end.x),
                height: abs(start.y - end.y)
            )
            if rect.width > 4 && rect.height > 4 {
                mutate { page.setBounds(rect, for: .cropBox) }
                tab?.errorMessage = nil
            }
            cropStart = nil
            cropPage = nil
            dragStart = nil
            tab?.cropPageIndex = nil
            tab?.errorMessage = nil
            return
        }

        switch tool {
        case .highlight, .underline, .strike:
            super.mouseUp(with: event)
            if let selection = currentSelection {
                mutate { AnnotationWriter.addMarkup(tool, to: selection) }
            }
        case .square:
            if let start = dragStart, let activePage = dragPage {
                let viewPoint = convert(event.locationInWindow, from: nil)
                let end = convert(viewPoint, to: activePage)
                mutate { AnnotationWriter.addSquare(from: start, to: end, on: activePage) }
            }
        case .text:
            if let start = dragStart, let activePage = dragPage {
                let viewPoint = convert(event.locationInWindow, from: nil)
                let end = convert(viewPoint, to: activePage)
                mutate { AnnotationWriter.addText(from: start, to: end, on: activePage) }
            }
        case .ink:
            if dragPoints.count > 1, let activePage = dragPage {
                let points = dragPoints
                mutate { AnnotationWriter.addInk(points: points, on: activePage) }
            }
        case .none, .note:
            super.mouseUp(with: event)
        }
        dragStart = nil
        dragPoints.removeAll()
        dragPage = nil
    }

    private func mutate(_ block: () -> Void) {
        if let tab {
            tab.mutate(block)
        } else {
            block()
        }
    }
}
