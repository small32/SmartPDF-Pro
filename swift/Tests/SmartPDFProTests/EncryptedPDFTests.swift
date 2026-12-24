import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

/// 真实 AES-256 加密 PDF 夹具：空用户密码（可直接打开读取）、所有者密码保护且禁止修改/提取。
/// 由 PyMuPDF 生成，断言依赖 PDFKit 实际权限解析而非手写标志。
@Suite("加密 PDF 权限拒绝")
struct EncryptedPDFTests {
    private static let encryptedPDFBase64 =
        "JVBERi0xLjcKJcK1wrYKCjEgMCBvYmoKPDwvVHlwZS9DYXRhbG9nL1BhZ2VzIDIgMCBSPj4KZW5kb2JqCgoyIDAgb2JqCjw8L1R5" +
        "cGUvUGFnZXMvQ291bnQgMS9LaWRzWzQgMCBSXT4+CmVuZG9iagoKMyAwIG9iago8PC9Gb250PDwvaGVsdiA1IDAgUj4+Pj4KZW5k" +
        "b2JqCgo0IDAgb2JqCjw8L1R5cGUvUGFnZS9NZWRpYUJveFswIDAgNjEyIDc5Ml0vUm90YXRlIDAvUmVzb3VyY2VzIDMgMCBSL1Bh" +
        "cmVudCAyIDAgUi9Db250ZW50c1s2IDAgUl0+PgplbmRvYmoKCjUgMCBvYmoKPDwvVHlwZS9Gb250L1N1YnR5cGUvVHlwZTEvQmFz" +
        "ZUZvbnQvSGVsdmV0aWNhL0VuY29kaW5nL1dpbkFuc2lFbmNvZGluZz4+CmVuZG9iagoKNiAwIG9iago8PC9MZW5ndGggMTI4L0Zp" +
        "bHRlci9GbGF0ZURlY29kZT4+CnN0cmVhbQrpBapZ18m2k7u6UuDLGcVKVOPtoc/RTgbyy+7GBsS347/vythsLY3oyfOkBC8k5CTh" +
        "eEl5RCDfjNFT+7s94ebgKRsz0uJzfK4r/2DT1fmgKj4NBtwM2XZyhACp+wFyM+Gc9PK2uot31CoD65BGB4opENj/WEQl7uwYvJ3d" +
        "ro/lYQplbmRzdHJlYW0KZW5kb2JqCgp4cmVmCjAgNwowMDAwMDAwMDAwIDY1NTM1IGYgCjAwMDAwMDAwMTYgMDAwMDAgbiAKMDAw" +
        "MDAwMDA2MiAwMDAwMCBuIAowMDAwMDAwMTE0IDAwMDAwIG4gCjAwMDAwMDAxNTUgMDAwMDAgbiAKMDAwMDAwMDI2MiAwMDAwMCBu" +
        "IAowMDAwMDAwMzUxIDAwMDAwIG4gCgp0cmFpbGVyCjw8L1NpemUgNy9Sb290IDEgMCBSL0lEWzxDMkFBNENDMkE2QzNCREMzOEMz" +
        "RUMzODVDMzlBNzZDMz48QkYwRDY0ODE0RTA1ODVBOUY2ODk3NkMwREZGNTY3Q0E+XS9FbmNyeXB0PDwvRmlsdGVyL1N0YW5kYXJk" +
        "L1IgNi9WIDUvTGVuZ3RoIDI1Ni9QIC0zMzg4L0VuY3J5cHRNZXRhZGF0YSB0cnVlL1N0bUYvU3RkQ0YvU3RyRi9TdGRDRi9DRjw8" +
        "L1N0ZENGPDwvQXV0aEV2ZW50L0RvY09wZW4vQ0ZNL0FFU1YzL0xlbmd0aCAzMj4+Pj4vTzwxQ0ExOEMyNEEzRkZFOTBERTg1NzFF" +
        "MDBDNjQ4QjJCRkM4N0Q2RUE3RDk0MjI3QzhCQ0ExNUVEN0ZEMUIwQUMwQzkxMkE0OUNEMEMwNDBGMUExODFGNUUxQkMwM0RDMTM+" +
        "L1U8OUQ4MUUxQjBDNUY2QUNERjVFRjQ5QTUxREU3MTJERTc1NDE3NTEwQTk0OEI5MUUwRTUyQzYwRDZBNURENDk1MDg2QkE2N0Q1" +
        "NjZGQTgzMDM1NjQ3RkYwNTBFQ0Q4OTJBPi9PRTw3RDNDOTM1NjhFQzlGNjkyMDc0MTI3QjU5NjIyQkRCQTBDMzFBRkY5N0RGRDRB" +
        "QTc3QTI4NDREN0U0ODJEM0Q0Pi9VRTxGQ0QxQjVGMUQzMDFCN0NGMUJENkY4Qzk2NkMxNDNBNzM0NUM1NjU2MzQzM0NEN0MxNjdF" +
        "Njg4ODQ4RkM5REZFPi9QZXJtczw4NzFEMjdGRDRGMUNGNjE4RkYxQjlCOEIyNEZDQUI0QT4+Pj4+CnN0YXJ0eHJlZgo1NDgKJSVF" +
        "T0YK"

    private static func encryptedData() throws -> Data {
        try #require(Data(base64Encoded: encryptedPDFBase64))
    }

    private static func temporaryURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Encrypted-\(UUID().uuidString).pdf")
        try encryptedData().write(to: url)
        return url
    }

    @Test func fixtureIsRealEncryptedPDFWithPermissionsEnforcedByPDFKit() throws {
        let data = try Self.encryptedData()
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 1)
        #expect(!document.isLocked)
        #expect(document.isEncrypted)
        #expect(!document.allowsDocumentChanges)
        #expect(!document.allowsDocumentAssembly)
        #expect(!document.allowsCopying)
        #expect(document.page(at: 0)?.string?.contains("Encrypted PDF permissions test") == true)
    }

    @Test func allPageEditServicesRejectEncryptedDocument() throws {
        let data = try Self.encryptedData()
        let document = try #require(PDFDocument(data: data))
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.validateEditing(document) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.validatePageAssembly(document) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.validateExtraction(document) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.rotateRaw(data, pages: [0]) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.deleteRaw(data, pages: [0]) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.moveRaw(data, pages: [0], finalStartIndex: 0) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.cropRaw(data, page: 0, rect: CGRect(x: 10, y: 10, width: 100, height: 100)) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.extractData(from: data, pages: [0]) }
        #expect(throws: PageEditError.documentEncrypted) { try PageEditService.mergeRaw(targetData: data, sourceData: data) }
    }

    @Test @MainActor func documentTabOpenEncryptedPDFAndRejectsEditsWithChineseError() throws {
        let url = try Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let tab = DocumentService.shared.makeTab(for: url)
        #expect(tab.errorMessage == nil)
        #expect(tab.pdfDocument?.isEncrypted == true)
        #expect(tab.pageCount == 1)

        let mutated = tab.mutateRaw { _ in try PageEditService.rotateRaw(try Self.encryptedData(), pages: [0]) }
        #expect(!mutated)
        #expect(tab.errorMessage?.contains("加密") == true)
        #expect(!tab.isDirty && !tab.canUndo)
    }
}
