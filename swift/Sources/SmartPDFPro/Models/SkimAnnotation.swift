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

struct SkimAnnotation: Identifiable {
    let id = UUID()
    var pageIndex: Int
    var type: SkimAnnotationType
    var bounds: NSRect
    var contents: String
    var color: NSColor?
    /// 旧版单笔画兼容字段；新导入填充 strokes。
    var points: [NSPoint]?
    /// Ink 独立笔画，每条路径至少一个有效线段。
    var strokes: [[NSPoint]] = []
    /// 逐行四边形（四点绝对 PDF 坐标），用于高亮/下划线/删除线。
    var quads: [[NSPoint]] = []
    /// 富文本正文（从 RTF/RTFD 还原），保留字体等样式。
    var attributedContents: NSAttributedString?
}

enum SkimImportError: LocalizedError {
    case empty
    case invalidPage(Int, max: Int)
    case sizeMismatch(page: Int)
    case invalidGeometry(String)

    var errorDescription: String? {
        switch self {
        case .empty: return "未从 Skim 文件中读取到可导入的批注。"
        case .invalidPage(let page, let max):
            return "Skim 批注引用第 \(page + 1) 页，但当前 PDF 只有 \(max) 页，页序不匹配。"
        case .sizeMismatch(let page):
            return "Skim 批注的页面尺寸与当前 PDF 第 \(page + 1) 页不一致，请确认选择了对应的 PDF。"
        case .invalidGeometry(let reason):
            return "Skim 批注几何无效：\(reason)"
        }
    }
}
