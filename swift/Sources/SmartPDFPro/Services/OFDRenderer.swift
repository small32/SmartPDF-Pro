import CoreGraphics
import CoreText
import Foundation
import ImageIO

// MARK: - 保真报告

/// OFD 降级/跳过报告条目：记录所在页（0 基；全文档级为 nil）、分类与说明，可跳转到对应页核对。
struct FidelityIssue: Identifiable, Equatable, Hashable {
    let id: Int
    let pageIndex: Int?
    /// 简短分类，如“复合对象”“字体替代”“文字勾边”“字幕样式”“图像”。
    let category: String
    let message: String

    var pageLabel: String { pageIndex.map { "第 \($0 + 1) 页" } ?? "全文档" }
}

/// 从 OFD 渲染告警文本推导分类，用于报告分组与展示。
enum OFDFidelityClassifier {
    static func category(for message: String) -> String {
        if message.contains("渐变") { return "渐变" }
        if message.contains("裁剪区域") || message.contains("裁剪约束") { return "裁剪" }
        if message.contains("图案填充") { return "图案填充" }
        if message.contains("批注") || message.contains("注释") { return "注释/批注" }
        if message.contains("签名") || message.contains("签章") { return "签名/签章" }
        if message.contains("复合对象") || message.contains("复合图形单元") { return "复合对象" }
        if message.contains("字体") || message.contains("字型") || message.contains("字体回退") { return "字体替代" }
        if message.contains("勾边") { return "文字勾边" }
        if message.contains("字形变换") || message.contains("CGTransform") { return "字形变换" }
        if message.contains("图像") || message.contains("图片") { return "图像" }
        if message.contains("颜色空间") { return "颜色空间" }
        if message.contains("资源组") || message.contains("资源包含") || message.contains("资源文件")
            || message.contains("资源路径") || message.contains("媒体资源") { return "资源" }
        if message.contains("不支持的图元") || message.contains("不支持的元素") || message.contains("不支持的节点") || message.contains("不支持的子元素") { return "未知对象" }
        if message.contains("页") || message.contains("页面") || message.contains("尺寸") { return "页面" }
        return "降级处理"
    }
}

// MARK: - 渲染入口

enum OFDRenderer {
    /// 毫米 → 点。
    static let mmToPt = 72.0 / 25.4

    static func render(document: OFDParsedDocument, warnings: inout [String]) throws -> (Data, [CGSize]) {
        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData) else {
            throw OFDError.corrupt("无法创建 PDF 写入器")
        }
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw OFDError.corrupt("无法创建 PDF 绘图上下文")
        }
        var sizes: [CGSize] = []
        let maxPageSide: CGFloat = 14_000
        for page in document.pages {
            let s = mmToPt
            let area = page.area
            // PDF 页面尺寸上限 14400pt（200 英寸），超大页面以同一比例缩放画布与坐标变换。
            let fit = min(1, maxPageSide / max(area.width * s, area.height * s))
            let pageScale = s * fit
            let width = area.width * pageScale
            let height = area.height * pageScale
            mediaBox = CGRect(x: 0, y: 0, width: width, height: height)
            ctx.beginPage(mediaBox: &mediaBox)
            // OFD 页面对象坐标（毫米，y 向下）→ PDF 点（y 向上）：缩放并翻转。
            let pageMatrix = CGAffineTransform(a: pageScale, b: 0, c: 0, d: -pageScale,
                                               tx: -area.x * pageScale, ty: (area.y + area.height) * pageScale)
            let renderer = OFDPageRenderer(ctx: ctx, pageMatrix: pageMatrix, resources: page.resources)
            if fit < 1 {
                renderer.warnings.append("页面尺寸超过输出上限，已按 \(String(format: "%.3f", fit)) 倍等比缩放。")
            }
            for template in page.backgroundTemplates {
                renderer.render(template)
                renderer.renderForeground(template)
            }
            renderer.render(page.page)
            for template in page.foregroundTemplates {
                renderer.render(template)
                renderer.renderForeground(template)
            }
            renderer.renderForeground(page.page)
            for message in renderer.warnings {
                let tagged = "第 \(sizes.count + 1) 页：\(message)"
                OFDParser.addWarning(&warnings, tagged)
            }
            ctx.endPage()
            sizes.append(CGSize(width: width, height: height))
        }
        ctx.closePDF()
        return (pdfData as Data, sizes)
    }

    /// 把带「第 N 页：」前缀（渲染器）或纯文档级文本的告警解析为结构化报告条目。
    static func structuredIssues(from warnings: [String]) -> [FidelityIssue] {
        var seen = Set<String>()
        var result: [FidelityIssue] = []
        let pattern = try? NSRegularExpression(pattern: "^第 ([0-9]+) 页：(.*)$")
        for message in warnings {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            var pageIndex: Int?
            var body = trimmed
            if let pattern {
                let range = NSRange(trimmed.startIndex..., in: trimmed)
                if let match = pattern.firstMatch(in: trimmed, options: [], range: range),
                   let numberRange = Range(match.range(at: 1), in: trimmed),
                   let bodyRange = Range(match.range(at: 2), in: trimmed),
                   let number = Int(trimmed[numberRange]) {
                    pageIndex = number - 1
                    body = String(trimmed[bodyRange])
                }
            }
            result.append(FidelityIssue(
                id: result.count, pageIndex: pageIndex,
                category: OFDFidelityClassifier.category(for: body), message: body
            ))
        }
        return result
    }
}

/// 图像解码预算：所有尺寸先有界化再转整数，避免极大缩放矩阵溢出或未知元数据回退超出像素上限。
struct OFDImageSamplingBudget {
    static let maxSourcePixels = 16_000_000
    static let maxSide = 8192
    static let sampleScale: CGFloat = 2.0

    static func plan(widthPt: CGFloat, heightPt: CGFloat,
                     sourceWidth: Int?, sourceHeight: Int?) -> (directDecode: Bool, maxPixelSize: Int) {
        func boundedSide(_ pt: CGFloat) -> Double {
            let scaled = pt * sampleScale
            guard scaled.isFinite else { return Double(maxSide) }
            return min(max(scaled, 1), Double(maxSide))
        }
        let neededWidth = boundedSide(widthPt)
        let neededHeight = boundedSide(heightPt)
        let pixelCap = min(Double(maxSourcePixels), neededWidth * neededHeight,
                           Double(maxSide) * Double(maxSide))
        let sourcePixels = sourceWidth.flatMap { w in sourceHeight.map { Double(w) * Double($0) } }
        let directDecode = sourceWidth.map { $0 > 0 && $0 <= maxSide } == true
            && sourceHeight.map { $0 > 0 && $0 <= maxSide } == true
            && sourcePixels.map { $0 <= pixelCap } == true
        let ceiling = min(floor(sqrt(pixelCap)), Double(maxSide))
        let maxPixelSize: Int
        if let sourceWidth, let sourceHeight, let sourcePixels, sourcePixels > 0 {
            let ratio = sqrt(pixelCap / sourcePixels)
            maxPixelSize = max(1, Int(min(ceiling, floor(Double(max(sourceWidth, sourceHeight)) * ratio))))
        } else {
            maxPixelSize = max(1, Int(ceiling))
        }
        return (directDecode, maxPixelSize)
    }
}

// MARK: - 单页渲染

/// 把一页的图层与图元绘制到 PDF 上下文。
///
/// 坐标约定与 GB/T 33190—2016 一致：页面对象坐标原点位于区域左上角、y 轴向下，
/// 单位毫米；`pageMatrix` 负责整体换算到 PDF 的点坐标（y 向上）。
private final class OFDPageRenderer {
    private let ctx: CGContext
    private let rootPageMatrix: CGAffineTransform
    /// 当前内容空间的页变换；底纹单元以独立毫米坐标系绘制时临时替换为单元变换。
    private var pageMatrix: CGAffineTransform
    /// 当前内容页空间到 PDF 的变换；顶层的 pageMatrix 已含页变换，底纹单元内为单元到 PDF 的变换。
    private var pageSpaceToPDF = CGAffineTransform.identity
    private let resources: OFDResources
    /// 复合图元的父级局部变换栈（不含 pageMatrix）；子对象绘制时按内到外组合。
    private var compositeTransformStack: [CGAffineTransform] = []
    private var compositeDepth = 0
    private var patternDepth = 0
    /// 单页所有图案累计平铺单元预算，防止多层嵌套时按层重复放大。
    private var patternTileBudget = 8192
    private static let maxCompositeDepth = 12
    private static let maxPatternDepth = 8
    private static let maxPatternTiles = 8192
    var warnings: [String]
    private var fontCache: [String: CTFont?] = [:]

    init(ctx: CGContext, pageMatrix: CGAffineTransform, resources: OFDResources) {
        self.ctx = ctx
        self.rootPageMatrix = pageMatrix
        self.pageMatrix = pageMatrix
        self.resources = resources
        self.warnings = []
    }

    func render(_ pageObject: OFDPageObject) {
        for layer in sortedLayers(of: pageObject) where layer.type != "Foreground" {
            renderBlocks(layer.objects, layerDrawParam: layer.drawParam)
        }
    }

    /// GB/T 33190 层叠序：前景层位于前景模板之上，最后绘制。
    func renderForeground(_ pageObject: OFDPageObject) {
        for layer in sortedLayers(of: pageObject) where layer.type == "Foreground" {
            renderBlocks(layer.objects, layerDrawParam: layer.drawParam)
        }
    }

    private func sortedLayers(of pageObject: OFDPageObject) -> [OFDLayer] {
        pageObject.layers.enumerated()
            .sorted { ($0.element.type == "Foreground" ? 2 : $0.element.type == "Background" ? 0 : 1, $0.offset)
                     < ($1.element.type == "Foreground" ? 2 : $1.element.type == "Background" ? 0 : 1, $1.offset) }
            .map(\.element)
    }

    private func renderBlocks(_ blocks: [OFDPageBlock], layerDrawParam: String?) {
        for block in blocks {
            switch block {
            case .text(let obj): drawText(obj, layerDrawParam: layerDrawParam)
            case .path(let obj): drawPath(obj, layerDrawParam: layerDrawParam)
            case .image(let obj): drawImage(obj)
            case .composite(let obj):
                drawComposite(obj, layerDrawParam: layerDrawParam)
            case .group(let children):
                renderBlocks(children, layerDrawParam: layerDrawParam)
            }
        }
    }

    // MARK: 裁剪区域（GB/T 33190 8.4 / 表 33）

    private func isFinite(_ matrix: CGAffineTransform) -> Bool {
        matrix.a.isFinite && matrix.b.isFinite && matrix.c.isFinite && matrix.d.isFinite
            && matrix.tx.isFinite && matrix.ty.isFinite
    }

    private func invertedIfInvertible(_ matrix: CGAffineTransform) -> CGAffineTransform? {
        guard isFinite(matrix) else { return nil }
        let determinant = matrix.a * matrix.d - matrix.b * matrix.c
        guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
        return matrix.inverted()
    }

    private func affine(_ values: [Double]?) -> CGAffineTransform {
        guard let values, values.count == 6, values.allSatisfy(\.isFinite) else { return .identity }
        return CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
    }

    /// 应用对象 `Clips`：每个 Clip 内多 Area 求并集，多 Clip 逐级 `clip` 求交。
    /// Path 的局部坐标按 Path.CTM → Path.Boundary → Area.CTM → 对象 Boundary → 页矩阵；
    /// 对象自身的 CTM 不参与裁剪坐标（裁剪约束定义在对象边界局部空间，与页矩阵一致）。
    private func applyClips(_ clips: [OFDClip], objectBoundary: OFDBox) -> Bool {
        guard !clips.isEmpty else { return true }
        let objectTranslate = CGAffineTransform(translationX: CGFloat(objectBoundary.x), y: CGFloat(objectBoundary.y))
        for clip in clips {
            let union = CGMutablePath()
            var usableAreas = 0
            for area in clip.areas {
                if let shape = area.path, let base = buildPath(shape.abbreviatedData) {
                    var matrix = affine(shape.ctm)
                        .concatenating(CGAffineTransform(translationX: CGFloat(shape.boundary?.x ?? 0), y: CGFloat(shape.boundary?.y ?? 0)))
                        .concatenating(affine(area.ctm))
                        .concatenating(objectTranslate)
                    for parent in compositeTransformStack.reversed() { matrix = matrix.concatenating(parent) }
                    matrix = matrix.concatenating(pageMatrix)
                    guard isFinite(matrix), let transformed = base.copy(using: &matrix), !transformed.isEmpty else {
                        warn("裁剪区域路径几何无效，已忽略。")
                        continue
                    }
                    union.addPath(transformed)
                    usableAreas += 1
                } else if let text = area.text {
                    let matrix = affine(text.ctm)
                        .concatenating(CGAffineTransform(translationX: text.boundary.x, y: text.boundary.y))
                        .concatenating(objectMatrix(objectBoundary, area.ctm))
                    guard isFinite(matrix), let outline = textOutline(text, matrix: matrix) else {
                        warn("文字裁剪区域无可用字形轮廓，已忽略该区域。")
                        continue
                    }
                    union.addPath(outline)
                    usableAreas += 1
                }
            }
            guard usableAreas > 0, !union.isEmpty else {
                warn("裁剪区域无法解析有效几何，已跳过该对象以避免无裁剪误绘。")
                return false
            }
            ctx.addPath(union)
            // Area 并集使用非零环绕；多个 Clip 依次 clip 由 CGContext 自动求交。
            ctx.clip(using: .winding)
        }
        return true
    }

    /// 图元对象坐标 → PDF 点：先 CTM、再平移到边界、最后页变换（应用顺序一致）。
    private func objectMatrix(_ boundary: OFDBox, _ ctm: [Double]?) -> CGAffineTransform {
        var m = affine(ctm)
            .concatenating(CGAffineTransform(translationX: boundary.x, y: boundary.y))
        for parent in compositeTransformStack.reversed() { m = m.concatenating(parent) }
        return m.concatenating(pageMatrix)
    }

    // MARK: 复合图元

    private func drawComposite(_ obj: OFDCompositeObject, layerDrawParam: String?) {
        guard !obj.resourceID.isEmpty, let unit = resources.compositeUnits[obj.resourceID],
              !unit.blocks.isEmpty else {
            warn("复合对象（ResourceID=\(obj.resourceID.isEmpty ? "缺少" : obj.resourceID)）未找到可用的 CompositeGraphicUnit，已跳过。")
            return
        }
        guard compositeDepth < Self.maxCompositeDepth else {
            warn("复合对象嵌套超过安全深度 \(Self.maxCompositeDepth)，已跳过可能存在循环的引用。")
            return
        }
        var local = affine(obj.ctm)
            .concatenating(CGAffineTransform(translationX: obj.boundary.x, y: obj.boundary.y))
        if let unitMatrix = unit.ctm {
            let unitAffine = affine(unitMatrix)
            if let bound = unit.boundary {
                local = unitAffine
                    .concatenating(CGAffineTransform(translationX: bound.x, y: bound.y))
                    .concatenating(local)
            } else {
                local = unitAffine.concatenating(local)
            }
        }
        guard isFinite(local) else {
            warn("复合对象变换矩阵无效，已跳过。")
            return
        }

        let objectAlpha = alphaFactor(obj.alpha)
        let unitAlpha = alphaFactor(unit.alpha)
        let effectiveAlpha = max(0, min(1, objectAlpha * unitAlpha))
        ctx.saveGState()
        guard applyClips(obj.clips, objectBoundary: obj.boundary) else {
            ctx.restoreGState()
            return
        }
        if effectiveAlpha < 0.999 {
            // 分组透明度：整个复合图元先绘入透明层，再以总 Alpha 合成，避免重叠子对象透出。
            ctx.setAlpha(CGFloat(effectiveAlpha))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        compositeTransformStack.append(local)
        compositeDepth += 1
        // 组合内子对象未显式 DrawParam 时可继承 CompositeObject 或单元自身的默认值。
        renderBlocks(unit.blocks, layerDrawParam: obj.drawParam ?? unit.drawParam ?? layerDrawParam)
        compositeDepth -= 1
        compositeTransformStack.removeLast()
        if effectiveAlpha < 0.999 { ctx.endTransparencyLayer() }
        ctx.restoreGState()
    }

    // MARK: 文字

    private func textOutline(_ obj: OFDTextObject, matrix: CGAffineTransform) -> CGPath? {
        guard let font = font(for: obj.font, sizePt: obj.size > 0 ? obj.size : 4.41) else { return nil }
        let chars = obj.textCodes.flatMap { Array($0.text) }
        let plan = obj.hasGlyphTransform ? explicitGlyphPlan(obj, font: font, chars: chars) : nil
        if obj.hasGlyphTransform && plan == nil { warn("文字裁剪区域 CGTransform 无效，已回退 Unicode。") }
        let points = textCodePoints(obj, font: font, plan: plan)
        let outline = CGMutablePath()
        for (index, ch) in chars.enumerated() {
            let transform = characterMatrix(obj, at: points[index], base: matrix)
            guard isFinite(transform) else { return nil }
            func append(_ glyph: CGGlyph, in face: CTFont, at offset: CGPoint) {
                guard let path = CTFontCreatePathForGlyph(face, glyph, nil) else {
                    if !ch.isWhitespace { warn("文字裁剪区域中字形缺少矢量轮廓，已跳过。") }
                    return
                }
                outline.addPath(path, transform: transform.translatedBy(x: offset.x, y: offset.y))
            }
            switch plan?[index] ?? .unicode(ch) {
            case .skip: continue
            case .glyphs(let ids):
                var offset = CGPoint.zero
                for id in ids {
                    append(id, in: font, at: offset)
                    offset.x += glyphAdvance(id, font: font)
                }
            case .unicode(let character):
                let text = NSAttributedString(string: String(character), attributes: [.font: font])
                let line = CTLineCreateWithAttributedString(text)
                for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                    // 字体回退后，字形编号只对该 run 的实际字体有效。
                    let face = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
                    for i in 0..<CTRunGetGlyphCount(run) {
                        var glyph = CGGlyph(), offset = CGPoint.zero
                        let range = CFRange(location: i, length: 1)
                        CTRunGetGlyphs(run, range, &glyph)
                        CTRunGetPositions(run, range, &offset)
                        append(glyph, in: face, at: offset)
                    }
                }
            }
        }
        return outline.isEmpty ? nil : outline
    }

    private func characterMatrix(_ obj: OFDTextObject, at point: CGPoint, base: CGAffineTransform) -> CGAffineTransform {
        CGAffineTransform(scaleX: obj.hScale ?? 1, y: -1)
            .concatenating(CGAffineTransform(rotationAngle: (obj.charDirection ?? 0) * .pi / 180))
            .concatenating(CGAffineTransform(translationX: point.x, y: point.y))
            .concatenating(base)
    }

    private func drawText(_ obj: OFDTextObject, layerDrawParam: String?) {
        let fill = obj.fill ?? true
        let stroke = obj.stroke ?? false
        guard fill || stroke else { return }

        // 规范表 20：Size 缺省按 4.41mm。字号与 Boundary/CTM 同处于毫米用户坐标，
        // 随后由 pageMatrix 统一换算为 pt；若这里再乘 mmToPt 会被二次缩放约 2.83 倍。
        let sizeMm = obj.size > 0 ? obj.size : 4.41
        let sizeUserUnits = CGFloat(sizeMm)
        guard let font = font(for: obj.font, sizePt: sizeUserUnits) else { return }

        let baseMatrix = objectMatrix(obj.boundary, obj.ctm)
        let dp = effectiveDrawParam(obj.drawParam, layerDrawParam)
        let fillSource = obj.fillColor ?? dp?.fillColor
        let strokeSource = obj.strokeColor ?? dp?.strokeColor
        let lineWidthMm = max(obj.lineWidth ?? dp?.lineWidth ?? 0.353, 0.0001)
        if (fill && fillSource?.hasComplexPaint == true) || (stroke && strokeSource?.hasComplexPaint == true),
           let outline = textOutline(obj, matrix: .identity) {
            ctx.saveGState()
            defer { ctx.restoreGState() }
            guard applyClips(obj.clips, objectBoundary: obj.boundary) else { return }
            let objectToPDF = baseMatrix.concatenating(pageSpaceToPDF)
            ctx.concatenate(baseMatrix)
            func paint(_ source: OFDColor?, stroke: Bool) {
                ctx.saveGState()
                defer { ctx.restoreGState() }
                ctx.addPath(outline)
                if stroke {
                    ctx.setLineWidth(lineWidthMm)
                    ctx.replacePathWithStrokedPath()
                }
                let paintBounds = ctx.boundingBoxOfPath
                ctx.clip()
                if let source, source.hasComplexPaint,
                   drawComplexPaint(source, objectAlpha: alphaFactor(obj.alpha),
                                    bounds: paintBounds, objectToPDF: objectToPDF) { return }
                if source?.pattern != nil { return }
                ctx.setFillColor(resolveColor(source, objAlpha: obj.alpha))
                ctx.fill(ctx.boundingBoxOfClipPath)
            }
            if fill { paint(fillSource, stroke: false) }
            if stroke { paint(strokeSource, stroke: true) }
            return
        }
        let chars = obj.textCodes.flatMap { Array($0.text) }
        guard !chars.isEmpty else { return }
        // CGTransform：只有引用真实内嵌字体时 Glyph ID 才可跨环境安全解释；
        // 一对一变码与多对一连字（后续字符跳过）实际按字形轮廓绘制，其余回退 Unicode 并告警。
        var glyphPlan: [OFDGlyphPlan]?
        if obj.hasGlyphTransform {
            if let plan = explicitGlyphPlan(obj, font: font, chars: chars) {
                glyphPlan = plan
            } else {
                warn("文字对象 CGTransform 的字形映射不受支持、字体未内嵌或 Glyph ID 越界，已回退 Unicode 逐字近似。")
            }
        }

        let fillColor = resolveFillColor(obj.fillColor, drawParam: dp, fallback: true, objectAlpha: obj.alpha)
        // 与路径一致：未给出描边色时默认黑色；对象 Alpha 与颜色自身 Alpha 相乘。
        let strokeColor = resolveColor(obj.strokeColor ?? dp?.strokeColor, objAlpha: obj.alpha)
        // CoreText 的 strokeWidth 是相对字号的百分比：正数只描边，负数填充并描边。
        // LineWidth 与 Size 都是毫米（对象用户坐标），百分比必须用 mm/mm 计算；
        // 字号以毫米用户单位创建（不再预乘 mmToPt），百分比仍保持 mm/mm。
        let strokePercent = CGFloat(lineWidthMm / max(sizeMm, 0.0001) * 100.0)
        let foregroundKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let strokeKey = NSAttributedString.Key(kCTStrokeColorAttributeName as String)
        let baseAttributes: [NSAttributedString.Key: Any]
        if fill && stroke {
            baseAttributes = [.font: font, foregroundKey: fillColor,
                              strokeKey: strokeColor, .strokeWidth: -strokePercent]
        } else if stroke {
            baseAttributes = [.font: font, strokeKey: strokeColor, .strokeWidth: strokePercent]
        } else {
            baseAttributes = [.font: font, foregroundKey: fillColor]
        }

        ctx.saveGState()
        guard applyClips(obj.clips, objectBoundary: obj.boundary) else {
            ctx.restoreGState()
            return
        }
        // 文本透明度已合并进 fillColor/strokeColor（对象 Alpha × 颜色 Alpha），不再额外 setAlpha 以免双重乘算。
        if fill { ctx.setFillColor(fillColor) }
        let points = textCodePoints(obj, font: font, plan: glyphPlan)
        for (index, ch) in chars.enumerated() {
            let matrix = characterMatrix(obj, at: points[index], base: baseMatrix)
            ctx.saveGState()
            ctx.concatenate(matrix)
            switch glyphPlan?[index] ?? .unicode(ch) {
            case .unicode(let character):
                let attributed = NSAttributedString(string: String(character), attributes: baseAttributes)
                // CTLineDraw 会推进文本位置，而每个字符的矩阵已包含 OFD 位移。
                ctx.textMatrix = .identity
                CTLineDraw(CTLineCreateWithAttributedString(attributed), ctx)
            case .skip:
                break
            case .glyphs(let glyphIDs):
                drawExplicitGlyphs(glyphIDs, font: font, fill: fill, stroke: stroke,
                                   fillColor: fillColor, strokeColor: strokeColor,
                                   lineWidthUserUnits: CGFloat(lineWidthMm))
            }
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    private enum OFDGlyphPlan {
        case unicode(Character)
        case glyphs([CGGlyph])
        case skip
    }

    private func glyphAdvance(_ glyph: CGGlyph, font: CTFont) -> CGFloat {
        var copy = glyph
        return CTFontGetAdvancesForGlyphs(font, .horizontal, &copy, nil, 1)
    }

    private func explicitGlyphPlan(_ obj: OFDTextObject, font: CTFont, chars: [Character]) -> [OFDGlyphPlan]? {
        guard let res = resources.fonts[obj.font], let url = res.fontFileURL,
              let data = try? Data(contentsOf: url),
              CTFontManagerCreateFontDescriptorsFromData(data as CFData) != nil else { return nil }
        let glyphCount = CTFontGetGlyphCount(font)
        var plan = chars.map { OFDGlyphPlan.unicode($0) }
        var covered = Set<Int>()
        for transform in obj.cgTransforms {
            guard transform.codeCount >= 1, transform.glyphCount >= 1,
                  transform.glyphCount == transform.glyphs.count,
                  transform.codePosition >= 0, transform.codeCount <= chars.count - transform.codePosition,
                  transform.glyphs.allSatisfy({ $0 >= 0 && $0 < glyphCount }) else { return nil }
            for index in transform.codePosition..<(transform.codePosition + transform.codeCount) {
                guard covered.insert(index).inserted else { return nil }
            }
            if transform.glyphs.count == transform.codeCount {
                for offset in 0..<transform.codeCount {
                    plan[transform.codePosition + offset] = .glyphs([CGGlyph(transform.glyphs[offset])])
                }
            } else if transform.glyphs.count == 1, transform.codeCount > 1 {
                // 多对一：整簇共用一个字形，在首字符位置绘制；其余字符不生成字形。
                plan[transform.codePosition] = .glyphs([CGGlyph(transform.glyphs[0])])
                for offset in 1..<transform.codeCount { plan[transform.codePosition + offset] = .skip }
            } else if transform.codeCount == 1, transform.glyphs.count > 1 {
                // 一对多：字形在首字符处按字体水平步进依次排列，其余码位不再重复绘制。
                plan[transform.codePosition] = .glyphs(transform.glyphs.map { CGGlyph($0) })
            } else {
                // 非等量且两端均多于一个的映射需要完整字形簇定位，目前明确回退而不误画。
                return nil
            }
        }
        return plan
    }

    private func drawExplicitGlyphs(_ glyphIDs: [CGGlyph], font: CTFont, fill: Bool, stroke: Bool,
                                    fillColor: CGColor, strokeColor: CGColor, lineWidthUserUnits: CGFloat) {
        ctx.textMatrix = .identity
        ctx.setTextDrawingMode(stroke ? (fill ? .fillStroke : .stroke) : .fill)
        ctx.setFillColor(fillColor)
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(lineWidthUserUnits)
        var origin = CGPoint.zero
        for glyphID in glyphIDs {
            var glyph = glyphID
            var point = origin
            CTFontDrawGlyphs(font, &glyph, &point, 1, ctx)
            origin.x += glyphAdvance(glyphID, font: font)
        }
    }

    /// 每个字符的落笔点（对象坐标，毫米）：首字符取 X/Y，其后按 DX/DY 累加，
    /// 增量不足时重复末位；X/Y 缺省沿用上一个 TextCode 的起绘坐标。
    private func textCodePoints(_ obj: OFDTextObject, font: CTFont, plan: [OFDGlyphPlan]?) -> [CGPoint] {
        var result: [CGPoint] = []
        var inheritedX = 0.0
        var inheritedY = 0.0
        for code in obj.textCodes {
            let startX = code.x ?? inheritedX
            let startY = code.y ?? inheritedY
            inheritedX = startX
            inheritedY = startY
            var cx = startX
            var cy = startY
            for (index, ch) in code.text.enumerated() {
                if index > 0 {
                    cx += delta(code.deltaX, index - 1)
                    cy += delta(code.deltaY, index - 1)
                }
                result.append(CGPoint(x: cx, y: cy))
                guard code.deltaX.isEmpty, code.deltaY.isEmpty else { continue }
                let advance: Double
                switch plan?[result.count - 1] ?? .unicode(ch) {
                case .unicode(let character):
                    let text = NSAttributedString(string: String(character), attributes: [.font: font])
                    advance = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)
                case .glyphs(let glyphs):
                    advance = glyphs.reduce(0) { $0 + glyphAdvance($1, font: font) }
                case .skip: continue
                }
                cx += advance * (obj.hScale ?? 1)
            }
        }
        return result
    }

    private func delta(_ deltas: [Double], _ index: Int) -> Double {
        guard !deltas.isEmpty else { return 0 }
        return index < deltas.count ? deltas[index] : deltas[deltas.count - 1]
    }

    private func font(for resourceID: String, sizePt: CGFloat) -> CTFont? {
        let key = "\(resourceID)|\(sizePt)"
        if let cached = fontCache[key] { return cached }
        let font: CTFont?
        if let res = resources.fonts[resourceID] {
            if let url = res.fontFileURL, let data = try? Data(contentsOf: url),
               let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
               let descriptor = descriptors.first {
                font = CTFontCreateWithFontDescriptor(descriptor, sizePt, nil)
            } else {
                font = systemFont(named: [res.fontName, res.familyName ?? ""], sizePt: sizePt)
                warn("字型 \(resourceID)（\(res.fontName)）未内嵌或加载失败，已使用系统字体替代。")
            }
        } else {
            font = systemFont(named: [], sizePt: sizePt)
            if !resourceID.isEmpty { warn("字型 \(resourceID) 未在资源中定义，已使用系统字体替代。") }
        }
        fontCache[key] = font
        return font
    }

    private func systemFont(named names: [String], sizePt: CGFloat) -> CTFont? {
        for name in names where !name.isEmpty {
            let candidate = CTFontCreateWithName(name as CFString, sizePt, nil)
            let family = CTFontCopyFamilyName(candidate) as String
            if family.localizedCaseInsensitiveContains(name) || name.localizedCaseInsensitiveContains(family) {
                return candidate
            }
        }
        // macOS 自带中文字体兜底；CoreText 会对缺失字形再做逐字回退。
        return CTFontCreateWithName("PingFang SC" as CFString, sizePt, nil)
    }

    // MARK: 路径

    private func drawPath(_ obj: OFDPathObject, layerDrawParam: String?) {
        guard !obj.abbreviatedData.isEmpty else { return }
        guard let path = buildPath(obj.abbreviatedData) else {
            warn("路径 AbbreviatedData 缺少有效的起始指令或几何数据，已跳过。")
            return
        }
        let dp = effectiveDrawParam(obj.drawParam, layerDrawParam)
        let fill = obj.fill ?? false
        let stroke = obj.stroke ?? true
        guard fill || stroke else { return }

        ctx.saveGState()
        guard applyClips(obj.clips, objectBoundary: obj.boundary) else {
            ctx.restoreGState()
            return
        }
        let localObjectMatrix = objectMatrix(obj.boundary, obj.ctm)
        let objectToPDF = localObjectMatrix.concatenating(pageSpaceToPDF)
        ctx.concatenate(localObjectMatrix)
        let fillRule: CGPathFillRule = (obj.rule == "Even-Odd" || obj.rule == "EvenOdd") ? .evenOdd : .winding
        if fill, let fillColor = obj.fillColor ?? dp?.fillColor {
            if fillColor.hasComplexPaint {
                // 用路径作为复杂颜色裁剪区；fillPath 不需要再消耗路径，保留给后续描边。
                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip(using: fillRule)
                let drawn = drawComplexPaint(fillColor, objectAlpha: alphaFactor(obj.alpha),
                                             bounds: path.boundingBoxOfPath, objectToPDF: objectToPDF)
                ctx.restoreGState()
                if !drawn && fillColor.pattern == nil {
                    ctx.addPath(path)
                    ctx.setFillColor(cgColor(resolveColor(fillColor, objAlpha: obj.alpha)))
                    ctx.fillPath(using: fillRule)
                }
            } else {
                // fillPath 会清空当前路径；填充与描边同时存在时，描边前必须重新 addPath。
                ctx.addPath(path)
                ctx.setFillColor(cgColor(resolveColor(fillColor, objAlpha: obj.alpha)))
                ctx.fillPath(using: fillRule)
            }
        }
        // 规范表 26：Fill=true 但未给出填充色时按透明处理，只跳过填充，不影响已请求的描边。
        if stroke {
            let strokeSource = obj.strokeColor ?? dp?.strokeColor
            if let source = strokeSource, source.hasComplexPaint {
                // CoreGraphics 无直接渐变描边：把路径替换为描边轮廓后作为裁剪区绘制复杂颜色。
                ctx.saveGState()
                ctx.addPath(path)
                applyStrokeStyle(obj, dp)
                ctx.replacePathWithStrokedPath()
                let strokedBounds = ctx.boundingBoxOfPath
                ctx.clip()
                let drawn = drawComplexPaint(source, objectAlpha: alphaFactor(obj.alpha),
                                             bounds: strokedBounds, objectToPDF: objectToPDF)
                ctx.restoreGState()
                if drawn || source.pattern != nil {
                    ctx.restoreGState()
                    return
                }
            }
            ctx.addPath(path)
            ctx.setStrokeColor(cgColor(resolveColor(strokeSource, objAlpha: obj.alpha)
                ?? CGColor(red: 0, green: 0, blue: 0, alpha: alphaFactor(obj.alpha))))
            applyStrokeStyle(obj, dp)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func applyStrokeStyle(_ obj: OFDPathObject, _ dp: OFDDrawParam?) {
            ctx.setLineWidth(max(obj.lineWidth ?? dp?.lineWidth ?? 0.353, 0.0001))
            switch obj.cap ?? dp?.cap {
            case "Round": ctx.setLineCap(.round)
            case "Square": ctx.setLineCap(.square)
            default: ctx.setLineCap(.butt)
            }
            switch obj.join ?? dp?.join {
            case "Round": ctx.setLineJoin(.round)
            case "Bevel": ctx.setLineJoin(.bevel)
            default: ctx.setLineJoin(.miter)
            }
            ctx.setMiterLimit(max(obj.miterLimit ?? dp?.miterLimit ?? 4.234, 1))
            if let pattern = obj.dashPattern ?? dp?.dashPattern,
               pattern.count >= 2, pattern.contains(where: { $0 > 0 }) {
                ctx.setLineDash(phase: CGFloat(obj.dashOffset ?? dp?.dashOffset ?? 0),
                                lengths: pattern.map { CGFloat($0) })
            }
    }

    /// 在当前裁剪区内绘制 Direct 轴向/径向渐变。Extend：1=起始前、2=结束后、3=两侧。
    private func drawGradient(_ gradient: OFDGradientSpec, objectAlpha: Double?) -> Bool {
        guard gradient.stops.count >= 2 else {
            warn("渐变至少需要两个色标，已回退纯色。")
            return false
        }
        guard gradient.startPoint.count == 2, gradient.endPoint.count == 2,
              gradient.startPoint.allSatisfy(\.isFinite), gradient.endPoint.allSatisfy(\.isFinite) else {
            warn("渐变起止点无效，已回退纯色。")
            return false
        }
        if gradient.kind == .radial {
            guard (0..<1).contains(gradient.eccentricity), gradient.angle.isFinite,
                  gradient.startRadius.isFinite, gradient.endRadius.isFinite else {
                warn("径向渐变的离心率、角度或半径无效，已回退纯色。")
                return false
            }
        }
        // PDF 着色器不保留色标的公共透明度，交给图形状态合成。
        let stops = gradient.stops.map { resolveColor($0.color, objAlpha: nil) }
        let commonAlpha = stops[0].alpha
        if !stops.allSatisfy({ $0.alpha == commonAlpha }) {
            warn("渐变色标透明度不一致，已按首个色标的透明度近似。")
        }
        var colors = stops.map { $0.copy(alpha: 1) ?? $0 }
        var locations = gradient.stops.map { CGFloat($0.position) }
        let mode = gradient.mapType.lowercased()
        if mode == "repeat" || mode == "reflect" {
            let length = gradient.kind == .axial
                ? hypot(gradient.endPoint[0] - gradient.startPoint[0], gradient.endPoint[1] - gradient.startPoint[1])
                : abs(gradient.endRadius - gradient.startRadius)
            // MapUnit 缺省为轴线长度，此时单周期与 Direct 绘制一致，无需降级告警。
            if let unit = gradient.mapUnit {
                if unit.isFinite, unit > 0, length.isFinite, length / unit > 0 {
                    let cycles = length / unit
                    if ceil(cycles) * Double(colors.count + 2) <= 4096 {
                        var pattern = Array(zip(locations, colors))
                        if locations[0] > 0 { pattern.insert((0, colors[0]), at: 0) }
                        if locations.last! < 1 { pattern.append((1, colors.last!)) }
                        colors.removeAll()
                        locations.removeAll()
                        for band in 0..<Int(ceil(cycles)) {
                            let reverse = mode == "reflect" && band % 2 == 1
                            for i in pattern.indices {
                                let (offset, color) = pattern[reverse ? pattern.count - 1 - i : i]
                                let position = Double(band) + (reverse ? 1 - offset : offset)
                                if position > cycles {
                                    // 末段只取到实际终点，Extend 延用截断处的颜色。
                                    let previous = locations.last! * cycles
                                    let t = (cycles - previous) / (position - previous)
                                    // 与 CGGradient 一样在目标色彩空间中插值，避免中间色二次转换。
                                    let space = CGColorSpaceCreateDeviceRGB()
                                    guard let left = colors.last?.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                                          let right = color.converted(to: space, intent: .defaultIntent, options: nil)?.components else {
                                        warn("渐变末段颜色转换失败，已回退纯色。")
                                        return false
                                    }
                                    let rgb = zip(left, right).prefix(3).map { $0 + ($1 - $0) * CGFloat(t) }
                                    colors.append(CGColor(colorSpace: space, components: rgb + [1])!)
                                    locations.append(1)
                                    break
                                }
                                locations.append(position / cycles)
                                colors.append(color)
                                if position == cycles { break }
                            }
                        }
                    } else {
                        warn("渐变周期数量或色标过多，已按 Direct 绘制。")
                    }
                } else {
                    warn("渐变 MapUnit 无效，已按 Direct 绘制。")
                }
            }
        } else if mode != "direct" {
            warn("渐变 MapType=\(gradient.mapType) 无效，已按 Direct 绘制。")
        }
        guard let cgGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                          colors: colors as CFArray, locations: locations) else {
            warn("无法创建渐变着色器，已回退纯色。")
            return false
        }
        ctx.setAlpha(alphaFactor(objectAlpha) * commonAlpha)
        var options: CGGradientDrawingOptions = []
        if gradient.extend == 1 || gradient.extend == 3 { options.insert(.drawsBeforeStartLocation) }
        if gradient.extend == 2 || gradient.extend == 3 { options.insert(.drawsAfterEndLocation) }
        let start = CGPoint(x: gradient.startPoint[0], y: gradient.startPoint[1])
        let end = CGPoint(x: gradient.endPoint[0], y: gradient.endPoint[1])
        switch gradient.kind {
        case .axial:
            ctx.drawLinearGradient(cgGradient, start: start, end: end, options: options)
        case .radial:
            let ratio = sqrt(1 - gradient.eccentricity * gradient.eccentricity)
            let angle = gradient.angle.truncatingRemainder(dividingBy: 360) * .pi / 180
            let ellipse = CGAffineTransform(rotationAngle: angle).scaledBy(x: 1, y: ratio)
            // 逆变换两个圆心，避免椭圆缩放改变渐变的起止位置。
            let inverse = ellipse.inverted()
            ctx.concatenate(ellipse)
            ctx.drawRadialGradient(cgGradient, startCenter: start.applying(inverse), startRadius: gradient.startRadius,
                                   endCenter: end.applying(inverse), endRadius: gradient.endRadius, options: options)
        }
        return true
    }

    /// 绘制复杂颜色：渐变保持原有矢量/裁剪实现，图案与网格在调用方已建立的裁剪区内绘制。
    private func drawComplexPaint(_ color: OFDColor, objectAlpha: Double, bounds: CGRect,
                                  objectToPDF: CGAffineTransform) -> Bool {
        let alpha = objectAlpha * alphaFactor(color.alpha)
        if let gradient = color.gradient {
            // drawGradient 的入参沿用 0...255 的 Alpha 约定。
            return drawGradient(gradient, objectAlpha: alpha * 255)
        }
        if let pattern = color.pattern {
            return drawPattern(pattern, objectAlpha: alpha, bounds: bounds, objectToPDF: objectToPDF)
        }
        if let mesh = color.mesh {
            return drawMesh(mesh, objectAlpha: alpha, bounds: bounds)
        }
        return false
    }

    // MARK: 底纹（Pattern）

    private func drawPattern(_ pattern: OFDPatternSpec, objectAlpha: Double, bounds: CGRect,
                             objectToPDF: CGAffineTransform) -> Bool {
        guard pattern.width.isFinite, pattern.height.isFinite,
              pattern.width > 0, pattern.height > 0 else {
            warn("图案填充的单元尺寸无效，已跳过该填充。")
            return false
        }
        guard !pattern.blocks.isEmpty else {
            warn("图案填充没有可绘制的单元内容，已跳过该填充。")
            return false
        }
        guard patternDepth < Self.maxPatternDepth else {
            warn("图案填充嵌套超过安全深度 \(Self.maxPatternDepth)，已跳过可能循环的内容。")
            return false
        }
        let rect = bounds.standardized
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return false }
        let ctm = affine(pattern.ctm)
        guard let inverseCTM = invertedIfInvertible(ctm) else {
            warn("图案填充的 CTM 不可逆，已跳过该填充。")
            return false
        }
        guard let inverseRoot = invertedIfInvertible(rootPageMatrix) else {
            warn("图案填充的页面变换不可逆，已跳过该填充。")
            return false
        }
        let relative = pattern.relativeTo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetBounds: CGRect
        let baseToCurrent: CGAffineTransform
        if relative == "page" {
            guard let inverseObject = invertedIfInvertible(objectToPDF) else {
                warn("图案填充的对象变换不可逆，已跳过该填充。")
                return false
            }
            targetBounds = rect.applying(objectToPDF.concatenating(inverseRoot))
            baseToCurrent = rootPageMatrix.concatenating(inverseObject)
        } else if relative == "object" || relative.isEmpty {
            targetBounds = rect
            baseToCurrent = .identity
        } else {
            warn("图案填充的 RelativeTo=\(pattern.relativeTo) 无效，已按 Object 处理。")
            targetBounds = rect
            baseToCurrent = .identity
        }
        guard targetBounds.width.isFinite, targetBounds.height.isFinite,
              abs(targetBounds.minX) < 1e9, abs(targetBounds.maxX) < 1e9,
              abs(targetBounds.minY) < 1e9, abs(targetBounds.maxY) < 1e9 else {
            warn("图案填充的目标区域超出可平铺范围，已跳过该填充。")
            return false
        }
        let patternBounds = targetBounds.applying(inverseCTM)
        guard patternBounds.width.isFinite, patternBounds.height.isFinite,
              abs(patternBounds.minX) < 1e9, abs(patternBounds.maxX) < 1e9,
              abs(patternBounds.minY) < 1e9, abs(patternBounds.maxY) < 1e9 else {
            warn("图案填充的逆变换范围无效，已跳过该填充。")
            return false
        }
        guard pattern.xStep.isFinite, pattern.yStep.isFinite, pattern.xStep > 0, pattern.yStep > 0 else {
            warn("图案填充的步进无效，已跳过该填充。")
            return false
        }
        // 仅枚举与填充区域真正相交的平铺单元；固定额外扩展一圈会让对齐单元也放大 16 倍。
        let rawStartI = floor((patternBounds.minX - pattern.width) / pattern.xStep)
        let rawEndI = ceil(patternBounds.maxX / pattern.xStep) - 1
        let rawStartJ = floor((patternBounds.minY - pattern.height) / pattern.yStep)
        let rawEndJ = ceil(patternBounds.maxY / pattern.yStep) - 1
        guard rawStartI.isFinite, rawEndI.isFinite, rawStartJ.isFinite, rawEndJ.isFinite,
              abs(rawStartI) < 1e9, abs(rawEndI) < 1e9,
              abs(rawStartJ) < 1e9, abs(rawEndJ) < 1e9 else {
            warn("图案填充的平铺索引超出范围，已跳过该填充。")
            return false
        }
        let minI = Int(rawStartI) + 1
        let maxI = Int(rawEndI)
        let minJ = Int(rawStartJ) + 1
        let maxJ = Int(rawEndJ)
        guard maxI >= minI, maxJ >= minJ else { return true }
        let tileCount = Double(maxI - minI + 1) * Double(maxJ - minJ + 1)
        guard tileCount <= Double(Self.maxPatternTiles) else {
            warn("图案填充需要平铺 \(Int(tileCount)) 个单元，超过安全上限 \(Self.maxPatternTiles)，已跳过该填充。")
            return false
        }
        guard patternTileBudget > 0 else {
            warn("图案填充累计平铺单元超过安全上限 \(Self.maxPatternTiles)，已跳过后续填充。")
            return true
        }
        let reflect = pattern.reflectMethod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let knownReflect = ["normal", "row", "column", "rowandcolumn", ""].contains(reflect)
        if !knownReflect {
            warn("图案填充的 ReflectMethod=\(pattern.reflectMethod) 无效，已按 Normal 处理。")
        }
        if objectAlpha <= 0 { return true }

        let savedPageMatrix = pageMatrix
        let savedStack = compositeTransformStack
        let savedPatternDepth = patternDepth
        let savedPageSpace = pageSpaceToPDF
        ctx.saveGState()
        let needsLayer = objectAlpha < 0.999
        if needsLayer {
            ctx.setAlpha(CGFloat(objectAlpha))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer {
            if needsLayer { ctx.endTransparencyLayer() }
            ctx.restoreGState()
            pageMatrix = savedPageMatrix
            compositeTransformStack = savedStack
            patternDepth = savedPatternDepth
            pageSpaceToPDF = savedPageSpace
        }
        // CellContent 使用独立毫米坐标系；单元内对象再由其自身 CTM/Boundary 定位。
        pageMatrix = .identity
        compositeTransformStack = []
        patternDepth = savedPatternDepth + 1
        let cellRect = CGRect(x: 0, y: 0, width: pattern.width, height: pattern.height)
        tiles: for i in minI...maxI {
            for j in minJ...maxJ {
                guard patternTileBudget > 0 else {
                    warn("图案填充累计平铺单元超过安全上限 \(Self.maxPatternTiles)，已跳过后续填充。")
                    break tiles
                }
                patternTileBudget -= 1
                let flipX = (reflect == "column" || reflect == "rowandcolumn") && i % 2 != 0
                let flipY = (reflect == "row" || reflect == "rowandcolumn") && j % 2 != 0
                var reflection = CGAffineTransform.identity
                if flipX || flipY {
                    reflection = CGAffineTransform(scaleX: flipX ? -1 : 1, y: flipY ? -1 : 1)
                        .concatenating(CGAffineTransform(translationX: flipX ? CGFloat(pattern.width) : 0,
                                                         y: flipY ? CGFloat(pattern.height) : 0))
                }
                let tileToPattern = reflection
                    .concatenating(CGAffineTransform(translationX: CGFloat(Double(i) * pattern.xStep),
                                                     y: CGFloat(Double(j) * pattern.yStep)))
                    .concatenating(ctm)
                let tileToCurrent = tileToPattern.concatenating(baseToCurrent)
                guard isFinite(tileToCurrent) else { continue }
                ctx.saveGState()
                ctx.concatenate(tileToCurrent)
                pageSpaceToPDF = tileToCurrent.concatenating(objectToPDF)
                ctx.clip(to: cellRect)
                renderBlocks(pattern.blocks, layerDrawParam: nil)
                ctx.restoreGState()
            }
        }
        return true
    }

    // MARK: 高洛德网格渐变

    private struct MeshVertex {
        let x: Double
        let y: Double
        let r: Double
        let g: Double
        let b: Double
        let a: Double
    }

    private func meshTriangleIndices(_ mesh: OFDMeshSpec) -> [(Int, Int, Int)] {
        var result: [(Int, Int, Int)] = []
        switch mesh.kind {
        case .lattice:
            guard let columns = mesh.verticesPerRow, columns >= 2,
                  mesh.points.count >= 4, mesh.points.count % columns == 0 else { return [] }
            let rows = mesh.points.count / columns
            guard rows >= 2 else { return [] }
            for row in 0..<(rows - 1) {
                for column in 0..<(columns - 1) {
                    let topLeft = row * columns + column
                    let topRight = topLeft + 1
                    let bottomLeft = (row + 1) * columns + column
                    let bottomRight = bottomLeft + 1
                    // 图 42：单元内 EdgeFlag 固定为 1，沿左下—右上对角线分为两个三角形。
                    result.append((topLeft, bottomLeft, topRight))
                    result.append((bottomRight, topRight, bottomLeft))
                }
            }
        case .gouraud:
            guard mesh.points.count >= 3 else { return [] }
            var index = 0
            var previous: (Int, Int, Int)?
            while index < mesh.points.count {
                let flag = mesh.points[index].edgeFlag
                if let (a, b, c) = previous, flag != 0 {
                    if flag == 1 {
                        result.append((b, c, index))
                        previous = (b, c, index)
                    } else {
                        result.append((a, c, index))
                        previous = (a, c, index)
                    }
                    index += 1
                } else {
                    guard index + 2 < mesh.points.count else { break }
                    let triangle = (index, index + 1, index + 2)
                    result.append(triangle)
                    previous = triangle
                    index += 3
                }
            }
        }
        return result
    }

    private func drawMesh(_ mesh: OFDMeshSpec, objectAlpha: Double, bounds: CGRect) -> Bool {
        let rect = bounds.standardized
        guard rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              abs(rect.minX) < 1e9, abs(rect.maxX) < 1e9,
              abs(rect.minY) < 1e9, abs(rect.maxY) < 1e9 else {
            warn("网格渐变的目标区域无效，已跳过该填充。")
            return false
        }
        let indices = meshTriangleIndices(mesh)
        guard !indices.isEmpty else {
            warn("网格渐变控制点不足或 VerticesPerRow 无效，已跳过该填充。")
            return false
        }
        let rgbSpace = CGColorSpaceCreateDeviceRGB()
        let resolved: [MeshVertex?] = mesh.points.map { point in
            guard point.x.isFinite, point.y.isFinite else { return nil }
            let color = resolveColor(point.color, objAlpha: nil).converted(to: rgbSpace, intent: .defaultIntent, options: nil)
            guard let components = color?.components, components.count >= 4 else { return nil }
            return MeshVertex(x: point.x, y: point.y, r: Double(components[0]), g: Double(components[1]),
                              b: Double(components[2]), a: Double(components[3]))
        }
        let triangles: [(MeshVertex, MeshVertex, MeshVertex)] = indices.compactMap { a, b, c in
            guard let va = resolved[a], let vb = resolved[b], let vc = resolved[c] else { return nil }
            return (va, vb, vc)
        }
        guard !triangles.isEmpty else {
            warn("网格渐变没有可用的控制点颜色，已跳过该填充。")
            return false
        }
        if objectAlpha <= 0 { return true }

        let area = Double(rect.width) * Double(rect.height)
        let maxPixels = 16_000_000.0
        let maxDimension = 8192.0
        let scale = min(8.0, sqrt(maxPixels / area), maxDimension / Double(rect.width), maxDimension / Double(rect.height))
        guard scale.isFinite, scale > 0 else {
            warn("网格渐变栅格化尺寸无效，已跳过该填充。")
            return false
        }
        let width = max(1, Int(ceil(Double(rect.width) * scale)))
        let height = max(1, Int(ceil(Double(rect.height) * scale)))
        guard width * height <= 16_777_216 else {
            warn("网格渐变栅格化尺寸超过安全上限，已跳过该填充。")
            return false
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let originX = Double(rect.minX), originY = Double(rect.minY)

        pixels.withUnsafeMutableBufferPointer { output in
            if mesh.extend, let back = mesh.backColor {
                let converted = resolveColor(back, objAlpha: nil).converted(to: rgbSpace, intent: .defaultIntent, options: nil)
                if let components = converted?.components, components.count >= 4 {
                    let a = min(max(Double(components[3]), 0), 1)
                    if a > 0 {
                        let r = UInt8((min(max(Double(components[0]), 0), 1) * a * 255).rounded())
                        let g = UInt8((min(max(Double(components[1]), 0), 1) * a * 255).rounded())
                        let b = UInt8((min(max(Double(components[2]), 0), 1) * a * 255).rounded())
                        let alpha = UInt8((a * 255).rounded())
                        for index in stride(from: 0, to: output.count, by: 4) {
                            output[index] = r; output[index + 1] = g; output[index + 2] = b; output[index + 3] = alpha
                        }
                    }
                }
            }
            func pixelRange(_ values: [Double], limit: Int) -> (Int, Int)? {
                guard let low = values.min(), let high = values.max() else { return nil }
                if high < 0 || low > Double(limit) { return nil }
                let lower = max(0, Int(max(floor(low), -1)))
                let upper = min(limit - 1, Int(min(ceil(high), Double(limit))))
                return lower <= upper ? (lower, upper) : nil
            }
            func clamped(_ value: Double) -> UInt8 {
                UInt8((min(max(value, 0), 1) * 255).rounded())
            }
            for triangle in triangles {
                let v0 = triangle.0, v1 = triangle.1, v2 = triangle.2
                let x0 = (v0.x - originX) * scale, y0 = (v0.y - originY) * scale
                let x1 = (v1.x - originX) * scale, y1 = (v1.y - originY) * scale
                let x2 = (v2.x - originX) * scale, y2 = (v2.y - originY) * scale
                let denominator = (y1 - y2) * (x0 - x2) + (x2 - x1) * (y0 - y2)
                guard denominator.isFinite, abs(denominator) > 1e-12 else { continue }
                guard let xRange = pixelRange([x0, x1, x2], limit: width),
                      let yRange = pixelRange([y0, y1, y2], limit: height) else { continue }
                for py in yRange.0...yRange.1 {
                    let y = Double(py) + 0.5
                    for px in xRange.0...xRange.1 {
                        let x = Double(px) + 0.5
                        let w0 = ((y1 - y2) * (x - x2) + (x2 - x1) * (y - y2)) / denominator
                        let w1 = ((y2 - y0) * (x - x2) + (x0 - x2) * (y - y2)) / denominator
                        let w2 = 1 - w0 - w1
                        guard w0 >= -1e-6, w1 >= -1e-6, w2 >= -1e-6 else { continue }
                        let a0 = max(0, w0), a1 = max(0, w1), a2 = max(0, w2)
                        let sum = a0 + a1 + a2
                        guard sum > 0 else { continue }
                        let u0 = a0 / sum, u1 = a1 / sum, u2 = a2 / sum
                        let alpha = u0 * v0.a + u1 * v1.a + u2 * v2.a
                        guard alpha > 0 else { continue }
                        let red = (u0 * v0.r + u1 * v1.r + u2 * v2.r) * alpha
                        let green = (u0 * v0.g + u1 * v1.g + u2 * v2.g) * alpha
                        let blue = (u0 * v0.b + u1 * v1.b + u2 * v2.b) * alpha
                        let offset = (py * width + px) * 4
                        let inverseAlpha = 1 - alpha
                        output[offset] = clamped(red + Double(output[offset]) / 255 * inverseAlpha)
                        output[offset + 1] = clamped(green + Double(output[offset + 1]) / 255 * inverseAlpha)
                        output[offset + 2] = clamped(blue + Double(output[offset + 2]) / 255 * inverseAlpha)
                        output[offset + 3] = clamped(alpha + Double(output[offset + 3]) / 255 * inverseAlpha)
                    }
                }
            }
        }
        if mesh.extend && mesh.backColor == nil {
            warn("网格渐变 Extend=1 但缺少 BackColor，范围外保持透明。")
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: rgbSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            warn("网格渐变位图创建失败，已跳过该填充。")
            return false
        }
        ctx.saveGState()
        ctx.setAlpha(CGFloat(objectAlpha))
        ctx.interpolationQuality = .high
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        ctx.restoreGState()
        return true
    }

    /// 解析 AbbreviatedData（表 36）：S/M 移动、L 直线、Q 二次曲线、B 三次曲线、
    /// A 椭圆弧、C 闭合。
    private func buildPath(_ data: String) -> CGPath? {
        let tokens = data.replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .map(String.init)
        let path = CGMutablePath()
        var index = 0
        var started = false
        var current = CGPoint.zero
        var start = CGPoint.zero

        func next() -> Double? {
            guard index < tokens.count else { return nil }
            guard let value = Double(tokens[index]), value.isFinite else {
                warn("路径坐标无效，已停止解析该路径。")
                return nil
            }
            index += 1
            return value
        }

        while index < tokens.count {
            switch tokens[index] {
            case "S", "M":
                index += 1
                guard let x = next(), let y = next() else { index = tokens.count; continue }
                current = CGPoint(x: x, y: y)
                start = current
                path.move(to: current)
                started = true
            case "L":
                index += 1
                guard started, let x = next(), let y = next() else { index = tokens.count; continue }
                current = CGPoint(x: x, y: y)
                path.addLine(to: current)
            case "Q":
                index += 1
                guard started, let cx = next(), let cy = next(), let x = next(), let y = next() else { index = tokens.count; continue }
                path.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: cx, y: cy))
                current = CGPoint(x: x, y: y)
            case "B":
                index += 1
                guard started, let c1x = next(), let c1y = next(), let c2x = next(), let c2y = next(),
                      let x = next(), let y = next() else { index = tokens.count; continue }
                path.addCurve(to: CGPoint(x: x, y: y),
                              control1: CGPoint(x: c1x, y: c1y), control2: CGPoint(x: c2x, y: c2y))
                current = CGPoint(x: x, y: y)
            case "A":
                index += 1
                guard started, let rx = next(), let ry = next(), let angle = next(),
                      let large = next(), let sweep = next(), let x = next(), let y = next() else { index = tokens.count; continue }
                appendArc(to: path, from: current, rx: rx, ry: ry, angleDeg: angle,
                          largeArc: large != 0, sweep: sweep != 0,
                          end: CGPoint(x: x, y: y))
                current = CGPoint(x: x, y: y)
            case "C":
                index += 1
                if started {
                    path.closeSubpath()
                    current = start
                }
            default:
                let token = tokens[index]
                if token.count == 1, token.first?.isLetter == true {
                    warn("路径缩写指令 \(token) 暂不支持，已跳过该指令。")
                }
                index += 1
            }
        }
        return started ? path : nil
    }

    /// 椭圆弧（端点参数化，rx ry angle large sweep x y），按 SVG 算法转中心参数化，
    /// 再以不超过 90° 的三次贝塞尔逼近。
    private func appendArc(to path: CGMutablePath, from current: CGPoint, rx: Double, ry: Double,
                           angleDeg: Double, largeArc: Bool, sweep: Bool, end: CGPoint) {
        var rx = abs(rx)
        var ry = abs(ry)
        guard rx > 0, ry > 0, current != end else {
            path.addLine(to: end)
            return
        }
        let phi = angleDeg * .pi / 180
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)
        let mid = CGPoint(x: (current.x + end.x) / 2, y: (current.y + end.y) / 2)
        let halfX = (current.x - end.x) / 2
        let halfY = (current.y - end.y) / 2
        let x1p = cosPhi * halfX + sinPhi * halfY
        let y1p = -sinPhi * halfX + cosPhi * halfY

        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1 {
            let sqrtLambda = sqrt(lambda)
            rx *= sqrtLambda
            ry *= sqrtLambda
        }

        let numerator = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
        let denominator = rx * rx * y1p * y1p + ry * ry * x1p * x1p
        guard numerator.isFinite, denominator.isFinite, denominator > 0 else {
            warn("椭圆弧计算超出数值范围，已用直线连接端点。")
            path.addLine(to: end)
            return
        }
        var coefficient = sqrt(max(0, numerator / denominator))
        if largeArc == sweep { coefficient = -coefficient }
        let centerXp = coefficient * rx * y1p / ry
        let centerYp = coefficient * -ry * x1p / rx

        let theta1 = atan2((y1p - centerYp) / ry, (x1p - centerXp) / rx)
        let theta2 = atan2((-y1p - centerYp) / ry, (-x1p - centerXp) / rx)
        guard theta1.isFinite, theta2.isFinite, centerXp.isFinite, centerYp.isFinite else {
            warn("椭圆弧计算超出数值范围，已用直线连接端点。")
            path.addLine(to: end)
            return
        }
        var deltaTheta = theta2 - theta1
        if !sweep, deltaTheta > 0 { deltaTheta -= 2 * .pi }
        if sweep, deltaTheta < 0 { deltaTheta += 2 * .pi }

        // 按不超过 90° 的段拆分逼近。
        let segmentCount = max(1, Int(ceil(abs(deltaTheta) / (.pi / 2))))
        let step = deltaTheta / Double(segmentCount)
        for segment in 0..<segmentCount {
            let t1 = theta1 + step * Double(segment)
            let t2 = t1 + step
            let k = 4.0 / 3.0 * tan(step / 4)
            let p0 = ellipsePoint(mid: mid, centerXp: centerXp, centerYp: centerYp, rx: rx, ry: ry,
                                  cosPhi: cosPhi, sinPhi: sinPhi, theta: t1)
            let p3 = ellipsePoint(mid: mid, centerXp: centerXp, centerYp: centerYp, rx: rx, ry: ry,
                                  cosPhi: cosPhi, sinPhi: sinPhi, theta: t2)
            let d1 = ellipseTangent(centerXp: centerXp, centerYp: centerYp, rx: rx, ry: ry,
                                    cosPhi: cosPhi, sinPhi: sinPhi, theta: t1)
            let d3 = ellipseTangent(centerXp: centerXp, centerYp: centerYp, rx: rx, ry: ry,
                                    cosPhi: cosPhi, sinPhi: sinPhi, theta: t2)
            path.addCurve(
                to: p3,
                control1: CGPoint(x: p0.x + k * d1.x, y: p0.y + k * d1.y),
                control2: CGPoint(x: p3.x - k * d3.x, y: p3.y - k * d3.y))
        }
    }

    /// 中心参数化坐标（相对端点中点、旋转了 φ 的椭圆坐标系）上的点，
    /// 旋转回页面坐标并平移回端点中点。
    private func ellipsePoint(mid: CGPoint, centerXp: Double, centerYp: Double, rx: Double, ry: Double,
                              cosPhi: Double, sinPhi: Double, theta: Double) -> CGPoint {
        let localX = centerXp + rx * cos(theta)
        let localY = centerYp + ry * sin(theta)
        return CGPoint(x: cosPhi * localX - sinPhi * localY + mid.x,
                       y: sinPhi * localX + cosPhi * localY + mid.y)
    }

    /// 椭圆参数曲线对 θ 的导数（切向），同样旋转回页面坐标。
    private func ellipseTangent(centerXp: Double, centerYp: Double, rx: Double, ry: Double,
                                cosPhi: Double, sinPhi: Double, theta: Double) -> CGPoint {
        _ = (centerXp, centerYp)
        let localX = -rx * sin(theta)
        let localY = ry * cos(theta)
        return CGPoint(x: cosPhi * localX - sinPhi * localY,
                       y: sinPhi * localX + cosPhi * localY)
    }

    // MARK: 图像

    private func drawImage(_ obj: OFDImageObject) {
        guard let url = resources.media[obj.resourceID],
              let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            warn("图像 \(obj.resourceID) 加载失败或格式不支持，已跳过。")
            return
        }
        ctx.saveGState()
        guard applyClips(obj.clips, objectBoundary: obj.boundary) else {
            ctx.restoreGState()
            return
        }
        var matrix: CGAffineTransform
        if let ctm = obj.ctm, ctm.count == 6, ctm.allSatisfy(\.isFinite) {
            matrix = CGAffineTransform(a: ctm[0], b: ctm[1], c: ctm[2], d: ctm[3], tx: ctm[4], ty: ctm[5])
        } else {
            matrix = CGAffineTransform(scaleX: CGFloat(max(obj.boundary.width, 0.0001)),
                                       y: CGFloat(max(obj.boundary.height, 0.0001)))
        }
        matrix = matrix.concatenating(CGAffineTransform(translationX: obj.boundary.x, y: obj.boundary.y))
        for parent in compositeTransformStack.reversed() { matrix = matrix.concatenating(parent) }
        matrix = matrix.concatenating(pageMatrix)
        guard isFinite(matrix), let image = decodedImage(source, resourceID: obj.resourceID, matrix: matrix) else {
            ctx.restoreGState()
            return
        }
        ctx.concatenate(matrix)
        ctx.setAlpha(CGFloat(alphaFactor(obj.alpha)))
        // OFD 坐标系 y 向下，而 CG 绘制在翻转 CTM 下会上下颠倒；
        // 在单位方框内翻转一次，使图像顶部对应边界上沿（与 Canvas drawImage 语义一致）。
        ctx.translateBy(x: 0, y: 1)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.restoreGState()
    }

    /// 按图像元数据与页面输出分辨率限制解码像素，避免小体积高像素图像造成内存峰值。
    private func decodedImage(_ source: CGImageSource, resourceID: String,
                              matrix: CGAffineTransform) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let sourceWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let sourceHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let origin = CGPoint.zero.applying(matrix)
        let unitX = CGPoint(x: 1, y: 0).applying(matrix)
        let unitY = CGPoint(x: 0, y: 1).applying(matrix)
        let widthPt = hypot(unitX.x - origin.x, unitX.y - origin.y)
        let heightPt = hypot(unitY.x - origin.x, unitY.y - origin.y)
        let budget = OFDImageSamplingBudget.plan(widthPt: widthPt, heightPt: heightPt,
                                                 sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        if budget.directDecode {
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                warn("图像 \(resourceID) 加载失败或格式不支持，已跳过。")
                return nil
            }
            return image
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: budget.maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            warn("图像 \(resourceID) 加载失败或格式不支持，已跳过。")
            return nil
        }
        if let sourceWidth, let sourceHeight {
            warn("图像 \(resourceID) 原始像素 \(sourceWidth)×\(sourceHeight) 超过输出采样预算，已降采样至 \(image.width)×\(image.height) 绘制。")
        } else {
            warn("图像 \(resourceID) 缺少像素元数据，已按输出采样预算降采样至 \(image.width)×\(image.height) 绘制。")
        }
        return image
    }

    // MARK: 颜色与绘制参数

    private func resolveFillColor(_ color: OFDColor?, drawParam: OFDDrawParam?, fallback: Bool,
                                  objectAlpha: Double? = nil) -> CGColor {
        if let color { return cgColor(resolveColor(color, objAlpha: objectAlpha)) }
        if let fill = drawParam?.fillColor { return cgColor(resolveColor(fill, objAlpha: objectAlpha)) }
        let alpha = fallback ? alphaFactor(objectAlpha) : 0
        return CGColor(gray: 0, alpha: CGFloat(alpha))
    }

    /// 依颜色空间把分量归一化；位深来自颜色空间资源，缺省按 8 位 RGB。
    private func resolveColor(_ color: OFDColor?, objAlpha: Double?) -> CGColor {
        if color?.pattern != nil {
            let alpha = alphaFactor(objAlpha) * alphaFactor(color?.alpha)
            warn("图案填充无法作为纯色使用，已回退黑色。")
            return cgColor(rgb: [0, 0, 0], alphaFactor: alpha)
        }
        if let mesh = color?.mesh {
            let alpha = alphaFactor(objAlpha) * alphaFactor(color?.alpha)
            guard let first = mesh.points.first else {
                warn("网格渐变没有可用控制点，已回退黑色。")
                return cgColor(rgb: [0, 0, 0], alphaFactor: alpha)
            }
            warn("网格渐变无法完整绘制，已回退首控制点颜色。")
            return resolveColor(first.color, objAlpha: alpha * 255)
        }
        if let gradient = color?.gradient {
            let alpha = alphaFactor(objAlpha) * alphaFactor(color?.alpha)
            guard !gradient.stops.isEmpty else {
                warn("渐变没有可用色标，已回退黑色。")
                return CGColor(red: 0, green: 0, blue: 0, alpha: alpha)
            }
            warn("渐变已使用中间色标近似。")
            let middle = gradient.stops[gradient.stops.count / 2]
            return resolveColor(middle.color, objAlpha: alpha * 255)
        }
        if let id = color?.colorSpace, resources.colorSpaces[id] == nil {
            warn("颜色空间 \(id) 未定义，已回退默认颜色空间或 RGB。")
        }
        let space = color?.colorSpace.flatMap { resources.colorSpaces[$0] }
            ?? resources.defaultCS.flatMap { resources.colorSpaces[$0] }
        let maxValue = Double(1 << min(space?.bits ?? 8, 16)) - 1
        let values: [Double]
        if let index = color?.index {
            if let palette = space?.palette, index >= 0, index < palette.count {
                values = palette[index]
            } else {
                warn("颜色索引 \(index) 在颜色空间 \(color?.colorSpace ?? "缺省") 中不可用，已按黑色近似。")
                values = []
            }
        } else {
            values = color?.values ?? []
        }
        func normalized(_ index: Int) -> Double {
            index < values.count ? values[index] / maxValue : 0
        }
        var r = 0.0
        var g = 0.0
        var b = 0.0
        if !values.isEmpty {
            // OFD 标准枚举为大写 GRAY/RGB/CMYK，同时兼容首字母大写写法。
            switch (space?.csType ?? "RGB").uppercased() {
            case "GRAY":
                let v = normalized(0)
                r = v; g = v; b = v
            case "CMYK" where values.count >= 4:
                let c = normalized(0), m = normalized(1), y = normalized(2), k = normalized(3)
                r = (1 - c) * (1 - k); g = (1 - m) * (1 - k); b = (1 - y) * (1 - k)
            default:
                r = normalized(0); g = normalized(1); b = normalized(2)
            }
        }
        // 颜色级 Alpha 与对象级 Alpha 相乘；两者缺省为不透明（255）。
        let alpha = alphaFactor(objAlpha) * alphaFactor(color?.alpha)
        return cgColor(rgb: [r, g, b], alphaFactor: alpha)
    }

    private func cgColor(_ rgba: CGColor) -> CGColor { rgba }

    private func cgColor(rgb: [Double], alphaFactor: Double) -> CGColor {
        CGColor(red: CGFloat(min(max(rgb[0], 0), 1)),
                green: CGFloat(min(max(rgb[1], 0), 1)),
                blue: CGFloat(min(max(rgb[2], 0), 1)),
                alpha: CGFloat(alphaFactor))
    }

    private func alphaFactor(_ alpha: Double?) -> Double {
        guard let alpha, alpha.isFinite, (0...255).contains(alpha) else { return 1 }
        return alpha / 255.0
    }

    /// 解析绘制参数：沿 Relative 链回退合并（子优先、父兜底），防循环引用；
    /// 图层绘制参数作最低优先级兜底。
    private func effectiveDrawParam(_ objectParam: String?, _ layerParam: String?) -> OFDDrawParam? {
        if let id = objectParam, resources.drawParams[id] == nil {
            warn("绘制参数 \(id) 未定义，已回退图层或默认值。")
        }
        func resolve(_ id: String?) -> OFDDrawParam? {
            guard let id, var param = resources.drawParams[id] else { return nil }
            var visited: Set<String> = [id]
            while let relative = param.relative, !visited.contains(relative),
                  let parent = resources.drawParams[relative] {
                visited.insert(relative)
                fillMissing(&param, from: parent)
                param.relative = parent.relative
            }
            return param
        }
        guard let own = resolve(objectParam) else { return resolve(layerParam) }
        var merged = own
        if let parent = resolve(layerParam) { fillMissing(&merged, from: parent) }
        return merged
    }

    private func fillMissing(_ destination: inout OFDDrawParam, from source: OFDDrawParam) {
        if destination.lineWidth == nil { destination.lineWidth = source.lineWidth }
        if destination.join == nil { destination.join = source.join }
        if destination.cap == nil { destination.cap = source.cap }
        if destination.miterLimit == nil { destination.miterLimit = source.miterLimit }
        if destination.dashOffset == nil { destination.dashOffset = source.dashOffset }
        if destination.dashPattern == nil { destination.dashPattern = source.dashPattern }
        if destination.fillColor == nil { destination.fillColor = source.fillColor }
        if destination.strokeColor == nil { destination.strokeColor = source.strokeColor }
    }

    private func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

}
