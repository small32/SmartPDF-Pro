import Foundation

// MARK: - XML 树

final class OFDXMLNode {
    let name: String
    var attributes: [String: String] = [:]
    var children: [OFDXMLNode] = []
    var text: String = ""

    init(name: String) { self.name = name }
}

private final class OFDTreeBuilder: NSObject, XMLParserDelegate {
    private(set) var root: OFDXMLNode?
    private var stack: [OFDXMLNode] = []

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let node = OFDXMLNode(name: OFDParser.localName(elementName))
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

// MARK: - 解析器

enum OFDParser {
    static let a4 = OFDBox(x: 0, y: 0, width: 210, height: 297)

    static func localName(_ name: String) -> String {
        name.contains(":") ? String(name.split(separator: ":", maxSplits: 1).last ?? "") : name
    }

    /// 从已解包的 OFD 目录解析整个文档；所有页按文档体出现顺序拼接。
    static func parse(packageRoot: URL, warnings: inout [String]) throws -> OFDParsedDocument {
        let rootPath = packageRoot.path
        guard let ofdXML = try readXML(packageRoot.appendingPathComponent("OFD.xml"), warnings: &warnings) else {
            throw OFDError.notOFD("包根目录缺少 OFD.xml")
        }

        var bodies: [(title: String?, docRoot: String?)] = []
        for body in children(ofdXML, "DocBody") {
            let title = children(body, "DocInfo").flatMap { children($0, "Title") }.first.map(\.text)
            bodies.append((title?.trimmingCharacters(in: .whitespacesAndNewlines),
                           children(body, "DocRoot").first?.text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        guard !bodies.isEmpty else { throw OFDError.notOFD("包内没有文档体（DocBody）") }
        reportPackageFeatures(packageRoot: packageRoot, warnings: &warnings)

        var pages: [OFDParsedPage] = []
        var titles: [String] = []
        for body in bodies {
            guard let docRoot = body.docRoot, !docRoot.isEmpty else {
                addWarning(&warnings, "文档体《\(body.title ?? "未命名")》缺少 DocRoot，已跳过。")
                titles.append(body.title ?? "")
                continue
            }
            guard let loc = resolveLoc(rootPath, packageRoot, docRoot) else {
                addWarning(&warnings, "文档根路径「\(docRoot)」越界，已跳过。")
                titles.append(body.title ?? "")
                continue
            }
            let parsed = try parseDocumentBody(docRoot: loc, packageRoot: packageRoot,
                                               pageOffset: pages.count, warnings: &warnings)
            titles.append(body.title ?? "")
            pages.append(contentsOf: parsed)
        }
        guard !pages.isEmpty else { throw OFDError.notOFD("OFD 文档不包含任何可读取的页面") }
        return OFDParsedDocument(pages: pages, titles: titles)
    }

    // MARK: Document.xml

    private static func parseDocumentBody(docRoot: URL, packageRoot: URL, pageOffset: Int,
                                          warnings: inout [String]) throws -> [OFDParsedPage] {
        let base = docRoot.deletingLastPathComponent()
        let document = try readXML(docRoot, warnings: &warnings)
        guard let document else { return [] }
        let commonData = children(document, "CommonData").first

        let defaultArea = commonData.flatMap { node in
            children(node, "PageArea").flatMap { children($0, "PhysicalBox") }.first.flatMap { box($0.text) }
        }
        let defaultCS = attr(commonData, "DefaultCS")
            ?? children(commonData, "DefaultCS").first?.text.trimmingCharacters(in: .whitespacesAndNewlines)

        var resLocs: [String] = []
        if let commonData {
            resLocs += children(commonData, "PublicRes").map(\.text)
            resLocs += children(commonData, "DocumentRes").map(\.text)
        }
        var templateDefs: [(id: String, baseLoc: String, zOrder: String?)] = []
        if let commonData {
            for node in children(commonData, "TemplatePage") {
                guard let id = attr(node, "ID"), let loc = attr(node, "BaseLoc") else { continue }
                templateDefs.append((id, loc.trimmingCharacters(in: .whitespacesAndNewlines), attr(node, "ZOrder")))
            }
        }

        var resources = OFDResources()
        resources.defaultCS = defaultCS
        for loc in resLocs {
            loadResources(into: &resources, base: base, loc: loc.trimmingCharacters(in: .whitespacesAndNewlines),
                          packageRoot: packageRoot, warnings: &warnings)
        }

        var pages: [OFDParsedPage] = []
        guard let pagesNode = children(document, "Pages").first else {
            addWarning(&warnings, "文档缺少 Pages 节点，已跳过。")
            return []
        }
        for pageRef in children(pagesNode, "Page") {
            guard let loc = attr(pageRef, "BaseLoc")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let contentURL = resolveLoc(packageRoot.path, base, loc) else {
                addWarning(&warnings, "页「\(attr(pageRef, "ID") ?? "?")」的内容路径缺失或越界，已跳过。")
                continue
            }
            guard let pageObject = try readXML(contentURL, warnings: &warnings) else {
                addWarning(&warnings, "页「\(attr(pageRef, "ID") ?? "?")」内容文件缺失或无法读取，已跳过。")
                continue
            }
            let pageNumber = pageOffset + pages.count + 1
            let page = parsePageObject(pageObject, pageNumber: pageNumber, warnings: &warnings)

            // 页级资源在文档资源之上合并。
            var merged = resources
            for resLoc in page.pageRes {
                loadResources(into: &merged, base: contentURL.deletingLastPathComponent(),
                              loc: resLoc, fallbackBase: base,
                              packageRoot: packageRoot, warnings: &warnings,
                              pageNumber: pageNumber)
            }

            // 模板页引用：按 ZOrder 分为背景与前景，同时按引用顺序记录模板显式区域。
            var bg: [OFDPageObject] = []
            var fg: [OFDPageObject] = []
            var templateAreas: [OFDBox] = []
            for ref in page.templates {
                guard let def = templateDefs.first(where: { $0.id == ref.templateID }) else {
                    addWarning(&warnings, "页「\(attr(pageRef, "ID") ?? "?")」引用的模板 \(ref.templateID) 未定义，已跳过。")
                    continue
                }
                guard let tplURL = resolveLoc(packageRoot.path, base, def.baseLoc),
                      let tplNode = try readXML(tplURL, warnings: &warnings) else {
                    addWarning(&warnings, "模板 \(ref.templateID) 的内容文件缺失，已跳过。")
                    continue
                }
                let tpl = parsePageObject(tplNode, pageNumber: pageNumber, warnings: &warnings)
                if let area = tpl.area { templateAreas.append(area) }
                let zOrder = ref.zOrder ?? def.zOrder
                if zOrder?.lowercased() == "foreground" { fg.append(tpl) } else { bg.append(tpl) }
            }

            let rawArea = page.area ?? templateAreas.first ?? defaultArea
            pages.append(OFDParsedPage(area: validatedArea(rawArea, warnings: &warnings),
                                       page: page, backgroundTemplates: bg, foregroundTemplates: fg,
                                       resources: merged))
        }
        return pages
    }

    private static func parsePageObject(_ node: OFDXMLNode, pageNumber: Int?, warnings: inout [String]) -> OFDPageObject {
        // 先递归扫描页树中的渐变/批注/签名等特性节点，避免静默丢失。
        scanUnsupportedFeatureNodes(node, pageNumber: pageNumber, warnings: &warnings)
        var templates: [OFDTemplateRef] = []
        for t in children(node, "Template") {
            guard let id = attr(t, "TemplateID") else { continue }
            templates.append(OFDTemplateRef(templateID: id, zOrder: attr(t, "ZOrder")))
        }
        let area = children(node, "Area").flatMap { children($0, "PhysicalBox") }.first.flatMap { box($0.text) }
        let pageRes = children(node, "PageRes").map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let knownPageChildren: Set<String> = ["Template", "Area", "PageRes", "Content"]
        for child in node.children where !knownPageChildren.contains(child.name) {
            if let issue = featureIssue(for: child) {
                addFeatureWarning(&warnings, pageNumber: pageNumber, issue)
            } else {
                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                  "页面包含暂不支持的元素 <\(child.name)>，已忽略。")
            }
        }

        var layers: [OFDLayer] = []
        if let content = children(node, "Content").first {
            for layerNode in children(content, "Layer") {
                layers.append(OFDLayer(type: attr(layerNode, "Type") ?? "Body",
                                       drawParam: attr(layerNode, "DrawParam"),
                                       objects: parseBlocks(layerNode.children, pageNumber: pageNumber, warnings: &warnings)))
            }
            for other in content.children where other.name != "Layer" {
                if let issue = featureIssue(for: other) {
                    addFeatureWarning(&warnings, pageNumber: pageNumber, issue)
                } else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber,
                                      "Content 包含暂不支持的节点 <\(other.name)>，已忽略。")
                }
            }
        }
        return OFDPageObject(templates: templates, area: area, pageRes: pageRes, layers: layers)
    }

    private static let maxPatternDepth = 16

    private static func parseBlocks(_ nodes: [OFDXMLNode], pageNumber: Int? = nil,
                                    warnings: inout [String], depth: Int = 0) -> [OFDPageBlock] {
        guard depth <= maxPatternDepth else {
            addFeatureWarning(&warnings, pageNumber: pageNumber, "图案填充嵌套超过安全深度，已跳过更深层内容。")
            return []
        }
        var result: [OFDPageBlock] = []
        for node in nodes {
            if bool(attr(node, "Visible")) == false { continue }
            switch node.name {
            case "TextObject": result.append(.text(parseTextObject(node, pageNumber: pageNumber, warnings: &warnings, depth: depth)))
            case "PathObject": result.append(.path(parsePathObject(node, pageNumber: pageNumber, warnings: &warnings, depth: depth)))
            case "ImageObject": result.append(.image(parseImageObject(node, pageNumber: pageNumber, warnings: &warnings)))
            case "CompositeObject": result.append(.composite(parseCompositeObject(node, pageNumber: pageNumber, warnings: &warnings)))
            case "Container", "PageBlock":
                result.append(.group(parseBlocks(node.children, pageNumber: pageNumber, warnings: &warnings, depth: depth + 1)))
            default:
                if let issue = featureIssue(for: node) {
                    addFeatureWarning(&warnings, pageNumber: pageNumber, issue)
                } else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber,
                                      "页面包含暂不支持的图元 <\(node.name)>，已跳过。")
                }
            }
        }
        return result
    }

    /// 识别当前渲染器尚未实现的 OFD 特性节点（名称来自规范扩展/标注、渐变及签章数据）。
    private static func featureIssue(for node: OFDXMLNode) -> String? {
        let lower = node.name.lowercased()
        if ["pattern", "gouraudshd", "lagouraudshd", "lagourandshd"].contains(lower) { return nil }
        if lower.contains("gradient") || lower.contains("shading") || lower.contains("gouraud") {
            return "渐变对象 <\(node.name)> 暂不支持渲染，已忽略。"
        }
        if lower.contains("pattern") {
            return "图案填充对象 <\(node.name)> 暂不支持渲染，已忽略。"
        }
        if lower.contains("annot") {
            return "批注/注释对象 <\(node.name)> 暂不支持渲染，已忽略。"
        }
        if lower.hasPrefix("sign") || lower.contains("signature") || lower.contains("seal") {
            return "签名/签章对象 <\(node.name)> 暂不支持验证或渲染，已忽略。"
        }
        return nil
    }

    private static func scanUnsupportedFeatureNodes(_ node: OFDXMLNode, pageNumber: Int?,
                                                    warnings: inout [String]) {
        if let issue = featureIssue(for: node) {
            // 容器节点（如 Annots/Clips）只报告一次，避免父包装与子节点重复计数。
            addFeatureWarning(&warnings, pageNumber: pageNumber, issue)
            return
        }
        for child in node.children {
            scanUnsupportedFeatureNodes(child, pageNumber: pageNumber, warnings: &warnings)
        }
    }

    /// 已知对象只消费白名单中的子元素；其余内容（如 Clips/Clip、蒙版、未知附加信息）显式告警，禁止静默忽略。
    private static func reportUnconsumedChildren(of node: OFDXMLNode, consumed: Set<String>,
                                                 pageNumber: Int?, warnings: inout [String]) {
        for child in node.children where !consumed.contains(child.name) {
            if let issue = featureIssue(for: child) {
                addFeatureWarning(&warnings, pageNumber: pageNumber, issue)
            } else {
                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                  "\(node.name) 包含暂不支持的子元素 <\(child.name)>，已忽略。")
            }
        }
    }

    private static func addFeatureWarning(_ warnings: inout [String], pageNumber: Int?, _ message: String) {
        let prefix = pageNumber.map { "第 \($0) 页：" } ?? ""
        addWarning(&warnings, prefix + message)
    }

    /// 检测 OFD 容器中的电子签章/批注数据文件；当前只读页面内容，不验证签名也不渲染批注外观。
    private static func reportPackageFeatures(packageRoot: URL, warnings: inout [String]) {
        guard let enumerator = FileManager.default.enumerator(
            at: packageRoot, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var signCandidates: [String] = []
        var annotCandidates: [String] = []
        let rootPath = packageRoot.standardizedFileURL.path
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
            let components = relative.lowercased().split(separator: "/").map(String.init)
            guard let file = components.last else { continue }
            // 按规范 Signs 目录与签名清单/签名后缀识别签章，兼容嵌套 Signs 组件；
            // 不按任意文件名子串猜测，避免 design.png 等普通资源误报签章。
            if components.contains("signs") || file == "signatures.xml"
                || file.hasSuffix(".sig") || file.hasSuffix(".p7s") {
                signCandidates.append(relative)
            }
            if components.contains(where: { $0.contains("annot") }) {
                annotCandidates.append(relative)
            }
        }
        let signFile = signCandidates.sorted {
            let lhs = $0.lowercased(), rhs = $1.lowercased()
            let lhsManifest = lhs == "signatures.xml" || lhs.hasSuffix("/signatures.xml")
            let rhsManifest = rhs == "signatures.xml" || rhs.hasSuffix("/signatures.xml")
            return lhsManifest != rhsManifest ? lhsManifest : $0 < $1
        }.first
        let annotFile = annotCandidates.sorted().first
        if let signFile {
            addWarning(&warnings, "OFD 包包含电子签章/签名数据（\(signFile)），当前版本未验证签名有效性或签章外观，已忽略签章处理。")
        }
        if let annotFile {
            addWarning(&warnings, "OFD 包包含批注/注释数据（\(annotFile)），当前版本未渲染批注/注释外观，已忽略。")
        }
    }

    private static func parseTextObject(_ node: OFDXMLNode, pageNumber: Int?,
                                        warnings: inout [String], depth: Int = 0) -> OFDTextObject {
        reportUnconsumedChildren(of: node, consumed: ["TextCode", "CGTransform", "FillColor", "StrokeColor", "Clips"],
                                 pageNumber: pageNumber, warnings: &warnings)
        if let readDirection = attr(node, "ReadDirection"),
           double(readDirection) != 0 {
            addFeatureWarning(&warnings, pageNumber: pageNumber,
                              "文字阅读方向 ReadDirection=\(readDirection.trimmingCharacters(in: .whitespacesAndNewlines)) 暂不支持，已按水平方向近似。")
        }
        let cgNodes = children(node, "CGTransform")
        let transforms: [OFDCGTransform] = cgNodes.map { cg in
            let glyphText = children(cg, "Glyphs").first?.text ?? ""
            let glyphs = glyphText.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { Int($0) ?? -1 }
            return OFDCGTransform(
                codePosition: int(attr(cg, "CodePosition")) ?? -1,
                codeCount: Int(attr(cg, "CodeCount") ?? "1") ?? 0,
                glyphCount: Int(attr(cg, "GlyphCount") ?? "1") ?? 0,
                glyphs: glyphs
            )
        }
        var codes: [OFDTextCode] = []
        for c in children(node, "TextCode") {
            let dx = attr(c, "DeltaX") ?? "", dy = attr(c, "DeltaY") ?? ""
            let xSteps = parseDeltas(dx), ySteps = parseDeltas(dy)
            if (!dx.isEmpty && xSteps.isEmpty) || (!dy.isEmpty && ySteps.isEmpty) {
                addFeatureWarning(&warnings, pageNumber: pageNumber, "文字位移序列无效或过长，已忽略异常方向的位移。")
            }
            codes.append(OFDTextCode(x: double(attr(c, "X")), y: double(attr(c, "Y")),
                                     deltaX: xSteps, deltaY: ySteps, text: c.text))
        }
        return OFDTextObject(boundary: box(attr(node, "Boundary")) ?? .init(x: 0, y: 0, width: 0, height: 0),
                             ctm: array(attr(node, "CTM")),
                             drawParam: attr(node, "DrawParam"),
                             alpha: double(attr(node, "Alpha")),
                             font: attr(node, "Font") ?? "",
                             size: double(attr(node, "Size")) ?? 0,
                             lineWidth: double(attr(node, "LineWidth")),
                             stroke: bool(attr(node, "Stroke")),
                             fill: bool(attr(node, "Fill")),
                             hScale: double(attr(node, "HScale")),
                             charDirection: double(attr(node, "CharDirection")),
                             hasGlyphTransform: !transforms.isEmpty,
                             fillColor: node.children.first(where: { $0.name == "FillColor" }).map {
                                 parseColor($0, pageNumber: pageNumber, warnings: &warnings, depth: depth)
                             },
                             strokeColor: node.children.first(where: { $0.name == "StrokeColor" }).map {
                                 parseColor($0, pageNumber: pageNumber, warnings: &warnings, depth: depth)
                             },
                             textCodes: codes,
                             clips: parseClips(node, objectKind: "TextObject", pageNumber: pageNumber, warnings: &warnings),
                             cgTransforms: transforms)
    }

    private static func parsePathObject(_ node: OFDXMLNode, pageNumber: Int?,
                                        warnings: inout [String], depth: Int = 0) -> OFDPathObject {
        reportUnconsumedChildren(of: node, consumed: ["FillColor", "StrokeColor", "AbbreviatedData", "Clips"],
                                 pageNumber: pageNumber, warnings: &warnings)
        return OFDPathObject(boundary: box(attr(node, "Boundary")) ?? .init(x: 0, y: 0, width: 0, height: 0),
                      ctm: array(attr(node, "CTM")),
                      drawParam: attr(node, "DrawParam"),
                      alpha: double(attr(node, "Alpha")),
                      lineWidth: double(attr(node, "LineWidth")),
                      cap: attr(node, "Cap"),
                      join: attr(node, "Join"),
                      miterLimit: double(attr(node, "MiterLimit")),
                      dashOffset: double(attr(node, "DashOffset")),
                      dashPattern: array(attr(node, "DashPattern")),
                      stroke: bool(attr(node, "Stroke")),
                      fill: bool(attr(node, "Fill")),
                      rule: attr(node, "Rule"),
                      fillColor: node.children.first(where: { $0.name == "FillColor" }).map {
                          parseColor($0, pageNumber: pageNumber, warnings: &warnings, depth: depth)
                      },
                      strokeColor: node.children.first(where: { $0.name == "StrokeColor" }).map {
                          parseColor($0, pageNumber: pageNumber, warnings: &warnings, depth: depth)
                      },
                      abbreviatedData: children(node, "AbbreviatedData").first?.text
                          .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                      clips: parseClips(node, objectKind: "PathObject", pageNumber: pageNumber, warnings: &warnings))
    }

    private static func parseCompositeObject(_ node: OFDXMLNode, pageNumber: Int?,
                                               warnings: inout [String]) -> OFDCompositeObject {
        // 组合图元本体由 ResourceID 引用的 CompositeGraphicUnit 提供；Clips 已接入真实裁剪，其余子节点仍告警。
        reportUnconsumedChildren(of: node, consumed: ["Clips"], pageNumber: pageNumber, warnings: &warnings)
        let res = attr(node, "ResourceID") ?? ""
        let boxValue = box(attr(node, "Boundary") ?? attr(node, "BoundBox")) ?? .init(x: 0, y: 0, width: 0, height: 0)
        if res.isEmpty {
            // 资源存在性在渲染阶段按页资源合并结果再判断；缺 ResourceID 时解析期即明确告警。
            addFeatureWarning(&warnings, pageNumber: pageNumber,
                              "复合对象缺少 ResourceID，无法解析复合图形单元，已跳过。")
        }
        return OFDCompositeObject(resourceID: res, boundary: boxValue,
                                  ctm: array(attr(node, "CTM")), alpha: double(attr(node, "Alpha")),
                                  drawParam: attr(node, "DrawParam"),
                                  clips: parseClips(node, objectKind: "CompositeObject", pageNumber: pageNumber, warnings: &warnings))
    }

    private static func parseImageObject(_ node: OFDXMLNode, pageNumber: Int?,
                                         warnings: inout [String]) -> OFDImageObject {
        // ImageObject 属性已消费；Clips 已接入真实裁剪，其他子元素（如蒙版）仍必须报告。
        reportUnconsumedChildren(of: node, consumed: ["Clips"], pageNumber: pageNumber, warnings: &warnings)
        // 不同产线对图像边界使用 BoundBox 或 Boundary，两种都接受。
        let boxText = attr(node, "BoundBox") ?? attr(node, "Boundary")
        return OFDImageObject(boundary: box(boxText) ?? .init(x: 0, y: 0, width: 0, height: 0),
                              ctm: array(attr(node, "CTM")),
                              alpha: double(attr(node, "Alpha")),
                              resourceID: attr(node, "ResourceID") ?? attr(node, "ResID") ?? "",
                              clips: parseClips(node, objectKind: "ImageObject", pageNumber: pageNumber, warnings: &warnings))
    }

    /// 解析对象下的 `<Clips><Clip><Area>…`：规范 8.4/表33，多个 Clip 求交，Clip 内多 Area 求并，
    /// Area 可含 Path 或 Text；Path 使用 Area CTM → Path CTM → Path Boundary → 对象 Boundary。
    private static func parseClips(_ node: OFDXMLNode, objectKind: String, pageNumber: Int?,
                                   warnings: inout [String]) -> [OFDClip] {
        var clips: [OFDClip] = []
        for clipsNode in children(node, "Clips") {
            for (clipIndex, clipNode) in children(clipsNode, "Clip").enumerated() {
                var areas: [OFDClipArea] = []
                for areaNode in children(clipNode, "Area") {
                    let areaCTM = array(attr(areaNode, "CTM"))
                    if let pathNode = children(areaNode, "Path").first ?? children(areaNode, "PathObject").first {
                        let data = children(pathNode, "AbbreviatedData").first?.text
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        guard !data.isEmpty else {
                            addFeatureWarning(&warnings, pageNumber: pageNumber,
                                              "\(objectKind) 的 Clip[\(clipIndex + 1)] 含空路径裁剪区域，已忽略该 Area。")
                            continue
                        }
                        areas.append(OFDClipArea(
                            ctm: areaCTM,
                            path: OFDClipPath(
                                ctm: array(attr(pathNode, "CTM")),
                                boundary: box(attr(pathNode, "Boundary") ?? attr(pathNode, "BoundBox")),
                                abbreviatedData: data,
                                rule: attr(pathNode, "Rule")
                            ),
                            text: nil
                        ))
                    } else if let textNode = children(areaNode, "Text").first ?? children(areaNode, "TextObject").first {
                        let boxValue = box(attr(textNode, "Boundary") ?? attr(textNode, "BoundBox"))
                            ?? box(attr(areaNode, "Boundary")) ?? box(attr(areaNode, "BoundBox"))
                        guard let boxValue, boxValue.width > 0, boxValue.height > 0 else {
                            addFeatureWarning(&warnings, pageNumber: pageNumber,
                                              "\(objectKind) 的 Clip[\(clipIndex + 1)] 含无边界文字裁剪区域，已忽略该 Area。")
                            continue
                        }
                        guard children(textNode, "Clips").isEmpty else {
                            addFeatureWarning(&warnings, pageNumber: pageNumber, "文字裁剪区域包含嵌套裁剪，已忽略该 Area。")
                            continue
                        }
                        var text = parseTextObject(textNode, pageNumber: pageNumber, warnings: &warnings)
                        text.boundary = boxValue
                        areas.append(OFDClipArea(ctm: areaCTM, path: nil, text: text))
                    } else if let boundary = box(attr(areaNode, "Boundary") ?? attr(areaNode, "BoundBox")),
                              let data = children(areaNode, "AbbreviatedData").first?.text
                                .trimmingCharacters(in: .whitespacesAndNewlines), !data.isEmpty {
                        areas.append(OFDClipArea(ctm: areaCTM,
                                                 path: OFDClipPath(ctm: nil, boundary: boundary, abbreviatedData: data, rule: attr(areaNode, "Rule")),
                                                 text: nil))
                    } else {
                        addFeatureWarning(&warnings, pageNumber: pageNumber,
                                          "\(objectKind) 的 Clip[\(clipIndex + 1)] 含暂不支持的 Area 几何或空裁剪区域，已忽略该 Clip。")
                    }
                }
                if !areas.isEmpty { clips.append(OFDClip(areas: areas)) }
            }
        }
        return clips
    }

    private static func parseColor(_ node: OFDXMLNode, pageNumber: Int? = nil,
                                   warnings: inout [String], depth: Int = 0,
                                   allowComplex: Bool = true) -> OFDColor {
        let alpha = double(node.attributes["Alpha"])
        let base = OFDColor(values: array(node.attributes["Value"]) ?? [],
                            colorSpace: node.attributes["ColorSpace"], alpha: alpha,
                            index: int(node.attributes["Index"]))
        guard allowComplex else { return base }
        if let gNode = node.children.first(where: { $0.name == "AxialShd" || $0.name == "RadialShd" }) {
            return OFDColor(values: [], colorSpace: node.attributes["ColorSpace"], alpha: alpha,
                            gradient: parseGradient(gNode, pageNumber: pageNumber, warnings: &warnings, depth: depth))
        }
        if let patternNode = children(node, "Pattern").first {
            return OFDColor(values: [], colorSpace: node.attributes["ColorSpace"], alpha: alpha,
                            pattern: parsePattern(patternNode, pageNumber: pageNumber, warnings: &warnings, depth: depth))
        }
        if let meshNode = node.children.first(where: {
            $0.name == "GouraudShd" || $0.name == "LaGouraudShd" || $0.name == "LaGourandShd"
        }) {
            let lattice = meshNode.name != "GouraudShd"
            return OFDColor(values: [], colorSpace: node.attributes["ColorSpace"], alpha: alpha,
                            mesh: parseMesh(meshNode, lattice: lattice, pageNumber: pageNumber,
                                            warnings: &warnings, depth: depth))
        }
        return base
    }

    /// GB/T 33190 8.3.4：Color 内嵌 AxialShd/RadialShd，多个 Segment 的 Position 缺省时均匀分布。
    private static func parseGradient(_ node: OFDXMLNode, pageNumber: Int? = nil,
                                      warnings: inout [String], depth: Int = 0) -> OFDGradientSpec {
        let isAxial = node.name == "AxialShd"
        func point(_ key: String, fallback: [Double]) -> [Double] {
            guard let raw = attr(node, key) else {
                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                  "渐变缺少 \(key)，已按默认起止点处理。")
                return fallback
            }
            guard let values = array(raw), values.count == 2 else {
                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                  "渐变 \(key)=\(raw) 无效，已按默认起止点处理。")
                return fallback
            }
            return values
        }
        let start = point("StartPoint", fallback: [0, 0])
        let end = point("EndPoint", fallback: [1, 0])
        let segmentNodes = children(node, "Segment")
        let rawPositions = segmentNodes.map { double(attr($0, "Position")) }
        var stops: [OFDGradientSpec.Stop] = []
        for (index, segment) in segmentNodes.enumerated() {
            guard let colorNode = children(segment, "Color").first else { continue }
            let color = parseColor(colorNode, pageNumber: pageNumber, warnings: &warnings, depth: depth, allowComplex: false)
            let fallback = segmentNodes.count > 1 ? Double(index) / Double(segmentNodes.count - 1) : 0
            // 规范：Position 超出 [0,1] 时按未设置处理，而非钳位到端点。
            let position: Double
            if let raw = rawPositions[index], raw.isFinite, (0...1).contains(raw) {
                position = raw
            } else {
                position = fallback
            }
            stops.append(.init(position: position, color: color))
        }
        stops.sort { $0.position < $1.position }
        let extend = Int(attr(node, "Extend") ?? "0") ?? 0
        let mapType = attr(node, "MapType") ?? "Direct"
        let mapUnit = double(attr(node, "MapUnit"))
        if isAxial {
            return OFDGradientSpec(kind: .axial, startPoint: start, endPoint: end,
                                   extend: extend, mapType: mapType, mapUnit: mapUnit, stops: stops)
        }
        return OFDGradientSpec(
            kind: .radial, startPoint: start, endPoint: end,
            startRadius: max(0, double(attr(node, "StartRadius")) ?? 0),
            endRadius: max(0, double(attr(node, "EndRadius")) ?? 0),
            eccentricity: double(attr(node, "Eccentricity")) ?? 0,
            angle: double(attr(node, "Angle")) ?? 0,
            extend: extend, mapType: mapType, mapUnit: mapUnit, stops: stops
        )
    }

    /// GB/T 33190 8.3.3 底纹：CellContent 使用独立左上原点、毫米、y 向下坐标系。
    private static func parsePattern(_ node: OFDXMLNode, pageNumber: Int?, warnings: inout [String],
                                     depth: Int) -> OFDPatternSpec {
        let width = double(attr(node, "Width")) ?? 0
        let height = double(attr(node, "Height")) ?? 0
        if !(width > 0 && height > 0) {
            addFeatureWarning(&warnings, pageNumber: pageNumber, "图案填充的 Width/Height 缺失或无效，已跳过该填充。")
        }
        func legalStep(_ raw: Double?, fallback: Double) -> Double {
            guard let raw, raw.isFinite, raw >= fallback, raw > 0 else { return fallback }
            return raw
        }
        let xStep = legalStep(double(attr(node, "XStep")), fallback: width)
        let yStep = legalStep(double(attr(node, "YStep")), fallback: height)
        let reflectMethod = attr(node, "ReflectMethod") ?? "Normal"
        let relativeTo = attr(node, "RelativeTo") ?? "Object"
        var ctm: [Double]?
        if let rawCTM = attr(node, "CTM"), !rawCTM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let parsed = array(rawCTM), parsed.count == 6 {
                ctm = parsed
            } else {
                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                  "图案填充的 CTM 需为 6 个有限数值，已按单位矩阵处理。")
            }
        }
        var blocks: [OFDPageBlock] = []
        if let content = children(node, "CellContent").first {
            if depth >= maxPatternDepth {
                addFeatureWarning(&warnings, pageNumber: pageNumber, "图案填充嵌套超过安全深度，已跳过更深层内容。")
            } else {
                blocks = parseBlocks(content.children, pageNumber: pageNumber, warnings: &warnings, depth: depth + 1)
            }
        } else {
            addFeatureWarning(&warnings, pageNumber: pageNumber, "图案填充缺少 CellContent，已跳过该填充。")
        }
        if blocks.isEmpty {
            addFeatureWarning(&warnings, pageNumber: pageNumber, "图案填充的 CellContent 不包含可绘制内容，已跳过该填充。")
        }
        return OFDPatternSpec(width: width, height: height, xStep: xStep, yStep: yStep,
                              reflectMethod: reflectMethod, relativeTo: relativeTo, ctm: ctm, blocks: blocks)
    }

    /// GB/T 33190 8.3.4.4/8.3.4.5：高洛德三角网格与格构网格渐变。
    private static func parseMesh(_ node: OFDXMLNode, lattice: Bool, pageNumber: Int?,
                                  warnings: inout [String], depth: Int) -> OFDMeshSpec {
        var points: [OFDMeshPoint] = []
        for pointNode in children(node, "Point") {
            guard let x = double(attr(pointNode, "X")), let y = double(attr(pointNode, "Y")),
                  let colorNode = children(pointNode, "Color").first else {
                addFeatureWarning(&warnings, pageNumber: pageNumber, "网格渐变控制点缺少有效坐标或颜色，已忽略该点。")
                continue
            }
            if colorNode.children.contains(where: { $0.name == "Pattern" || $0.name == "GouraudShd"
                || $0.name == "LaGouraudShd" || $0.name == "LaGourandShd" || $0.name == "AxialShd" || $0.name == "RadialShd" }) {
                addFeatureWarning(&warnings, pageNumber: pageNumber, "网格渐变控制点必须使用基本颜色，复杂颜色已按黑色处理。")
            }
            let color = parseColor(colorNode, pageNumber: pageNumber, warnings: &warnings, depth: depth, allowComplex: false)
            var edgeFlag = int(attr(pointNode, "EdgeFlag")) ?? 0
            if !(0...2).contains(edgeFlag) {
                addFeatureWarning(&warnings, pageNumber: pageNumber, "网格渐变控制点 EdgeFlag=\(edgeFlag) 无效，已按 0 处理。")
                edgeFlag = 0
            }
            points.append(OFDMeshPoint(x: x, y: y, color: color, edgeFlag: edgeFlag))
        }
        let extend = (int(attr(node, "Extend")) ?? 0) == 1
        let backColor = children(node, "BackColor").first.map {
            parseColor($0, pageNumber: pageNumber, warnings: &warnings, depth: depth, allowComplex: false)
        }
        let verticesPerRow = lattice ? int(attr(node, "VerticesPerRow")) : nil
        return OFDMeshSpec(kind: lattice ? .lattice : .gouraud, points: points, extend: extend,
                           backColor: backColor, verticesPerRow: verticesPerRow)
    }

    // MARK: 资源文件

    private static func loadResources(into resources: inout OFDResources, base: URL, loc: String,
                                      fallbackBase: URL? = nil,
                                      packageRoot: URL, warnings: inout [String],
                                      pageNumber: Int? = nil) {
        guard !loc.isEmpty else { return }
        var resURL = resolveLoc(packageRoot.path, base, loc)
        if let fallbackBase,
           (resURL == nil || !FileManager.default.fileExists(atPath: resURL!.path)),
           let alternate = resolveLoc(packageRoot.path, fallbackBase, loc),
           FileManager.default.fileExists(atPath: alternate.path) {
            resURL = alternate
        }
        guard let resURL else {
            addFeatureWarning(&warnings, pageNumber: pageNumber,
                              "资源文件路径「\(loc)」无效或越出包目录，已跳过，依赖的资源将无法正确渲染。")
            return
        }
        guard FileManager.default.fileExists(atPath: resURL.path) else {
            addFeatureWarning(&warnings, pageNumber: pageNumber,
                              "资源文件「\(loc)」缺失，已跳过，依赖的资源将无法正确渲染。")
            return
        }
        guard let res = try? readXML(resURL, warnings: &warnings) else {
            addFeatureWarning(&warnings, pageNumber: pageNumber,
                              "资源文件「\(loc)」无法读取或 XML 解析失败，依赖的资源将无法正确渲染。")
            return
        }
        scanUnsupportedFeatureNodes(res, pageNumber: pageNumber, warnings: &warnings)
        let knownResourceGroups: Set<String> = ["Fonts", "MultiMedias", "DrawParams", "ColorSpaces", "CompositeGraphicUnits"]
        for group in res.children where !knownResourceGroups.contains(group.name) {
            if featureIssue(for: group) == nil {
                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                  "资源包含暂不支持的资源组 <\(group.name)>，相关对象可能无法正确渲染。")
            }
        }
        // 资源数据文件的基准目录：资源文件所在目录叠加其 @BaseLoc。
        var dataBase = resURL.deletingLastPathComponent()
        if let baseLoc = attr(res, "BaseLoc")?.trimmingCharacters(in: .whitespacesAndNewlines), !baseLoc.isEmpty,
           let resolved = resolveLoc(packageRoot.path, dataBase, baseLoc) {
            dataBase = resolved
        }

        for group in res.children where group.name == "Fonts" {
            for font in children(group, "Font") {
                guard let id = attr(font, "ID") else { continue }
                var fileURL: URL?
                if let f = children(font, "FontFile").first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
                   !f.isEmpty {
                    fileURL = resolveLoc(packageRoot.path, dataBase, f)
                    if fileURL == nil {
                        addFeatureWarning(&warnings, pageNumber: pageNumber,
                                          "字体 \(id) 的文件路径「\(f)」无效或越界，已按未内嵌字体处理。")
                    }
                }
                resources.fonts[id] = OFDResourceFont(fontName: attr(font, "FontName") ?? "",
                                                      familyName: attr(font, "FamilyName"),
                                                      fontFileURL: fileURL)
            }
        }
        for group in res.children where group.name == "MultiMedias" {
            for media in children(group, "MultiMedia") {
                guard let id = attr(media, "ID") else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber, "媒体资源缺少 ID，已忽略。")
                    continue
                }
                guard let file = children(media, "MediaFile").first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
                      !file.isEmpty else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber, "媒体资源 \(id) 缺少文件路径，引用它的对象将无法渲染。")
                    continue
                }
                guard let url = resolveLoc(packageRoot.path, dataBase, file) else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber,
                                      "媒体资源 \(id) 的文件路径「\(file)」无效或越界，引用它的对象将无法渲染。")
                    continue
                }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber,
                                      "媒体资源 \(id) 的文件「\(file)」缺失，引用它的对象将无法渲染。")
                    continue
                }
                resources.media[id] = url
            }
        }
        for group in res.children where group.name == "DrawParams" {
            for dp in children(group, "DrawParam") {
                guard let id = attr(dp, "ID") else { continue }
                resources.drawParams[id] = OFDDrawParam(
                    relative: attr(dp, "Relative"),
                    lineWidth: double(attr(dp, "LineWidth")),
                    join: attr(dp, "Join"), cap: attr(dp, "Cap"),
                    miterLimit: double(attr(dp, "MiterLimit")),
                    dashOffset: double(attr(dp, "DashOffset")),
                    dashPattern: array(attr(dp, "DashPattern")),
                    fillColor: dp.children.first(where: { $0.name == "FillColor" }).map {
                        parseColor($0, pageNumber: pageNumber, warnings: &warnings)
                    },
                    strokeColor: dp.children.first(where: { $0.name == "StrokeColor" }).map {
                        parseColor($0, pageNumber: pageNumber, warnings: &warnings)
                    })
            }
        }
        for group in res.children where group.name == "ColorSpaces" {
            for cs in children(group, "ColorSpace") {
                guard let id = attr(cs, "ID") else { continue }
                let csType = attr(cs, "Type") ?? "RGB"
                if !["RGB", "GRAY", "CMYK"].contains(csType.uppercased()) {
                    addFeatureWarning(&warnings, pageNumber: pageNumber,
                                      "颜色空间 \(id) 的类型 \(csType) 暂不支持，已按 RGB 近似。")
                }
                if let profile = attr(cs, "Profile"), !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    addFeatureWarning(&warnings, pageNumber: pageNumber,
                                      "颜色空间 \(id) 指定了 ICC 配置文件「\(profile)」，当前未做色彩管理转换。")
                }
                let palette = children(children(cs, "Palette").first, "CV").compactMap { array($0.text) }
                resources.colorSpaces[id] = OFDColorSpace(csType: csType,
                                                          bits: max(1, min(16, int(attr(cs, "BitsPerComponent")) ?? 8)),
                                                          palette: palette)
            }
        }
        for group in res.children where group.name == "CompositeGraphicUnits" {
            for unitNode in children(group, "CompositeGraphicUnit") {
                guard let id = attr(unitNode, "ID"), !id.trimmingCharacters(in: .whitespaces).isEmpty else {
                    addFeatureWarning(&warnings, pageNumber: pageNumber, "复合图形单元缺少 ID，已忽略。")
                    continue
                }
                var root = unitNode
                var baseDir = dataBase
                if let loc = attr(unitNode, "BaseLoc")?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                    guard let url = resolveLoc(packageRoot.path, baseDir, loc) else {
                        addFeatureWarning(&warnings, pageNumber: pageNumber,
                                          "复合图形单元 \(id) 的文件路径「\(loc)」无效或越界，已跳过。")
                        continue
                    }
                    guard FileManager.default.fileExists(atPath: url.path),
                          let loaded = try? readXML(url, warnings: &warnings) else {
                        addFeatureWarning(&warnings, pageNumber: pageNumber,
                                          "复合图形单元 \(id) 的文件「\(loc)」缺失或无法解析，已跳过。")
                        continue
                    }
                    root = children(loaded, "CompositeGraphicUnit").first ?? loaded
                    baseDir = url.deletingLastPathComponent()
                }
                var blocks: [OFDPageBlock] = []
                let contents = children(root, "Content")
                if contents.isEmpty {
                    blocks = parseBlocks(root.children, pageNumber: pageNumber, warnings: &warnings)
                } else {
                    for content in contents {
                        for layer in children(content, "Layer") {
                            blocks.append(contentsOf: parseBlocks(layer.children, pageNumber: pageNumber, warnings: &warnings))
                        }
                        for other in content.children where other.name != "Layer" {
                            if let issue = featureIssue(for: other) {
                                addFeatureWarning(&warnings, pageNumber: pageNumber, issue)
                            } else {
                                addFeatureWarning(&warnings, pageNumber: pageNumber,
                                                  "CompositeGraphicUnit[\(id)] 的 Content 含暂不支持的节点 <\(other.name)>，已忽略。")
                            }
                        }
                    }
                }
                if blocks.isEmpty {
                    addFeatureWarning(&warnings, pageNumber: pageNumber, "复合图形单元 \(id) 不包含可绘制对象，已跳过。")
                    continue
                }
                resources.compositeUnits[id] = OFDCompositeUnit(
                    blocks: blocks,
                    drawParam: attr(root, "DrawParam") ?? attr(unitNode, "DrawParam"),
                    alpha: double(attr(root, "Alpha")),
                    ctm: array(attr(root, "CTM")),
                    boundary: box(attr(root, "Boundary"))
                )
                _ = baseDir
            }
        }
    }

    // MARK: 基础解析工具

    static func children(_ node: OFDXMLNode?, _ name: String) -> [OFDXMLNode] {
        node?.children.filter { $0.name == name } ?? []
    }

    static func attr(_ node: OFDXMLNode?, _ key: String) -> String? {
        node?.attributes[key]
    }

    static func double(_ string: String?) -> Double? {
        guard let string, let value = Double(string.trimmingCharacters(in: .whitespaces)) else { return nil }
        return value.isFinite ? value : nil
    }

    static func int(_ string: String?) -> Int? {
        guard let string else { return nil }
        return Int(string.trimmingCharacters(in: .whitespaces))
    }

    static func bool(_ string: String?) -> Bool? {
        switch string?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    /// "x y w h" 形式的矩形。
    static func box(_ string: String?) -> OFDBox? {
        let v = array(string)
        guard let v, v.count == 4, v.allSatisfy({ $0.isFinite }) else { return nil }
        return OFDBox(x: v[0], y: v[1], width: v[2], height: v[3])
    }

    static func array(_ string: String?) -> [Double]? {
        guard let string else { return nil }
        let parts = string.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," })
        let values = parts.compactMap { Double($0) }
        return values.count == parts.count && !values.isEmpty && values.allSatisfy(\.isFinite) ? values : nil
    }

    /// DeltaX/DeltaY 序列，支持 `g n v` 游程编码（v 重复 n 次）。
    static func parseDeltas(_ raw: String) -> [Double] {
        var result: [Double] = []
        var tokens = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }).map(String.init)
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if token == "g" || token == "G" {
                guard index + 1 < tokens.count, let count = Int(tokens[index]),
                      count > 0, count <= 100_000 - result.count,
                      let value = double(tokens[index + 1]) else { return [] }
                index += 2
                result.append(contentsOf: repeatElement(value, count: count))
            } else {
                guard result.count < 100_000, let value = double(token) else { return [] }
                result.append(value)
            }
        }
        return result
    }

    /// 页面区域校验：非法/异常尺寸回退 A4。
    static func validatedArea(_ area: OFDBox?, warnings: inout [String]) -> OFDBox {
        if let area, area.width.isFinite, area.height.isFinite,
           area.width > 0.1, area.height > 0.1, area.width <= 10_000, area.height <= 10_000 {
            return area
        }
        addWarning(&warnings, "页面尺寸缺失或异常（\(area.map { "\($0.width)×\($0.height)mm" } ?? "无")），已回退 A4。")
        return a4
    }

    static func resolveLoc(_ rootPath: String, _ base: URL, _ loc: String) -> URL? {
        guard !loc.isEmpty else { return nil }
        let joined = (base.path as NSString).appendingPathComponent(loc)
        let standard = (joined as NSString).standardizingPath
        guard standard == rootPath || standard.hasPrefix(rootPath + "/") else { return nil }
        return URL(fileURLWithPath: standard)
    }

    private static func readXML(_ url: URL, warnings: inout [String]) throws -> OFDXMLNode? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let builder = OFDTreeBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        guard parser.parse() else {
            addWarning(&warnings, "XML「\(url.lastPathComponent)」解析失败：\(parser.parserError?.localizedDescription ?? "未知错误")。")
            return nil
        }
        return builder.root
    }

    static func addWarning(_ warnings: inout [String], _ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }
}