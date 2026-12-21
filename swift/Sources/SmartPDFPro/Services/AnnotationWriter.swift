import AppKit
import Foundation
import PDFKit

enum AnnotationWriter {
    static func addMarkup(_ tool: AnnotationTool, to selection: PDFSelection) {
        guard tool == .highlight || tool == .underline || tool == .strike else { return }
        let pages = selection.pages ?? []
        for page in pages {
            let rect = selection.bounds(for: page)
            guard !rect.isEmpty else { continue }
            let annotation = PDFAnnotation(bounds: rect, forType: tool.pdfType ?? .highlight, withProperties: nil)
            annotation.contents = tool.title
            annotation.color = color(for: tool)
            page.addAnnotation(annotation)
        }
    }

    static func addNote(at point: NSPoint, on page: PDFPage) {
        let rect = NSRect(x: point.x, y: point.y, width: 22, height: 22)
        let annotation = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
        annotation.contents = "便笺"
        annotation.color = .systemYellow
        page.addAnnotation(annotation)
    }

    static func addSquare(from start: NSPoint, to end: NSPoint, on page: PDFPage) {
        let rect = normalizedRect(start, end)
        let annotation = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        annotation.contents = "矩形"
        annotation.color = .systemRed
        let border = PDFBorder()
        border.lineWidth = 1.5
        annotation.border = border
        page.addAnnotation(annotation)
    }

    static func addInk(points: [NSPoint], on page: PDFPage) {
        guard points.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: points[0])
        for point in points.dropFirst() { path.line(to: point) }
        path.lineWidth = 2
        let ink = PDFAnnotationInk(bounds: bounds(of: points), forType: .ink, withProperties: nil)
        ink.add(path)
        ink.color = .systemBlue
        ink.contents = "画笔"
        page.addAnnotation(ink)
    }

    static func addText(from start: NSPoint, to end: NSPoint, on page: PDFPage) {
        let rect = normalizedRect(start, end)
        let alert = NSAlert()
        alert.messageText = "添加文本框"
        alert.informativeText = "请输入文本内容"
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "文本"
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        let annotation = PDFAnnotationFreeText(bounds: rect, forType: .freeText, withProperties: nil)
        annotation.contents = field.stringValue
        annotation.font = NSFont.systemFont(ofSize: 12)
        annotation.color = .textColor
        page.addAnnotation(annotation)
    }

    static func importSkim(_ annotations: [SkimAnnotation], into document: PDFDocument) {
        for item in annotations {
            guard let page = document.page(at: item.pageIndex) else { continue }
            let rect = item.bounds
            switch item.type {
            case .note:
                let annotation = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
                annotation.contents = item.contents
                annotation.color = .systemYellow
                page.addAnnotation(annotation)
            case .square, .text, .highlight, .underline, .strike, .ink:
                let annotation: PDFAnnotation
                if item.type == .ink, let points = item.points, points.count > 1 {
                    let path = NSBezierPath()
                    path.move(to: points[0])
                    for point in points.dropFirst() { path.line(to: point) }
                    path.lineWidth = 2
                    let ink = PDFAnnotationInk(bounds: rect, forType: .ink, withProperties: nil)
                    ink.add(path)
                    annotation = ink
                } else {
                    annotation = PDFAnnotation(bounds: rect, forType: item.type.pdfType, withProperties: nil)
                }
                annotation.contents = item.contents
                annotation.color = item.color ?? .systemOrange
                page.addAnnotation(annotation)
            }
        }
    }

    private static func color(for tool: AnnotationTool) -> NSColor {
        switch tool {
        case .highlight: return .systemYellow
        case .underline: return .systemGreen
        case .strike: return .systemRed
        case .note: return .systemYellow
        case .square: return .systemRed
        case .ink: return .systemBlue
        case .text: return .textColor
        case .none: return .clear
        }
    }

    private static func normalizedRect(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }

    private static func bounds(of points: [NSPoint]) -> NSRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
