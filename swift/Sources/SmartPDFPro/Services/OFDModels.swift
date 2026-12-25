import CoreGraphics
import Foundation
import PDFKit

// MARK: - 对外结果与错误

/// OFD（GB/T 33190—2016）转 PDF 的结果。
struct OFDConversionResult {
    /// 可直接交给 PDFKit 打开的 PDF 数据。
    let pdfData: Data
    let pageCount: Int
    /// 每页尺寸，单位 pt。
    let pageSizes: [CGSize]
    /// 包内各文档体的标题（按出现顺序）。
    let titles: [String]
    /// 转换过程中跳过的不支持特性等提示信息。
    let warnings: [String]

    var pdfDocument: PDFDocument? { PDFDocument(data: pdfData) }
}

enum OFDError: LocalizedError {
    case notOFD(String)
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case .notOFD(let reason): return "不是有效的 OFD 文件：\(reason)"
        case .corrupt(let reason): return "OFD 文件解析失败：\(reason)"
        }
    }
}

// MARK: - 内部解析模型（坐标单位均为毫米）

struct OFDBox: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

enum OFDPageBlock {
    case text(OFDTextObject)
    case path(OFDPathObject)
    case image(OFDImageObject)
    case composite(OFDCompositeObject)
    case group([OFDPageBlock])
}

final class OFDGradientSpec {
    enum Kind { case axial, radial }
    struct Stop {
        var position: Double
        var color: OFDColor
    }
    var kind: Kind
    var startPoint: [Double]
    var endPoint: [Double]
    var startRadius: Double
    var endRadius: Double
    var eccentricity: Double
    var angle: Double
    var extend: Int
    var mapType: String
    var mapUnit: Double?
    var stops: [Stop]

    init(kind: Kind, startPoint: [Double], endPoint: [Double], startRadius: Double = 0,
         endRadius: Double = 0, eccentricity: Double = 0, angle: Double = 0,
         extend: Int = 0, mapType: String = "Direct", mapUnit: Double? = nil, stops: [Stop]) {
        self.kind = kind; self.startPoint = startPoint; self.endPoint = endPoint
        self.startRadius = startRadius; self.endRadius = endRadius
        self.eccentricity = eccentricity; self.angle = angle
        self.extend = extend; self.mapType = mapType; self.mapUnit = mapUnit; self.stops = stops
    }
}

final class OFDPatternSpec {
    var width: Double
    var height: Double
    var xStep: Double
    var yStep: Double
    var reflectMethod: String
    var relativeTo: String
    var ctm: [Double]?
    var blocks: [OFDPageBlock]

    init(width: Double, height: Double, xStep: Double, yStep: Double,
         reflectMethod: String, relativeTo: String, ctm: [Double]?, blocks: [OFDPageBlock]) {
        self.width = width; self.height = height; self.xStep = xStep; self.yStep = yStep
        self.reflectMethod = reflectMethod; self.relativeTo = relativeTo
        self.ctm = ctm; self.blocks = blocks
    }
}

enum OFDMeshKind {
    case gouraud
    case lattice
}

struct OFDMeshPoint {
    var x: Double
    var y: Double
    var color: OFDColor
    var edgeFlag: Int
}

final class OFDMeshSpec {
    var kind: OFDMeshKind
    var points: [OFDMeshPoint]
    var extend: Bool
    var backColor: OFDColor?
    var verticesPerRow: Int?

    init(kind: OFDMeshKind, points: [OFDMeshPoint], extend: Bool, backColor: OFDColor?, verticesPerRow: Int?) {
        self.kind = kind; self.points = points; self.extend = extend
        self.backColor = backColor; self.verticesPerRow = verticesPerRow
    }
}

struct OFDColor {
    var values: [Double]
    var colorSpace: String?
    var alpha: Double?
    /// 调色板颜色空间的 Color/@Index（优先于 Value）。
    var index: Int?
    /// 非纯色：FillColor/StrokeColor 子元素 AxialShd 或 RadialShd。
    var gradient: OFDGradientSpec? = nil
    var pattern: OFDPatternSpec? = nil
    var mesh: OFDMeshSpec? = nil

    var hasComplexPaint: Bool { gradient != nil || pattern != nil || mesh != nil }
}

struct OFDTextCode {
    var x: Double?
    var y: Double?
    var deltaX: [Double]
    var deltaY: [Double]
    var text: String
}

struct OFDClipPath {
    /// Path 子元素自身 CTM（可缺省）。
    var ctm: [Double]?
    var boundary: OFDBox?
    var abbreviatedData: String
    var rule: String?
}

struct OFDClipArea {
    var ctm: [Double]?
    var path: OFDClipPath?
    var text: OFDTextObject?
}

/// 一个 Clip 内多个 Area 取并集；对象有多个 Clip 时逐级求交。
struct OFDClip {
    var areas: [OFDClipArea]
}

struct OFDCGTransform {
    var codePosition: Int
    var codeCount: Int
    var glyphCount: Int
    var glyphs: [Int]
}

struct OFDTextObject {
    var boundary: OFDBox
    var ctm: [Double]?
    var drawParam: String?
    var alpha: Double?
    var font: String
    var size: Double
    /// 文字描边线宽（毫米，画布用户单位）；缺省走 DrawParam 或 0.353mm。
    var lineWidth: Double?
    var stroke: Bool?
    var fill: Bool?
    var hScale: Double?
    var charDirection: Double?
    var hasGlyphTransform: Bool
    var fillColor: OFDColor?
    var strokeColor: OFDColor?
    var textCodes: [OFDTextCode]
    var clips: [OFDClip] = []
    var cgTransforms: [OFDCGTransform] = []
}

struct OFDPathObject {
    var boundary: OFDBox
    var ctm: [Double]?
    var drawParam: String?
    var alpha: Double?
    var lineWidth: Double?
    var cap: String?
    var join: String?
    var miterLimit: Double?
    var dashOffset: Double?
    var dashPattern: [Double]?
    var stroke: Bool?
    var fill: Bool?
    var rule: String?
    var fillColor: OFDColor?
    var strokeColor: OFDColor?
    var abbreviatedData: String
    var clips: [OFDClip] = []
}

struct OFDCompositeObject {
    var resourceID: String
    var boundary: OFDBox
    var ctm: [Double]?
    var alpha: Double?
    var drawParam: String?
    var clips: [OFDClip] = []
}

struct OFDImageObject {
    var boundary: OFDBox
    var ctm: [Double]?
    var alpha: Double?
    var resourceID: String
    var clips: [OFDClip] = []
}

struct OFDLayer {
    var type: String
    var drawParam: String?
    var objects: [OFDPageBlock]
}

struct OFDTemplateRef {
    var templateID: String
    var zOrder: String?
}

struct OFDPageObject {
    var templates: [OFDTemplateRef]
    var area: OFDBox?
    var pageRes: [String]
    var layers: [OFDLayer]
}

struct OFDDrawParam {
    var relative: String?
    var lineWidth: Double?
    var join: String?
    var cap: String?
    var miterLimit: Double?
    var dashOffset: Double?
    var dashPattern: [Double]?
    var fillColor: OFDColor?
    var strokeColor: OFDColor?
}

struct OFDColorSpace {
    var csType: String
    var bits: Int
    var palette: [[Double]] = []
}

struct OFDResourceFont {
    var fontName: String
    var familyName: String?
    var fontFileURL: URL?
}

/// 单个文档解析出的资源表（文档级 + 页级已合并）。
struct OFDCompositeUnit {
    var blocks: [OFDPageBlock]
    var drawParam: String?
    var alpha: Double?
    var ctm: [Double]?
    var boundary: OFDBox?
}

struct OFDResources {
    var fonts: [String: OFDResourceFont] = [:]
    var media: [String: URL] = [:]
    var drawParams: [String: OFDDrawParam] = [:]
    var colorSpaces: [String: OFDColorSpace] = [:]
    var compositeUnits: [String: OFDCompositeUnit] = [:]
    var defaultCS: String?
}

/// 一页的全部渲染输入：页区域（已校验）、页内容、模板与资源。
struct OFDParsedPage {
    /// 已校验的页面物理区域（毫米），异常时已回退 A4。
    var area: OFDBox
    var page: OFDPageObject
    var backgroundTemplates: [OFDPageObject]
    var foregroundTemplates: [OFDPageObject]
    var resources: OFDResources
}

struct OFDParsedDocument {
    var pages: [OFDParsedPage]
    var titles: [String]
}