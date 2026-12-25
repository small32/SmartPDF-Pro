import Foundation

struct EPUBChapter: Equatable {
    let id: String
    let title: String
    let href: String
    let fileURL: URL
    let isLinear: Bool
}

struct EPUBTOCEntry: Identifiable, Hashable {
    let id: String
    let title: String
    /// 对应 chapters 中的下标；同一章节可因锚点出现多个目录项。
    let chapterIndex: Int?
    let fragment: String?
    var children: [EPUBTOCEntry]
}

/// 把按文档顺序排列的扁平目录链接还原为层级树，EPUB/FB2/MOBI 共用同一套逻辑。
enum BookTOCBuilder {
    struct Link {
        let id: String
        let title: String
        let chapterIndex: Int?
        let fragment: String?
        let depth: Int
    }

    static func build(_ links: [Link]) -> [EPUBTOCEntry] {
        var roots: [EPUBTOCEntry] = []
        var stack: [(depth: Int, entry: EPUBTOCEntry)] = []
        for link in links {
            let entry = EPUBTOCEntry(id: link.id, title: link.title,
                                     chapterIndex: link.chapterIndex, fragment: link.fragment, children: [])
            let normalizedDepth = max(0, link.depth)
            while let last = stack.last, last.depth >= normalizedDepth { stack.removeLast() }
            let actualDepth = min(normalizedDepth, stack.count)
            if actualDepth == 0 {
                roots.append(entry)
                stack.append((0, entry))
            } else {
                let parentIndex = stack.count - 1
                var parent = stack[parentIndex].entry
                parent.children.append(entry)
                stack[parentIndex].entry = parent
                // 值语义逐层写回祖先，最后同步当前根。
                var updated = parent
                for level in stride(from: parentIndex - 1, through: 0, by: -1) {
                    var ancestor = stack[level].entry
                    if let childIndex = ancestor.children.lastIndex(where: { $0.id == updated.id }) {
                        ancestor.children[childIndex] = updated
                        stack[level].entry = ancestor
                        updated = ancestor
                    }
                }
                if !roots.isEmpty { roots[roots.count - 1] = updated }
                stack.append((actualDepth, entry))
            }
        }
        return roots
    }
}

struct EPUBBook {
    let rootURL: URL
    let bookTitle: String
    let language: String?
    let chapters: [EPUBChapter]
    let toc: [EPUBTOCEntry]
    let warnings: [String]

    var readingChapters: [EPUBChapter] {
        let linear = chapters.filter(\.isLinear)
        return linear.isEmpty ? chapters : linear
    }

    func index(of chapterID: String) -> Int? {
        chapters.firstIndex { $0.id == chapterID }
    }
}

enum EPUBParseError: LocalizedError {
    case missingContainer
    case invalidContainer
    case missingPackage(String)
    case invalidPackage
    case emptyPackage

    var errorDescription: String? {
        switch self {
        case .missingContainer:
            return "EPUB 包中找不到 META-INF/container.xml。"
        case .invalidContainer:
            return "container.xml 中没有有效的 rootfile 条目。"
        case .missingPackage(let path):
            return "EPUB 包中找不到出版物文件 \(path)。"
        case .invalidPackage:
            return "无法解析 EPUB 的 OPF 元数据文件。"
        case .emptyPackage:
            return "EPUB 的 spine 中没有任何可读章节。"
        }
    }
}

enum EPUBLibrary {
    static func load(rootURL: URL) throws -> EPUBBook {
        let root = rootURL.standardizedFileURL
        let container = root.appendingPathComponent("META-INF/container.xml")
        guard FileManager.default.fileExists(atPath: container.path),
              let containerParser = XMLParser(contentsOf: container) else {
            throw EPUBParseError.missingContainer
        }
        let containerDelegate = ContainerXMLParser()
        containerParser.delegate = containerDelegate
        guard containerParser.parse(), let opfPath = containerDelegate.rootFilePath, !opfPath.isEmpty else {
            throw EPUBParseError.invalidContainer
        }
        guard let resolvedOPF = resolvePath(opfPath, relativeTo: root, root: root) else {
            throw EPUBParseError.missingPackage(opfPath)
        }
        let opfDir = resolvedOPF.deletingLastPathComponent()

        guard FileManager.default.fileExists(atPath: resolvedOPF.path),
              let opfParser = XMLParser(contentsOf: resolvedOPF) else {
            throw EPUBParseError.missingPackage(opfPath)
        }
        let opfDelegate = OPFParser()
        opfParser.delegate = opfDelegate
        guard opfParser.parse() else {
            throw EPUBParseError.invalidPackage
        }
        let packageInfo = opfDelegate.packageInfo

        var warnings: [String] = []
        guard !packageInfo.spine.isEmpty else {
            throw EPUBParseError.emptyPackage
        }

        var tocTitles: [String: String] = [:]
        var tocSources: [(parser: TOCParser, base: URL)] = []
        for tocSourceID in packageInfo.navItemIDs + packageInfo.ncxItemIDs {
            guard let item = packageInfo.manifest.first(where: { $0.id == tocSourceID }),
                  let tocURL = resolvePath(item.href, relativeTo: opfDir, root: root),
                  let tocParser = XMLParser(contentsOf: tocURL) else { continue }
            let tocDelegate = TOCParser()
            tocParser.delegate = tocDelegate
            if tocParser.parse() {
                let base = tocURL.deletingLastPathComponent()
                tocSources.append((tocDelegate, base))
                for entry in tocDelegate.preferredEntries(relativeTo: base, root: root) {
                    if tocTitles[entry.key] == nil {
                        tocTitles[entry.key] = entry.value
                    }
                }
            }
        }

        var chapters: [EPUBChapter] = []
        for (index, ref) in packageInfo.spine.enumerated() {
            guard let item = packageInfo.manifest.first(where: { $0.id == ref.idref }) else {
                warnings.append("spine 第 \(index + 1) 项引用了 manifest 中不存在的 id“\(ref.idref)”，已跳过。")
                continue
            }
            guard let fileURL = resolvePath(item.href, relativeTo: opfDir, root: root) else {
                warnings.append("章节“\(item.href)”的路径无法解析或越出包目录，已跳过。")
                continue
            }
            let title = tocTitles[fileURL.path]
                ?? EPUBTitleScanner.firstHeadingText(in: fileURL)
                ?? fileURL.deletingPathExtension().lastPathComponent
            chapters.append(EPUBChapter(
                id: ref.idref.isEmpty ? "chapter-\(index)" : ref.idref,
                title: title,
                href: item.href,
                fileURL: fileURL,
                isLinear: ref.isLinear
            ))
        }
        guard !chapters.isEmpty else {
            throw EPUBParseError.emptyPackage
        }

        var toc: [EPUBTOCEntry] = []
        for source in tocSources {
            toc = buildTOC(links: source.parser.preferredLinks(relativeTo: source.base, root: root), chapters: chapters)
            if !toc.isEmpty { break }
        }
        if toc.isEmpty {
            toc = chapters.enumerated().map { index, chapter in
                EPUBTOCEntry(id: "chapter-\(index)", title: chapter.title,
                             chapterIndex: index, fragment: nil, children: [])
            }
        }

        let fallbackTitle = rootURL.deletingPathExtension().lastPathComponent
        return EPUBBook(
            rootURL: root,
            bookTitle: packageInfo.title.isEmpty ? fallbackTitle : packageInfo.title,
            language: packageInfo.language,
            chapters: chapters,
            toc: toc,
            warnings: warnings
        )
    }

    /// 把 TOC 链接按深度还原为层级树，并映射到 spine 章节与锚点。
    private static func buildTOC(links: [TOCParser.Link], chapters: [EPUBChapter]) -> [EPUBTOCEntry] {
        var indexByPath: [String: Int] = [:]
        for (index, chapter) in chapters.enumerated() {
            indexByPath[chapter.fileURL.standardizedFileURL.path] = index
        }
        let ordered = links.enumerated().compactMap { order, link -> BookTOCBuilder.Link? in
            guard let chapterIndex = indexByPath[link.path] else { return nil }
            let title = link.title.isEmpty ? chapters[chapterIndex].title : link.title
            return BookTOCBuilder.Link(id: "toc-\(order)-\(chapterIndex)-\(link.fragment ?? "")",
                                       title: title, chapterIndex: chapterIndex,
                                       fragment: link.fragment, depth: link.depth)
        }
        return BookTOCBuilder.build(ordered)
    }

    static func resolvePath(_ href: String, relativeTo baseDir: URL, root: URL) -> URL? {
        var path = href
        if let fragment = path.firstIndex(of: "#") { path = String(path[..<fragment]) }
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        guard !path.isEmpty else { return nil }
        let decoded = path.removingPercentEncoding ?? path
        guard !decoded.hasPrefix("/") else { return nil }
        let rootPath = lexicalPath(root.path, appending: [])
        guard let basePath = lexicalPath(baseDir.path, appending: decoded.split(separator: "/", omittingEmptySubsequences: true).map(String.init)),
              let normalizedRoot = rootPath,
              basePath == normalizedRoot || basePath.hasPrefix(normalizedRoot + "/") else {
            return nil
        }
        return URL(fileURLWithPath: basePath)
    }

    private static func lexicalPath(_ absoluteBase: String, appending pieces: [String]) -> String? {
        var stack = absoluteBase.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for piece in pieces {
            if piece == "." {
                continue
            }
            if piece == ".." {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            } else {
                stack.append(piece)
            }
        }
        return "/" + stack.joined(separator: "/")
    }
}

struct OPFPackage {
    var title = ""
    var language: String?
    var manifest: [OPFManifestItem] = []
    var spine: [OPFSpineItem] = []

    var navItemIDs: [String] {
        manifest.filter { $0.properties.contains("nav") }.map(\.id)
    }

    var ncxItemIDs: [String] {
        manifest.filter { item in
            item.mediaType?.lowercased() == "application/x-dtbncx+xml"
        }.map(\.id)
    }
}

struct OPFManifestItem {
    let id: String
    let href: String
    let mediaType: String?
    let properties: [String]
}

struct OPFSpineItem {
    let idref: String
    let isLinear: Bool
}

private final class ContainerXMLParser: NSObject, XMLParserDelegate {
    private(set) var rootFilePath: String?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if localName(elementName) == "rootfile", rootFilePath == nil, let path = attributeDict["full-path"] {
            rootFilePath = path
        }
    }

    private func localName(_ name: String) -> String {
        name.components(separatedBy: ":").last ?? name
    }
}

private final class OPFParser: NSObject, XMLParserDelegate {
    var packageInfo = OPFPackage()

    private var inMetadata = false
    private var captureElement = ""
    private var captureText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        switch name {
        case "metadata":
            inMetadata = true
        case "title", "language":
            if inMetadata {
                captureElement = name
                captureText = ""
            }
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                packageInfo.manifest.append(OPFManifestItem(
                    id: id,
                    href: href,
                    mediaType: attributeDict["media-type"],
                    properties: (attributeDict["properties"] ?? "")
                        .split(separator: " ")
                        .map(String.init)
                ))
            }
        case "itemref":
            let idref = attributeDict["idref"] ?? ""
            let linear = (attributeDict["linear"] ?? "yes").lowercased() != "no"
            packageInfo.spine.append(OPFSpineItem(idref: idref, isLinear: linear))
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !captureElement.isEmpty {
            captureText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        if name == "metadata" {
            inMetadata = false
        } else if !captureElement.isEmpty, name == captureElement {
            let text = captureText.trimmingCharacters(in: .whitespacesAndNewlines)
            if captureElement == "title" {
                if packageInfo.title.isEmpty { packageInfo.title = text }
            } else if captureElement == "language", packageInfo.language == nil, !text.isEmpty {
                packageInfo.language = text
            }
            captureElement = ""
            captureText = ""
        }
    }

    private func localName(_ name: String) -> String {
        name.components(separatedBy: ":").last ?? name
    }
}

private final class TOCParser: NSObject, XMLParserDelegate {
    struct Link {
        let path: String
        let fragment: String?
        let title: String
        let depth: Int
        let isToc: Bool
    }

    private struct NavPoint {
        let depth: Int
        var label: String?
        var inNavLabel = false
    }

    private var entries: [Link] = []
    private var navStack: [Bool] = []
    private var navIsToc = false
    private var navDepth = 0
    private var listDepth = 0
    private var navPointStack: [NavPoint] = []
    private var pendingHref: String?
    private var pendingTitle = ""
    private var pendingDepth = 0
    private var pendingIsToc = false
    private var capturingNavPointText = false
    private var navPointText = ""

    private func localName(_ name: String) -> String {
        // NCX 使用 navPoint/navLabel 等驼峰写法，统一小写后再匹配。
        (name.components(separatedBy: ":").last ?? name).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch localName(elementName) {
        case "nav":
            navStack.append(navIsToc)
            navDepth += 1
            let type = (attributeDict["epub:type"] ?? attributeDict["type"] ?? "").lowercased()
            navIsToc = type.contains("toc")
        case "ol", "ul":
            if navDepth > 0 { listDepth += 1 }
        case "a":
            guard navDepth > 0, let href = attributeDict["href"], !href.isEmpty else { return }
            pendingHref = href
            pendingTitle = ""
            pendingDepth = max(0, listDepth - 1)
            pendingIsToc = navIsToc
        case "navpoint":
            navPointStack.append(NavPoint(depth: navPointStack.count))
        case "navlabel":
            if !navPointStack.isEmpty {
                navPointStack[navPointStack.count - 1].inNavLabel = true
            }
        case "text":
            if navPointStack.last?.inNavLabel == true {
                capturingNavPointText = true
                navPointText = ""
            }
        case "content":
            guard !navPointStack.isEmpty, let src = attributeDict["src"], !src.isEmpty else { return }
            let point = navPointStack[navPointStack.count - 1]
            entries.append(Link(path: src, fragment: nil, title: point.label ?? "",
                                depth: point.depth, isToc: true))
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if pendingHref != nil { pendingTitle += string }
        if capturingNavPointText { navPointText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch localName(elementName) {
        case "nav":
            navDepth = max(0, navDepth - 1)
            navIsToc = navStack.popLast() ?? false
        case "ol", "ul":
            if navDepth > 0 { listDepth = max(0, listDepth - 1) }
        case "a":
            guard let href = pendingHref else { return }
            entries.append(Link(path: href, fragment: nil,
                                title: pendingTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                                depth: pendingDepth, isToc: pendingIsToc))
            pendingHref = nil
            pendingTitle = ""
        case "navlabel":
            if !navPointStack.isEmpty {
                navPointStack[navPointStack.count - 1].inNavLabel = false
            }
        case "text":
            if capturingNavPointText {
                let label = navPointText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !navPointStack.isEmpty, !label.isEmpty {
                    navPointStack[navPointStack.count - 1].label = label
                }
                capturingNavPointText = false
                navPointText = ""
            }
        case "navpoint":
            if !navPointStack.isEmpty { navPointStack.removeLast() }
        default:
            break
        }
    }

    func preferredLinks(relativeTo tocDir: URL, root: URL) -> [Link] {
        let scoped = entries.filter { $0.isToc }
        let source = scoped.isEmpty ? entries : scoped
        var result: [Link] = []
        for entry in source {
            guard let (path, fragment) = Self.splitHref(entry.path),
                  let resolved = EPUBLibrary.resolvePath(path, relativeTo: tocDir, root: root) else { continue }
            result.append(Link(path: resolved.standardizedFileURL.path, fragment: fragment,
                               title: entry.title, depth: entry.depth, isToc: entry.isToc))
        }
        return result
    }

    func preferredEntries(relativeTo tocDir: URL, root: URL) -> [(key: String, value: String)] {
        preferredLinks(relativeTo: tocDir, root: root).map { ($0.path, $0.title) }
    }

    private static func splitHref(_ href: String) -> (String, String?)? {
        guard let hash = href.firstIndex(of: "#") else { return (href, nil) }
        let path = String(href[..<hash])
        let fragment = String(href[href.index(after: hash)...])
        return (path, fragment.isEmpty ? nil : (fragment.removingPercentEncoding ?? fragment))
    }
}

enum EPUBTitleScanner {
    static func firstHeadingText(in url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text: String
        if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else if let latin = String(data: data, encoding: .isoLatin1) {
            text = latin
        } else {
            return nil
        }
        return scanHeadings(text)
    }

    static func scanHeadings(_ text: String) -> String? {
        for pattern in ["<h[1-6](?:\\s[^>]*)?>([\\s\\S]*?)</h[1-6]>", "<title(?:\\s[^>]*)?>([\\s\\S]*?)</title>"] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            for match in regex.matches(in: text, options: [], range: NSRange(text.startIndex..., in: text)) {
                guard match.numberOfRanges >= 2,
                      let contentRange = Range(match.range(at: 1), in: text) else { continue }
                let stripped = String(text[contentRange])
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                let decoded = decodeEntities(stripped)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                if !decoded.isEmpty { return decoded }
            }
        }
        return nil
    }

    static func decodeEntities(_ input: String) -> String {
        var result = input
        result = result.replacingOccurrences(of: "&lt;", with: "<")
        result = result.replacingOccurrences(of: "&gt;", with: ">")
        result = result.replacingOccurrences(of: "&quot;", with: "\"")
        result = result.replacingOccurrences(of: "&apos;", with: "'")
        result = result.replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
        while let range = result.range(of: "&#", options: .regularExpression) {
            guard let semicolon = result[range.upperBound...].firstIndex(of: ";") else { break }
            let entity = String(result[range.lowerBound...semicolon])
            let digits = entity.dropFirst(2).dropLast()
            var scalar: UInt32?
            if digits.lowercased().hasPrefix("x") {
                scalar = UInt32(digits.dropFirst(), radix: 16)
            } else {
                scalar = UInt32(digits, radix: 10)
            }
            guard let value = scalar, let unicode = Unicode.Scalar(value) else { break }
            result.replaceSubrange(range.lowerBound...semicolon, with: String(unicode))
        }
        result = result.replacingOccurrences(of: "&amp;", with: "&")
        return result
    }
}