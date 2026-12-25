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
        context.coordinator.tab = tab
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
        // 交互画布同样显示搜索命中：全部命中淡黄高亮，当前命中设为当前选择并滚动到视口。
        context.coordinator.applySearchFeedback(to: view, tab: tab)
    }
}

extension PDFCanvasView {
    final class Coordinator {
        weak var tab: DocumentTab?
        weak var view: AnnotatablePDFView?
        private var observers: [NSObjectProtocol] = []
        private var lastSearchKey: String?

        /// 仅在查询/当前命中变化时更新 PDFView 选择与滚动，避免用户手动选择被每次更新覆盖。
        func applySearchFeedback(to view: PDFView, tab: DocumentTab) {
            guard let match = tab.currentSearchMatch, let document = tab.pdfDocument else {
                if lastSearchKey != nil {
                    lastSearchKey = nil
                    view.highlightedSelections = nil
                    view.clearSelection()
                }
                return
            }
            let key = "\(tab.searchQuery)|\(tab.searchResultIndex)|\(tab.searchResults.count)|\(match.pageIndex)|\(match.rangeLocation)|\(tab.renderRevision)"
            guard key != lastSearchKey else { return }
            lastSearchKey = key
            let selections = tab.searchResults.compactMap { PDFSearchService.selection(for: $0, in: document) }
            view.highlightedSelections = selections.isEmpty ? nil : selections
            if let selection = PDFSearchService.selection(for: match, in: document) {
                view.setCurrentSelection(selection, animate: false)
                view.go(to: selection)
            }
        }

        init(tab: DocumentTab) {
            self.tab = tab
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: .PDFViewPageChanged, object: nil, queue: .main) { [weak self] note in
                guard let self, let observedView = note.object as? PDFView, observedView === self.view else { return }
                guard let document = observedView.document, let page = observedView.currentPage else { return }
                let index = document.index(for: page)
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
            guard self.page(for: point, nearest: false) === page else { return }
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
            var cropped = false
            if let tab, let cropIndex = tab.cropPageIndex, let sourceData = tab.renderData {
                // 裁剪也走原始对象编辑：保留 OCG 标记内容、表单与链接，并进入统一撤销栈。
                cropped = tab.mutateRaw { _ in try PageEditService.cropRaw(sourceData, page: cropIndex, rect: rect) }
                if cropped { tab.errorMessage = nil }
            }
            cropStart = nil
            cropPage = nil
            dragStart = nil
            tab?.cropPageIndex = nil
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

    @discardableResult
    private func mutate(_ block: () throws -> Void) -> Bool {
        if let tab {
            return tab.mutate(block)
        }
        do { try block(); return true } catch { return false }
    }
}
