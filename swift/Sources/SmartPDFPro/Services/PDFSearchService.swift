import Foundation
import PDFKit

/// 文档内全文搜索结果（按 Unicode 标量/字符偏移，保留原文）。
struct PDFSearchMatch: Identifiable, Equatable, Hashable {
    let id: Int
    let pageIndex: Int
    /// 突发附近上下文（页内单行，用于列表展示）。
    let snippet: String
    /// 命中文本在页字符串中的位置（UTF-16 offset / length，供 PDFKit 选择与高亮）。
    let rangeLocation: Int
    let rangeLength: Int

    var pageLabel: String { "第 \(pageIndex + 1) 页" }
}

enum PDFSearchError: LocalizedError {
    case emptyQuery
    case invalidQuery

    var errorDescription: String? {
        switch self {
        case .emptyQuery: return "请输入要搜索的文字。"
        case .invalidQuery: return "搜索条件无效。"
        }
    }
}

struct PDFSearchOptions: Equatable, Sendable {
    var caseSensitive = false
    var wholeWords = false
    var maxResults = 500

    static let `default` = PDFSearchOptions()
}

/// 文档全文搜索：对 PDF 各页抽取文本（PDFKit `page.string`），返回按页排序的命中与上下文，
/// 支持大小写不敏感、整词匹配与结果上限；不读取渲染缓存，纯数据。
enum PDFSearchService {
    static func search(
        in document: PDFDocument,
        query: String,
        options: PDFSearchOptions = .default
    ) throws -> [PDFSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PDFSearchError.emptyQuery }
        guard options.maxResults > 0, !trimmed.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw PDFSearchError.invalidQuery
        }
        var results: [PDFSearchMatch] = []
        let needle = options.caseSensitive ? trimmed : normalized(trimmed)
        for pageIndex in 0..<document.pageCount {
            guard results.count < options.maxResults else { break }
            guard let page = document.page(at: pageIndex), let text = page.string, !text.isEmpty else { continue }
            let matches = findRanges(needle: needle, in: text, options: options, limit: options.maxResults - results.count)
            for match in matches {
                let nsRange = NSRange(match, in: text)
                let snippet = snippet(in: text, range: match)
                results.append(PDFSearchMatch(
                    id: results.count, pageIndex: pageIndex, snippet: snippet,
                    rangeLocation: nsRange.location, rangeLength: nsRange.length
                ))
            }
        }
        return results
    }

    // 只替换单个 UTF-16 码元，避免改变 PDFKit 选择范围或去掉其他语言的重音。
    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "İ", with: "I", options: .literal)
    }

    private static func findRanges(needle: String, in original: String, options: PDFSearchOptions, limit: Int) -> [Range<String.Index>] {
        func isWord(_ character: Character) -> Bool {
            character.isASCII && (character.isLetter || character.isNumber || character == "_")
        }
        let text = (options.caseSensitive ? original : normalized(original)) as NSString
        let comparison: NSString.CompareOptions = options.caseSensitive ? [] : [.caseInsensitive]
        var ranges: [Range<String.Index>] = []
        var cursor = 0
        while cursor < text.length, ranges.count < limit {
            let found = text.range(of: needle, options: comparison, range: NSRange(location: cursor, length: text.length - cursor))
            guard found.location != NSNotFound, found.length > 0 else { break }
            cursor = NSMaxRange(found)
            guard let range = Range(found, in: original) else { continue }
            if options.wholeWords {
                if range.lowerBound > original.startIndex, needle.first.map(isWord) == true,
                   isWord(original[original.index(before: range.lowerBound)]) { continue }
                if range.upperBound < original.endIndex, needle.last.map(isWord) == true,
                   isWord(original[range.upperBound]) { continue }
            }
            ranges.append(range)
        }
        return ranges
    }

    /// 页内命中上下文：取命中所在行的文本，超长时以命中为中心截取窗口并加省略号。
    static func snippet(in text: String, range: Range<String.Index>, maxLength: Int = 80) -> String {
        let lineRange = text.lineRange(for: range)
        let line = text[lineRange]
        let leadingWhitespace = line.prefix(while: \.isWhitespace).count
        let flat = String(line.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines))
        guard flat.count > maxLength else { return flat }
        // 摘要已去掉行首缩进，命中偏移必须同步扣除，否则窗口会滑过命中词。
        let matchOffset = max(0, text.distance(from: lineRange.lowerBound, to: range.lowerBound) - leadingWhitespace)
        let startInFlat = min(max(0, matchOffset - 12), max(0, flat.count - maxLength))
        let window = String(flat.dropFirst(startInFlat).prefix(maxLength))
        let hasLeadingEllipsis = startInFlat > 0
        let hasTrailingEllipsis = startInFlat + maxLength < flat.count
        return (hasLeadingEllipsis ? "…" : "") + window + (hasTrailingEllipsis ? "…" : "")
    }

    /// 把命中转换为 PDFKit 选择对象，供交互画布高亮或复制。
    static func selection(for match: PDFSearchMatch, in document: PDFDocument) -> PDFSelection? {
        guard match.pageIndex >= 0, match.pageIndex < document.pageCount,
              let page = document.page(at: match.pageIndex) else { return nil }
        let ns = (page.string ?? "") as NSString
        guard match.rangeLocation >= 0, match.rangeLength > 0,
              match.rangeLocation <= ns.length - match.rangeLength else { return nil }
        return page.selection(for: NSRange(location: match.rangeLocation, length: match.rangeLength))
    }
}
