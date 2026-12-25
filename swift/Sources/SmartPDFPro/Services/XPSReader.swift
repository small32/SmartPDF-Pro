import CoreGraphics
import CoreText
import Foundation
import ImageIO

// MARK: - 错误与入口

enum XPSReaderError: LocalizedError {
    case notXPS(String)
    case tooLarge(String)

    var errorDescription: String? {
        switch self {
        case .notXPS(let reason): return "无法打开 XPS 文档：\(reason)"
        case .tooLarge(let reason): return "无法打开 XPS 文档：\(reason)"
        }
    }
}

/// XPS（OPC ZIP 包）原生读取器：从已安全解包的目录生成 PDF 数据。
///
/// 支持 OPC 关系导航（_rels/.rels → FixedDocumentSequence → FixedDocument → FixedPage）、
/// 页序保持、Path（WPF 式 mini-language 与对象语法）、Glyphs（内嵌字体 + 系统字体回退）、
/// Canvas/Grid/AlternateContent、纯色/渐变/图片画刷、变换与裁剪；不支持的特性按“第 N 页：”
/// 前缀输出中文降级告警。所有包内路径解析都限制在 root 目录内。
enum XPSReader {
    /// 设备无关单位（1/96 英寸）→ 点。
    static let dipToPt = 72.0 / 96.0
    static let maxPages = 4096
    static let maxDocuments = 256
    static let maxDepth = 100

    static func convert(root: URL) throws -> (pdfData: Data, warnings: [String]) {
        var warnings: [String] = []
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            throw XPSReaderError.notXPS("解包目录不存在或不是目录。")
        }
        let pkg = XPSPackage(root: root)

        // 1. 起始部件：_rels/.rels 中的 fixedrepresentation 关系。
        guard let rels = pkg.parseXML("_rels/.rels") else {
            throw XPSReaderError.notXPS("包内缺少 _rels/.rels 关系文件，不是有效的 XPS 包。")
        }
        guard let startRel = Self.startPart(in: rels, pkg: pkg) else {
            throw XPSReaderError.notXPS("_rels/.rels 中未找到 XPS 起始部件（fixedrepresentation）关系。")
        }
        guard let sequence = pkg.parseXML(startRel) else {
            throw XPSReaderError.notXPS("起始部件「\(startRel)」缺失或无法解析。")
        }

        // 2. 文档与页序：FixedDocumentSequence → FixedDocument（去重保序）→ PageContent。
        let sequenceBase = XPSPackage.dirname(startRel)
        var documents: [String] = []
        var pages: [String] = []
        var seenDocuments = Set<String>()
        var seenPages = Set<String>()
        for node in sequence.allDescendants {
            switch node.name {
            case "DocumentReference", "FixedDocument", "FixedDocumentReference":
                guard let source = node.attr("Source")?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !source.isEmpty else { continue }
                if let rel = pkg.resolveTarget(baseDir: sequenceBase, target: source) {
                    if seenDocuments.insert(rel).inserted {
                        guard documents.count < maxDocuments else { throw XPSReaderError.tooLarge("文档数量超过上限。") }
                        documents.append(rel)
                    }
                } else {
                    OFDParser.addWarning(&warnings, "文档引用路径「\(source)」越出包范围，已跳过。")
                }
            case "PageContent":
                try Self.collectPage(node, seen: &seenPages, pkg: pkg, baseDir: sequenceBase, into: &pages, warnings: &warnings)
            default:
                break
            }
        }
        guard !documents.isEmpty else {
            throw XPSReaderError.notXPS("FixedDocumentSequence 未引用任何 FixedDocument 部件。")
        }
        for docRel in documents {
            let dir = XPSPackage.dirname(docRel)
            let base = (docRel as NSString).lastPathComponent
            let relsDir = dir.isEmpty ? "_rels" : "\(dir)/_rels"
            if let relsNode = pkg.parseXML("\(relsDir)/\(base).rels") {
                for node in relsNode.allDescendants where node.name == "PageContent" {
                    try Self.collectPage(node, seen: &seenPages, pkg: pkg, baseDir: dir, into: &pages, warnings: &warnings)
                }
            }
            if let docNode = pkg.parseXML(docRel) {
                for node in docNode.allDescendants where node.name == "PageContent" {
                    try Self.collectPage(node, seen: &seenPages, pkg: pkg, baseDir: dir, into: &pages, warnings: &warnings)
                }
            }
        }
        guard !pages.isEmpty else {
            throw XPSReaderError.notXPS("XPS 文档不包含任何页面（PageContent）。")
        }

        // 3. 渲染 PDF。
        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData) else {
            throw XPSReaderError.notXPS("无法创建 PDF 数据写入器。")
        }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw XPSReaderError.notXPS("无法创建 PDF 绘图上下文。")
        }
        for (index, pageRel) in pages.enumerated() {
            var pageWarnings: [String] = []
            let baseDir = XPSPackage.dirname(pageRel)
            var pageNode: XPSNode?
            var width = XPSUnit.defaultPageWidth
            var height = XPSUnit.defaultPageHeight
            if let root = pkg.parseXML(pageRel) {
                pageNode = Self.fixedPageRoot(root)
                if let node = pageNode {
                    if let w = XPSUnit.length(node.attr("Width")), w > 0.1, w.isFinite {
                        width = w
                    } else {
                        pageWarnings.append("页面缺少有效 Width 属性，已按 8.5 英寸宽度处理。")
                    }
                    if let h = XPSUnit.length(node.attr("Height")), h > 0.1, h.isFinite {
                        height = h
                    } else {
                        pageWarnings.append("页面缺少有效 Height 属性，已按 11 英寸高度处理。")
                    }
                    if node.attr("FlowDirection")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "righttoleft" {
                        pageWarnings.append("页面 FlowDirection 为 RightToLeft，当前按从左到右渲染。")
                    }
                    if node.attr("BleedBox") != nil || node.attr("ContentBox") != nil {
                        pageWarnings.append("页面包含 BleedBox/ContentBox，当前仅按 Width/Height 输出，未应用出血或内容框裁切。")
                    }
                }
            }
            if pageNode == nil {
                pageWarnings.append("页面部件缺失或 XML 解析失败，已按空白页输出。")
            }
            // PDF 页面单边上限 14400 点，超限按比例缩小整页。
            let k = min(dipToPt, 14_000 / max(width, height))
            if k < dipToPt {
                pageWarnings.append("页面尺寸超出 PDF 上限，已按比例缩小。")
            }
            mediaBox = CGRect(x: 0, y: 0, width: width * k, height: height * k)
            ctx.beginPage(mediaBox: &mediaBox)
            // XPS 页面对象坐标（左上原点、y 向下、1/96 英寸）→ PDF 点（y 向上）。
            let pageMatrix = CGAffineTransform(a: k, b: 0, c: 0, d: -k, tx: 0, ty: height * k)
            ctx.saveGState()
            ctx.concatenate(pageMatrix)
            if let pageNode {
                let renderer = XPSPageRenderer(pkg: pkg, ctx: ctx, baseDir: baseDir)
                renderer.renderPage(pageNode)
                pageWarnings.append(contentsOf: renderer.warnings)
            }
            ctx.restoreGState()
            ctx.endPage()
            for message in pageWarnings {
                OFDParser.addWarning(&warnings, "第 \(index + 1) 页：\(message)")
            }
        }
        ctx.closePDF()
        return (pdfData as Data, warnings)
    }

    /// 把「第 N 页：」前缀的告警解析为结构化保真条目（与 OFD 报告同一格式）。
    static func structuredIssues(from warnings: [String]) -> [FidelityIssue] {
        OFDRenderer.structuredIssues(from: warnings)
    }

    private static func startPart(in rels: XPSNode, pkg: XPSPackage) -> String? {
        for node in rels.allDescendants where node.name == "Relationship" {
            guard let type = node.attr("Type"),
                  node.attr("TargetMode")?.lowercased() != "external",
                  type == "http://schemas.microsoft.com/xps/2005/06/fixedrepresentation"
                    || type == "http://schemas.openxps.org/oxps/v1.0/fixedrepresentation" else { continue }
            if let target = node.attr("Target")?.trimmingCharacters(in: .whitespacesAndNewlines),
               let rel = pkg.resolveTarget(baseDir: "", target: target) {
                return rel
            }
        }
        return nil
    }

    private static func collectPage(_ node: XPSNode, seen: inout Set<String>, pkg: XPSPackage, baseDir: String,
                                    into pages: inout [String], warnings: inout [String]) throws {
        guard let source = node.attr("Source")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !source.isEmpty else { return }
        if let rel = pkg.resolveTarget(baseDir: baseDir, target: source) {
            guard seen.insert(rel).inserted else { return }
            guard pages.count < maxPages else { throw XPSReaderError.tooLarge("页面数量超过上限。") }
            pages.append(rel)
        } else {
            OFDParser.addWarning(&warnings, "页面路径「\(source)」越出包范围，已跳过。")
        }
    }

    /// 页面部件根节点：AlternateContent 时选择 xps 分支。
    private static func fixedPageRoot(_ node: XPSNode) -> XPSNode? {
        if node.name == "AlternateContent", let chosen = XPSAlternateContent.resolve(node),
           chosen.name == "FixedPage" {
            return chosen
        }
        return node.name == "FixedPage" ? node : nil
    }
}

// MARK: - XML 树

final class XPSNode {
    let name: String
    var attributes: [String: String] = [:]
    var children: [XPSNode] = []
    var text: String = ""

    init(name: String) { self.name = name }

    /// 属性查找：优先精确键，其次按局部名匹配（兼容 x:Key 等前缀写法）。
    func attr(_ name: String) -> String? {
        if let value = attributes[name] { return value }
        for (key, value) in attributes where XPSNode.localName(key) == name { return value }
        return nil
    }

    var allDescendants: [XPSNode] {
        var result: [XPSNode] = []
        func walk(_ node: XPSNode, depth: Int) {
            guard depth < 200 else { return }
            result.append(node)
            for child in node.children { walk(child, depth: depth + 1) }
        }
        walk(self, depth: 0)
        return result
    }

    static func localName(_ name: String) -> String {
        name.contains(":") ? String(name.split(separator: ":", maxSplits: 1).last ?? "") : name
    }
}

private final class XPSTreeBuilder: NSObject, XMLParserDelegate {
    private(set) var root: XPSNode?
    private var stack: [XPSNode] = []

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let node = XPSNode(name: XPSNode.localName(elementName))
        node.attributes = attributeDict
        if stack.isEmpty { root = node } else { stack.last?.children.append(node) }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if !stack.isEmpty { stack.removeLast() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }
}

// MARK: - OPC 包

/// 已解包 XPS 目录的访问层：路径解析限制在 root 内，部件解析带缓存与大小上限。
private final class XPSPackage {
    static let maxPartBytes = 64 * 1024 * 1024

    let rootURL: URL
    private let resolvedRootPath: String
    private var xmlCache: [String: XPSNode?] = [:]

    init(root: URL) {
        let standardized = (root.path as NSString).standardizingPath
        rootURL = URL(fileURLWithPath: standardized, isDirectory: true)
        resolvedRootPath = rootURL.resolvingSymlinksInPath().path
    }

    static func dirname(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// 把关系目标解析为包内相对路径；越界、为空或非法时返回 nil。
    func resolveTarget(baseDir: String, target: String) -> String? {
        var value = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
        guard !value.isEmpty else { return nil }
        value = value.removingPercentEncoding ?? value
        guard !value.isEmpty else { return nil }
        var stack: [String] = []
        if !value.hasPrefix("/") {
            stack = baseDir.isEmpty ? [] : baseDir.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        }
        for piece in value.split(separator: "/", omittingEmptySubsequences: false) {
            if piece == "." || piece.isEmpty { continue }
            if piece == ".." {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            } else {
                stack.append(String(piece))
            }
        }
        guard !stack.isEmpty else { return nil }
        return stack.joined(separator: "/")
    }

    /// 读取部件数据；不存在、越界或超过大小上限返回 nil。
    func readData(_ rel: String) -> Data? {
        guard !rel.isEmpty else { return nil }
        let url = rootURL.appendingPathComponent(rel)
        let resolved = url.resolvingSymlinksInPath().path
        guard resolved == resolvedRootPath || resolved.hasPrefix(resolvedRootPath + "/") else { return nil }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size <= Self.maxPartBytes else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    func parseXML(_ rel: String) -> XPSNode? {
        if let cached = xmlCache[rel] { return cached }
        var node: XPSNode?
        if let data = readData(rel) {
            let builder = XPSTreeBuilder()
            let parser = XMLParser(data: data)
            parser.delegate = builder
            parser.shouldResolveExternalEntities = false
            if parser.parse() { node = builder.root }
        }
        xmlCache[rel] = node
        return node
    }
}

// MARK: - 单位、数值、颜色

private enum XPSUnit {
    static let defaultPageWidth = 816.0  // 8.5in，设备无关单位
    static let defaultPageHeight = 1056.0 // 11in

    /// 带单位长度 → 设备无关单位（1/96 英寸）。支持裸数值、in/cm/mm/px。
    static func length(_ string: String?) -> Double? {
        guard let trimmed = string?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if let plain = Double(trimmed), plain.isFinite { return plain }
        var end = trimmed.endIndex
        while end > trimmed.startIndex {
            let previous = trimmed.index(before: end)
            if trimmed[previous].isLetter { end = previous } else { break }
        }
        let unit = String(trimmed[end...].lowercased())
        let numberText = String(trimmed[..<end])
        guard let value = Double(numberText), value.isFinite else { return nil }
        switch unit {
        case "in": return value * 96
        case "cm": return value * 96 / 2.54
        case "mm": return value * 96 / 25.4
        case "px", "": return value
        default: return nil
        }
    }
}

private enum XPSNumbers {
    /// "x,y" 或 "x y" 形式的点。
    static func point(_ string: String?) -> CGPoint? {
        guard let string else { return nil }
        let parts = string.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
            .filter { !$0.isEmpty }
        guard parts.count >= 2, let x = Double(parts[0]), let y = Double(parts[1]),
              x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// "x,y,w,h" 形式的矩形。
    static func rect(_ string: String?) -> CGRect? {
        guard let string else { return nil }
        let parts = string.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
            .filter { !$0.isEmpty }
        guard parts.count == 4,
              let x = Double(parts[0]), let y = Double(parts[1]),
              let w = Double(parts[2]), let h = Double(parts[3]),
              [x, y, w, h].allSatisfy(\.isFinite) else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// "M11,M12,M21,M22,Offset1,Offset2" 形式的 2×3 矩阵；容忍 "matrix(...)" 包裹。
    static func matrix(_ string: String?) -> CGAffineTransform? {
        guard var string else { return nil }
        if string.localizedCaseInsensitiveContains("matrix") {
            string = string.replacingOccurrences(of: "matrix", with: "")
                .replacingOccurrences(of: "(", with: "")
                .replacingOccurrences(of: ")", with: "")
        }
        let parts = string.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
            .filter { !$0.isEmpty }
        guard parts.count >= 6,
              let m11 = Double(parts[0]), let m12 = Double(parts[1]),
              let m21 = Double(parts[2]), let m22 = Double(parts[3]),
              let tx = Double(parts[4]), let ty = Double(parts[5]),
              [m11, m12, m21, m22, tx, ty].allSatisfy(\.isFinite) else { return nil }
        return CGAffineTransform(a: m11, b: m12, c: m21, d: m22, tx: tx, ty: ty)
    }

    static func double(_ string: String?) -> Double? {
        guard let trimmed = string?.trimmingCharacters(in: .whitespacesAndNewlines),
              let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    static func bool(_ string: String?) -> Bool? {
        switch string?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    /// "2,2" 形式的虚线数组（设备无关单位）。
    static func dashArray(_ string: String?) -> [CGFloat]? {
        guard let string else { return nil }
        let parts = string.split(whereSeparator: { $0 == "," || $0 == " " })
            .filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.count <= 64 else { return nil }
        let values = parts.compactMap { Double($0) }
        guard values.count == parts.count, values.allSatisfy({ $0 > 0 && $0.isFinite }) else { return nil }
        return values.map { CGFloat($0) }
    }

    /// "10,20 30,40" 形式的点列。
    static func pointList(_ string: String?) -> [CGPoint] {
        guard let string else { return [] }
        var result: [CGPoint] = []
        for token in string.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
        where !token.isEmpty {
            if let point = point(String(token)) { result.append(point) }
        }
        return result
    }
}

private enum XPSColor {
    static let black = CGColor(gray: 0, alpha: 1)

    static func parse(_ string: String?, alphaMultiplier: Double = 1) -> CGColor? {
        guard let trimmed = string?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        var r = 0.0, g = 0.0, b = 0.0, a = 1.0
        if trimmed.hasPrefix("#") {
            let hex = Array(trimmed.dropFirst())
            func nib(_ index: Int) -> Double? {
                guard index >= 0, index < hex.count, let value = hex[index].hexDigitValue else { return nil }
                return Double(value)
            }
            func pair(_ index: Int) -> Double? {
                guard let high = nib(index), let low = nib(index + 1) else { return nil }
                return high * 16 + low
            }
            switch hex.count {
            case 3: // #RGB
                guard let r0 = nib(0), let g0 = nib(1), let b0 = nib(2) else { return nil }
                r = r0 / 15; g = g0 / 15; b = b0 / 15
            case 4: // #ARGB
                guard let a0 = nib(0), let r0 = nib(1), let g0 = nib(2), let b0 = nib(3) else { return nil }
                a = a0 / 15; r = r0 / 15; g = g0 / 15; b = b0 / 15
            case 6: // #RRGGBB
                guard let rv = pair(0), let gv = pair(2), let bv = pair(4) else { return nil }
                r = rv / 255; g = gv / 255; b = bv / 255
            case 8: // #AARRGGBB（XPS/MS 惯例：首字节为 Alpha）
                guard let av = pair(0), let rv = pair(2), let gv = pair(4), let bv = pair(6) else { return nil }
                a = av / 255; r = rv / 255; g = gv / 255; b = bv / 255
            default:
                return nil
            }
        } else {
            switch trimmed.lowercased() {
            case "black": break
            case "white": r = 1; g = 1; b = 1
            case "transparent": a = 0
            case "red": r = 1
            case "green": g = 1
            case "blue": b = 1
            case "yellow": r = 1; g = 1
            case "cyan", "aqua": g = 1; b = 1
            case "magenta", "fuchsia": r = 1; b = 1
            case "gray", "grey": r = 0.5; g = 0.5; b = 0.5
            case "silver": r = 0.75; g = 0.75; b = 0.75
            case "orange": r = 1; g = 0.647
            case "navy": b = 0.5
            case "teal": g = 0.5; b = 0.5
            case "lime": g = 1
            case "olive": r = 0.5; g = 0.5
            case "purple": r = 0.5; b = 0.5
            case "maroon": r = 0.5
            default: return nil // scRGB、ContextColor 等暂不支持
            }
        }
        let finalAlpha = max(0, min(1, a * alphaMultiplier))
        return CGColor(red: r, green: g, blue: b, alpha: finalAlpha)
    }
}

// MARK: - AlternateContent

private enum XPSAlternateContent {
    /// 选择 xps 分支；无匹配时退回 Fallback 的第一个子元素。
    static func resolve(_ node: XPSNode) -> XPSNode? {
        var fallback: XPSNode?
        for child in node.children {
            switch child.name {
            case "Choice":
                let requires = (child.attr("Requires") ?? "").split(whereSeparator: { $0 == " " || $0 == "\t" })
                if requires.allSatisfy({ $0 == "xps" }) || (child.attr("Requires") ?? "").isEmpty {
                    return child.children.first
                }
            case "Fallback":
                if fallback == nil { fallback = child.children.first }
            default:
                break
            }
        }
        return fallback
    }
}

// MARK: - 资源字典

private final class XPSResourceDictionary {
    private(set) var entries: [String: (node: XPSNode, baseDir: String)] = [:]
    var parent: XPSResourceDictionary?

    static func parse(container: XPSNode, baseDir: String, pkg: XPSPackage, warn: (String) -> Void) -> XPSResourceDictionary? {
        let dict = XPSResourceDictionary()
        var found = false
        var visited = Set<String>()
        func absorb(_ node: XPSNode, baseDir: String, depth: Int = 0) {
            guard depth <= XPSReader.maxDepth else {
                warn("资源字典嵌套超过上限，已跳过该分支。")
                return
            }
            for child in node.children {
                if child.name == "ResourceDictionary", let source = child.attr("Source") {
                    guard let rel = pkg.resolveTarget(baseDir: baseDir, target: source),
                          let remoteRoot = pkg.parseXML(rel) else {
                        warn("资源字典缺失、越界或无法读取，已跳过。")
                        continue
                    }
                    guard visited.insert(rel).inserted else {
                        warn("资源字典循环或重复引用，已跳过重复项。")
                        continue
                    }
                    absorb(remoteRoot, baseDir: XPSPackage.dirname(rel), depth: depth + 1)
                } else if let key = child.attr("x:Key") ?? child.attr("Key") {
                    dict.entries[key] = (child, baseDir)
                    found = true
                } else if child.name == "ResourceDictionary" {
                    // 内联 ResourceDictionary：继续吸收其子项。
                    absorb(child, baseDir: baseDir, depth: depth + 1)
                }
            }
        }
        absorb(container, baseDir: baseDir)
        return found ? dict : nil
    }

    func lookup(_ name: String) -> (node: XPSNode, baseDir: String)? {
        if let entry = entries[name] { return entry }
        return parent?.lookup(name)
    }

    /// "{StaticResource key}" → key。
    static func resourceName(_ value: String) -> String? {
        guard value.hasPrefix("{StaticResource ") else { return nil }
        let rest = value.dropFirst("{StaticResource ".count)
        guard let end = rest.firstIndex(of: "}") else { return nil }
        let name = rest[..<end]
        return name.isEmpty ? nil : String(name)
    }
}

// MARK: - 单页渲染

private final class XPSPageRenderer {
    private let pkg: XPSPackage
    private let ctx: CGContext
    private let baseDir: String
    var warnings: [String] = []

    private var fontCache: [String: CTFontDescriptor?] = [:]
    private var imageCache: [String: XPSDecodedImage?] = [:]
    private var warnedMessages = Set<String>()
    private var depth = 0

    init(pkg: XPSPackage, ctx: CGContext, baseDir: String) {
        self.pkg = pkg
        self.ctx = ctx
        self.baseDir = baseDir
    }

    func renderPage(_ node: XPSNode) {
        var resources: XPSResourceDictionary?
        for child in node.children where child.name == "FixedPage.Resources" {
            resources = XPSResourceDictionary.parse(container: child, baseDir: baseDir, pkg: pkg, warn: warn)
        }
        for child in node.children where child.name != "FixedPage.Resources" {
            renderElement(child, dict: resources)
        }
    }

    private func renderElement(_ node: XPSNode, dict: XPSResourceDictionary?) {
        if depth >= XPSReader.maxDepth {
            warnOnce("depth", "内容嵌套超过 \(XPSReader.maxDepth) 层，后续嵌套内容已跳过。")
            return
        }
        depth += 1
        defer { depth -= 1 }
        switch node.name {
        case "Canvas":
            renderCanvas(node, dict: dict)
        case "Grid":
            // Grid 是逻辑布局元素，按其出现顺序渲染可视子元素。
            for child in node.children { renderElement(child, dict: dict) }
        case "Path":
            renderPath(node, dict: dict)
        case "Glyphs":
            renderGlyphs(node, dict: dict)
        case "AlternateContent":
            if let chosen = XPSAlternateContent.resolve(node) { renderElement(chosen, dict: dict) }
        default:
            break
        }
    }

    private func renderCanvas(_ node: XPSNode, dict: XPSResourceDictionary?) {
        warnOpacityMask(node, tag: "Canvas")
        var childDict = dict
        for child in node.children where child.name == "Canvas.Resources" {
            if let parsed = XPSResourceDictionary.parse(container: child, baseDir: baseDir, pkg: pkg, warn: warn) {
                parsed.parent = childDict
                childDict = parsed
            }
        }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if let opacity = XPSNumbers.double(node.attr("Opacity")) {
            ctx.setAlpha(CGFloat(max(0, min(1, opacity))))
        }
        if let transform = resolveTransform(node, attrName: "RenderTransform", childTag: "Canvas.RenderTransform", dict: dict) {
            ctx.concatenate(transform)
        }
        applyClip(node, dict: childDict)
        for child in node.children where !child.name.hasPrefix("Canvas.") {
            renderElement(child, dict: childDict)
        }
    }

    // MARK: Path

    private func renderPath(_ node: XPSNode, dict: XPSResourceDictionary?) {
        warnOpacityMask(node, tag: "Path")
        var geometry: CGMutablePath?
        var fillRule: CGPathFillRule = .evenOdd
        if let dataTag = node.children.first(where: { $0.name == "Path.Data" })?.children.first {
            (geometry, fillRule) = parseGeometryObject(dataTag, dict: dict)
        } else if let dataAttr = node.attr("Data")?.trimmingCharacters(in: .whitespacesAndNewlines), !dataAttr.isEmpty {
            if let name = XPSResourceDictionary.resourceName(dataAttr), let entry = dict?.lookup(name) {
                (geometry, fillRule) = parseGeometryObject(entry.node, dict: dict)
            } else {
                let parsed = XPSMiniLanguage.parse(dataAttr)
                geometry = parsed.path
                fillRule = parsed.fillRule
                if parsed.hasError { warnOnce("minilang", "路径数据存在无法解析的内容，已按可用部分绘制。") }
            }
        }
        guard let path = geometry else { return }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        if let transform = resolveTransform(node, attrName: "RenderTransform", childTag: "Path.RenderTransform", dict: dict) {
            ctx.concatenate(transform)
        }
        applyClip(node, dict: dict)
        if let opacity = XPSNumbers.double(node.attr("Opacity")) {
            ctx.setAlpha(CGFloat(max(0, min(1, opacity))))
        }
        if let fill = resolveBrush(node, attrName: "Fill", childTag: "Path.Fill", dict: dict) {
            drawFill(fill, path: path, fillRule: fillRule)
        }
        if let stroke = resolveBrush(node, attrName: "Stroke", childTag: "Path.Stroke", dict: dict) {
            drawStroke(stroke, path: path, node: node)
        }
    }

    private func drawFill(_ paint: XPSPagePaint, path: CGPath, fillRule: CGPathFillRule) {
        switch paint {
        case .solid(let color):
            ctx.addPath(path)
            ctx.setFillColor(color)
            ctx.fillPath(using: fillRule)
        case .image(let imageSpec):
            drawBrushClippedToPath(path, rule: fillRule) { drawImageBrush(imageSpec, in: $0) }
        case .linear(let linearSpec):
            drawBrushClippedToPath(path, rule: fillRule) { drawLinearBrush(linearSpec, in: $0) }
        case .radial(let radialSpec):
            drawBrushClippedToPath(path, rule: fillRule) { drawRadialBrush(radialSpec, in: $0) }
        case .unsupported(let what):
            warnOnce("brush-\(what)", "画刷「\(what)」暂不支持，已跳过该填充。")
        }
    }

    /// 复杂画刷填充：按路径包围盒绘制（clip 会清空当前路径，必须先取包围盒）。
    private func drawBrushClippedToPath(_ path: CGPath, rule: CGPathFillRule, _ draw: (CGRect) -> Void) {
        ctx.addPath(path)
        // 控制点包围盒：直线/矩形几何精确，曲线路径会略宽松。
        let boundingBox = ctx.boundingBoxOfPath
        ctx.saveGState()
        ctx.clip(using: rule)
        draw(boundingBox)
        ctx.restoreGState()
    }

    private func drawStroke(_ paint: XPSPagePaint, path: CGPath, node: XPSNode) {
        guard case .solid(let color) = paint else {
            warnOnce("strokebrush", "描边仅支持纯色画刷，复杂画刷描边已跳过。")
            return
        }
        ctx.addPath(path)
        ctx.setStrokeColor(color)
        let thickness = max(XPSUnit.length(node.attr("StrokeThickness")) ?? 1, 0.0001)
        ctx.setLineWidth(CGFloat(thickness))
        if let dash = XPSNumbers.dashArray(node.attr("StrokeDashArray")) {
            ctx.setLineDash(phase: 0, lengths: dash)
        }
        ctx.setLineJoin(lineJoin(node.attr("StrokeLineJoin")))
        ctx.setMiterLimit(CGFloat(XPSNumbers.double(node.attr("StrokeMiterLimit")) ?? 10))
        if let startCap = lineCap(node.attr("StrokeStartLineCap")) { ctx.setLineCap(startCap) }
        if let endCap = lineCap(node.attr("StrokeEndLineCap")) { ctx.setLineCap(endCap) }
        ctx.strokePath()
    }

    private func lineCap(_ value: String?) -> CGLineCap? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "flat", nil: return .butt
        case "round": return .round
        case "square": return .square
        case "triangle":
            warnOnce("triangecap", "三角形线帽暂不支持，已按圆形线帽绘制。")
            return .round
        default: return .butt
        }
    }

    private func lineJoin(_ value: String?) -> CGLineJoin {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bevel": return .bevel
        case "round": return .round
        default: return .miter
        }
    }

    // MARK: Glyphs

    private func renderGlyphs(_ node: XPSNode, dict: XPSResourceDictionary?) {
        warnOpacityMask(node, tag: "Glyphs")
        guard let fontURI = node.attr("FontUri")?.trimmingCharacters(in: .whitespacesAndNewlines), !fontURI.isEmpty else {
            warnOnce("glyphsnofont", "文字元素缺少 FontUri 属性，已跳过。")
            return
        }
        var origin: CGPoint?
        if let originAttr = node.attr("Origin") { origin = XPSNumbers.point(originAttr) }
        if origin == nil,
           let x = node.attr("OriginX").flatMap({ XPSUnit.length($0) }),
           let y = node.attr("OriginY").flatMap({ XPSUnit.length($0) }) {
            origin = CGPoint(x: x, y: y)
        }
        guard let origin else {
            warnOnce("glyphsnopos", "文字元素缺少有效 Origin/OriginX/OriginY 属性，已跳过。")
            return
        }
        guard var text = glyphsText(node), !text.isEmpty else {
            warnOnce("glyphsnotext", "文字元素缺少 UnicodeString/CodePoints 内容，已跳过。")
            return
        }
        if text.count > 50_000 {
            text = String(text.prefix(50_000))
            warnOnce("glyphstruncate", "单段文字超过 50000 字符，已截断渲染。")
        }
        if (Int(node.attr("BidiLevel") ?? "") ?? 0) & 1 == 1 {
            warnOnce("bidi", "文字 BidiLevel 为从右到左，当前按从左到右渲染。")
        }
        let emSize = XPSUnit.length(node.attr("FontRenderingEmSize")) ?? XPSUnit.length(node.attr("FontSize")) ?? 10
        let face = applyStyleSimulations(font(for: fontURI, size: CGFloat(max(emSize, 0.5))), node.attr("StyleSimulations"))

        var color = XPSColor.black
        if let brush = resolveBrush(node, attrName: "Fill", childTag: "Glyphs.Fill", dict: dict) {
            if case .solid(let solid) = brush {
                color = solid
            } else {
                warnOnce("glyphsbrush", "文字填充仅支持纯色画刷，已用黑色替代。")
            }
        }
        if let opacity = XPSNumbers.double(node.attr("Opacity")) {
            color = applyAlpha(color, CGFloat(max(0, min(1, opacity))))
        }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        if let transform = resolveTransform(node, attrName: "RenderTransform", childTag: "Glyphs.RenderTransform", dict: dict) {
            ctx.concatenate(transform)
        }
        applyClip(node, dict: dict)
        ctx.concatenate(CGAffineTransform(translationX: origin.x, y: origin.y))
        // 页面矩阵已含 y 翻转；文字空间需再翻一次（或横排时交换轴）保证字形正立。
        let sideways = XPSNumbers.bool(node.attr("IsSideways")) ?? false
        ctx.concatenate(sideways
            ? CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
            : CGAffineTransform(scaleX: 1, y: -1))
        ctx.textMatrix = .identity
        let foregroundKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let attributed = NSAttributedString(string: text, attributes: [.font: face, foregroundKey: color])
        CTLineDraw(CTLineCreateWithAttributedString(attributed), ctx)
    }

    private func glyphsText(_ node: XPSNode) -> String? {
        if let value = node.attr("UnicodeString") {
            return value.hasPrefix("{}") ? String(value.dropFirst(2)) : value
        }
        guard let codePoints = node.attr("CodePoints") else { return nil }
        let units = codePoints.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
            .compactMap { UInt16($0, radix: 16) }
        var scalars: [Unicode.Scalar] = []
        var index = units.startIndex
        while index < units.endIndex {
            let unit = units[index]
            index = units.index(after: index)
            if unit >= 0xD800, unit <= 0xDBFF, index < units.endIndex,
               units[index] >= 0xDC00, units[index] <= 0xDFFF {
                let combined = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(units[index]) - 0xDC00)
                index = units.index(after: index)
                scalars.append(Unicode.Scalar(combined) ?? "\u{FFFD}")
            } else {
                scalars.append(Unicode.Scalar(UInt32(unit)) ?? "\u{FFFD}")
            }
        }
        return String(scalars.map(Character.init))
    }

    /// 按系数缩放 CGColor 的 Alpha。
    private func applyAlpha(_ color: CGColor, _ factor: CGFloat) -> CGColor {
        guard factor < 1, var components = color.components else { return color }
        components[components.count - 1] *= factor
        return CGColor(colorSpace: color.colorSpace ?? CGColorSpaceCreateDeviceRGB(), components: components) ?? color
    }

    private func applyStyleSimulations(_ font: CTFont, _ simulations: String?) -> CTFont {
        guard let simulations, simulations.lowercased() != "none" else { return font }
        let wantsBold = simulations.localizedCaseInsensitiveContains("bold")
        let wantsItalic = simulations.localizedCaseInsensitiveContains("italic")
        guard wantsBold || wantsItalic else { return font }
        // 模拟样式：保留字族，叠加字重/倾斜特征；失败时回退原字体。
        var traits: [CFString: Any] = [:]
        if wantsBold { traits[kCTFontWeightTrait] = 0.4 }
        if wantsItalic { traits[kCTFontSlantTrait] = 1.0 }
        var attributes: [CFString: Any] = [kCTFontTraitsAttribute: traits]
        let family = CTFontCopyFamilyName(font) as String
        if !family.isEmpty { attributes[kCTFontNameAttribute] = family }
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, CTFontGetSize(font), nil)
    }

    private func font(for uri: String, size: CGFloat) -> CTFont {
        var descriptor: CTFontDescriptor?
        if let rel = pkg.resolveTarget(baseDir: baseDir, target: uri) {
            if let cached = fontCache[rel] {
                descriptor = cached
            } else {
                var loaded: CTFontDescriptor?
                if let data = pkg.readData(rel) {
                    let clean = XPSFontTools.deobfuscate(data, partPath: rel)
                    if let descriptors = CTFontManagerCreateFontDescriptorsFromData(clean as CFData) as? [CTFontDescriptor] {
                        loaded = descriptors.first
                    }
                }
                fontCache[rel] = loaded
                descriptor = loaded
            }
        }
        if let descriptor {
            return CTFontCreateWithFontDescriptor(descriptor, size, nil)
        }
        if !warnedMessages.contains("font-\(uri)") {
            warnedMessages.insert("font-\(uri)")
            warn("字体「\(uri)」不存在或无法加载，已回退系统字体。")
        }
        let hint = ((uri as NSString).lastPathComponent as NSString).deletingPathExtension
        return XPSFontTools.systemFont(hint: hint, size: size)
    }

    // MARK: 画刷

    private func resolveBrush(_ node: XPSNode, attrName: String, childTag: String,
                              dict: XPSResourceDictionary?) -> XPSPagePaint? {
        if let tag = node.children.first(where: { $0.name == childTag })?.children.first {
            return paint(fromBrushNode: tag)
        }
        guard let value = node.attr(attrName)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if let name = XPSResourceDictionary.resourceName(value),
           let entry = dict?.lookup(name) {
            return paint(fromBrushNode: entry.node)
        }
        if let color = XPSColor.parse(value) { return .solid(color) }
        warnOnce("color-\(value)", "无法识别颜色「\(value)」，已忽略该画刷。")
        return nil
    }

    private func paint(fromBrushNode node: XPSNode) -> XPSPagePaint? {
        switch node.name {
        case "SolidColorBrush":
            let opacity = XPSNumbers.double(node.attr("Opacity")) ?? 1
            guard let color = XPSColor.parse(node.attr("Color"), alphaMultiplier: opacity) else {
                warnOnce("solid-\(node.attr("Color") ?? "nil")", "SolidColorBrush 颜色缺失或无法识别，已用黑色。")
                return .solid(XPSColor.black)
            }
            return .solid(color)
        case "ImageBrush":
            return parseImageBrush(node)
        case "LinearGradientBrush":
            return parseLinearBrush(node)
        case "RadialGradientBrush":
            return parseRadialBrush(node)
        default:
            return .unsupported(node.name)
        }
    }

    private func parseImageBrush(_ node: XPSNode) -> XPSPagePaint? {
        guard let source = node.attr("ImageSource")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !source.isEmpty,
              let decoded = image(for: source) else {
            warnOnce("imagebrush", "ImageBrush 缺少有效 ImageSource 或图像无法解码，已跳过该填充。")
            return nil
        }
        let viewport = XPSNumbers.rect(node.attr("Viewport")) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let viewportAbsolute = node.attr("ViewportUnits")?.lowercased() == "absolute"
        let viewbox = XPSNumbers.rect(node.attr("Viewbox")) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let viewboxAbsolute = node.attr("ViewboxUnits")?.lowercased() == "absolute"
        return .image(XPSImageBrushSpec(image: decoded.image, dpiX: decoded.dpiX, dpiY: decoded.dpiY,
                                        viewport: viewport, viewportAbsolute: viewportAbsolute,
                                        viewbox: viewbox, viewboxAbsolute: viewboxAbsolute,
                                        stretch: node.attr("Stretch") ?? "None",
                                        tileMode: node.attr("TileMode")))
    }

    private func drawImageBrush(_ spec: XPSImageBrushSpec, in boundingBox: CGRect) {
        if let tile = spec.tileMode?.lowercased(), tile != "none" {
            warnOnce("tilemode", "图像平铺模式（\(tile)）暂不支持，已按单块绘制。")
        }
        let viewport = spec.viewportAbsolute ? spec.viewport : CGRect(
            x: boundingBox.minX + spec.viewport.minX * boundingBox.width,
            y: boundingBox.minY + spec.viewport.minY * boundingBox.height,
            width: spec.viewport.width * boundingBox.width,
            height: spec.viewport.height * boundingBox.height)
        let pixels = CGFloat(spec.image.width), rows = CGFloat(spec.image.height)
        guard pixels > 0, rows > 0 else { return }
        // Absolute Viewbox 以 1/96 英寸为单位，需按图像 DPI 换算回像素；相对值则按图像宽高比例。
        let pixelsPerDipX = spec.dpiX / 96, pixelsPerDipY = spec.dpiY / 96
        let rawSource = spec.viewboxAbsolute ? CGRect(
            x: spec.viewbox.minX * pixelsPerDipX, y: spec.viewbox.minY * pixelsPerDipY,
            width: spec.viewbox.width * pixelsPerDipX, height: spec.viewbox.height * pixelsPerDipY) : CGRect(
            x: spec.viewbox.minX * pixels, y: spec.viewbox.minY * rows,
            width: spec.viewbox.width * pixels, height: spec.viewbox.height * rows)
        let source = rawSource.intersection(CGRect(x: 0, y: 0, width: pixels, height: rows))
        guard source.width > 0, source.height > 0 else { return }
        let destination: CGRect
        switch spec.stretch.lowercased() {
        case "fill":
            destination = viewport
        case "uniform":
            let scale = min(viewport.width / source.width, viewport.height / source.height)
            destination = CGRect(x: viewport.midX - source.width * scale / 2,
                                 y: viewport.midY - source.height * scale / 2,
                                 width: source.width * scale, height: source.height * scale)
        case "uniformtofill":
            let scale = max(viewport.width / source.width, viewport.height / source.height)
            destination = CGRect(x: viewport.midX - source.width * scale / 2,
                                 y: viewport.midY - source.height * scale / 2,
                                 width: source.width * scale, height: source.height * scale)
        default: // None：保持图像自然尺寸（像素按 DPI 换算为 1/96 英寸单位）。
            destination = CGRect(x: viewport.minX, y: viewport.minY,
                                 width: source.width / pixelsPerDipX, height: source.height / pixelsPerDipY)
        }
        let scaleX = destination.width / source.width
        let scaleY = destination.height / source.height
        let fullImageRect = CGRect(x: destination.minX - source.minX * scaleX,
                                   y: destination.minY - source.minY * scaleY,
                                   width: pixels * scaleX, height: rows * scaleY)
        ctx.saveGState()
        // Stretch 的绘制可超出 Viewport（UniformToFill/None），必须裁到 Viewport 边缘。
        ctx.clip(to: viewport)
        ctx.draw(spec.image, in: fullImageRect)
        ctx.restoreGState()
    }

    private func parseLinearBrush(_ node: XPSNode) -> XPSPagePaint? {
        let (colors, locations) = gradientStops(node)
        guard !colors.isEmpty else { return nil }
        let start = XPSNumbers.point(node.attr("StartPoint")) ?? CGPoint(x: 0, y: 0)
        let end = XPSNumbers.point(node.attr("EndPoint")) ?? CGPoint(x: 0, y: 1)
        let absolute = node.attr("MappingMode")?.lowercased() == "absolute"
        warnSpreadMethod(node.attr("SpreadMethod"))
        return .linear(XPSLinearBrushSpec(colors: colors, locations: locations, start: start, end: end, absolute: absolute))
    }

    private func drawLinearBrush(_ spec: XPSLinearBrushSpec, in boundingBox: CGRect) {
        func map(_ point: CGPoint) -> CGPoint {
            spec.absolute ? point : CGPoint(x: boundingBox.minX + point.x * boundingBox.width,
                                            y: boundingBox.minY + point.y * boundingBox.height)
        }
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: spec.colors as CFArray, locations: spec.locations) else { return }
        ctx.drawLinearGradient(gradient, start: map(spec.start), end: map(spec.end), options: [])
    }

    private func parseRadialBrush(_ node: XPSNode) -> XPSPagePaint? {
        let (colors, locations) = gradientStops(node)
        guard !colors.isEmpty else { return nil }
        let center = XPSNumbers.point(node.attr("Center")) ?? CGPoint(x: 0.5, y: 0.5)
        let origin = XPSNumbers.point(node.attr("GradientOrigin")) ?? center
        let radiusX = XPSNumbers.double(node.attr("RadiusX")) ?? 0.5
        let radiusY = XPSNumbers.double(node.attr("RadiusY")) ?? radiusX
        let absolute = node.attr("MappingMode")?.lowercased() == "absolute"
        warnSpreadMethod(node.attr("SpreadMethod"))
        return .radial(XPSRadialBrushSpec(colors: colors, locations: locations, center: center, origin: origin,
                                          radiusX: radiusX, radiusY: radiusY, absolute: absolute))
    }

    private func drawRadialBrush(_ spec: XPSRadialBrushSpec, in boundingBox: CGRect) {
        let radiusX = spec.absolute ? spec.radiusX : spec.radiusX * boundingBox.width
        let radiusY = spec.absolute ? spec.radiusY : spec.radiusY * boundingBox.height
        guard radiusX > 0, radiusY > 0 else {
            ctx.setFillColor(spec.colors.last ?? XPSColor.black)
            ctx.fill(boundingBox)
            return
        }
        let centerX = spec.absolute ? spec.center.x : boundingBox.minX + spec.center.x * boundingBox.width
        let centerY = spec.absolute ? spec.center.y : boundingBox.minY + spec.center.y * boundingBox.height
        // 单位圆空间：把椭圆映射为半径 1 的圆后绘制径向渐变。
        let originX = (spec.absolute ? spec.origin.x - centerX : (spec.origin.x - spec.center.x) * boundingBox.width) / radiusX
        let originY = (spec.absolute ? spec.origin.y - centerY : (spec.origin.y - spec.center.y) * boundingBox.height) / radiusY
        ctx.saveGState()
        ctx.translateBy(x: centerX, y: centerY)
        ctx.scaleBy(x: radiusX, y: radiusY)
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: spec.colors as CFArray, locations: spec.locations) {
            ctx.drawRadialGradient(gradient, startCenter: CGPoint(x: originX, y: originY), startRadius: 0,
                                   endCenter: .zero, endRadius: 1, options: [])
        }
        ctx.restoreGState()
    }

    private func gradientStops(_ node: XPSNode) -> ([CGColor], [CGFloat]) {
        let stopNodes = node.children.filter { $0.name == "GradientStop" }
        guard !stopNodes.isEmpty else { return ([XPSColor.black], [0, 1]) }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for (index, stop) in stopNodes.enumerated() {
            colors.append(XPSColor.parse(stop.attr("Color")) ?? XPSColor.black)
            if let offset = XPSNumbers.double(stop.attr("Offset")) {
                locations.append(CGFloat(max(0, min(1, offset))))
            } else {
                locations.append(stopNodes.count > 1 ? CGFloat(index) / CGFloat(stopNodes.count - 1) : 0)
            }
        }
        return (colors, locations)
    }

    private func warnSpreadMethod(_ value: String?) {
        guard let value = value?.lowercased(), value != "pad" else { return }
        warnOnce("spread-\(value)", "渐变扩展方式（\(value)）暂不支持，已按 Pad 处理。")
    }

    private func image(for uri: String) -> XPSDecodedImage? {
        guard let rel = pkg.resolveTarget(baseDir: baseDir, target: uri) else {
            warnOnce("image-uri-\(uri)", "图像路径「\(uri)」越出包范围或为空，已拒绝。")
            return nil
        }
        if let cached = imageCache[rel] {
            if cached == nil { warnOnce("image-\(rel)", "图像「\(uri)」缺失或无法解码，已跳过。") }
            return cached
        }
        var image: XPSDecodedImage?
        if let data = pkg.readData(rel),
           let source = CGImageSourceCreateWithData(data as CFData, nil),
           let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            var dpiX: CGFloat = 96, dpiY: CGFloat = 96
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                if let value = properties[kCGImagePropertyDPIWidth] as? NSNumber,
                   value.doubleValue.isFinite, value.doubleValue > 0 { dpiX = CGFloat(value.doubleValue) }
                if let value = properties[kCGImagePropertyDPIHeight] as? NSNumber,
                   value.doubleValue.isFinite, value.doubleValue > 0 { dpiY = CGFloat(value.doubleValue) }
            }
            image = XPSDecodedImage(image: decoded, dpiX: dpiX, dpiY: dpiY)
        }
        imageCache[rel] = image
        if image == nil { warnOnce("image-\(rel)", "图像「\(uri)」缺失或无法解码，已跳过。") }
        return image
    }

    // MARK: 几何与变换

    /// 解析 Clip：子元素几何对象优先，其次 mini-language 属性。
    private func applyClip(_ node: XPSNode, dict: XPSResourceDictionary?) {
        let geometry: (path: CGPath, fillRule: CGPathFillRule)
        if let tag = node.children.first(where: { $0.name == node.name + ".Clip" })?.children.first {
            geometry = parseGeometryObject(tag, dict: dict)
        } else if let value = node.attr("Clip")?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            if let name = XPSResourceDictionary.resourceName(value), let entry = dict?.lookup(name) {
                geometry = parseGeometryObject(entry.node, dict: dict)
            } else {
                let parsed = XPSMiniLanguage.parse(value)
                geometry = (parsed.path, parsed.fillRule)
                if parsed.hasError { warnOnce("clip", "裁剪路径不完整，已按可用部分处理。") }
            }
        } else { return }
        ctx.addPath(geometry.path)
        ctx.clip(using: geometry.fillRule)
    }

    private func resolveTransform(_ node: XPSNode, attrName: String, childTag: String,
                                  dict: XPSResourceDictionary?) -> CGAffineTransform? {
        if let value = node.attr(attrName)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            if let name = XPSResourceDictionary.resourceName(value), let entry = dict?.lookup(name) {
                if let transform = transformFromNode(entry.node) { return transform }
            }
            if let matrix = XPSNumbers.matrix(value) { return matrix }
            warnOnce("transform-\(value)", "无法解析 \(attrName)「\(value)」，已忽略。")
        }
        if let tag = node.children.first(where: { $0.name == childTag })?.children.first,
           let transform = transformFromNode(tag) {
            return transform
        }
        return nil
    }

    private func transformFromNode(_ node: XPSNode) -> CGAffineTransform? {
        switch node.name {
        case "MatrixTransform":
            return XPSNumbers.matrix(node.attr("Matrix"))
        case "RotateTransform":
            let degrees = (XPSNumbers.double(node.attr("Angle")) ?? 0) * .pi / 180
            let center = XPSNumbers.point(node.attr("CenterX") ?? node.attr("Center")) ?? .zero
            // 先平移到原点旋转再平移回去；concatenating 按调用顺序作用于点。
            let transform = CGAffineTransform(translationX: -center.x, y: -center.y)
                .concatenating(CGAffineTransform(rotationAngle: degrees))
                .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
            return transform
        case "ScaleTransform":
            return CGAffineTransform(scaleX: CGFloat(XPSNumbers.double(node.attr("ScaleX")) ?? 1),
                                     y: CGFloat(XPSNumbers.double(node.attr("ScaleY")) ?? 1))
        case "TranslateTransform":
            return CGAffineTransform(translationX: CGFloat(XPSNumbers.double(node.attr("X")) ?? 0),
                                     y: CGFloat(XPSNumbers.double(node.attr("Y")) ?? 0))
        default:
            return nil
        }
    }

    /// Path.Data 子元素的几何对象语法：PathGeometry / RectangleGeometry / EllipseGeometry / LineGeometry。
    private func parseGeometryObject(_ node: XPSNode, dict: XPSResourceDictionary?) -> (path: CGMutablePath, fillRule: CGPathFillRule) {
        let path = CGMutablePath()
        var fillRule: CGPathFillRule = .evenOdd
        switch node.name {
        case "PathGeometry":
            if let rule = node.attr("FillRule")?.lowercased() {
                fillRule = rule == "nonzero" ? .winding : .evenOdd
            }
            if let figures = node.attr("Figures") {
                let parsed = XPSMiniLanguage.parse(figures)
                path.addPath(parsed.path)
                fillRule = parsed.fillRule
                if parsed.hasError { warnOnce("minilang", "路径数据存在无法解析的内容，已按可用部分绘制。") }
            }
            var current = CGPoint.zero
            for figure in node.children where figure.name == "PathFigure" {
                let start = XPSNumbers.point(figure.attr("StartPoint")) ?? .zero
                path.move(to: start)
                current = start
                for segment in figure.children {
                    switch segment.name {
                    case "LineSegment":
                        if let point = XPSNumbers.point(segment.attr("Point")) {
                            path.addLine(to: point); current = point
                        }
                    case "PolyLineSegment":
                        for point in XPSNumbers.pointList(segment.attr("Points")) {
                            path.addLine(to: point); current = point
                        }
                    case "PolyBezierSegment":
                        let points = XPSNumbers.pointList(segment.attr("Points"))
                        guard points.count >= 3, points.count % 3 == 0 else { continue }
                        for offset in stride(from: 0, to: points.count, by: 3) {
                            path.addCurve(to: points[offset + 2], control1: points[offset], control2: points[offset + 1])
                            current = points[offset + 2]
                        }
                    case "PolyQuadraticBezierSegment":
                        let points = XPSNumbers.pointList(segment.attr("Points"))
                        guard points.count >= 2, points.count % 2 == 0 else { continue }
                        for offset in stride(from: 0, to: points.count, by: 2) {
                            path.addQuadCurve(to: points[offset + 1], control: points[offset])
                            current = points[offset + 1]
                        }
                    case "ArcSegment":
                        guard let end = XPSNumbers.point(segment.attr("Point")) else { continue }
                        let size = XPSNumbers.point(segment.attr("Size")) ?? CGPoint(x: 1, y: 1)
                        XPSArc.add(to: path, from: current, to: end,
                                   rx: size.x, ry: size.y,
                                   rotation: XPSNumbers.double(segment.attr("RotationAngle")) ?? 0,
                                   largeArc: XPSNumbers.bool(segment.attr("IsLargeArc")) ?? false,
                                   clockwise: segment.attr("SweepDirection")?.lowercased() != "counterclockwise")
                        current = end
                    default:
                        break
                    }
                }
                if XPSNumbers.bool(figure.attr("IsClosed")) ?? false { path.closeSubpath() }
            }
            if let transformTag = node.children.first(where: { $0.name == "PathGeometry.Transform" })?.children.first,
               var transform = transformFromNode(transformTag),
               let shaped = path.copy(using: &transform) {
                // 几何变换应替换原路径，而非叠加。
                let replaced = CGMutablePath()
                replaced.addPath(shaped)
                return (replaced, fillRule)
            }
        case "RectangleGeometry":
            if let rect = XPSNumbers.rect(node.attr("Rect")) { path.addRect(rect) }
        case "EllipseGeometry":
            let center = XPSNumbers.point(node.attr("Center")) ?? .zero
            let radiusX = XPSNumbers.double(node.attr("RadiusX")) ?? 1
            let radiusY = XPSNumbers.double(node.attr("RadiusY")) ?? radiusX
            if radiusX > 0, radiusY > 0 {
                path.addEllipse(in: CGRect(x: center.x - radiusX, y: center.y - radiusY,
                                           width: radiusX * 2, height: radiusY * 2))
            }
        case "LineGeometry":
            let start = XPSNumbers.point(node.attr("StartPoint")) ?? .zero
            let end = XPSNumbers.point(node.attr("EndPoint")) ?? .zero
            path.move(to: start)
            path.addLine(to: end)
        default:
            warnOnce("geometry-\(node.name)", "几何对象「\(node.name)」暂不支持，已跳过。")
        }
        return (path, fillRule)
    }

    // MARK: 告警

    private func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    private func warnOnce(_ key: String, _ message: String) {
        guard warnedMessages.insert(key).inserted else { return }
        warn(message)
    }

    private func warnOpacityMask(_ node: XPSNode, tag: String) {
        if node.attr("OpacityMask") != nil || node.children.contains(where: { $0.name == "\(tag).OpacityMask" }) {
            warnOnce("opacitymask-\(tag)", "不透明度蒙版（OpacityMask）暂不支持，已忽略。")
        }
    }
}

// MARK: - 画刷类型

struct XPSDecodedImage {
    let image: CGImage
    let dpiX: CGFloat
    let dpiY: CGFloat
}

struct XPSImageBrushSpec {
    let image: CGImage
    let dpiX: CGFloat
    let dpiY: CGFloat
    let viewport: CGRect
    let viewportAbsolute: Bool
    let viewbox: CGRect
    let viewboxAbsolute: Bool
    let stretch: String
    let tileMode: String?
}

struct XPSLinearBrushSpec {
    let colors: [CGColor]
    let locations: [CGFloat]
    let start: CGPoint
    let end: CGPoint
    let absolute: Bool
}

struct XPSRadialBrushSpec {
    let colors: [CGColor]
    let locations: [CGFloat]
    let center: CGPoint
    let origin: CGPoint
    let radiusX: Double
    let radiusY: Double
    let absolute: Bool
}

private enum XPSPagePaint {
    case solid(CGColor)
    case image(XPSImageBrushSpec)
    case linear(XPSLinearBrushSpec)
    case radial(XPSRadialBrushSpec)
    case unsupported(String)
}

// MARK: - mini-language

/// XPS 路径 mini-language（与 WPF 相同家族）：F/M/L/H/V/C/S/Q/A/Z，
/// 大写绝对、小写相对，点为逗号分隔对，重复参数沿用上一指令。
private enum XPSMiniLanguage {
    struct Result {
        var path: CGMutablePath
        var fillRule: CGPathFillRule
        var hasError: Bool
    }

    static let maxTokens = 200_000
    private static let validCommands: Set<String> = ["F", "M", "m", "L", "l", "H", "h", "V", "v", "C", "c", "S", "s", "Q", "q", "A", "a", "Z", "z"]

    static func parse(_ text: String) -> Result {
        let path = CGMutablePath()
        var fillRule: CGPathFillRule = .evenOdd
        var hasError = false
        var current = CGPoint.zero
        var smooth = CGPoint.zero
        var smoothValid = false
        var lastCommand = ""

        var tokens: [String] = []
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character.isASCII, character.isLetter {
                tokens.append(String(character))
                index += 1
            } else if "0123456789.+-eE".contains(character) {
                var end = index
                while end < characters.count, "0123456789.+-eE".contains(characters[end]) { end += 1 }
                tokens.append(String(characters[index..<end]))
                index = end
            } else {
                index += 1
            }
        }
        if tokens.count > maxTokens {
            tokens = Array(tokens.prefix(maxTokens))
            hasError = true
        }

        var cursor = 0
        while cursor < tokens.count {
            let token = tokens[cursor]
            let command: String
            if let first = token.first, "0123456789.+-".contains(first) {
                command = lastCommand // 数字重复上一指令
            } else {
                command = String(token.first ?? " ")
                cursor += 1
            }
            guard !command.isEmpty, Self.validCommands.contains(command) else {
                // 非法命令或没有起始命令的数字：立刻终止本条路径，避免原位死循环。
                return Result(path: path, fillRule: fillRule, hasError: true)
            }
            smoothValid = (command == "C" || command == "c" || command == "S" || command == "s") ? smoothValid : false
            if !smoothValid { smooth = .zero }

            func numbers(_ count: Int) -> [CGFloat]? {
                guard cursor + count <= tokens.count else { return nil }
                var values: [CGFloat] = []
                for offset in 0..<count {
                    guard let value = Double(tokens[cursor + offset]), value.isFinite else { return nil }
                    values.append(CGFloat(value))
                }
                cursor += count
                return values
            }

            func failed() -> Result {
                Result(path: path, fillRule: fillRule, hasError: true)
            }

            switch command {
            case "F":
                guard let values = numbers(1) else { return failed() }
                fillRule = values[0] == 0 ? .evenOdd : .winding
            case "M":
                guard let values = numbers(2) else { return failed() }
                current = CGPoint(x: values[0], y: values[1])
                path.move(to: current)
            case "m":
                guard let values = numbers(2) else { return failed() }
                current = CGPoint(x: current.x + values[0], y: current.y + values[1])
                path.move(to: current)
            case "L":
                guard let values = numbers(2) else { return failed() }
                current = CGPoint(x: values[0], y: values[1])
                path.addLine(to: current)
            case "l":
                guard let values = numbers(2) else { return failed() }
                current = CGPoint(x: current.x + values[0], y: current.y + values[1])
                path.addLine(to: current)
            case "H":
                guard let values = numbers(1) else { return failed() }
                current.x = values[0]
                path.addLine(to: current)
            case "h":
                guard let values = numbers(1) else { return failed() }
                current.x += values[0]
                path.addLine(to: current)
            case "V":
                guard let values = numbers(1) else { return failed() }
                current.y = values[0]
                path.addLine(to: current)
            case "v":
                guard let values = numbers(1) else { return failed() }
                current.y += values[0]
                path.addLine(to: current)
            case "C":
                guard let values = numbers(6) else { return failed() }
                path.addCurve(to: CGPoint(x: values[4], y: values[5]),
                              control1: CGPoint(x: values[0], y: values[1]),
                              control2: CGPoint(x: values[2], y: values[3]))
                smooth = CGPoint(x: values[4] - values[2], y: values[5] - values[3])
                smoothValid = true
                current = CGPoint(x: values[4], y: values[5])
            case "c":
                guard let values = numbers(6) else { return failed() }
                let end = CGPoint(x: current.x + values[4], y: current.y + values[5])
                path.addCurve(to: end,
                              control1: CGPoint(x: current.x + values[0], y: current.y + values[1]),
                              control2: CGPoint(x: current.x + values[2], y: current.y + values[3]))
                smooth = CGPoint(x: end.x - (current.x + values[2]), y: end.y - (current.y + values[3]))
                smoothValid = true
                current = end
            case "S":
                guard let values = numbers(4) else { return failed() }
                let control1 = CGPoint(x: current.x + smooth.x, y: current.y + smooth.y)
                path.addCurve(to: CGPoint(x: values[2], y: values[3]),
                              control1: control1, control2: CGPoint(x: values[0], y: values[1]))
                smooth = CGPoint(x: values[2] - values[0], y: values[3] - values[1])
                smoothValid = true
                current = CGPoint(x: values[2], y: values[3])
            case "s":
                guard let values = numbers(4) else { return failed() }
                let end = CGPoint(x: current.x + values[2], y: current.y + values[3])
                let control2 = CGPoint(x: current.x + values[0], y: current.y + values[1])
                let control1 = CGPoint(x: current.x + smooth.x, y: current.y + smooth.y)
                path.addCurve(to: end, control1: control1, control2: control2)
                smooth = CGPoint(x: end.x - control2.x, y: end.y - control2.y)
                smoothValid = true
                current = end
            case "Q":
                guard let values = numbers(4) else { return failed() }
                path.addQuadCurve(to: CGPoint(x: values[2], y: values[3]), control: CGPoint(x: values[0], y: values[1]))
                current = CGPoint(x: values[2], y: values[3])
            case "q":
                guard let values = numbers(4) else { return failed() }
                let control = CGPoint(x: current.x + values[0], y: current.y + values[1])
                current = CGPoint(x: current.x + values[2], y: current.y + values[3])
                path.addQuadCurve(to: current, control: control)
            case "A", "a":
                guard let values = numbers(7) else { return failed() }
                let end = command == "A"
                    ? CGPoint(x: values[5], y: values[6])
                    : CGPoint(x: current.x + values[5], y: current.y + values[6])
                XPSArc.add(to: path, from: current, to: end,
                           rx: values[0], ry: values[1], rotation: values[2],
                           largeArc: values[3] != 0, clockwise: values[4] != 0)
                current = end
            case "Z", "z":
                path.closeSubpath()
            default:
                return failed()
            }
            // M/m 后的连续坐标对按隐式 L/l 处理；Z 后不接受孤立数字，以免再次落入 Z 分支不消耗 token。
            lastCommand = command == "M" ? "L" : (command == "m" ? "l" : (command == "Z" || command == "z" ? "" : command))
        }
        return Result(path: path, fillRule: fillRule, hasError: hasError)
    }
}

// MARK: - 椭圆弧

/// 端点参数化 → 中心参数化的椭圆弧（SVG 附录算法），供 mini-language A/a 与 ArcSegment 共用。
private enum XPSArc {
    static func add(to path: CGMutablePath, from current: CGPoint, to end: CGPoint,
                    rx: Double, ry: Double, rotation: Double, largeArc: Bool, clockwise: Bool) {
        var rx = abs(rx), ry = abs(ry)
        guard rx.isFinite, ry.isFinite, rotation.isFinite,
              current.x.isFinite, current.y.isFinite, end.x.isFinite, end.y.isFinite,
              rx > 0.001, ry > 0.001, current != end else {
            path.addLine(to: end)
            return
        }
        let angle = rotation * .pi / 180
        let cosA = cos(angle), sinA = sin(angle)
        // F.6.5.1：中点差旋转到椭圆坐标系。
        let dx = (current.x - end.x) / 2
        let dy = (current.y - end.y) / 2
        let x1t = cosA * dx + sinA * dy
        let y1t = -sinA * dx + cosA * dy
        // F.6.6.2：半径放大到可行。
        let lambda = (x1t * x1t) / (rx * rx) + (y1t * y1t) / (ry * ry)
        if lambda > 1 {
            let scale = sqrt(lambda)
            rx *= scale
            ry *= scale
        }
        guard rx.isFinite, ry.isFinite else {
            path.addLine(to: end)
            return
        }
        // F.6.5.2：中心（椭圆坐标系）。
        let numerator = rx * rx * ry * ry - rx * rx * y1t * y1t - ry * ry * x1t * x1t
        let denominator = rx * rx * y1t * y1t + ry * ry * x1t * x1t
        guard denominator > 0, denominator.isFinite, numerator.isFinite else {
            path.addLine(to: end)
            return
        }
        // W3C F.6.5.2：中心符号由 large-arc 与 sweep 标志组合决定。
        var coefficient = sqrt(max(0, numerator / denominator))
        if largeArc == clockwise { coefficient = -coefficient }
        let cxt = coefficient * (rx * y1t) / ry
        let cyt = coefficient * -(ry * x1t) / rx
        // F.6.5.3：中心旋转回用户坐标系。
        let cx = cosA * cxt - sinA * cyt + (current.x + end.x) / 2
        let cy = sinA * cxt + cosA * cyt + (current.y + end.y) / 2
        // F.6.5.4：起止角（y 向下约定：正角度方向即视觉顺时针）。
        func angleBetween(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let det = ux * vy - uy * vx
            let sign: Double = det < 0 ? -1 : 1
            let magU = sqrt(ux * ux + uy * uy)
            let magV = sqrt(vx * vx + vy * vy)
            guard magU > 0, magV > 0 else { return 0 }
            var cosine = (ux * vx + uy * vy) / (magU * magV)
            cosine = min(1, max(-1, cosine))
            return sign * acos(cosine)
        }
        let ux = (x1t - cxt) / rx, uy = (y1t - cyt) / ry
        let vx = (-x1t - cxt) / rx, vy = (-y1t - cyt) / ry
        let theta1 = angleBetween(1, 0, ux, uy)
        // W3C：sweep=1（顺时针）⇒ 扫掠角取正；sweep=0 ⇒ 取负。
        var dTheta = angleBetween(ux, uy, vx, vy)
        if clockwise, dTheta < 0 { dTheta += 2 * .pi }
        if !clockwise, dTheta > 0 { dTheta -= 2 * .pi }
        guard [cxt, cyt, cx, cy, ux, uy, vx, vy, theta1, dTheta].allSatisfy(\.isFinite) else {
            path.addLine(to: end)
            return
        }
        // 单位圆 → 用户坐标：先缩放、再旋转、后平移（concatenating 按调用顺序作用）。
        let transform = CGAffineTransform(scaleX: CGFloat(rx), y: CGFloat(ry))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: cx, y: cy))
        let arcPath = CGMutablePath()
        arcPath.addArc(center: .zero, radius: 1, startAngle: theta1, endAngle: theta1 + dTheta,
                       clockwise: dTheta < 0)
        var shapedTransform = transform
        if let shaped = arcPath.copy(using: &shapedTransform) {
            path.addPath(shaped)
        }
        path.addLine(to: end)
    }
}

// MARK: - 字体工具

private enum XPSFontTools {
    /// XPS 混淆字体（.odttf）：用部件名中的 GUID 十六进制字符 XOR 前 32 字节。
    static func deobfuscate(_ data: Data, partPath: String) -> Data {
        guard partPath.lowercased().hasSuffix(".odttf"), data.count >= 32 else { return data }
        let base = (partPath as NSString).lastPathComponent
        var hex: [Character] = []
        for character in base where character.isHexDigit {
            hex.append(character)
            if hex.count == 32 { break }
        }
        guard hex.count == 32 else { return data }
        func value(_ index: Int) -> UInt8 {
            let high = Int(String(hex[index]), radix: 16) ?? 0
            let low = Int(String(hex[index + 1]), radix: 16) ?? 0
            return UInt8(clamping: high << 4 | low)
        }
        var output = data
        for index in 0..<16 {
            output[index] ^= value(15 - index)
            output[index + 16] ^= value(15 - index)
        }
        return output
    }

    static func systemFont(hint: String, size: CGFloat) -> CTFont {
        if !hint.isEmpty {
            let candidate = CTFontCreateWithName(hint as CFString, size, nil)
            let family = CTFontCopyFamilyName(candidate) as String
            if family.localizedCaseInsensitiveContains(hint) || hint.localizedCaseInsensitiveContains(family) {
                return candidate
            }
        }
        // macOS 中文字体兜底；CoreText 对缺失字形再做逐字回退。
        return CTFontCreateWithName("PingFang SC" as CFString, size, nil)
    }
}