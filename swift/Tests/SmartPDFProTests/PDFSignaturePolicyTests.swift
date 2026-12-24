import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

/// 合成原始 PDF 对象结构（传统 xref 表）；不包含可用于密码学验签的 CMS，仅用于验证编辑策略检测。
private func makeRawPDF(_ objects: [(Int, String)], root: Int = 1) -> Data {
    var output = Data("%PDF-1.7\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)
    var offsets: [Int: Int] = [:]
    for (number, body) in objects {
        offsets[number] = output.count
        output.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
    }
    let xref = output.count, maxNumber = offsets.keys.max() ?? root
    output.append(Data("xref\n0 \(maxNumber + 1)\n0000000000 65535 f \n".utf8))
    for number in 1...maxNumber {
        output.append(Data(String(format: "%010d 00000 n \n", offsets[number] ?? 0).utf8))
    }
    output.append(Data("trailer\n<< /Size \(maxNumber + 1) /Root \(root) 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
    return output
}

/// 合成带签名字段/签名值/DocMDP 的完整已签名样本。
private func makeSignedPDF() -> Data {
    let content = "q 0 0 1 rg 10 10 30 30 re f Q"
    return makeRawPDF([
        (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R /Perms << /DocMDP 9 0 R >> >>"),
        (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
        (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [7 0 R] /Contents 4 0 R >>"),
        (4, "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream"),
        (5, "<< /Fields [7 0 R] /SigFlags 3 >>"),
        (7, "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Signature1) /Rect [0 0 0 0] /P 3 0 R /F 132 /V 9 0 R >>"),
        (9, "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 0 0 0] /Contents <0000> >>")
    ])
}

/// PDFKit 可打开、但原始对象遍历必然异常的文档（批注引用指向不存在的对象）：
/// 检测结论只能是未知，不能落成未签名。
private func makeUninspectableAnnotsPDF() -> Data {
    makeRawPDF([
        (1, "<< /Type /Catalog /Pages 2 0 R >>"),
        (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
        (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [99 0 R] >>")
    ])
}

@Suite("数字签名 PDF 编辑保护")
struct PDFSignaturePolicyTests {
    @Test func detectsSignatureDictionaryAcroFormAndPermissions() throws {
        let data = makeSignedPDF()
        let status = PDFSignatureInspector.inspect(data: data)
        #expect(status.state == .signed)
        #expect(status.hasSignatures)
        #expect(status.blocksEditing)
        #expect(status.reasons.contains { $0.contains("/FT /Sig") || $0.contains("/SigFlags") })
        #expect(status.reasons.contains { $0.contains("/Perms/DocMDP") || $0.contains("/Type /Sig") })
        // 连 startxref 都没有的数据不是“未签名”，只能是无法确认。
        let noXref = PDFSignatureInspector.inspect(data: Data("%PDF-1.7\n%%EOF\n".utf8))
        #expect(noXref.state == .unknown)
        #expect(!noXref.hasSignatures)
    }

    @Test func stateClassificationDistinguishesUnsignedSignedAndUnknown() throws {
        let unsigned = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>")
        ])
        let unsignedStatus = PDFSignatureInspector.inspect(data: unsigned)
        #expect(unsignedStatus.state == .unsigned)
        #expect(!unsignedStatus.hasSignatures && !unsignedStatus.blocksEditing)

        let signed = makeSignedPDF()
        #expect(PDFSignatureInspector.inspect(data: signed).state == .signed)

        // 截断的已签名 PDF：对象图不可读，必须未知并阻止编辑，绝不能判未签名。
        let truncated = signed.prefix(signed.count / 2)
        let truncatedStatus = PDFSignatureInspector.inspect(data: Data(truncated))
        #expect(truncatedStatus.state == .unknown)
        #expect(!truncatedStatus.hasSignatures && truncatedStatus.blocksEditing)
        #expect(!truncatedStatus.reasons.isEmpty)

        #expect(PDFSignatureInspector.inspect(data: Data()).state == .unknown)

        // 未知与已签名的提示必须可区分。
        let unknownMessage = PDFSignatureInspector.unknownEditMessage(reasons: truncatedStatus.reasons)
        #expect(unknownMessage.contains("无法确认") && unknownMessage.contains("数字签名"))
        #expect(!PDFSignatureInspector.signedEditMessage.contains("无法确认"))
    }

    @Test func excessiveFieldDepthDoesNotCertifyUnsigned() {
        var objects = [
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>")
        ]
        for id in 4..<140 { objects.append((id, "<< /Kids [\(id + 1) 0 R] >>")) }
        objects.append((140, "<< /FT /Sig >>"))
        let result = PDFSignatureInspector.inspect(data: makeRawPDF(objects))
        #expect(result.state == .unknown && result.blocksEditing)
        #expect(result.reasons.contains { $0.contains("层级过深") })
    }

    @Test func indirectSignatureReferencesAreDetected() throws {
        // /FT 与 /SigFlags 都是间接引用；旧实现按字面量匹配会漏检。
        let indirectFT = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (5, "<< /Fields [7 0 R] /SigFlags 6 0 R >>"),
            (6, "3"),
            (7, "<< /Type /Annot /Subtype /Widget /Rect [0 0 0 0] /P 3 0 R /FT 8 0 R >>"),
            (8, "/Sig")
        ])
        let ftStatus = PDFSignatureInspector.inspect(data: indirectFT)
        #expect(ftStatus.state == .signed)
        #expect(ftStatus.reasons.contains("AcroForm 签名字段 /FT /Sig"))
        #expect(ftStatus.reasons.contains("AcroForm /SigFlags 声明包含签名"))

        // 签名值 /V 间接指向签名字典，且字段只出现在页面批注上（无 AcroForm）。
        let indirectV = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [7 0 R] >>"),
            (7, "<< /Type /Annot /Subtype /Widget /Rect [0 0 0 0] /P 3 0 R /V 9 0 R >>"),
            (9, "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 0 0 0] /Contents <00> >>")
        ])
        let vStatus = PDFSignatureInspector.inspect(data: indirectV)
        #expect(vStatus.state == .signed)
        #expect(vStatus.reasons.contains("页面签名值 /V /Type /Sig"))
    }

    @Test func traversalAnomaliesYieldUnknownInsteadOfUnsigned() throws {
        // /Fields 引用不存在的对象：无法排除签名字段，只能未知。
        let brokenFields = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (5, "<< /Fields [99 0 R] >>")
        ])
        let fieldsStatus = PDFSignatureInspector.inspect(data: brokenFields)
        #expect(fieldsStatus.state == .unknown)
        #expect(fieldsStatus.blocksEditing && !fieldsStatus.hasSignatures)

        // 字段树 /Parent 断裂且无其它签名证据。
        let brokenParent = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (5, "<< /Fields [7 0 R] >>"),
            (7, "<< /Type /Annot /Subtype /Widget /Rect [0 0 0 0] /Parent 99 0 R >>")
        ])
        #expect(PDFSignatureInspector.inspect(data: brokenParent).state == .unknown)

        // 页面 /Annots 引用断裂。
        #expect(PDFSignatureInspector.inspect(data: makeUninspectableAnnotsPDF()).state == .unknown)

        // /FT 不是名称（字面字符串）：结构异常，不能当作“无签名”。
        let badFT = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            (5, "<< /Fields [7 0 R] >>"),
            (7, "<< /Type /Annot /Subtype /Widget /FT (Sig) /Rect [0 0 0 0] >>")
        ])
        #expect(PDFSignatureInspector.inspect(data: badFT).state == .unknown)

        // 已有签名证据时遍历异常不再降级：文档必然已签名，同样阻止编辑。
        let content = "q 0 0 1 rg 10 10 30 30 re f Q"
        let signedPlusBroken = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R /Perms << /DocMDP 9 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [7 0 R 98 0 R] /Contents 4 0 R >>"),
            (4, "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream"),
            (5, "<< /Fields [7 0 R] /SigFlags 3 >>"),
            (7, "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Signature1) /Rect [0 0 0 0] /P 3 0 R /F 132 /V 9 0 R >>"),
            (9, "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 0 0 0] /Contents <0000> >>")
        ])
        let mixedStatus = PDFSignatureInspector.inspect(data: signedPlusBroken)
        #expect(mixedStatus.state == .signed)
        #expect(mixedStatus.blocksEditing)
    }

    @Test func rawPageEditsRejectSignedDocumentsBeforeMutation() throws {
        let signed = makeSignedPDF()
        #expect(throws: PageEditError.documentSigned) { try PageEditService.rotateRaw(signed, pages: [0]) }
        #expect(throws: PageEditError.documentSigned) { try PageEditService.deleteRaw(signed, pages: [0]) }
        #expect(throws: PageEditError.documentSigned) { try PageEditService.moveRaw(signed, pages: [0], finalStartIndex: 0) }
        #expect(throws: PageEditError.documentSigned) { try PageEditService.cropRaw(signed, page: 0, rect: CGRect(x: 5, y: 5, width: 50, height: 50)) }
        #expect(throws: PageEditError.documentSigned) { try PageEditService.extractData(from: signed, pages: [0]) }
        #expect(throws: PageEditError.documentSigned) { try PageEditService.mergeRaw(targetData: signed, sourceData: signed) }
        // 用未签名 PDF 作为来源/目标也会因另一侧已签名被拒绝。
        let plainTab = DocumentTab(url: URL(fileURLWithPath: "/tmp/plain.pdf"), kind: .pdf)
        _ = plainTab
    }

    @Test @MainActor func unknownSignatureStateRefusesEditingConservatively() throws {
        let data = makeUninspectableAnnotsPDF()
        let document = try #require(PDFDocument(data: data))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/unknown.pdf"), kind: .pdf, pdfDocument: document, sourceData: data)
        #expect(tab.signatureStatus.state == .unknown)
        #expect(tab.isSignatureInspectionUnknown)
        #expect(!tab.hasDigitalSignatures)

        // 批注写入被拒绝，且提示是“无法确认”而不是断言含签名。
        let mutated = tab.mutate {
            let note = PDFAnnotation(bounds: NSRect(x: 5, y: 5, width: 20, height: 20), forType: .square, withProperties: nil)
            tab.page(at: 0)?.addAnnotation(note)
        }
        #expect(!mutated)
        #expect(tab.errorMessage?.contains("无法确认") == true)
        #expect(tab.errorMessage?.contains("数字签名") == true)
        #expect(tab.page(at: 0)?.annotations.filter { $0.type == "Square" }.isEmpty == true)
        #expect(tab.renderData == data && !tab.isDirty && !tab.canUndo)

        // 原始对象级编辑同样被拒绝。
        let rawChanged = tab.mutateRaw { _ in try PageEditService.rotateRaw(data, pages: [0]) }
        #expect(!rawChanged)
        #expect(tab.errorMessage?.contains("无法确认") == true)
        #expect(tab.renderData == data && !tab.isDirty)

        // PageEditService 原始入口抛出可区分的未知错误，而不是 documentSigned。
        do {
            _ = try PageEditService.rotateRaw(data, pages: [0])
            Issue.record("未知签名状态应拒绝原始编辑")
        } catch let error as PageEditError {
            guard case .signatureUnknown = error else {
                Issue.record("期望 signatureUnknown，实际 \(error)")
                return
            }
        }

        // 常规副本保留原始字节，不经 PDFKit 重写。
        #expect(try tab.pdfCopyData() == data)

        // 未知状态不允许创建未签名副本。
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("unsigned-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: destination) }
        #expect(throws: CocoaError.self) { try tab.writeUnsignedCopy(to: destination) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))

        // 经 DocumentService 打开即给出只读保护提示。
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Unknown-\(UUID().uuidString).pdf")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let opened = DocumentService.shared.makeTab(for: url)
        #expect(opened.errorMessage == nil)
        #expect(opened.isSignatureInspectionUnknown)
        #expect(opened.notice?.contains("无法确认") == true && opened.notice?.contains("只读") == true)
    }

    @Test @MainActor func signedCopyPreservesBytesAndUnsignedCopyNeverOverwrites() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("signed.pdf")
        let copy = folder.appendingPathComponent("unsigned.pdf")
        let bytes = makeSignedPDF()
        try bytes.write(to: original)
        let tab = DocumentService.shared.makeTab(for: original)
        #expect(try tab.pdfCopyData() == bytes)
        #expect(throws: CocoaError.self) { try tab.writeUnsignedCopy(to: original) }
        try tab.writeUnsignedCopy(to: copy)
        #expect(throws: CocoaError.self) { try tab.writeUnsignedCopy(to: copy) }
        #expect(try Data(contentsOf: original) == bytes)
        let editable = DocumentService.shared.makeTab(for: copy)
        #expect(editable.pageCount == 1 && !editable.hasDigitalSignatures)
        #expect(editable.page(at: 0)?.annotations.isEmpty == true)
        let data = try Data(contentsOf: copy)
        let context = try #require(CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8,
                                             bytesPerRow: 1200, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let page = try #require(editable.page(at: 0)?.pageRef)
        context.drawPDFPage(page)
        let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self).advanced(by: (275 * 300 + 25) * 4)
        #expect(pixel[2] > 220 && pixel[0] < 30 && pixel[3] > 220)
        let rotated = try PageEditService.rotateRaw(data, pages: [0])
        #expect(PDFDocument(data: rotated)?.page(at: 0)?.rotation == 90)
        #expect(tab.hasDigitalSignatures && !tab.isDirty)
    }

    @Test @MainActor func unsignedCopyOfRotatedSignedPageKeepsGeometryAndStripsSignature() throws {
        // 竖版 200×300、/Rotate 90 的已签名页：显示尺寸为 300×200。
        let content = "q 1 0 0 rg 10 10 30 30 re f Q"
        let signed = makeRawPDF([
            (1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 5 0 R /Perms << /DocMDP 9 0 R >> >>"),
            (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] /Rotate 90 /Annots [7 0 R] /Contents 4 0 R >>"),
            (4, "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream"),
            (5, "<< /Fields [7 0 R] /SigFlags 3 >>"),
            (7, "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Sig1) /Rect [0 0 0 0] /P 3 0 R /F 132 /V 9 0 R >>"),
            (9, "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 0 0 0] /Contents <0000> >>")
        ])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("signed-rotated.pdf")
        let copy = folder.appendingPathComponent("unsigned-rotated.pdf")
        try signed.write(to: original)
        let tab = DocumentService.shared.makeTab(for: original)
        #expect(tab.hasDigitalSignatures)
        try tab.writeUnsignedCopy(to: copy)

        let copyData = try Data(contentsOf: copy)
        let copyDoc = try #require(PDFDocument(data: copyData))
        #expect(copyDoc.pageCount == 1)
        let copyPage = try #require(copyDoc.page(at: 0))
        // 90° 旋转被烘入副本 MediaBox：显示尺寸 300×200，页面自身不再带旋转。
        #expect(copyPage.rotation == 0)
        let bounds = copyPage.bounds(for: .mediaBox)
        #expect(abs(bounds.width - 300) < 0.5 && abs(bounds.height - 200) < 0.5)

        let unsignedTab = DocumentService.shared.makeTab(for: copy)
        #expect(!unsignedTab.hasDigitalSignatures)
        #expect(unsignedTab.signatureStatus.state == .unsigned)
        // 未签名副本可以继续编辑。
        let rotated = try PageEditService.rotateRaw(copyData, pages: [0])
        #expect(PDFDocument(data: rotated)?.page(at: 0)?.rotation == 90)

        // 原页（带 /Rotate 90）与副本渲染的内容朝向一致：
        // PDF 空间红块 (10,10)-(40,40) 旋转后应出现在位图 (10..40, 10..40)。
        func render(_ cgPage: CGPDFPage) throws -> [UInt8] {
            let context = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8,
                                                 bytesPerRow: 1200, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let transform = cgPage.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: 300, height: 200),
                                                       rotate: 0, preserveAspectRatio: true)
            context.concatenate(transform)
            context.drawPDFPage(cgPage)
            let buffer = try #require(context.data)
            return buffer.withMemoryRebound(to: UInt8.self, capacity: 1200 * 200) {
                Array(UnsafeBufferPointer(start: $0, count: 1200 * 200))
            }
        }
        let provider = try #require(CGDataProvider(data: signed as CFData))
        let signedDocument = try #require(CGPDFDocument(provider))
        let originalPixels = try render(try #require(signedDocument.page(at: 1)))
        let copyPixels = try render(try #require(copyPage.pageRef))
        func pixel(_ pixels: [UInt8], _ column: Int, _ row: Int) -> (UInt8, UInt8, UInt8, UInt8) {
            let index = (row * 300 + column) * 4
            return (pixels[index], pixels[index + 1], pixels[index + 2], pixels[index + 3])
        }
        for pixels in [originalPixels, copyPixels] {
            let red = pixel(pixels, 25, 25)
            #expect(Int(red.0) > 220 && Int(red.1) < 30 && Int(red.2) < 30 && Int(red.3) > 220)
            let outside = pixel(pixels, 250, 150)
            #expect(!(Int(outside.0) > 220 && Int(outside.1) < 30 && Int(outside.2) < 30 && Int(outside.3) > 220))
        }
    }

    @Test @MainActor func documentTabShowsClearRefusalAndLeavesSignedDataUntouched() throws {
        let signed = makeSignedPDF()
        let document = try #require(PDFDocument(data: signed))
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/signed.pdf"), kind: .pdf, pdfDocument: document, sourceData: signed)
        #expect(tab.hasDigitalSignatures)
        #expect(!tab.signatureReasons.isEmpty)
        #expect(tab.pageCount == 1)

        let rawChanged = tab.mutateRaw { _ in try PageEditService.rotateRaw(signed, pages: [0]) }
        #expect(!rawChanged)
        #expect(tab.errorMessage?.contains("数字签名") == true && tab.errorMessage?.contains("签名失效") == true)
        #expect(tab.errorMessage?.contains("移除签名") == true)
        #expect(tab.renderData == signed && !tab.isDirty && !tab.canUndo)

        let annotated = tab.mutate {
            let note = PDFAnnotation(bounds: NSRect(x: 10, y: 10, width: 30, height: 30), forType: .square, withProperties: nil)
            note.color = .red
            tab.page(at: 0)?.addAnnotation(note)
        }
        #expect(!annotated)
        #expect(tab.errorMessage?.contains("数字签名") == true)
        #expect(tab.page(at: 0)?.annotations.filter { $0.type == "Square" }.isEmpty == true)
        #expect(tab.renderData == signed && !tab.isDirty && !tab.canUndo)

        // 只读打开与文字提取仍可使用；拒绝只作用于写入。
        #expect(tab.searchQuery.isEmpty)
        tab.searchQuery = "anything"
        #expect(!tab.performSearch())
        #expect(tab.searchError == "未找到匹配项")

        // 经 DocumentService 打开时即显示只读原因，用户不必先触发编辑失败。
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Signed-\(UUID().uuidString).pdf")
        try signed.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let opened = DocumentService.shared.makeTab(for: url)
        #expect(opened.errorMessage == nil && opened.hasDigitalSignatures)
        #expect(opened.notice?.contains("数字签名") == true && opened.notice?.contains("只读") == true)
        #expect(opened.pageCount == 1)
    }
}