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
        let needle = options.caseSensitive ? trimmed : trimmed.lowercased()
        for pageIndex in 0..<document.pageCount {
            guard results.count < options.maxResults else { break }
            guard let page = document.page(at: pageIndex), let text = page.string, !text.isEmpty else { continue }
            let haystack = options.caseSensitive ? text : text.lowercased()
            // 不区分大小写时可能改变长度（如 ß → ss、土耳其 İ）：若长度不同退回到逐字符/正则查找。
            let matches = findRanges(needle: needle, in: haystack, original: text, caseSensitive: options.caseSensitive, wholeWords: options.wholeWords)
            for match in matches where results.count < options.maxResults {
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

    /// 在页文本中定位全部命中：先尝试直接子串匹配；若大小写折叠导致长度变化，使用正则
    /// （`.caseInsensitive`）。整词匹配通过检查命中两侧字符是否为字母数字/下划线实现，
    /// 对中文按连续汉字做自然分词边界（两侧不粘连其它汉字/数字/字母）。
    private static func findRanges(
        needle: String, in haystack: String, original: String,
        caseSensitive: Bool, wholeWords: Bool
    ) -> [Range<String.Index>] {
        func isWord(_ character: Character) -> Bool {
            // 对拉丁字母/数字/下划线做整词边界；CJK 等表意文字之间无空格，不视为词内粘连。
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "_"
        }
        func accepted(_ range: Range<String.Index>) -> Bool {
            guard wholeWords else { return true }
            let before: Character? = range.lowerBound > original.startIndex ? original[original.index(before: range.lowerBound)] : nil
            let after: Character? = range.upperBound < original.endIndex ? original[range.upperBound] : nil
            let leftBlocked = before.map(isWord) == true && needle.first.map(isWord) == true
            let rightBlocked = after.map(isWord) == true && needle.last.map(isWord) == true
            return !leftBlocked && !rightBlocked
        }

        // 大小写不敏感且折叠后字符数未变化时按字符偏移逐字比较/查找，过滤后再映射回原文。
        if !caseSensitive, haystack.count == original.count {
            var ranges: [Range<String.Index>] = []
            var searchStart = haystack.startIndex
            while searchStart < haystack.endIndex,
                  let found = haystack.range(of: needle, options: [.literal], range: searchStart..<haystack.endIndex) {
                let startOffset = haystack.distance(from: haystack.startIndex, to: found.lowerBound)
                let endOffset = haystack.distance(from: haystack.startIndex, to: found.upperBound)
                let originalStart = original.index(original.startIndex, offsetBy: startOffset)
                let originalEnd = original.index(original.startIndex, offsetBy: endOffset)
                if accepted(originalStart..<originalEnd) {
                    ranges.append(originalStart..<originalEnd)
                }
                searchStart = found.upperBound
            }
            return ranges
        }
        if caseSensitive {
            var ranges: [Range<String.Index>] = []
            var searchStart = original.startIndex
            while searchStart < original.endIndex,
                  let found = original.range(of: needle, options: [.literal], range: searchStart..<original.endIndex) {
                if accepted(found) { ranges.append(found) }
                searchStart = found.upperBound
            }
            return ranges
        }
        // 兜底：大小写折叠改变字符数（如 ß → ss）时用正则直接作用于原文。
        let escaped = NSRegularExpression.escapedPattern(for: needle)
        let pattern = wholeWords ? "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])" : escaped
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = original as NSString
        return regex.matches(in: original, options: [], range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard match.range.location != NSNotFound else { return nil }
            return Range(match.range, in: original)
        }
    }

    /// 大小写折叠后同字符数时按字符偏移映射；不同则返回 nil 交由正则回退。
    private static func mapRange(_ range: Range<String.Index>, from folded: String, to original: String, caseSensitive: Bool) -> Range<String.Index>? {
        if caseSensitive { return range }
        let offset = folded.distance(from: folded.startIndex, to: range.lowerBound)
        let length = folded.distance(from: range.lowerBound, to: range.upperBound)
        guard original.count == folded.count else { return nil }
        let start = original.index(original.startIndex, offsetBy: offset)
        let end = original.index(start, offsetBy: length)
        return start..<end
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
              match.rangeLocation + match.rangeLength <= ns.length else { return nil }
        return page.selection(for: NSRange(location: match.rangeLocation, length: match.rangeLength))
    }
}
