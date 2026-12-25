import AppKit
import Foundation
import PDFKit

enum AnnotationWriter {
    static func isValidRect(_ rect: NSRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.width > 0.5 && rect.height > 0.5
    }

    static func isValidPoints(_ points: [NSPoint]) -> Bool {
        guard points.count > 1 else { return false }
        return points.allSatisfy { $0.x.isFinite && $0.y.isFinite }
            && points.contains { $0 != points[0] }
    }

    static func addMarkup(_ tool: AnnotationTool, to selection: PDFSelection) {
        guard tool == .highlight || tool == .underline || tool == .strike else { return }
        let lines = selection.selectionsByLine() ?? []
        let targets = lines.isEmpty ? [selection] : lines
        for line in targets {
            for page in line.pages ?? [] {
                let rect = line.bounds(for: page)
                guard isValidRect(rect) else { continue }
                let annotation = PDFAnnotation(bounds: rect, forType: tool.pdfType ?? .highlight, withProperties: nil)
                annotation.contents = tool.title
                annotation.color = color(for: tool)
                annotation.shouldPrint = true
                annotation.quadrilateralPoints = cornerPoints(of: rect).map(NSValue.init(point:))
                page.addAnnotation(annotation)
            }
        }
    }

    static func addNote(at point: NSPoint, on page: PDFPage) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let rect = NSRect(x: point.x, y: point.y, width: 22, height: 22)
        let annotation = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
        annotation.contents = "便笺"
        annotation.color = .systemYellow
        annotation.shouldPrint = true
        page.addAnnotation(annotation)
    }

    static func addSquare(from start: NSPoint, to end: NSPoint, on page: PDFPage) {
        let rect = normalizedRect(start, end)
        guard isValidRect(rect) else { return }
        let annotation = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        annotation.contents = "矩形"
        annotation.color = .systemRed
        annotation.shouldPrint = true
        let border = PDFBorder()
        border.lineWidth = 1.5
        annotation.border = border
        page.addAnnotation(annotation)
    }

    static func addInk(points: [NSPoint], on page: PDFPage) {
        guard isValidPoints(points) else { return }
        addInkStrokes([points], bounds: bounds(of: points), contents: "画笔", color: .systemBlue, on: page)
    }

    static func addText(from start: NSPoint, to end: NSPoint, on page: PDFPage) {
        let rect = normalizedRect(start, end)
        guard isValidRect(rect) else { return }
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
        annotation.shouldPrint = true
        page.addAnnotation(annotation)
    }

    static func importSkim(_ annotations: [SkimAnnotation], into document: PDFDocument) {
        for item in annotations {
            guard let page = document.page(at: item.pageIndex), isValidRect(item.bounds) else { continue }
            // Skim 与 PDFKit 批注均使用 PDF 原始用户坐标；不旋转 bounds 或点，
            // PDFKit 会按目标页 /Rotate 自动旋转显示。只做原点平移得到相对四边形。
            let rect = item.bounds
            let annotation: PDFAnnotation
            switch item.type {
            case .note:
                annotation = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
                annotation.color = item.color ?? .systemYellow
            case .ink:
                let strokes = item.strokes.filter(isValidPoints)
                guard !strokes.isEmpty else { continue }
                let inkBounds = rect.union(bounds(of: strokes.flatMap { $0 }))
                guard isValidRect(inkBounds) else { continue }
                guard let ink = makeInkAnnotation(strokes: strokes, bounds: inkBounds, contents: item.contents, color: item.color, on: page) else { continue }
                page.addAnnotation(ink)
                continue
            case .square, .text, .highlight, .underline, .strike:
                if item.type == .highlight || item.type == .underline || item.type == .strike {
                    let hasValidQuad = item.quads.contains { quad in
                        quad.count == 4 && quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
                    }
                    guard hasValidQuad else { continue }
                }
                annotation = PDFAnnotation(bounds: rect, forType: item.type.pdfType, withProperties: nil)
                annotation.color = item.color ?? .systemOrange
                if !item.quads.isEmpty {
                    // 同一套相对坐标约定：将页面绝对的 Skim 四边形点减去批注 bounds 原点。
                    var points: [NSPoint] = []
                    for quad in item.quads {
                        guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { continue }
                        points.append(contentsOf: quad.map { point in
                            NSPoint(x: point.x - rect.origin.x, y: point.y - rect.origin.y)
                        })
                    }
                    if !points.isEmpty { annotation.quadrilateralPoints = points.map(NSValue.init(point:)) }
                }
            }
            annotation.contents = item.contents
            annotation.shouldPrint = true
            page.addAnnotation(annotation)
        }
    }

    /// 删除批注并清理指向它的 Popup / IRT / RT / Parent 引用链。
    static func remove(_ annotation: PDFAnnotation, from page: PDFPage) {
        let irtKey = PDFAnnotationKey(rawValue: "IRT")
        let rtKey = PDFAnnotationKey(rawValue: "RT")
        let popupKey = PDFAnnotationKey(rawValue: "Popup")
        let parentKey = PDFAnnotationKey(rawValue: "Parent")
        if let document = page.document {
            for index in 0..<document.pageCount {
                guard let candidatePage = document.page(at: index) else { continue }
                for other in candidatePage.annotations where other !== annotation {
                    if let popup = other.popup, popup === annotation { other.popup = nil }
                    // /RT 的值是回复类型（R 或 Group），不是对主批注的引用；
                    // 一旦确认该批注通过 /IRT 回复了被删批注，必须同时清掉 IRT 与 RT。
                    if let irt = other.value(forAnnotationKey: irtKey), references(irt, annotation) {
                        other.removeValue(forAnnotationKey: irtKey)
                        other.removeValue(forAnnotationKey: rtKey)
                    }
                    for key in [popupKey, parentKey] {
                        guard let value = other.value(forAnnotationKey: key), references(value, annotation) else { continue }
                        other.removeValue(forAnnotationKey: key)
                    }
                }
            }
        }
        if let popup = annotation.popup { page.removeAnnotation(popup) }
        page.removeAnnotation(annotation)
    }

    private static func references(_ value: Any, _ target: PDFAnnotation) -> Bool {
        if let annotation = value as? PDFAnnotation { return annotation === target }
        if let string = value as? String { return string.contains(String(describing: target)) }
        return false
    }

    private static func cornerPoints(of rect: NSRect) -> [NSPoint] {
        [
            NSPoint(x: 0, y: rect.height),
            NSPoint(x: rect.width, y: rect.height),
            NSPoint(x: 0, y: 0),
            NSPoint(x: rect.width, y: 0)
        ]
    }

    private static func makeInkAnnotation(
        strokes: [[NSPoint]],
        bounds: NSRect,
        contents: String,
        color: NSColor?,
        on page: PDFPage
    ) -> PDFAnnotationInk? {
        let ink = PDFAnnotationInk(bounds: bounds, forType: .ink, withProperties: nil)
        let origin = bounds.origin
        for stroke in strokes where isValidPoints(stroke) {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: stroke[0].x - origin.x, y: stroke[0].y - origin.y))
            for point in stroke.dropFirst() {
                path.line(to: NSPoint(x: point.x - origin.x, y: point.y - origin.y))
            }
            path.lineWidth = 2
            ink.add(path)
        }
        ink.contents = contents
        ink.color = color ?? .systemBlue
        ink.shouldPrint = true
        return ink
    }

    private static func addInkStrokes(
        _ strokes: [[NSPoint]],
        bounds: NSRect,
        contents: String,
        color: NSColor?,
        on page: PDFPage
    ) {
        guard isValidRect(bounds), let ink = makeInkAnnotation(strokes: strokes, bounds: bounds, contents: contents, color: color, on: page) else { return }
        page.addAnnotation(ink)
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
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private static func bounds(of points: [NSPoint]) -> NSRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
