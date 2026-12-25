import Foundation

struct FB2Section {
    let title: String?
    let subtitle: String?
    let blocks: [FB2Block]
    let children: [FB2Section]
}

enum FB2Block {
    case paragraph([FB2Inline])
    case emptyLine
    case image(binaryId: String?)
    case epigraph(blocks: [FB2Block], author: String?)
    case poem(title: String?, stanzas: [[String]])
    case table(rows: [[String]])
    case citation(blocks: [FB2Block])
    case date(String?)
}

indirect enum FB2Inline {
    case text(String)
    case span(tag: String, cssClass: String?, children: [FB2Inline])
}

struct FB2Binary {
    let id: String
    let contentType: String?
    let data: Data
}

struct FB2Book {
    let title: String
    let authors: [String]
    let language: String?
    let sections: [FB2Section]
    let binaries: [String: FB2Binary]

    func exportHTML() -> String {
        FB2HTMLRenderer().render(book: self)
    }

    /// 导出带章节锚点的 HTML，并返回与锚点一一对应的分层目录。
    func exportHTMLWithTOC() -> (html: String, toc: [EPUBTOCEntry]) {
        var links: [BookTOCBuilder.Link] = []
        var idsByPath: [String: String] = [:]
        var counter = 0
        func walk(_ sections: [FB2Section], path: [Int]) {
            for (index, section) in sections.enumerated() {
                let currentPath = path + [index]
                let key = currentPath.map(String.init).joined(separator: ".")
                var anchor: String?
                if let title = section.title, !title.isEmpty {
                    counter += 1
                    let id = "fb2-sec-\(counter)"
                    idsByPath[key] = id
                    links.append(BookTOCBuilder.Link(id: "fb2-\(key)", title: title,
                                                     chapterIndex: 0, fragment: id, depth: path.count))
                    anchor = id
                }
                if let subtitle = section.subtitle, !subtitle.isEmpty {
                    counter += 1
                    let id = "fb2-sec-\(counter)"
                    idsByPath[key + "-sub"] = id
                    links.append(BookTOCBuilder.Link(id: "fb2-\(key)-sub", title: subtitle,
                                                     chapterIndex: 0, fragment: id,
                                                     depth: path.count + (anchor == nil ? 0 : 1)))
                }
                walk(section.children, path: currentPath)
            }
        }
        walk(sections, path: [])
        let renderer = FB2HTMLRenderer()
        renderer.sectionIDResolver = { idsByPath[$0.map(String.init).joined(separator: ".")] }
        renderer.subtitleIDResolver = { idsByPath[$0.map(String.init).joined(separator: ".") + "-sub"] }
        let html = renderer.render(book: self)
        let toc = BookTOCBuilder.build(links)
        return (html, toc.isEmpty ? [EPUBTOCEntry(id: "fb2-body", title: title,
                                                  chapterIndex: 0, fragment: nil, children: [])] : toc)
    }

    func exportHTML(to url: URL) throws {
        try exportHTML().data(using: .utf8)?.write(to: url, options: .atomic)
    }

    func plainText() -> String {
        func inlineText(_ items: [FB2Inline]) -> String {
            items.map { item -> String in
                switch item {
                case .text(let text): return text
                case .span(_, _, let children): return inlineText(children)
                }
            }.joined()
        }
        func blocksText(_ blocks: [FB2Block]) -> String {
            blocks.map(blockText).joined(separator: "\n")
        }
        func blockText(_ block: FB2Block) -> String {
            switch block {
            case .paragraph(let items): return inlineText(items)
            case .emptyLine: return ""
            case .image: return ""
            case .epigraph(let blocks, let author):
                return blocksText(blocks) + (author.map { "\n" + $0 } ?? "")
            case .poem(let title, let stanzas):
                return (([title] as [String?]) + stanzas.map { $0.joined(separator: "\n") })
                    .compactMap { $0 }
                    .joined(separator: "\n")
            case .table(let rows):
                return rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
            case .citation(let blocks):
                return blocksText(blocks)
            case .date(let value): return value ?? ""
            }
        }
        func sectionText(_ section: FB2Section) -> String {
            var parts: [String] = []
            if let title = section.title, !title.isEmpty { parts.append(title) }
            if let subtitle = section.subtitle, !subtitle.isEmpty { parts.append(subtitle) }
            parts.append(contentsOf: section.blocks.map(blockText))
            parts.append(contentsOf: section.children.map(sectionText))
            return parts.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let body = sections.map(sectionText).filter { !$0.isEmpty }.joined(separator: "\n")
        return ([title] + authors + [body]).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

enum FB2ParserError: LocalizedError {
    case invalidXML
    case notFB2

    var errorDescription: String? {
        switch self {
        case .invalidXML:
            return "FB2 文件不是合法的 XML，可能已损坏。"
        case .notFB2:
            return "文件根元素不是 FictionBook，无法按 FB2 解析。"
        }
    }
}

enum FB2Parser {
    static func parse(data: Data) throws -> FB2Book {
        let parser = XMLParser(data: data)
        let builder = FB2XMLBuilder()
        parser.delegate = builder
        guard parser.parse() else {
            throw FB2ParserError.invalidXML
        }
        guard !builder.rootRejected else {
            throw FB2ParserError.notFB2
        }
        return builder.makeBook()
    }
}

func fb2InlineItemsText(_ items: [FB2Inline]) -> String {
    items.map { item -> String in
        switch item {
        case .text(let text): return text
        case .span(_, _, let children): return fb2InlineItemsText(children)
        }
    }.joined()
}

private final class FB2XMLBuilder: NSObject, XMLParserDelegate {
    private final class Frame {
        enum Kind {
            case root, titleInfo, author, section, epigraph, citation, poem, stanza, table, row, cell
            case paragraph, titleHolder, subtitleHolder, date, textAuthor
        }

        let kind: Kind
        var items: [FB2Inline] = []
        var completedBlocks: [FB2Block] = []

        init(kind: Kind) {
            self.kind = kind
        }
        var sectionChildren: [FB2Section] = []
        var titleText: String?
        var subtitleText: String?
        var authorText: String?
        var firstName = ""
        var middleName = ""
        var lastName = ""
        var lines: [String] = []
        var stanzas: [[String]] = []
        var rows: [[String]] = []
        var cells: [String] = []
        var dateText: String?
        var isBody = false

        var acceptsInline: Bool {
            switch kind {
            case .paragraph, .titleHolder, .subtitleHolder, .cell, .textAuthor: return true
            default: return false
            }
        }

        func appendText(_ text: String) {
            if let last = items.last, case .text(let existing) = last {
                items[items.count - 1] = .text(existing + text)
            } else {
                items.append(.text(text))
            }
        }

        func appendInlineItem(_ item: FB2Inline) {
            items.append(item)
        }
    }

    private final class InlineFrame {
        enum Role {
            case styled(tag: String, cssClass: String?)
            case link(href: String?)
            case verseLine
            case transparent
        }

        let role: Role
        var items: [FB2Inline] = []

        init(role: Role) {
            self.role = role
        }

        func appendText(_ text: String) {
            if let last = items.last, case .text(let existing) = last {
                items[items.count - 1] = .text(existing + text)
            } else {
                items.append(.text(text))
            }
        }
    }

    private enum AuthorField { case first, middle, last }

    private static let inlineTagMap: [String: String] = [
        "emphasis": "em",
        "strong": "strong",
        "style": "span",
        "sub": "sub",
        "sup": "sup",
        "strikethrough": "s",
        "code": "code",
        "cite": "cite",
        "b": "b",
        "i": "i",
        "u": "u",
        "big": "big",
        "small": "small"
    ]

    private(set) var rootRejected = false
    private var bookTitle = ""
    private var language: String?
    private var authors: [String] = []
    private var binaries: [String: FB2Binary] = [:]
    private var bodySections: [FB2Section] = []

    private var frameStack: [Frame] = []
    private var inlineStack: [InlineFrame] = []

    private var bookTitleCapture = false
    private var languageCapture = false
    private var authorField: (frame: Frame, which: AuthorField)?
    private var binaryCapture: (id: String, contentType: String?, buffer: String)?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        if frameStack.isEmpty {
            if name == "FictionBook" {
                frameStack.append(Frame(kind: .root))
            } else {
                rootRejected = true
            }
            return
        }
        switch name {
        case "title-info", "description":
            frameStack.append(Frame(kind: .titleInfo))
        case "author":
            if let parent = frameStack.last, parent.kind == .titleInfo {
                frameStack.append(Frame(kind: .author))
            }
        case "first-name":
            setAuthorField(.first)
        case "middle-name":
            setAuthorField(.middle)
        case "last-name":
            setAuthorField(.last)
        case "book-title":
            bookTitleCapture = true
        case "lang":
            languageCapture = true
        case "body":
            let frame = Frame(kind: .section)
            frame.isBody = true
            frameStack.append(frame)
        case "section":
            frameStack.append(Frame(kind: .section))
        case "title":
            frameStack.append(Frame(kind: .titleHolder))
        case "subtitle":
            frameStack.append(Frame(kind: .subtitleHolder))
        case "p":
            frameStack.append(Frame(kind: .paragraph))
        case "empty-line":
            attachBlock(.emptyLine)
        case "image":
            var binaryId: String?
            if let raw = hrefAttribute(attributeDict), raw.hasPrefix("#") {
                binaryId = String(raw.dropFirst())
            }
            attachBlock(.image(binaryId: binaryId))
        case "binary":
            let id = attributeDict["content-id"] ?? attributeDict["id"] ?? ""
            binaryCapture = (id: id, contentType: attributeDict["content-type"], buffer: "")
        case "epigraph":
            frameStack.append(Frame(kind: .epigraph))
        case "text-author":
            frameStack.append(Frame(kind: .textAuthor))
        case "cite":
            frameStack.append(Frame(kind: .citation))
        case "poem":
            frameStack.append(Frame(kind: .poem))
        case "stanza":
            frameStack.append(Frame(kind: .stanza))
        case "v":
            inlineStack.append(InlineFrame(role: .verseLine))
        case "table":
            frameStack.append(Frame(kind: .table))
        case "tr":
            frameStack.append(Frame(kind: .row))
        case "td", "th":
            frameStack.append(Frame(kind: .cell))
        case "date":
            let frame = Frame(kind: .date)
            frame.dateText = attributeDict["value"]
            frameStack.append(frame)
        default:
            if let tag = Self.inlineTagMap[name] {
                let cssClass = name == "style" ? attributeDict["class"] : nil
                inlineStack.append(InlineFrame(role: .styled(tag: tag, cssClass: cssClass)))
            } else if name == "a" {
                inlineStack.append(InlineFrame(role: .link(href: hrefAttribute(attributeDict))))
            } else {
                inlineStack.append(InlineFrame(role: .transparent))
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if string.isEmpty { return }
        if binaryCapture != nil {
            binaryCapture?.buffer += string
            return
        }
        if let field = authorField {
            switch field.which {
            case .first: field.frame.firstName += string
            case .middle: field.frame.middleName += string
            case .last: field.frame.lastName += string
            }
            return
        }
        if bookTitleCapture {
            bookTitle += string
            return
        }
        if languageCapture {
            language = (language ?? "") + string
            return
        }
        if let inline = inlineStack.last {
            inline.appendText(string)
            return
        }
        if let frame = frameStack.last, frame.acceptsInline {
            frame.appendText(string)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        switch name {
        case "FictionBook":
            frameStack.removeAll()
        case "title-info", "description":
            popFrameIf(kind: .titleInfo)
        case "author":
            guard let frame = frameStack.last, frame.kind == .author else { break }
            popFrameIf(kind: .author)
            let joined = [frame.firstName, frame.lastName, frame.middleName]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !joined.isEmpty {
                authors.append(joined)
            }
            authorField = nil
        case "first-name", "middle-name", "last-name":
            authorField = nil
        case "book-title":
            bookTitleCapture = false
        case "lang":
            languageCapture = false
        case "binary":
            if let capture = binaryCapture, !capture.id.isEmpty,
               let data = Data(base64Encoded: capture.buffer.replacingOccurrences(of: "\\s", with: "", options: .regularExpression)) {
                binaries[capture.id] = FB2Binary(id: capture.id, contentType: capture.contentType, data: data)
            }
            binaryCapture = nil
        case "title", "subtitle":
            let holderKind: Frame.Kind = name == "title" ? .titleHolder : .subtitleHolder
            guard let frame = frameStack.last, frame.kind == holderKind else { break }
            popFrameIf(kind: holderKind)
            let text = fb2InlineItemsText(frame.items)
            let owner = nearestFrame(kinds: [.section, .poem])
            if name == "title" {
                owner?.titleText = text.isEmpty ? nil : text
            } else {
                owner?.subtitleText = text.isEmpty ? nil : text
            }
        case "p":
            guard let frame = frameStack.last, frame.kind == .paragraph else { break }
            popFrameIf(kind: .paragraph)
            // FB2 规范的章节/诗歌标题常写成 <title><p>…</p></title>，文本应归入标题而不是正文块。
            if let holder = frameStack.last, holder.kind == .titleHolder || holder.kind == .subtitleHolder {
                if !frame.items.isEmpty {
                    holder.appendInlineItem(.text(fb2InlineItemsText(frame.items)))
                }
                break
            }
            if !frame.items.isEmpty {
                attachBlock(.paragraph(frame.items))
            }
        case "body":
            guard let frame = frameStack.last, frame.kind == .section, frame.isBody else { break }
            popFrameIf(kind: .section)
            bodySections.append(contentsOf: frame.sectionChildren)
            if !frame.completedBlocks.isEmpty {
                bodySections.insert(
                    FB2Section(title: nil, subtitle: nil, blocks: frame.completedBlocks, children: []),
                    at: 0
                )
            }
        case "section":
            guard let frame = frameStack.last, frame.kind == .section else { break }
            popFrameIf(kind: .section)
            let section = FB2Section(
                title: frame.titleText,
                subtitle: frame.subtitleText,
                blocks: frame.completedBlocks,
                children: frame.sectionChildren
            )
            if frame.isBody {
                bodySections = section.children
                if !section.blocks.isEmpty {
                    bodySections.insert(
                        FB2Section(title: nil, subtitle: nil, blocks: section.blocks, children: []),
                        at: 0
                    )
                }
            } else {
                attachSection(section)
            }
        case "epigraph":
            guard let frame = frameStack.last, frame.kind == .epigraph else { break }
            popFrameIf(kind: .epigraph)
            attachBlock(.epigraph(blocks: frame.completedBlocks, author: frame.authorText))
        case "text-author":
            guard let frame = frameStack.last, frame.kind == .textAuthor else { break }
            popFrameIf(kind: .textAuthor)
            let text = fb2InlineItemsText(frame.items)
            nearestFrame(kinds: [.epigraph])?.authorText = text.isEmpty ? nil : text
        case "cite":
            guard let frame = frameStack.last, frame.kind == .citation else { break }
            popFrameIf(kind: .citation)
            attachBlock(.citation(blocks: frame.completedBlocks))
        case "poem":
            guard let frame = frameStack.last, frame.kind == .poem else { break }
            popFrameIf(kind: .poem)
            attachBlock(.poem(title: frame.titleText, stanzas: frame.stanzas))
        case "stanza":
            guard let frame = frameStack.last, frame.kind == .stanza else { break }
            popFrameIf(kind: .stanza)
            nearestFrame(kinds: [.poem])?.stanzas.append(frame.lines)
        case "v":
            guard let inline = inlineStack.last else { break }
            inlineStack.removeLast()
            let text = fb2InlineItemsText(inline.items)
            if let stanza = nearestFrame(kinds: [.stanza]) {
                stanza.lines.append(text)
            } else {
                appendInline(.span(tag: "span", cssClass: nil, children: inline.items))
            }
        case "table":
            guard let frame = frameStack.last, frame.kind == .table else { break }
            popFrameIf(kind: .table)
            attachBlock(.table(rows: frame.rows))
        case "tr":
            guard let frame = frameStack.last, frame.kind == .row else { break }
            popFrameIf(kind: .row)
            nearestFrame(kinds: [.table])?.rows.append(frame.cells)
        case "td", "th":
            guard let frame = frameStack.last, frame.kind == .cell else { break }
            popFrameIf(kind: .cell)
            let text = fb2InlineItemsText(frame.items).trimmingCharacters(in: .whitespacesAndNewlines)
            nearestFrame(kinds: [.row])?.cells.append(text)
        case "date":
            guard let frame = frameStack.last, frame.kind == .date else { break }
            popFrameIf(kind: .date)
            let text = frame.dateText?.trimmingCharacters(in: .whitespacesAndNewlines)
            attachBlock(.date(text.flatMap { $0.isEmpty ? nil : $0 }))
        default:
            guard let inline = inlineStack.last else { break }
            inlineStack.removeLast()
            switch inline.role {
            case .styled(let tag, let cssClass):
                appendInline(.span(tag: tag, cssClass: cssClass, children: inline.items))
            case .link(let href):
                appendInline(.span(tag: "a", cssClass: href, children: inline.items))
            case .verseLine:
                appendInline(.span(tag: "span", cssClass: nil, children: inline.items))
            case .transparent:
                appendInlineContents(inline.items)
            }
        }
    }

    private func setAuthorField(_ which: AuthorField) {
        guard let frame = frameStack.last, frame.kind == .author else { return }
        authorField = (frame, which)
    }

    private func hrefAttribute(_ attrs: [String: String]) -> String? {
        for (key, value) in attrs {
            if localName(key) == "href", !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func popFrameIf(kind: Frame.Kind) {
        if let last = frameStack.last, last.kind == kind {
            frameStack.removeLast()
        }
    }

    private func nearestFrame(kinds: [Frame.Kind]) -> Frame? {
        frameStack.last { kinds.contains($0.kind) }
    }

    private func attachBlock(_ block: FB2Block) {
        nearestFrame(kinds: [.section, .epigraph, .citation])?.completedBlocks.append(block)
    }

    private func attachSection(_ section: FB2Section) {
        if let owner = frameStack.last, owner.kind == .section {
            owner.sectionChildren.append(section)
        } else {
            bodySections.append(section)
        }
    }

    private func appendInline(_ item: FB2Inline) {
        if let inline = inlineStack.last {
            inline.items.append(item)
            return
        }
        if let frame = frameStack.last, frame.acceptsInline {
            frame.appendInlineItem(item)
        }
    }

    private func appendInlineContents(_ items: [FB2Inline]) {
        for item in items {
            appendInline(item)
        }
    }

    func makeBook() -> FB2Book {
        let title = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return FB2Book(
            title: title.isEmpty ? "未命名作品" : title,
            authors: authors,
            language: language?.trimmingCharacters(in: .whitespacesAndNewlines),
            sections: bodySections,
            binaries: binaries
        )
    }

    private func localName(_ name: String) -> String {
        name.components(separatedBy: ":").last ?? name
    }
}

private final class FB2HTMLRenderer {
    var sectionIDResolver: (([Int]) -> String?)?
    var subtitleIDResolver: (([Int]) -> String?)?
    private static let safeTags: Set<String> = [
        "em", "strong", "span", "sub", "sup", "s", "code", "cite", "b", "i", "u", "big", "small", "a"
    ]

    func render(book: FB2Book) -> String {
        currentBook = book
        var html = """
        <!DOCTYPE html>
        <html lang="\(escapeAttr(book.language ?? "zh"))">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <title>\(escapeHTML(book.title))</title>
        <style>
        body { font-family: "Songti SC", "STSong", serif; line-height: 1.7; margin: 0 auto; max-width: 44em; padding: 24px 16px 64px; color: #222; }
        h1 { text-align: center; font-size: 1.8em; }
        .fb2-authors { text-align: center; color: #666; margin-top: -8px; }
        h2, h3, h4, h5, h6 { margin-top: 1.6em; }
        p { margin: 0.8em 0; text-indent: 2em; }
        .fb2-empty-line { height: 1em; }
        .fb2-epigraph { margin: 1em 2em; padding-left: 1em; border-left: 3px solid #ccc; font-style: italic; }
        .fb2-epigraph p { text-indent: 0; }
        .fb2-text-author { text-align: right; font-style: normal; color: #666; }
        .fb2-poem { margin: 1em 2em; }
        .fb2-poem-title { font-weight: bold; }
        .fb2-stanza { margin: 0.8em 0; }
        .fb2-date { color: #666; }
        .fb2-citation { margin: 1em 2em; }
        table.fb2-table { border-collapse: collapse; margin: 1em 0; }
        table.fb2-table td, table.fb2-table th { border: 1px solid #999; padding: 4px 8px; }
        img { max-width: 100%; height: auto; }
        a { color: #06c; }
        </style>
        </head>
        <body>
        <header>
        <h1>\(escapeHTML(book.title))</h1>
        """
        if !book.authors.isEmpty {
            html += "<p class=\"fb2-authors\">\(escapeHTML(book.authors.joined(separator: "、")))}</p>\n"
        }
        html += "</header>\n"
        for (index, section) in book.sections.enumerated() {
            html += renderSection(section, depth: 1, path: [index])
        }
        html += """
        </body>
        </html>
        """
        return html
    }

    private func renderSection(_ section: FB2Section, depth: Int, path: [Int]) -> String {
        var html = "<section>\n"
        let level = min(depth + 1, 6)
        if let title = section.title, !title.isEmpty {
            let idAttr = sectionIDResolver?(path).map { " id=\"\(escapeAttr($0))\"" } ?? ""
            html += "<h\(level)\(idAttr)>\(escapeHTML(title))</h\(level)>\n"
        }
        if let subtitle = section.subtitle, !subtitle.isEmpty {
            let idAttr = subtitleIDResolver?(path).map { " id=\"\(escapeAttr($0))\"" } ?? ""
            html += "<h\(min(level + 1, 6))\(idAttr)>\(escapeHTML(subtitle))</h\(min(level + 1, 6))>\n"
        }
        for block in section.blocks {
            html += renderBlock(block)
        }
        for (index, child) in section.children.enumerated() {
            html += renderSection(child, depth: depth + 1, path: path + [index])
        }
        html += "</section>\n"
        return html
    }

    private func renderBlock(_ block: FB2Block) -> String {
        switch block {
        case .paragraph(let items):
            return "<p>\(renderInline(items))</p>\n"
        case .emptyLine:
            return "<div class=\"fb2-empty-line\"></div>\n"
        case .image(let binaryId):
            guard let id = binaryId, let data = imageData(for: id) else { return "" }
            return "<p><img src=\"\(escapeAttr(data))\"></p>\n"
        case .epigraph(let blocks, let author):
            var html = "<div class=\"fb2-epigraph\">\n"
            for block in blocks {
                html += renderBlock(block)
            }
            if let author = author, !author.isEmpty {
                html += "<div class=\"fb2-text-author\">\(escapeHTML(author))</div>\n"
            }
            html += "</div>\n"
            return html
        case .poem(let title, let stanzas):
            var html = "<div class=\"fb2-poem\">\n"
            if let title = title, !title.isEmpty {
                html += "<div class=\"fb2-poem-title\">\(escapeHTML(title))</div>\n"
            }
            for stanza in stanzas {
                html += "<div class=\"fb2-stanza\">\(stanza.map(escapeHTML).joined(separator: "<br>"))</div>\n"
            }
            html += "</div>\n"
            return html
        case .table(let rows):
            var html = "<table class=\"fb2-table\">\n"
            for row in rows {
                html += "<tr>" + row.map { "<td>\(escapeHTML($0))</td>" }.joined() + "</tr>\n"
            }
            html += "</table>\n"
            return html
        case .citation(let blocks):
            var html = "<div class=\"fb2-citation\">\n"
            for block in blocks {
                html += renderBlock(block)
            }
            html += "</div>\n"
            return html
        case .date(let value):
            guard let value = value, !value.isEmpty else { return "" }
            return "<p class=\"fb2-date\">\(escapeHTML(value))</p>\n"
        }
    }

    /// 仅允许白名单内的位图 MIME 进入 data URI。FB2 的 content-type 来自不可信 XML：
    /// 直接拼接会让引号逃逸 src 属性并注入标签/远程资源。未知或恶意声明则按魔数识别；
    /// 无法识别为受支持位图时跳过该图片。SVG 等可携带主动内容的类型不进入 data URI。
    private static let allowedImageMIME: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp",
        "image/tiff", "image/x-icon", "image/avif"
    ]

    private static func safeImageMIME(declared: String?, data: Data) -> String? {
        let raw = (declared ?? "").split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        let alias: String
        switch raw {
        case "image/jpg", "image/pjpeg": alias = "image/jpeg"
        case "image/x-png": alias = "image/png"
        default: alias = raw
        }
        if allowedImageMIME.contains(alias) { return alias }
        // 声明缺失、异常或不在白名单：用文件魔数安全推断。
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 8, bytes[0...7] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] { return "image/png" }
        if bytes.count >= 3, bytes[0...2] == [0xFF, 0xD8, 0xFF] { return "image/jpeg" }
        if bytes.count >= 6, Array(bytes[0...5]) == Array("GIF87a".utf8) || Array(bytes[0...5]) == Array("GIF89a".utf8) { return "image/gif" }
        if bytes.count >= 12, Array(bytes[0...3]) == Array("RIFF".utf8), Array(bytes[8...11]) == Array("WEBP".utf8) { return "image/webp" }
        if bytes.count >= 2, bytes[0...1] == [0x42, 0x4D] { return "image/bmp" }
        return nil
    }

    private func imageData(for id: String) -> String? {
        guard let binary = currentBook?.binaries[id], !binary.data.isEmpty,
              let mime = Self.safeImageMIME(declared: binary.contentType, data: binary.data) else { return nil }
        // mime 来自白名单，base64 只含安全字符；escapeAttr 作为属性上下文的纵深防御。
        return "data:\(mime);base64,\(binary.data.base64EncodedString())"
    }

    private var currentBook: FB2Book?

    private func renderInline(_ items: [FB2Inline]) -> String {
        items.map { item -> String in
            switch item {
            case .text(let text):
                return escapeHTML(text)
            case .span(let tag, let cssClass, let children):
                let safeTag = Self.safeTags.contains(tag) ? tag : "span"
                var attributes = ""
                if let cssClass = cssClass, !cssClass.isEmpty {
                    if safeTag == "a" {
                        attributes = " href=\"\(escapeAttr(sanitizeHref(cssClass)))\""
                    } else {
                        attributes = " class=\"\(escapeAttr(cssClass))\""
                    }
                }
                return "<\(safeTag)\(attributes)>\(renderInline(children))</\(safeTag)>"
            }
        }.joined()
    }

    private func sanitizeHref(_ href: String) -> String {
        let lowered = href.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") || lowered.hasPrefix("mailto:") {
            return href
        }
        return "#"
    }

    private func escapeHTML(_ input: String) -> String {
        var output = input
        output = output.replacingOccurrences(of: "&", with: "&amp;")
        output = output.replacingOccurrences(of: "<", with: "&lt;")
        output = output.replacingOccurrences(of: ">", with: "&gt;")
        return output
    }

    private func escapeAttr(_ input: String) -> String {
        escapeHTML(input)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}