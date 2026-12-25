import Foundation
import PDFKit

/// PDF 书签（大纲）节点：由 PDFDocument.outlineRoot 递归构建，保留层级、标题与目标页索引。
struct PDFBookmark: Identifiable, Hashable {
    let id: String
    let title: String
    /// 目标页在文档中的 0 基索引；动作型大纲项可能没有页面目标，此时为 nil（仍显示但不跳转）。
    let pageIndex: Int?
    /// 大纲树中的显式层级（根子项为 0），不受多位序号影响。
    let depth: Int
    let children: [PDFBookmark]

    var hasChildren: Bool { !children.isEmpty }
}

enum PDFOutlineBuilder {
    /// 递归展开 PDFKit 大纲。PDFKit 的 root 本身通常是空标题容器，只展开其子项。
    static func build(from document: PDFDocument) -> [PDFBookmark] {
        guard let root = document.outlineRoot else { return [] }
        return children(of: root, document: document, path: "0", depth: 0)
    }

    private static func children(of parent: PDFOutline, document: PDFDocument, path: String, depth: Int) -> [PDFBookmark] {
        guard depth < 128, parent.numberOfChildren > 0 else { return [] }
        var result: [PDFBookmark] = []
        for index in 0..<parent.numberOfChildren {
            guard let item = parent.child(at: index) else { continue }
            let id = "\(path).\(index)"
            let title = (item.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let destination = item.destination ?? (item.action as? PDFActionGoTo)?.destination
            let targetPage = destination?.page ?? (item.action as? PDFActionGoTo)?.destination.page
            // PDFDocument 没有 pageIndex(for:)（那是 PDFView 的 API）；按页对象身份查找索引。
            let pageIndex = targetPage.flatMap { page in
                (0..<document.pageCount).first { document.page(at: $0) === page }
            }
            let nested = children(of: item, document: document, path: id, depth: depth + 1)
            // 无标题且无子项的节点不可用；无标题但有子项的容器保留一个占位标题。
            let label = title.isEmpty ? (nested.isEmpty ? "未命名书签" : "分组") : title
            result.append(PDFBookmark(id: id, title: label, pageIndex: pageIndex, depth: depth, children: nested))
        }
        return result
    }

    static func flatten(_ bookmarks: [PDFBookmark]) -> [PDFBookmark] {
        var result: [PDFBookmark] = []
        for bookmark in bookmarks {
            result.append(bookmark)
            if bookmark.hasChildren {
                // 必须追加 children 的扁平结果（而非嵌套数组），才能深度优先展开所有后代。
                result.append(contentsOf: flatten(bookmark.children))
            }
        }
        return result
    }

    /// 当前页对应的书签：优先取目标页等于当前页且层级最深的项；若该页没有直接书签，
    /// 取目标页不晚于当前页的最近前项（当前章节），供侧栏高亮与上一节/下一节导航。
    static func activeBookmark(in bookmarks: [PDFBookmark], currentPage: Int) -> PDFBookmark? {
        let all = flatten(bookmarks).filter { $0.pageIndex != nil }
        let exact = all.filter { $0.pageIndex == currentPage }
        let candidates = exact.isEmpty ? all.filter { ($0.pageIndex ?? Int.max) <= currentPage } : exact
        return candidates.enumerated().max { lhs, rhs in
            let left = lhs.element
            let right = rhs.element
            if exact.isEmpty {
                let leftPage = left.pageIndex ?? -1
                let rightPage = right.pageIndex ?? -1
                if leftPage != rightPage { return leftPage < rightPage }
            }
            if left.depth != right.depth { return left.depth < right.depth }
            return lhs.offset < rhs.offset
        }?.element
    }

    /// 上一节/下一节：按扁平顺序中目标页单调递增的书签序列定位当前项。
    static func adjacent(in bookmarks: [PDFBookmark], currentPage: Int, direction: Int) -> PDFBookmark? {
        let ordered = flatten(bookmarks).filter { $0.pageIndex != nil }
        guard !ordered.isEmpty, direction != 0 else { return nil }
        if direction > 0, let next = ordered.first(where: { ($0.pageIndex ?? 0) > currentPage }) {
            return next
        }
        if direction < 0, let previous = ordered.last(where: { ($0.pageIndex ?? Int.max) < currentPage }) {
            return previous
        }
        return nil
    }
}
