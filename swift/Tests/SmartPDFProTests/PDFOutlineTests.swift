import AppKit
import Foundation
import PDFKit
import SwiftUI
import Testing
@testable import SmartPDFPro

@Suite("PDF 书签大纲")
struct PDFOutlineTests {
    /// 构造一个 5 页、含层级大纲的 PDF：第一章(p0) → 1.1(p1)/1.2(p2)；第二章(p3)；附录(p4)。
    private func makeOutlinedPDF() throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for index in 0..<5 {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
            _ = index
        }
        ctx.closePDF()
        let document = try #require(PDFDocument(data: data as Data))
        let root = PDFOutline()
        let chapter1 = PDFOutline()
        chapter1.label = "第一章 概述"
        chapter1.destination = PDFDestination(page: try #require(document.page(at: 0)), at: CGPoint(x: 0, y: 400))
        let sub1 = PDFOutline()
        sub1.label = "1.1 背景"
        sub1.destination = PDFDestination(page: try #require(document.page(at: 1)), at: .zero)
        let sub2 = PDFOutline()
        sub2.label = "1.2 目标"
        sub2.destination = PDFDestination(page: try #require(document.page(at: 2)), at: .zero)
        chapter1.insertChild(sub1, at: 0)
        chapter1.insertChild(sub2, at: 1)
        let chapter2 = PDFOutline()
        chapter2.label = "第二章 方法"
        chapter2.destination = PDFDestination(page: try #require(document.page(at: 3)), at: .zero)
        let appendix = PDFOutline()
        appendix.label = "附录 A"
        appendix.destination = PDFDestination(page: try #require(document.page(at: 4)), at: .zero)
        root.insertChild(chapter1, at: 0)
        root.insertChild(chapter2, at: 1)
        root.insertChild(appendix, at: 2)
        document.outlineRoot = root
        return try #require(document.dataRepresentation())
    }

    @Test func buildsHierarchyTitlesAndPageTargetsFromRealPDF() throws {
        let data = try makeOutlinedPDF()
        let document = try #require(PDFDocument(data: data))
        let bookmarks = PDFOutlineBuilder.build(from: document)
        #expect(bookmarks.count == 3)
        #expect(bookmarks[0].title == "第一章 概述" && bookmarks[0].pageIndex == 0)
        #expect(bookmarks[0].children.map(\.title) == ["1.1 背景", "1.2 目标"])
        #expect(bookmarks[0].children.map(\.pageIndex) == [1, 2])
        #expect(bookmarks[1].title == "第二章 方法" && bookmarks[1].pageIndex == 3)
        #expect(bookmarks[2].title == "附录 A" && bookmarks[2].pageIndex == 4)
        #expect(PDFOutlineBuilder.flatten(bookmarks).count == 5)
        // 无大纲的 PDF 返回空。
        let plain = try #require(PDFDocument(data: try makeOutlinedPDF()))
        plain.outlineRoot = PDFOutline()
        #expect(PDFOutlineBuilder.build(from: plain).isEmpty)
    }

    @Test func activeBookmarkAndAdjacentNavigation() throws {
        let bookmarks = PDFOutlineBuilder.build(from: try #require(PDFDocument(data: makeOutlinedPDF())))
        // 精确目标页：第 1 页→第一章；第 2 页→1.1 背景；第 3 页→1.2 目标；第 4 页→第二章；第 5 页→附录 A。
        #expect(PDFOutlineBuilder.activeBookmark(in: bookmarks, currentPage: 1)?.title == "1.1 背景")
        #expect(PDFOutlineBuilder.activeBookmark(in: bookmarks, currentPage: 2)?.title == "1.2 目标")
        #expect(PDFOutlineBuilder.activeBookmark(in: bookmarks, currentPage: 0)?.title == "第一章 概述")
        #expect(PDFOutlineBuilder.activeBookmark(in: bookmarks, currentPage: 3)?.title == "第二章 方法")
        #expect(PDFOutlineBuilder.activeBookmark(in: bookmarks, currentPage: 4)?.title == "附录 A")
        // 相邻跳转按显示顺序的页目标递增。
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 0, direction: 1)?.title == "1.1 背景")
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 1, direction: 1)?.title == "1.2 目标")
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 2, direction: 1)?.title == "第二章 方法")
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 3, direction: 1)?.title == "附录 A")
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 4, direction: 1) == nil)
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 1, direction: -1)?.title == "第一章 概述")
        #expect(PDFOutlineBuilder.adjacent(in: bookmarks, currentPage: 0, direction: -1) == nil)
    }

    @Test func veryDeepOutlineStopsBeforeRecursionExhaustion() {
        let document = PDFDocument()
        let root = PDFOutline()
        var item = root
        for index in 0..<180 {
            let child = PDFOutline()
            child.label = String(index)
            item.insertChild(child, at: 0)
            item = child
        }
        document.outlineRoot = root
        let visible = PDFOutlineBuilder.flatten(PDFOutlineBuilder.build(from: document))
        #expect(visible.count == 128)
        #expect(visible.last?.depth == 127)
    }

    @Test func activeBookmarkUsesExplicitDepthNotIDLength() throws {
        let bookmarks = PDFOutlineBuilder.build(from: try #require(PDFDocument(data: makeOutlinedPDF())))
        #expect(bookmarks.map(\.depth) == [0, 0, 0])
        #expect(bookmarks[0].children.map(\.depth) == [1, 1])

        let deep = PDFBookmark(id: "0.2.0.0", title: "深层章节", pageIndex: 3, depth: 3, children: [])
        let shallowWithLongID = PDFBookmark(id: "0.100.10", title: "浅层长编号", pageIndex: 3, depth: 2, children: [])
        var roots = (0...100).map { index in
            PDFBookmark(id: "0.\(index)", title: "项 \(index)", pageIndex: 0, depth: 0, children: [])
        }
        roots[2] = PDFBookmark(id: "0.2", title: "容器", pageIndex: 0, depth: 0, children: [
            PDFBookmark(id: "0.2.0", title: "中层", pageIndex: 0, depth: 1, children: [deep])
        ])
        roots[100] = PDFBookmark(id: "0.100", title: "容器 100", pageIndex: 0, depth: 0, children: [shallowWithLongID])
        #expect(PDFOutlineBuilder.activeBookmark(in: roots, currentPage: 3)?.title == "深层章节",
                "同页多个书签必须按显式深度而非 ID 字符数选最深项")
    }

    @Test @MainActor func outlineViewDropsStaleWrappersWhenOutlineChanges() async throws {
        _ = NSApplication.shared
        let document = try #require(PDFDocument(data: makeOutlinedPDF()))
        let sourceData = try #require(document.dataRepresentation())
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/stale-outline.pdf"), kind: .pdf,
                              pdfDocument: document, sourceData: sourceData)
        func tree(titlePrefix: String, firstPage: Int) -> [PDFBookmark] {
            [PDFBookmark(id: "0.1", title: "\(titlePrefix)第一章", pageIndex: firstPage, depth: 0, children: [
                PDFBookmark(id: "0.1.1", title: "\(titlePrefix)小节", pageIndex: firstPage + 1, depth: 1, children: [])
            ])]
        }
        tab.bookmarks = tree(titlePrefix: "旧", firstPage: 0)
        let host = NSHostingView(rootView: BookmarkOutlineView(tab: tab))
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 360, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.order(.below, relativeTo: 0)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func outline(in view: NSView) -> NSOutlineView? {
            if let match = view as? NSOutlineView { return match }
            return view.subviews.lazy.compactMap { outline(in: $0) }.first
        }
        let table = try #require(outline(in: host))
        func titles() -> [String] {
            (0..<table.numberOfRows).compactMap {
                (table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? NSTableCellView)?.textField?.stringValue
            }
        }
        #expect(titles() == ["旧第一章（第 1 页）", "旧小节（第 2 页）"])
        tab.bookmarks = tree(titlePrefix: "新", firstPage: 3)
        let deadline = ContinuousClock.now + .seconds(5)
        while titles() != ["新第一章（第 4 页）", "新小节（第 5 页）"] && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(titles() == ["新第一章（第 4 页）", "新小节（第 5 页）"],
                "路径 ID 不变但标题与页面重排时必须清掉旧 wrapper：\(titles())")
        #expect(table.selectedRow == -1, "当前页在首个书签之前时不能保留旧高亮")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        #expect(tab.currentPageIndex == 3, "点击刷新后的书签应跳转到新目的地")
    }

    @Test func extractKeepsOutlinesAndRemapsTargetsToExtractedPages() throws {
        let extracted = try PageEditService.extractData(from: makeOutlinedPDF(), pages: [0, 1])
        let document = try #require(PDFDocument(data: extracted))
        #expect(document.pageCount == 2)
        let bookmarks = PDFOutlineBuilder.build(from: document)
        #expect(bookmarks.map(\.title) == ["第一章 概述", "第二章 方法", "附录 A"])
        #expect(bookmarks[0].pageIndex == 0)
        #expect(bookmarks[0].children.map(\.title) == ["1.1 背景", "1.2 目标"])
        #expect(bookmarks[0].children.map(\.pageIndex) == [1, nil])
        // 指向未提取页的目标不应越界，仍保留的命名/大纲项目标均落在 0..<2。
        #expect(bookmarks.dropFirst().allSatisfy { $0.pageIndex == nil || ($0.pageIndex ?? 0) < 2 })
    }

    @Test @MainActor func documentTabJumpsAndRebuildsBookmarksIncludingAfterRawEdit() throws {
        let data = try makeOutlinedPDF()
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/outlined.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        #expect(tab.bookmarks.count == 3)
        let sub = try #require(PDFOutlineBuilder.flatten(tab.bookmarks).first { $0.title == "1.2 目标" })
        tab.jumpToBookmark(sub)
        #expect(tab.currentPageIndex == 2)
        #expect(tab.activeBookmarkID == sub.id)
        tab.moveBookmark(by: 1)
        #expect(tab.currentPageIndex == 3)
        tab.moveBookmark(by: -1)
        #expect(tab.currentPageIndex == 2)

        // 原始对象级删除第 2 页后，大纲重建：指向被删页的书签不再指向旧索引，后续目标前移。
        let edited = tab.mutateRaw { _ in try PageEditService.deleteRaw(data, pages: [2]) }
        #expect(edited)
        #expect(tab.pageCount == 4)
        let after = PDFOutlineBuilder.flatten(tab.bookmarks)
        #expect(after.count == 5)
        // 删除第 2 页（索引 2）后第二章由索引 3 前移至 2；PDFKit 对失效目标的处理可能为移除或保留，均不得越界。
        #expect(after.allSatisfy { bookmark in bookmark.pageIndex.map { $0 >= 0 && $0 < 4 } ?? true })
        #expect(after.first { $0.title == "第二章 方法" }?.pageIndex == 2)
        tab.undo()
        #expect(tab.pageCount == 5)
        #expect(tab.bookmarks.first?.children.count == 2)
    }
}
