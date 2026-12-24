import CoreGraphics
import Foundation
import PDFKit

/// 页面编辑（旋转/删除/移动/提取/合并/裁剪）的集中实现。
///
/// 集成方式：所有原地修改的函数都设计为在 `DocumentTab.mutate { }` 的闭包内调用，
/// 从而进入既有撤销栈；失败时抛出 `PageEditError`，调用方捕获后写入
/// `tab.errorMessage`。`extract` 返回新文档，不落盘。
///
/// PDFKit 保真说明（实测结论见 PageEditTests）：
/// - 插入/提取页面时 PDFKit 深拷贝页面资源、内容流与批注（含链接、表单 widget
///   及其外观流），表单值随页面保留。
/// - 删除页面时先解除仍存活批注对已删页批注的回复关系（IRT/RT/Popup/Parent），
///   再移除页面，避免悬空引用。
/// - 合并外部 PDF 时，链接的 URI 动作原样保留；GoTo 目标指向来源文档内部页时
///   PDFKit 无法跨文档重映射（见测试报告的限制）。
/// - OCG 图层定义位于文档目录级（/OCProperties），PDFKit 合并页面时不会携带，
///   属于已知限制。
enum PageEditError: LocalizedError, Equatable {
    case documentEncrypted
    case documentSigned
    case signatureUnknown(String)
    case editingNotAllowed
    case pageAssemblyNotAllowed
    case extractionNotAllowed
    case mergeSourceEncrypted
    case mergeSourceNoPages
    case noPagesSelected
    case invalidPageIndex
    case mustKeepOnePage
    case invalidTargetIndex(Int)
    case invalidCropRect
    case writeFailed
    case objectStructure(String)

    var errorDescription: String? {
        switch self {
        case .documentEncrypted:
            return "文档已加密，无法编辑页面。"
        case .documentSigned:
            return PDFSignatureInspector.signedEditMessage
        case .signatureUnknown(let reason):
            return PDFSignatureInspector.unknownEditMessage(reasons: [reason])
        case .editingNotAllowed:
            return "当前 PDF 权限不允许修改文档内容。"
        case .pageAssemblyNotAllowed:
            return "当前 PDF 权限不允许插入、删除、移动或旋转页面。"
        case .extractionNotAllowed:
            return "当前 PDF 权限不允许提取或复制页面。"
        case .mergeSourceEncrypted:
            return "无法合并加密的 PDF。"
        case .mergeSourceNoPages:
            return "要合并的 PDF 没有页面。"
        case .noPagesSelected:
            return "请先选择页面。"
        case .invalidPageIndex:
            return "页码超出范围或重复。"
        case .mustKeepOnePage:
            return "至少需要保留一页。"
        case .invalidTargetIndex(let index):
            return "目标页码 \(index + 1) 超出可移动范围。"
        case .invalidCropRect:
            return "裁剪范围无效或太小。"
        case .writeFailed:
            return "保存 PDF 失败。"
        case .objectStructure(let reason):
            return "PDF 对象级编辑失败：\(reason)"
        }
    }
}

enum PageEditService {
    // MARK: - 权限检查

    /// 编辑（旋转/删除/移动/裁剪）前的通用检查：未加密且允许修改内容。
    static func validateEditing(_ doc: PDFDocument) throws {
        guard !doc.isEncrypted else { throw PageEditError.documentEncrypted }
        try validateSignatureStatus(PDFSignatureInspector.inspect(document: doc))
        guard doc.allowsDocumentChanges else { throw PageEditError.editingNotAllowed }
    }

    private static func validateRawNotSigned(_ data: Data) throws {
        let status = PDFSignatureInspector.inspect(data: data)
        // 加密文档无法完成签名检测：放行给后续加密/权限检查给出专门的拒绝原因。
        guard !status.isEncrypted else { return }
        try validateSignatureStatus(status)
    }

    /// 三态签名判定：已签名与未知都拒绝编辑，未知时给出可区分的准确原因。
    private static func validateSignatureStatus(_ status: PDFSignatureStatus) throws {
        switch status.state {
        case .signed:
            throw PageEditError.documentSigned
        case .unknown:
            throw PageEditError.signatureUnknown(status.reasons.first ?? "对象结构检查未完成")
        case .unsigned:
            return
        }
    }

    /// 页面管理类操作（插入/删除/移动/旋转）额外要求允许页面组装。
    static func validatePageAssembly(_ doc: PDFDocument) throws {
        try validateEditing(doc)
        guard doc.allowsDocumentAssembly else { throw PageEditError.pageAssemblyNotAllowed }
    }

    /// 提取/合并来源（复制页面）要求允许内容提取。
    static func validateExtraction(_ doc: PDFDocument) throws {
        guard !doc.isEncrypted else { throw PageEditError.documentEncrypted }
        try validateSignatureStatus(PDFSignatureInspector.inspect(document: doc))
        guard doc.allowsCopying else { throw PageEditError.extractionNotAllowed }
    }

    /// 合并入口检查：目标文档可组装页面，来源文档未加密、允许复制且有页面。
    static func validateMerge(target: PDFDocument, source: PDFDocument) throws {
        try validatePageAssembly(target)
        try validateExtraction(source)
        guard source.pageCount > 0 else { throw PageEditError.mergeSourceNoPages }
    }

    // MARK: - 页码校验

    /// 校验页码列表非空、无重复、都在范围内，返回升序排序结果。
    static func normalizedIndices(_ pages: [Int], pageCount: Int) throws -> [Int] {
        guard !pages.isEmpty else { throw PageEditError.noPagesSelected }
        var seen = Set<Int>()
        for page in pages {
            guard page >= 0, page < pageCount, seen.insert(page).inserted else {
                throw PageEditError.invalidPageIndex
            }
        }
        return pages.sorted()
    }

    // MARK: - 编辑操作

    /// 将选中页各旋转 90°（先吸附到 90° 的倍数，与渲染行为一致）。
    static func rotate(_ doc: PDFDocument, pages: [Int]) throws {
        try validatePageAssembly(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        for index in indices {
            guard let page = doc.page(at: index) else { continue }
            page.rotation = (PageGeometry.snappedRotation(page.rotation) + 90) % 360
        }
    }

    /// 删除选中页，至少保留一页。删除前解除存活批注对已删页批注的回复关系。
    static func delete(_ doc: PDFDocument, pages: [Int]) throws {
        try validatePageAssembly(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        guard doc.pageCount - indices.count >= 1 else { throw PageEditError.mustKeepOnePage }
        let deletedPages = indices.compactMap { doc.page(at: $0) }
        unlinkReplies(onDeletedPages: deletedPages, in: doc)
        for index in indices.reversed() {
            doc.removePage(at: index)
        }
    }

    /// 将选中页（保持相对顺序）整体移动到最终文档的 `finalStartIndex` 位置
    /// （0 起算）。PDFKit 无原地重排，实现为先移除再插入（深拷贝页面与批注）。
    static func move(_ doc: PDFDocument, pages: [Int], finalStartIndex: Int) throws {
        try validatePageAssembly(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        guard finalStartIndex >= 0, finalStartIndex <= doc.pageCount - indices.count else {
            throw PageEditError.invalidTargetIndex(finalStartIndex)
        }
        let moving = indices.compactMap { doc.page(at: $0) }
        guard moving.count == indices.count else { throw PageEditError.invalidPageIndex }
        for index in indices.reversed() {
            doc.removePage(at: index)
        }
        for (offset, page) in moving.enumerated() {
            doc.insert(page, at: finalStartIndex + offset)
        }
    }

    /// 将选中页提取为新的 PDFDocument（按选中顺序）。要求来源允许复制。
    static func extract(_ doc: PDFDocument, pages: [Int]) throws -> PDFDocument {
        try validateExtraction(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        let output = PDFDocument()
        for (offset, index) in indices.enumerated() {
            guard let page = doc.page(at: index) else { continue }
            output.insert(page, at: offset)
        }
        guard output.pageCount == indices.count else { throw PageEditError.writeFailed }
        return output
    }

    /// 将另一文档的全部页面追加到末尾。
    static func merge(target: PDFDocument, with source: PDFDocument) throws {
        try validateMerge(target: target, source: source)
        for index in 0..<source.pageCount {
            guard let page = source.page(at: index) else { continue }
            target.insert(page, at: target.pageCount)
        }
    }

    /// 裁剪指定页：`rect` 为页面坐标系（未旋转）中的矩形，与 MediaBox 求交后
    /// 写入 CropBox。范围无效或过小（任一边小于 1pt）时抛错。
    static func crop(_ doc: PDFDocument, page index: Int, rect: CGRect) throws {
        try validatePageAssembly(doc)
        guard index >= 0, index < doc.pageCount else { throw PageEditError.invalidPageIndex }
        guard let page = doc.page(at: index) else { throw PageEditError.invalidPageIndex }
        guard rect.width.isFinite, rect.height.isFinite else { throw PageEditError.invalidCropRect }
        let media = page.bounds(for: .mediaBox)
        let clipped = rect.intersection(media)
        guard clipped.width >= 1, clipped.height >= 1 else { throw PageEditError.invalidCropRect }
        page.setBounds(clipped, for: .cropBox)
    }

    // MARK: - 对象级保真编辑（OCG / GoTo / AcroForm）

    /// 与 `rotate` 对应的原始对象级实现：保留目录级 OCG、标记内容流、表单与跨页 GoTo 引用。
    static func rotateRaw(_ data: Data, pages: [Int]) throws -> Data {
        try validateRawNotSigned(data)
        guard let doc = PDFDocument(data: data) else { throw PageEditError.writeFailed }
        try validatePageAssembly(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        let source = try openRaw(data)
        let infos = try rawPages(source)
        var actions: [Int: (inout [String: RawPDFValue]) throws -> Void] = [:]
        for index in indices {
            let inherited = infos[index].dictionary["Rotate"] ?? infos[index].inherited["Rotate"]
            let next = (PageGeometry.snappedRotation(inherited?.integerValue ?? 0) + 90) % 360
            actions[index] = { dict in dict["Rotate"] = .number(String(next)) }
        }
        return try rebuildSameDocument(source, infos: infos, order: Array(0..<infos.count), linkFilter: nil, actions: actions)
    }

    static func deleteRaw(_ data: Data, pages: [Int]) throws -> Data {
        try validateRawNotSigned(data)
        guard let doc = PDFDocument(data: data) else { throw PageEditError.writeFailed }
        try validatePageAssembly(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        guard doc.pageCount - indices.count >= 1 else { throw PageEditError.mustKeepOnePage }
        let source = try openRaw(data)
        let infos = try rawPages(source)
        let removed = Set(indices)
        let order = infos.indices.filter { !removed.contains($0) }
        let allowed = Set(order.map { infos[$0].objectNumber })
        return try rebuildSameDocument(source, infos: infos, order: order, linkFilter: allowed, actions: [:])
    }

    static func moveRaw(_ data: Data, pages: [Int], finalStartIndex: Int) throws -> Data {
        try validateRawNotSigned(data)
        guard let doc = PDFDocument(data: data) else { throw PageEditError.writeFailed }
        try validatePageAssembly(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        guard finalStartIndex >= 0, finalStartIndex <= doc.pageCount - indices.count else {
            throw PageEditError.invalidTargetIndex(finalStartIndex)
        }
        let source = try openRaw(data)
        let infos = try rawPages(source)
        var order = Array(0..<infos.count)
        let selected = Set(indices)
        order.removeAll { selected.contains($0) }
        order.insert(contentsOf: indices, at: finalStartIndex)
        return try rebuildSameDocument(source, infos: infos, order: order, linkFilter: nil, actions: [:])
    }

    static func cropRaw(_ data: Data, page index: Int, rect: CGRect) throws -> Data {
        try validateRawNotSigned(data)
        guard let doc = PDFDocument(data: data) else { throw PageEditError.writeFailed }
        try validatePageAssembly(doc)
        guard index >= 0, index < doc.pageCount, let page = doc.page(at: index) else { throw PageEditError.invalidPageIndex }
        guard rect.width.isFinite, rect.height.isFinite else { throw PageEditError.invalidCropRect }
        let clipped = rect.intersection(page.bounds(for: .mediaBox))
        guard clipped.width >= 1, clipped.height >= 1 else { throw PageEditError.invalidCropRect }
        let source = try openRaw(data)
        let infos = try rawPages(source)
        let box: RawPDFValue = .array([
            .number(Self.pdfNumber(clipped.minX)), .number(Self.pdfNumber(clipped.minY)),
            .number(Self.pdfNumber(clipped.maxX)), .number(Self.pdfNumber(clipped.maxY))
        ])
        let actions: [Int: (inout [String: RawPDFValue]) throws -> Void] = [index: { dict in dict["CropBox"] = box }]
        return try rebuildSameDocument(source, infos: infos, order: Array(0..<infos.count), linkFilter: nil, actions: actions)
    }

    /// 提取为原始 PDF 数据：保留 OCG 定义/标记内容、AcroForm 字段与外观，并只保留选中页之间的显式 GoTo 链接。
    static func extractData(from data: Data, pages: [Int]) throws -> Data {
        try validateRawNotSigned(data)
        guard let doc = PDFDocument(data: data) else { throw PageEditError.writeFailed }
        try validateExtraction(doc)
        let indices = try normalizedIndices(pages, pageCount: doc.pageCount)
        let source = try openRaw(data)
        let infos = try rawPages(source)
        let selected = indices.map { infos[$0] }
        let assembler = RawPDFAssembler(mainSource: source)
        do {
            _ = try assembler.beginExtract(from: source, selectedPages: selected)
            return try assembler.serialize()
        } catch {
            throw Self.mapRawError(error)
        }
    }

    /// 合并原始 PDF：追加来源页并保留来源 OCG 目录与 AcroForm，GoTo 目标对象引用随克隆映射到合并后的页。
    static func mergeRaw(targetData: Data, sourceData: Data) throws -> Data {
        try validateRawNotSigned(targetData)
        try validateRawNotSigned(sourceData)
        guard let targetDoc = PDFDocument(data: targetData), let sourceDoc = PDFDocument(data: sourceData) else {
            throw PageEditError.writeFailed
        }
        try validateMerge(target: targetDoc, source: sourceDoc)
        guard targetDoc.pageCount > 0 else { throw PageEditError.writeFailed }
        let target = try openRaw(targetData)
        let source = try openRaw(sourceData)
        let targetPages = try rawPages(target)
        let sourcePages = try rawPages(source)
        let assembler = RawPDFAssembler(mainSource: target)
        do {
            let targetID = ObjectIdentifier(target)
            let catalogID = try assembler.begin(
                baseCatalogOf: target, selectedPages: targetPages,
                selectedNumbers: [targetID: targetPages.map(\.objectNumber)]
            )
            try assembler.appendPages(sourcePages, from: source)
            try assembler.mergeDocumentLevelResources(from: source, catalogID: catalogID)
            return try assembler.serialize()
        } catch {
            throw Self.mapRawError(error)
        }
    }

    private static func pdfNumber(_ value: CGFloat) -> String {
        if value == value.rounded() { return String(Int(value)) }
        return String(format: "%.4f", Double(value))
    }

    private static func openRaw(_ data: Data) throws -> RawPDFSource {
        do { return try RawPDFSource(data: data) }
        catch { throw mapRawError(error) }
    }

    private static func rawPages(_ source: RawPDFSource) throws -> [RawPDFPageInfo] {
        do { return try RawPDFAssembler.pages(in: source) }
        catch { throw mapRawError(error) }
    }

    private static func mapRawError(_ error: Error) -> PageEditError {
        if let raw = error as? RawPDFError {
            if case .encrypted = raw { return .documentEncrypted }
            return .objectStructure(raw.errorDescription ?? "未知错误")
        }
        return .objectStructure(error.localizedDescription)
    }

    private static func rebuildSameDocument(
        _ source: RawPDFSource,
        infos: [RawPDFPageInfo],
        order: [Int],
        linkFilter: Set<Int>?,
        actions: [Int: (inout [String: RawPDFValue]) throws -> Void]
    ) throws -> Data {
        let key = ObjectIdentifier(source)
        var mutators: [ObjectIdentifier: [Int: (inout [String: RawPDFValue]) throws -> Void]] = [:]
        if !actions.isEmpty {
            var keyed: [Int: (inout [String: RawPDFValue]) throws -> Void] = [:]
            for (pageIndex, action) in actions {
                guard pageIndex >= 0, pageIndex < infos.count else { throw PageEditError.invalidPageIndex }
                keyed[infos[pageIndex].objectNumber] = action
            }
            mutators[key] = keyed
        }
        let selected = order.map { infos[$0] }
        let filter: [ObjectIdentifier: [Int]]? = linkFilter.map { [key: Array($0)] }
        let assembler = RawPDFAssembler(mainSource: source)
        do {
            _ = try assembler.begin(
                baseCatalogOf: source, selectedPages: selected,
                mutators: mutators, selectedNumbers: filter ?? [:]
            )
            return try assembler.serialize()
        } catch {
            throw Self.mapRawError(error)
        }
    }

    // MARK: - 批注回复清理

    /// 删除页面前，解除仍存活批注上指向已删页批注的 /IRT、/RT、/Popup、/Parent
    /// 引用；Popup 批注的父批注被删时直接移除该 Popup。
    ///
    /// 通过 PDFKit 的 valueForAnnotationKey/removeValueForAnnotationKey 操作原始
    /// 规范键。若 IRT/Popup/Parent 的值不是可解析的 PDFAnnotation（例如已是
    /// 断裂的间接引用），PDFKit 无法读取其归属页，此时跳过并在测试中如实报告。
    private static func unlinkReplies(onDeletedPages deletedPages: [PDFPage], in doc: PDFDocument) {
        guard !deletedPages.isEmpty else { return }
        let deletedIDs = Set(deletedPages.map { ObjectIdentifier($0) })
        let deletedAnnotationDescriptions = Set(deletedPages.flatMap { $0.annotations }.map { String(describing: $0) })
        let isDeletedPage: (PDFPage?) -> Bool = { page in
            guard let page else { return false }
            return deletedIDs.contains(ObjectIdentifier(page))
        }
        let irtKey = PDFAnnotationKey(rawValue: "IRT")
        let rtKey = PDFAnnotationKey(rawValue: "RT")
        for index in 0..<doc.pageCount {
            guard let page = doc.page(at: index) else { continue }
            guard !deletedIDs.contains(ObjectIdentifier(page)) else { continue }
            for annotation in page.annotations {
                if let irt = annotation.value(forAnnotationKey: irtKey) {
                    let pointsToDeleted = (irt as? PDFAnnotation).flatMap { isDeletedPage($0.page) } ?? false
                        || ((irt as? String).map { deletedAnnotationDescriptions.contains($0) } ?? false)
                    if pointsToDeleted {
                        annotation.removeValue(forAnnotationKey: irtKey)
                        annotation.removeValue(forAnnotationKey: rtKey)
                    }
                }
                if let popup = annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "Popup")) as? PDFAnnotation,
                   isDeletedPage(popup.page) {
                    annotation.removeValue(forAnnotationKey: PDFAnnotationKey(rawValue: "Popup"))
                }
                if let parent = annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "Parent")) as? PDFAnnotation,
                   isDeletedPage(parent.page) {
                    if annotation.type == "Popup" {
                        page.removeAnnotation(annotation)
                    } else {
                        annotation.removeValue(forAnnotationKey: PDFAnnotationKey(rawValue: "Parent"))
                    }
                }
            }
        }
    }
}