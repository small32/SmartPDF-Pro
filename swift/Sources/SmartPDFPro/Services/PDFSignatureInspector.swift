import Foundation
import PDFKit

/// 签名检测的三种结论。检测失败绝不能落成“未签名”：
/// 解析失败可能意味着包含签名的对象图恰好读不出来，放行会破坏既有签名。
enum PDFSignatureState: Equatable, Sendable {
    case unsigned
    case signed
    case unknown
}

struct PDFSignatureStatus: Equatable {
    let state: PDFSignatureState
    /// signed 时为签名证据；unknown 时为无法完成检测的原因。
    let reasons: [String]
    /// 加密文档无法在对象级检测签名；调用方应按加密语义给出专门拒绝原因，而非签名提示。
    let isEncrypted: Bool

    init(state: PDFSignatureState, reasons: [String], isEncrypted: Bool = false) {
        self.state = state
        self.reasons = reasons
        self.isEncrypted = isEncrypted
    }

    static let unsigned = PDFSignatureStatus(state: .unsigned, reasons: [])

    var hasSignatures: Bool { state == .signed }
    /// 编辑保护：已签名确认破坏签名，未知状态无法排除签名，同样禁止编辑。
    var blocksEditing: Bool { state != .unsigned }
}

/// 数字签名检测：通过原始 PDF 对象图检查 AcroForm `/SigFlags`、字段 `/FT /Sig`、
/// 签名值 `/V << /Type /Sig >>`、页面批注及 Catalog `/Perms`（DocMDP/UR3）。
/// 任何对象级编辑都会改变字节范围并让既有签名失效，因此编辑入口必须先显式拒绝。
///
/// 结论分三态：找到证据即 signed；未找到证据且遍历完整才 unsigned；
/// 对象解析失败、签名字段树遍历异常等一律 unknown，由调用方保守拒绝编辑。
enum PDFSignatureInspector {
    static let signedEditMessage = "文档包含数字签名，任何修改都会使签名失效，已拒绝编辑。如需编辑，可选择“创建未签名编辑副本…”，确认后仅在新副本中移除签名，不改写原文件。"

    static func unknownEditMessage(reasons: [String]) -> String {
        let detail = reasons.isEmpty ? "" : "（\(reasons.prefix(3).joined(separator: "；"))）"
        return "无法确认文档是否包含数字签名\(detail)。为避免破坏可能存在的签名，已拒绝编辑；“另存为 PDF 副本…”会原样保留文件字节。"
    }

    static func inspect(data: Data) -> PDFSignatureStatus {
        guard !data.isEmpty else {
            return PDFSignatureStatus(state: .unknown, reasons: ["文档数据为空，无法检测签名"])
        }
        let source: RawPDFSource
        do {
            source = try RawPDFSource(data: data)
        } catch let error as RawPDFError {
            if case .encrypted = error {
                return PDFSignatureStatus(state: .unknown, reasons: ["文档已加密，无法在对象级检测签名"], isEncrypted: true)
            }
            return PDFSignatureStatus(state: .unknown, reasons: [error.errorDescription ?? "PDF 结构解析失败"])
        } catch {
            return PDFSignatureStatus(state: .unknown, reasons: ["PDF 结构解析失败：\(error.localizedDescription)"])
        }
        var reasons: Set<String> = []
        do {
            try collectEvidence(in: source, reasons: &reasons)
        } catch {
            // 遍历中途异常：已有签名证据时文档必然已签名；否则无法排除签名，保守判未知。
            if reasons.isEmpty {
                let note = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return PDFSignatureStatus(state: .unknown, reasons: [note])
            }
        }
        guard !reasons.isEmpty else {
            return PDFSignatureStatus(state: .unsigned, reasons: [])
        }
        return PDFSignatureStatus(state: .signed, reasons: reasons.sorted())
    }

    /// 对已加载的 PDFDocument 做尽力检测（用于只拿到 PDFKit 对象、没有原始 bytes 的兼容入口）。
    /// PDFKit 无法导出字节时同样无法排除签名，必须返回未知而不是“未签名”。
    static func inspect(document: PDFDocument) -> PDFSignatureStatus {
        guard let data = document.dataRepresentation() else {
            return PDFSignatureStatus(state: .unknown, reasons: ["PDFKit 无法导出文档字节，无法在对象级检测签名"])
        }
        return inspect(data: data)
    }

    private static func collectEvidence(in source: RawPDFSource, reasons: inout Set<String>) throws {
        let catalog = try source.catalog
        if let perms = try resolvedDictionary(catalog["Perms"], in: source, context: "Catalog /Perms"), !perms.isEmpty {
            for key in ["DocMDP", "UR3", "UR", "MR"] where perms[key] != nil {
                reasons.insert("目录级权限签名 /Perms/\(key)")
            }
        }
        if let acro = try resolvedDictionary(catalog["AcroForm"], in: source, context: "Catalog /AcroForm") {
            if let flags = try resolvedInteger(acro["SigFlags"], in: source, context: "AcroForm /SigFlags"),
               (flags & 0b11) != 0 {
                reasons.insert("AcroForm /SigFlags 声明包含签名")
            }
            var visited: Set<Int> = []
            for field in try resolvedArray(acro["Fields"], in: source, context: "AcroForm /Fields") ?? [] {
                try inspectField(field, in: source, visited: &visited, reasons: &reasons)
            }
        }

        // 部分 PDF 的签名字段是页面 Widget，不一定出现在 AcroForm/Fields；逐页扫描批注。
        for page in try RawPDFAssembler.pages(in: source) {
            let annotations = try resolvedArray(page.dictionary["Annots"], in: source, context: "页 \(page.objectNumber) /Annots") ?? []
            for annotation in annotations {
                try inspectAnnotation(annotation, in: source, reasons: &reasons)
            }
        }
    }

    private static func inspectField(_ field: RawPDFValue, in source: RawPDFSource, visited: inout Set<Int>, reasons: inout Set<String>, depth: Int = 0) throws {
        guard depth < 128 else { throw RawPDFError.malformed("签名字段层级过深") }
        if case .reference(let id) = field {
            guard visited.insert(id).inserted else { return }
        }
        // /FT 可能写在 Parent 上（合并字段/Widget），沿 Parent 与 Kids 递归覆盖。
        guard let dict = try resolvedDictionary(field, in: source, context: "签名字段") else { return }
        if try resolvedName(dict["FT"], in: source, context: "字段 /FT") == "Sig" {
            reasons.insert("AcroForm 签名字段 /FT /Sig")
        }
        if let valueDict = try resolvedSignatureValue(dict["V"], in: source, context: "字段 /V"),
           try resolvedName(valueDict["Type"], in: source, context: "签名值 /Type") == "Sig" {
            reasons.insert("字段签名值 /V /Type /Sig")
        }
        for kid in try resolvedArray(dict["Kids"], in: source, context: "字段 /Kids") ?? [] {
            try inspectField(kid, in: source, visited: &visited, reasons: &reasons, depth: depth + 1)
        }
        if let parent = dict["Parent"] {
            try inspectField(parent, in: source, visited: &visited, reasons: &reasons, depth: depth + 1)
        }
    }

    private static func inspectAnnotation(_ annotation: RawPDFValue, in source: RawPDFSource, reasons: inout Set<String>) throws {
        guard let dict = try resolvedDictionary(annotation, in: source, context: "页面批注") else { return }
        if try resolvedName(dict["FT"], in: source, context: "批注 /FT") == "Sig" {
            reasons.insert("页面签名字段 /FT /Sig")
        }
        if let valueDict = try resolvedSignatureValue(dict["V"], in: source, context: "批注 /V"),
           try resolvedName(valueDict["Type"], in: source, context: "签名值 /Type") == "Sig" {
            reasons.insert("页面签名值 /V /Type /Sig")
        }
    }

    /// 解析字段/批注的 /V：文本、勾选、列表框等字段的 /V 本就是字符串/数字/布尔/数组，
    /// 非字典只说明不是签名值字典，不算结构异常；仅引用断裂才向上抛出。
    private static func resolvedSignatureValue(_ value: RawPDFValue?, in source: RawPDFSource, context: String) throws -> [String: RawPDFValue]? {
        guard let value, value != .null else { return nil }
        if case .reference = value {
            return try source.dictionary(value)
        }
        return value.dictionaryValue
    }

    // MARK: - 间接引用解析（引用目标异常视为结构异常，向上抛出转为未知）

    private static func resolvedDictionary(_ value: RawPDFValue?, in source: RawPDFSource, context: String) throws -> [String: RawPDFValue]? {
        guard let value, value != .null else { return nil }
        if let dict = try source.dictionary(value) { return dict }
        throw RawPDFError.malformed("\(context) 不是字典")
    }

    private static func resolvedArray(_ value: RawPDFValue?, in source: RawPDFSource, context: String) throws -> [RawPDFValue]? {
        guard let value, value != .null else { return nil }
        if case .reference(let id) = value {
            guard let items = try source.object(id).arrayValue else {
                throw RawPDFError.malformed("\(context) 引用目标不是数组")
            }
            return items
        }
        guard let items = value.arrayValue else {
            throw RawPDFError.malformed("\(context) 不是数组")
        }
        return items
    }

    private static func resolvedName(_ value: RawPDFValue?, in source: RawPDFSource, context: String) throws -> String? {
        guard let value, value != .null else { return nil }
        if let name = value.nameValue { return name }
        if case .reference(let id) = value {
            guard let name = try source.object(id).nameValue else {
                throw RawPDFError.malformed("\(context) 引用目标不是名称")
            }
            return name
        }
        throw RawPDFError.malformed("\(context) 不是名称")
    }

    private static func resolvedInteger(_ value: RawPDFValue?, in source: RawPDFSource, context: String) throws -> Int? {
        guard let value, value != .null else { return nil }
        if case .reference(let id) = value {
            guard let integer = try source.object(id).integerValue else {
                throw RawPDFError.malformed("\(context) 引用目标不是整数")
            }
            return integer
        }
        guard let integer = value.integerValue else {
            throw RawPDFError.malformed("\(context) 不是整数")
        }
        return integer
    }
}