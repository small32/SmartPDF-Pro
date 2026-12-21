import AppKit
import Foundation
import PDFKit

enum SkimAnnotationType: Sendable {
    case note
    case square
    case text
    case highlight
    case underline
    case strike
    case ink

    var pdfType: PDFAnnotationSubtype {
        switch self {
        case .note: return .text
        case .square: return .square
        case .text: return .freeText
        case .highlight: return .highlight
        case .underline: return .underline
        case .strike: return .strikeOut
        case .ink: return .ink
        }
    }
}

struct SkimAnnotation {
    var pageIndex: Int
    var type: SkimAnnotationType
    var bounds: NSRect
    var contents: String
    var color: NSColor?
    var points: [NSPoint]?
}
