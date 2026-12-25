import AppKit
import Foundation
import PDFKit

/// 单条被跳过或不兼容的 Skim 笔记说明（用于导入前差异报告）。
struct SkimImportIssue: Identifiable, Equatable {
    let id: String
    let pageIndex: Int?
    let type: String
    let reason: String
    var pageLabel: String { pageIndex.map { "第 \($0 + 1) 页" } ?? "未知页" }
}

struct SkimImportReport {
    let annotations: [SkimAnnotation]
    let totalNotes: Int
    let invalidCount: Int
    let unsupportedTypes: [String]
    /// 逐条跳过/不兼容原因，供导入前预览面板展示。
    var issues: [SkimImportIssue] = []

    var skippedCount: Int { max(0, totalNotes - annotations.count) }

    var summary: String {
        var text = "已导入 \(annotations.count) 条 Skim 批注"
        if skippedCount > 0 {
            var reasons: [String] = []
            if !unsupportedTypes.isEmpty { reasons.append("不支持类型 " + unsupportedTypes.joined(separator: "、")) }
            if invalidCount > 0 { reasons.append("格式或几何无效 \(invalidCount) 条") }
            text += "；跳过 \(skippedCount) 条（" + reasons.joined(separator: "，") + "）"
        }
        return text + "。"
    }
}

enum SkimImporter {
    static func annotations(from url: URL) -> [SkimAnnotation] {
        report(from: url).annotations
    }

    static func annotations(from data: Data) -> [SkimAnnotation] {
        report(from: data).annotations
    }

    static func report(from url: URL) -> SkimImportReport {
        guard let data = try? Data(contentsOf: url) else {
            return SkimImportReport(annotations: [], totalNotes: 0, invalidCount: 0, unsupportedTypes: [])
        }
        return report(from: data)
    }

    /// 自报告导入：除成功条目外，统计不支持的类型与格式/几何无效条目，供界面向用户说明。
    static func report(from data: Data) -> SkimImportReport {
        guard let root = unarchive(data) else {
            return SkimImportReport(annotations: [], totalNotes: 0, invalidCount: 0, unsupportedTypes: [])
        }
        let resolver = ArchiveResolver(root: root)
        guard let notes = resolver.topNotes() else {
            return SkimImportReport(annotations: [], totalNotes: 0, invalidCount: 0, unsupportedTypes: [])
        }
        var parsed: [SkimAnnotation] = []
        var unsupported = Set<String>()
        var invalid = 0
        var issues: [SkimImportIssue] = []
        for (index, note) in notes.enumerated() {
            let rawType = (resolver.string(resolver.field(note, "type")) ?? "未知")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let page = resolver.integer(resolver.field(note, "pageIndex"))
            if let item = resolver.parse(note) {
                parsed.append(item)
            } else if let type = resolver.lastUnsupportedType {
                unsupported.insert(type)
                issues.append(SkimImportIssue(
                    id: "skip-\(index)", pageIndex: page, type: type,
                    reason: "不支持的批注类型“\(type)”。"
                ))
            } else {
                invalid += 1
                issues.append(SkimImportIssue(
                    id: "invalid-\(index)", pageIndex: page, type: rawType.isEmpty ? "未知" : rawType,
                    reason: "页码、边界或几何格式无效。"
                ))
            }
        }
        return SkimImportReport(
            annotations: parsed, totalNotes: notes.count, invalidCount: invalid,
            unsupportedTypes: unsupported.sorted(), issues: issues
        )
    }

    /// 导入前校验目标 PDF 页数、页面尺寸和几何有效性。
    static func validate(_ annotations: [SkimAnnotation], for document: PDFDocument) throws {
        guard !annotations.isEmpty else { throw SkimImportError.empty }
        for item in annotations {
            guard item.pageIndex >= 0, item.pageIndex < document.pageCount else {
                throw SkimImportError.invalidPage(item.pageIndex, max: document.pageCount)
            }
            let page = document.page(at: item.pageIndex)
            let bounds = page?.bounds(for: .cropBox) ?? .zero
            guard bounds.width > 0, bounds.height > 0 else { continue }
            // Skim 存的是 PDF 原始用户坐标（未旋转的 cropBox 空间）；PDFKit 的批注 bounds
            // 同样使用原始坐标并自动随页旋转渲染，因此两者直接比较，不能用显示尺寸校验。
            let rawSize = PageGeometry.finiteSize(bounds.size)
            guard AnnotationWriter.isValidRect(item.bounds) else {
                throw SkimImportError.invalidGeometry("第 \(item.pageIndex + 1) 页边界非法")
            }
            for quad in item.quads {
                guard quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
                    throw SkimImportError.invalidGeometry("第 \(item.pageIndex + 1) 页四边形无效")
                }
            }
            for stroke in item.strokes {
                guard AnnotationWriter.isValidPoints(stroke) else {
                    throw SkimImportError.invalidGeometry("第 \(item.pageIndex + 1) 页笔画无效")
                }
            }
            if item.type == .ink || item.type == .highlight || item.type == .underline || item.type == .strike {
                let hasGeometry = item.type == .ink
                    ? item.strokes.contains(where: AnnotationWriter.isValidPoints)
                    : item.quads.contains { $0.count == 4 && $0.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) }
                guard hasGeometry else {
                    throw SkimImportError.invalidGeometry("第 \(item.pageIndex + 1) 页缺少有效几何")
                }
            }
            let tolerance = max(2.0, rawSize.width * 0.02)
            if item.bounds.minX < bounds.minX - tolerance || item.bounds.minY < bounds.minY - tolerance
                || item.bounds.maxX > bounds.maxX + tolerance
                || item.bounds.maxY > bounds.maxY + tolerance {
                throw SkimImportError.sizeMismatch(page: item.pageIndex)
            }
        }
    }

    private static func unarchive(_ data: Data) -> Any? {
        // NSKeyedArchiver 归档与手写 plist 都是标准 plist；直接解析对象图，
        // 避免 NSKeyedUnarchiver 对外部 .skim 文件执行类反归档（更安全、也不会崩溃）。
        try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }

    private final class ArchiveResolver {
        private let objects: [Any]
        private let top: [String: Any]?
        private let rawRoot: Any?
        private(set) var lastUnsupportedType: String?

        init(root: Any) {
            if let dict = root as? [String: Any], dict["$archiver"] != nil {
                objects = (dict["$objects"] as? [Any]) ?? []
                top = dict["$top"] as? [String: Any]
                rawRoot = nil
            } else {
                objects = []
                top = nil
                rawRoot = root
            }
        }

        func topNotes() -> [[String: Any]]? {
            if let top, let ref = top["root"] ?? top.values.first {
                let value = resolveUID(ref) ?? ref
                if let list = value as? [[String: Any]] { return list }
                if let dict = value as? [String: Any] {
                    if let keys = array(dict["NS.keys"]), let values = array(dict["NS.objects"]) {
                        return keys.indices.compactMap { index in
                            index < values.count ? (resolveUID(values[index]) ?? values[index]) as? [String: Any] : nil
                        }
                    }
                    // 根节点是 NSArray：归档为 {"NS.objects": [UID, UID, ...]}。
                    if let values = array(dict["NS.objects"]) {
                        return values.compactMap { resolveUID($0) as? [String: Any] }
                    }
                    return [dict]
                }
            }
            if let rawRoot {
                if let list = rawRoot as? [[String: Any]] { return list }
                if let dict = rawRoot as? [String: Any] { return [dict] }
            }
            return nil
        }

        /// 解码 NSKeyedArchiver 的对象引用：真实归档里是私有 CFKeyedArchiverUID，
        /// 其描述形如 `<CFKeyedArchiverUID 0x...>{value = N}`；手写 plist 则可能是整数。
        private func directIndex(_ value: Any) -> Int? {
            if let number = value as? NSNumber { return number.intValue }
            if let int = value as? Int { return int }
            // 集合/字符串/数据即使内部含有 UID 也不是 UID 本身，不能从它们的描述中提取数字。
            guard !(value is String), !(value is Data), !(value is NSDictionary),
                  !(value is NSArray), !(value is [Any]), !(value is [String: Any]) else { return nil }
            let description = String(describing: value)
            guard description.contains("<CFKeyedArchiverUID"),
                  let marker = description.range(of: "{value = ") else { return nil }
            let digits = description[marker.upperBound...].prefix { $0.isNumber }
            return Int(digits)
        }

        func resolve(_ value: Any?) -> Any? {
            guard let value else { return nil }
            if objects.isEmpty { return value }
            if let index = directIndex(value), index >= 0, index < objects.count {
                return objects[index]
            }
            return value
        }

        func field(_ dict: [String: Any], _ key: String) -> Any? {
            if objects.isEmpty { return dict[key] }
            guard let keys = array(dict["NS.keys"]), let values = array(dict["NS.objects"]) else {
                return dict[key]
            }
            for (index, storedKey) in keys.enumerated() where index < values.count {
                if string(storedKey) == key { return values[index] }
            }
            return nil
        }


        func string(_ value: Any?) -> String? {
            if let text = value as? String { return text }
            if let number = value as? NSNumber { return number.stringValue }
            guard let resolved = resolveUID(value), resolved as? String != value as? String else { return nil }
            if let text = resolved as? String { return text }
            if let number = resolved as? NSNumber { return number.stringValue }
            guard let dict = resolved as? [String: Any] else { return nil }
            return string(dict["NS.string"] ?? dict["NSString"])
        }

        func integer(_ value: Any?) -> Int? {
            if let number = value as? NSNumber { return number.intValue }
            if let int = value as? Int { return int }
            guard let resolved = resolveUID(value) else { return nil }
            if let number = resolved as? NSNumber { return number.intValue }
            if let dict = resolved as? [String: Any], let inner = dict["NS.intval"] {
                return integer(inner)
            }
            if let text = resolved as? String { return Int(text) }
            return nil
        }

        func array(_ value: Any?) -> [Any]? {
            if let list = value as? [Any] { return list }
            // 归档的 NSArray/NSMutableArray 本身是 {"NS.objects":[UID...]} 字典。
            if let dict = value as? [String: Any], let list = dict["NS.objects"] as? [Any] { return list }
            guard let resolved = resolveUID(value) else { return nil }
            if let list = resolved as? [Any] { return list }
            return (resolved as? [String: Any])?["NS.objects"] as? [Any]
        }

        func data(_ value: Any?) -> Data? {
            if let data = value as? Data { return data }
            guard let resolved = resolveUID(value) else { return nil }
            if let data = resolved as? Data { return data }
            guard let dict = resolved as? [String: Any] else { return nil }
            if let data = dict["NS.data"] as? Data { return data }
            if let base64 = string(dict["NS.string"]) { return Data(base64Encoded: base64) }
            return nil
        }

        private func resolveUID(_ value: Any?) -> Any? {
            guard let value else { return nil }
            if let index = directIndex(value), objects.indices.contains(index), index > 0 {
                return objects[index]
            }
            return nil
        }

        func parse(_ note: [String: Any]) -> SkimAnnotation? {
            lastUnsupportedType = nil
            guard let rawType = string(field(note, "type")) else { return nil }
            let typeName = rawType.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let type: SkimAnnotationType
            switch typeName {
            case "Note", "Text": type = .note
            case "Square": type = .square
            case "Highlight": type = .highlight
            case "Underline": type = .underline
            case "StrikeOut": type = .strike
            case "Ink": type = .ink
            case "FreeText": type = .text
            default:
                lastUnsupportedType = typeName.isEmpty ? "未知" : String(typeName.prefix(32))
                return nil
            }

            guard let page = integer(field(note, "pageIndex")), page >= 0,
                  let boundsString = string(field(note, "bounds")),
                  let bounds = parseBounds(boundsString),
                  AnnotationWriter.isValidRect(bounds) else { return nil }

            let attributed = parseRichText(field(note, "text"))
                ?? parseRichText(field(note, "RTFData"))
                ?? parseRichText(field(note, "RTFDData"))
            let title = string(field(note, "contents")) ?? string(field(note, "string")) ?? ""
            let body = (attributed?.string.replacingOccurrences(of: "\u{FFFC}", with: "") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var contents = title
            if !body.isEmpty, body != title {
                contents = title.isEmpty ? body : "\(title)\n\n\(body)"
            }
            if contents.contains("\0") { return nil }

            let localPoint: (Any?) -> NSPoint? = { value in
                guard let text = self.string(value), let p = self.parsePoint(text) else { return nil }
                let x = p.x + bounds.origin.x
                let y = p.y + bounds.origin.y
                guard x.isFinite, y.isFinite else { return nil }
                return NSPoint(x: x, y: y)
            }

            var quads: [[NSPoint]] = []
            var strokes: [[NSPoint]] = []
            switch type {
            case .highlight, .underline, .strike:
                guard let rawPoints = array(field(note, "quadrilateralPoints")),
                      !rawPoints.isEmpty, rawPoints.count % 4 == 0 else { return nil }
                for stride in 0..<(rawPoints.count / 4) {
                    let slice = rawPoints[(stride * 4)..<(stride * 4 + 4)]
                    guard let quad = normalizeQuads(slice.compactMap(localPoint)) else { return nil }
                    quads.append(quad)
                }
            case .ink:
                guard let lists = array(field(note, "pointLists")) else { return nil }
                for list in lists {
                    guard let raw = array(list) else { continue }
                    let stroke = raw.compactMap(localPoint)
                    guard stroke.count > 1, stroke.contains(where: { $0 != stroke[0] }) else { continue }
                    strokes.append(stroke)
                }
                guard !strokes.isEmpty else { return nil }
            default:
                break
            }

            let hasGeometry = type == .square || !quads.isEmpty || !strokes.isEmpty
            guard !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasGeometry else {
                return nil
            }

            return SkimAnnotation(
                pageIndex: page,
                type: type,
                bounds: bounds,
                contents: contents,
                color: parseColor(field(note, "color")),
                points: strokes.first,
                strokes: strokes,
                quads: quads,
                attributedContents: attributed
            )
        }

        /// Skim 在无附件时写 RTF（首部 `{\rtf`），含附件时写扁平 RTFD（首部 `rtfd`）。
        /// 两者必须交给对应的 AppKit 解码器；RTFD 的附件占位符 U+FFFC 由调用方清理。
        private func parseRichText(_ value: Any?) -> NSAttributedString? {
            guard let value else { return nil }
            // 纯文本正文在部分归档中直接是 NSString，而不是富文本 NSData。
            if let plain = value as? String {
                return plain.isEmpty ? nil : NSAttributedString(string: plain)
            }
            guard let rich = data(value), !rich.isEmpty else { return nil }
            let first = rich.firstIndex(where: { !($0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D) }) ?? rich.startIndex
            let isRTF = rich[first...].starts(with: Data("{\\rtf".utf8))
            let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
                .documentType: isRTF ? NSAttributedString.DocumentType.rtf : NSAttributedString.DocumentType.rtfd
            ]
            return try? NSAttributedString(data: rich, options: options, documentAttributes: nil)
        }

        private func parseColor(_ value: Any?) -> NSColor? {
            guard let value else { return nil }
            let current = resolveUID(value) ?? value
            if let color = current as? NSColor { return color }
            // 归档的 NSArray / 普通数组：元素可能是直接数值，也可能是 NSNumber 的 UID。
            if let components = current as? [Double] { return color(from: components) }
            if let components = current as? [CGFloat] { return color(from: components) }
            if let list = array(current) { return color(from: list) }
            // 归档的 NSColor 常见形态：NSRGB / NSWhite 分量以字符串或 Data 保存。
            if let dict = current as? [String: Any] {
                for key in ["NSRGB", "NSWhite", "NS.components"] {
                    guard let raw = dict[key] else { continue }
                    let resolved = resolveUID(raw) ?? raw
                    let text: String?
                    if let string = resolved as? String { text = string }
                    else if let data = resolved as? Data { text = String(data: data, encoding: .utf8) }
                    else if let data = data(raw) { text = String(data: data, encoding: .utf8) }
                    else { text = nil }
                    guard let text else { continue }
                    let numbers = text.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                        .split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
                        .compactMap { Double($0) }
                    if let color = color(from: numbers) { return color }
                }
            }
            return nil
        }

        private func color(from values: [Any]) -> NSColor? {
            let numbers = values.compactMap { value -> Double? in
                let resolved = resolveUID(value) ?? value
                return (resolved as? NSNumber)?.doubleValue
            }
            return color(from: numbers)
        }

        private func color(from numbers: [Double]) -> NSColor? {
            guard numbers.allSatisfy(\.isFinite) else { return nil }
            // 与 Rust 参考一致：1 分量为灰度，2 分量为灰度+透明度，3/4 分量为 RGB(A)。
            if numbers.count == 1 || numbers.count == 2 {
                let gray = min(max(numbers[0], 0), 1)
                let alpha = numbers.count == 2 ? min(max(numbers[1], 0), 1) : 1
                return NSColor(calibratedWhite: gray, alpha: alpha)
            }
            guard numbers.count >= 3 else { return nil }
            let alpha = numbers.count >= 4 ? numbers[3] : 1
            return NSColor(
                calibratedRed: min(max(numbers[0], 0), 1),
                green: min(max(numbers[1], 0), 1),
                blue: min(max(numbers[2], 0), 1),
                alpha: min(max(alpha, 0), 1)
            )
        }

        private func parseBounds(_ text: String) -> NSRect? {
            let scanner = Scanner(string: text)
            scanner.charactersToBeSkipped = CharacterSet(charactersIn: "{}, ")
            var x = 0.0, y = 0.0, width = 0.0, height = 0.0
            guard scanner.scanDouble(&x), scanner.scanDouble(&y),
                  scanner.scanDouble(&width), scanner.scanDouble(&height),
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite,
                  width > 0, height > 0 else { return nil }
            return NSRect(x: x, y: y, width: width, height: height)
        }

        private func parsePoint(_ text: String) -> NSPoint? {
            let scanner = Scanner(string: text)
            scanner.charactersToBeSkipped = CharacterSet(charactersIn: "{}, ")
            var x = 0.0, y = 0.0
            guard scanner.scanDouble(&x), scanner.scanDouble(&y), x.isFinite, y.isFinite else { return nil }
            return NSPoint(x: x, y: y)
        }

        /// 将四边形归一化为 PDF 的 `[左上, 右上, 左下, 右下]` 阅读顺序。
        /// 与 Rust 参考版 normalize_quad_order 同算法：兼容新版 `[UL,UR,LL,LR]`
        /// 与旧版 Skim `[UL,UR,LR,LL]`（远端边方向相反），并拒绝共线/退化四边形。
        private func normalizeQuads(_ points: [NSPoint]) -> [NSPoint]? {
            guard points.count == 4,
                  points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
            var quad = points
            let direction = (quad[1].x - quad[0].x) * (quad[3].x - quad[2].x)
                + (quad[1].y - quad[0].y) * (quad[3].y - quad[2].y)
            if direction < 0 { quad.swapAt(2, 3) }
            let cross = (quad[1].x - quad[0].x) * (quad[2].y - quad[0].y)
                - (quad[1].y - quad[0].y) * (quad[2].x - quad[0].x)
            guard cross.isFinite, cross != 0 else { return nil }
            // PDF 正 y 轴向上：保持阅读方向的负叉积表示上边在前，若相反则整体翻转。
            if cross > 0 {
                quad.swapAt(0, 2)
                quad.swapAt(1, 3)
            }
            return quad
        }
    }
}
