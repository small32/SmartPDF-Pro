import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("PDF 全文搜索")
struct PDFSearchTests {
    /// 生成可抽取文字的 PDF：第 1 页 3 次 Swift（大小写混合、含 swiftcoder 干扰词）；
    /// 第 2 页 1 次 Swift；第 3 页无匹配；第 4 页 1 次「框架设计」。
    private func makeTextPDF() throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        let pages = [
            "Swift is a language. A swift bird flies. SWIFT code. swiftcoder is not a match.",
            "Second page mentions Swift once for navigation testing.",
            "This page has no relevant term.",
            "中文框架设计基线与框架设计模式案例。"
        ]
        for text in pages {
            ctx.beginPDFPage(nil)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            let attributed = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 14),
                .paragraphStyle: style
            ])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let path = CGPath(rect: CGRect(x: 40, y: 600, width: 500, height: 180), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            CTFrameDraw(frame, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    @Test func caseInsensitiveSearchAcrossPagesWithSnippets() throws {
        let document = try #require(PDFDocument(data: makeTextPDF()))
        let results = try PDFSearchService.search(in: document, query: "swift")
        // 第 1 页匹配 Swift / swift / SWIFT 三次；swiftcoder 不算独立命中但作为子串包含在结果中；
        // 第 2 页 1 次，共 4 次。
        #expect(results.count == 5, "结果=\(results.map { "\($0.pageLabel):\($0.snippet)" })")
        #expect(results.map(\.pageIndex) == [0, 0, 0, 0, 1])
        #expect(results[0].snippet.contains("Swift is a language"))
        #expect(results[1].snippet.contains("swift bird"))
        #expect(results[2].snippet.contains("SWIFT code"))
        #expect(results[4].snippet.contains("Second page"))
        // 选择范围指向原文中的真实命中。
        let selection = try #require(PDFSearchService.selection(for: results[0], in: document))
        #expect(selection.string == "Swift")
        let pageText = try #require(document.page(at: 0)?.string) as NSString
        #expect(pageText.substring(with: NSRange(location: results[1].rangeLocation, length: results[1].rangeLength)) == "swift")
        #expect(pageText.substring(with: NSRange(location: results[2].rangeLocation, length: results[2].rangeLength)) == "SWIFT")
    }

    @Test func caseSensitiveAndWholeWordFilters() throws {
        let document = try #require(PDFDocument(data: makeTextPDF()))
        let sensitive = try PDFSearchService.search(in: document, query: "swift", options: PDFSearchOptions(caseSensitive: true, wholeWords: false))
        // 敏感大小写子串 "swift" 出现在第 1 页的 "Swift"(偏移 1) 与 "swift"(偏移 23) 中；
        // 后续不检查大小写的 SWIFT 单列存在。共 2 次。
        #expect(sensitive.map(\.pageIndex) == [0, 0], "区分大小写结果=\(sensitive.map { "\($0.pageIndex)/\($0.rangeLocation)" })")
        #expect(sensitive.count == 2)
        let upper = try PDFSearchService.search(in: document, query: "SWIFT", options: PDFSearchOptions(caseSensitive: true, wholeWords: false))
        #expect(upper.count == 1 && upper[0].pageIndex == 0)
        let mixed = try PDFSearchService.search(in: document, query: "Swift", options: PDFSearchOptions(caseSensitive: true, wholeWords: false))
        #expect(mixed.count == 2 && mixed.allSatisfy { $0.pageIndex == 0 || $0.pageIndex == 1 })
        let wholeWords = try PDFSearchService.search(in: document, query: "swift", options: PDFSearchOptions(caseSensitive: false, wholeWords: true))
        // 整词模式：swiftcoder 不命中，且不受“c”字母影响。
        let pageText = try #require(document.page(at: 0)?.string) as NSString
        let matchedStrings = wholeWords.filter { $0.pageIndex == 0 }.map { pageText.substring(with: NSRange(location: $0.rangeLocation, length: $0.rangeLength)) }
        #expect(wholeWords.count == 4, "整词命中=\(matchedStrings) all=\(wholeWords.map(\.pageIndex))")
        #expect(matchedStrings == ["Swift", "swift", "SWIFT"])
        #expect(wholeWords.filter { $0.pageIndex == 1 }.count == 1)
        #expect(!matchedStrings.contains("swiftc"))
    }

    @Test func chineseQueryAndEmptyQueryError() throws {
        let document = try #require(PDFDocument(data: makeTextPDF()))
        let results = try PDFSearchService.search(in: document, query: "框架设计")
        #expect(results.count == 2, "中文查询结果=\(results.map(\.pageIndex))")
        #expect(results.allSatisfy { $0.pageIndex == 3 })
        #expect(results[0].snippet.contains("框架设计"))
        let whole = try PDFSearchService.search(in: document, query: "框架设计", options: PDFSearchOptions(caseSensitive: false, wholeWords: true))
        #expect(whole.count == 2)
        #expect(throws: PDFSearchError.self) { try PDFSearchService.search(in: document, query: "   ") }
        #expect(try PDFSearchService.search(in: document, query: "不存在的词xyz").isEmpty)
    }

    @Test func longIndentedSnippetKeepsMatchVisible() throws {
        let line = String(repeating: " ", count: 40)
            + String(repeating: "a", count: 60) + "TARGET" + String(repeating: "b", count: 134) + "\n"
        let text = "首页\n" + line + "末行\n"
        let nsRange = (text as NSString).range(of: "TARGET")
        let match = try #require(Range(nsRange, in: text))
        let snippet = PDFSearchService.snippet(in: text, range: match, maxLength: 80)
        #expect(snippet.contains("TARGET"), "长缩进行摘要不得因行首空白偏移而漏掉命中词：\(snippet)")
        #expect(snippet.hasPrefix("…") && snippet.hasSuffix("…"))
        let short = "    缩进命中\n"
        let shortRange = try #require(Range((short as NSString).range(of: "命中"), in: short))
        #expect(PDFSearchService.snippet(in: short, range: shortRange) == "缩进命中")
    }

    @Test func maxResultsCapsOutput() throws {
        let document = try #require(PDFDocument(data: makeTextPDF()))
        let results = try PDFSearchService.search(in: document, query: "swift", options: PDFSearchOptions(caseSensitive: false, wholeWords: false, maxResults: 2))
        #expect(results.count == 2)
        #expect(results.map(\.id) == [0, 1])
    }

    @Test @MainActor func documentTabSearchNavigationAndInvalidationAfterEdit() throws {
        let data = try makeTextPDF()
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/search.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        tab.searchQuery = "swift"
        #expect(tab.performSearch())
        #expect(tab.searchResults.count == 5)
        #expect(tab.currentPageIndex == 0)
        #expect(tab.searchSelection?.string == "Swift")
        #expect(tab.searchError == nil)
        tab.moveSearchResult(by: 1)
        #expect(tab.searchResultIndex == 1 && tab.searchSelection?.string == "swift")
        tab.moveSearchResult(by: 3)
        #expect(tab.searchResultIndex == 4 && tab.currentPageIndex == 1)
        // 下一项越界回到第一项（循环）；上一项从第一个回到最后一个。
        tab.moveSearchResult(by: 1)
        #expect(tab.searchResultIndex == 0 && tab.currentPageIndex == 0)
        tab.moveSearchResult(by: -1)
        #expect(tab.searchResultIndex == 4)
        // 无结果：错误提示、不跳页。
        tab.searchQuery = "没有这个词"
        #expect(tab.searchResults.isEmpty && tab.searchSelection == nil && tab.searchResultIndex == 0)
        #expect(!tab.performSearch())
        #expect(tab.searchResults.isEmpty && tab.searchError == "未找到匹配项" && tab.searchSelection == nil)
        // 有结果后编辑文档：旧命中与选择必须失效。
        tab.searchQuery = "框架设计"
        #expect(tab.performSearch())
        #expect(!tab.searchResults.isEmpty)
        #expect(tab.mutateRaw { _ in try PageEditService.rotateRaw(data, pages: [0]) })
        #expect(tab.searchResults.isEmpty && tab.searchSelection == nil)
        #expect(tab.searchError == nil)
    }
}
