import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("OFD 保真报告")
struct OFDFidelityReportTests {
    /// 用仓库示例重新走「解包 → 解析 → 渲染」，确认告警带页码前缀且可归因到具体页。
    private static func report(for url: URL) throws -> (String, [FidelityIssue]) {
        let root = try DocumentArchive.extract(url)
        defer { try? FileManager.default.removeItem(at: root) }
        var warnings: [String] = []
        let parsed = try OFDParser.parse(packageRoot: root, warnings: &warnings)
        _ = try OFDRenderer.render(document: parsed, warnings: &warnings)
        return (warnings.joined(separator: "\n"), OFDRenderer.structuredIssues(from: warnings))
    }

    @Test func structuredIssuesParsePagePrefixesAndCategories() {
        let warnings = [
            "第 2 页：复合对象（矢量图像组）暂不支持渲染，已跳过。",
            "第 3 页：字型 F1（SimSun）未内嵌或加载失败，已使用系统字体替代。",
            "第 3 页：文字勾边暂不支持，已跳过勾边。",
            "第 4 页：图像 img1 加载失败或格式不支持，已跳过。",
            "第 1 页：文字对象含字形变换（CGTransform），暂按字符直接映射渲染。",
            "文档体《无标题》缺少 DocRoot，已跳过。",
            "第 2 页：复合对象（矢量图像组）暂不支持渲染，已跳过。" // 重复合并
        ]
        let issues = OFDRenderer.structuredIssues(from: warnings)
        #expect(issues.count == 6)
        #expect(issues[0].pageIndex == 1 && issues[0].pageLabel == "第 2 页" && issues[0].category == "复合对象")
        #expect(issues[0].message == "复合对象（矢量图像组）暂不支持渲染，已跳过。")
        #expect(issues[1].pageIndex == 2 && issues[1].category == "字体替代")
        #expect(issues[2].category == "文字勾边")
        #expect(issues[3].category == "图像")
        #expect(issues[4].category == "字形变换")
        #expect(issues[5].pageIndex == nil && issues[5].pageLabel == "全文档")
        #expect(Set(issues.map(\.id)).count == issues.count)
    }

    /// 用 store 存储型 zip 写一个 2 页、含未内嵌字型（触发渲染期字体回退告警）的临时 OFD。
    private static func warningFixture() throws -> URL {
        func u16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func u32(_ v: Int) -> Data {
            Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }
        let table: [UInt32] = (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            return c
        }
        func crc(_ data: Data) -> UInt32 {
            var value = UInt32(0xFFFF_FFFF)
            for byte in data { value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8) }
            return value ^ 0xFFFF_FFFF
        }
        let header = """
        <ofd:OFD xmlns:ofd="http://www.ofdspec.org/2016" Version="1.0" DocType="OFD"><ofd:DocBody><ofd:DocInfo><ofd:Title>报告样本</ofd:Title></ofd:DocInfo><ofd:DocRoot>Doc_0/Document.xml</ofd:DocRoot></ofd:DocBody></ofd:OFD>
        """
        let document = """
        <ofd:Document xmlns:ofd="http://www.ofdspec.org/2016"><ofd:CommonData><ofd:MaxUnitID>1000</ofd:MaxUnitID><ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea></ofd:CommonData><ofd:Pages><ofd:Page ID="1" BaseLoc="Pages/Page_0/Content.xml"/><ofd:Page ID="2" BaseLoc="Pages/Page_1/Content.xml"/></ofd:Pages></ofd:Document>
        """
        let layer = """
        <ofd:TextObject Boundary="20 20 80 12" Size="5" Font="不存在字型XYZ"><ofd:TextCode X="0" Y="10" DX="5.5" DY="0">回退</ofd:TextCode></ofd:TextObject>
        """
        let page = """
        <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016"><ofd:Content><ofd:Layer Type="Body">\(layer)</ofd:Layer></ofd:Content></ofd:Page>
        """
        let entries: [(String, String)] = [
            ("OFD.xml", header), ("Doc_0/Document.xml", document),
            ("Doc_0/Pages/Page_0/Content.xml", page), ("Doc_0/Pages/Page_1/Content.xml", page)
        ]
        var body = Data(), central = Data()
        for (name, text) in entries {
            let fileData = Data(text.utf8), nameData = Data(name.utf8), checksum = crc(fileData)
            let offset = body.count
            body.append(u32(0x0403_4B50) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0x21))
            body.append(u32(Int(checksum)) + u32(fileData.count) + u32(fileData.count))
            body.append(u16(nameData.count) + u16(0) + nameData + fileData)
            central.append(u32(0x0201_4B50) + u16(20) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0x21))
            central.append(u32(Int(checksum)) + u32(fileData.count) + u32(fileData.count))
            central.append(u16(nameData.count) + u16(0) + u16(0) + u16(0) + u16(0))
            central.append(u32(0) + u32(offset) + nameData)
        }
        let directoryOffset = body.count
        let end = body + central + u32(0x0605_4B50) + u16(0) + u16(0) + u16(entries.count)
            + u16(entries.count) + u32(central.count) + u32(directoryOffset) + u16(0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("OFDReport-\(UUID().uuidString).ofd")
        try end.write(to: url)
        return url
    }

    @Test @MainActor func openingOFDRecordsFidelityIssuesWithPageNumbers() throws {
        let url = try Self.warningFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let (warningText, issues) = try Self.report(for: url)
        #expect(!issues.isEmpty, "夹具告警=\(warningText)")
        #expect(issues.count == 2, "两页同字体回退各自记录，实际=\(warningText)")
        #expect(issues.map(\.pageIndex) == [0, 1])
        #expect(issues.allSatisfy { $0.category == "字体替代" && $0.message.contains("系统字体替代") })

        let tab = DocumentService.shared.makeTab(for: url)
        #expect(tab.pageCount == 2)
        #expect(tab.fidelityIssues == issues)
        #expect(tab.notice?.contains("保真报告") == true)
        #expect(tab.notice?.contains("第 1 页：") != true, "摘要不应泄漏内部页码前缀")
        #expect(tab.errorMessage == nil)
        // 点击报告条目跳转到告警所在页。
        let second = try #require(tab.fidelityIssues.first { $0.pageIndex == 1 })
        tab.goToPage(second.pageIndex ?? 0)
        #expect(tab.currentPageIndex == 1 && second.pageLabel == "第 2 页")
    }

    /// 构造包含渐变/批注/签名/未知图元/不支持资源及签章、注释数据文件的 OFD 包。
    private static func unsupportedFeaturesFixture() throws -> URL {
        func u16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func u32(_ v: Int) -> Data {
            Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }
        let table: [UInt32] = (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            return c
        }
        func crc(_ data: Data) -> UInt32 {
            var value = UInt32(0xFFFF_FFFF)
            for byte in data { value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8) }
            return value ^ 0xFFFF_FFFF
        }
        let header = "<ofd:OFD xmlns:ofd=\"http://www.ofdspec.org/2016\" Version=\"1.0\" DocType=\"OFD\"><ofd:DocBody><ofd:DocInfo><ofd:Title>静默特性样本</ofd:Title></ofd:DocInfo><ofd:DocRoot>Doc_0/Document.xml</ofd:DocRoot></ofd:DocBody></ofd:OFD>"
        let document = "<ofd:Document xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:CommonData><ofd:MaxUnitID>1000</ofd:MaxUnitID><ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea><ofd:DocumentRes>DocRes.xml</ofd:DocumentRes></ofd:CommonData><ofd:Pages><ofd:Page ID=\"1\" BaseLoc=\"Pages/Page_0/Content.xml\"/></ofd:Pages></ofd:Document>"
        let page = """
        <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016"><ofd:Content><ofd:Layer Type="Body">
          <ofd:PathObject Boundary="10 10 20 20"><ofd:FillColor Value="0 0 255"/><ofd:AbbreviatedData>S 0 0 L 20 0 L 20 20 L 0 20 C</ofd:AbbreviatedData><ofd:Clips><ofd:Clip><ofd:Area>2 2 10 10</ofd:Area></ofd:Clip></ofd:Clips></ofd:PathObject>
          <ofd:LinearGradient StartPoint="0 0" EndPoint="100 0"><ofd:Color Stop="0" Value="255 0 0"/></ofd:LinearGradient>
          <ofd:Annots><ofd:Annot ID="a1"/></ofd:Annots>
          <ofd:Signature ID="s1"/>
          <ofd:VideoObject ID="v1"/>
        </ofd:Layer></ofd:Content></ofd:Page>
        """
        let resources = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:ColorSpaces><ofd:ColorSpace ID="CS1" Type="Lab" BitsPerComponent="8"/></ofd:ColorSpaces>
          <ofd:CompositeGraphicUnits><ofd:CompositeGraphicUnit ID="CGU1"/></ofd:CompositeGraphicUnits>
        </ofd:Res>
        """
        let entries: [(String, String)] = [
            ("OFD.xml", header), ("Doc_0/Document.xml", document), ("Doc_0/DocRes.xml", resources),
            ("Doc_0/Pages/Page_0/Content.xml", page),
            ("Signs/Signatures.xml", "<ofd:Signatures xmlns:ofd=\"http://www.ofdspec.org/2016\"/>"),
            ("Doc_0/Annots/Annot.xml", "<ofd:Annots xmlns:ofd=\"http://www.ofdspec.org/2016\"/>")
        ]
        var body = Data(), central = Data()
        for (name, text) in entries {
            let fileData = Data(text.utf8), nameData = Data(name.utf8), checksum = crc(fileData)
            let offset = body.count
            body.append(u32(0x0403_4B50) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0x21))
            body.append(u32(Int(checksum)) + u32(fileData.count) + u32(fileData.count))
            body.append(u16(nameData.count) + u16(0) + nameData + fileData)
            central.append(u32(0x0201_4B50) + u16(20) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0x21))
            central.append(u32(Int(checksum)) + u32(fileData.count) + u32(fileData.count))
            central.append(u16(nameData.count) + u16(0) + u16(0) + u16(0) + u16(0))
            central.append(u32(0) + u32(offset) + nameData)
        }
        let directoryOffset = body.count
        let archive = body + central + u32(0x0605_4B50) + u16(0) + u16(0) + u16(entries.count)
            + u16(entries.count) + u32(central.count) + u32(directoryOffset) + u16(0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("OFDUnsupported-\(UUID().uuidString).ofd")
        try archive.write(to: url)
        return url
    }

    @Test @MainActor func unsupportedFeaturesAreReportedInsteadOfSilentlyDropped() throws {
        let url = try Self.unsupportedFeaturesFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let (raw, issues) = try Self.report(for: url)
        // 页面内容中的渐变、注释、签名与未知图元必须逐项进入保真报告（带页索引 0）。
        #expect(issues.contains { $0.pageIndex == 0 && $0.category == "渐变" && $0.message.contains("LinearGradient") }, "raw=\(raw)")
        #expect(issues.contains { $0.pageIndex == 0 && $0.category == "裁剪" && $0.message.contains("Clip") })
        #expect(issues.contains { $0.pageIndex == 0 && $0.category == "注释/批注" && $0.message.contains("Annots") })
        // 外层 Annots 与子 Annot 不得重复计数。
        #expect(issues.filter { $0.pageIndex == 0 && $0.category == "注释/批注" }.count == 1)
        #expect(issues.contains { $0.pageIndex == 0 && $0.category == "签名/签章" && $0.message.contains("Signature") })
        #expect(issues.contains { $0.pageIndex == 0 && $0.category == "未知对象" && $0.message.contains("VideoObject") })
        // 资源中的不支持颜色空间/资源组以及容器内签章/注释文件也必须留下全文档级告警。
        #expect(issues.contains { $0.pageIndex == nil && $0.category == "颜色空间" && $0.message.contains("Lab") })
        // CompositeGraphicUnits 已作为复合图元资源解析；空单元必须报告为复合对象降级而非静默忽略。
        #expect(issues.contains { $0.pageIndex == nil && $0.category == "复合对象" && $0.message.contains("CGU1") && $0.message.contains("不包含可绘制对象") })
        #expect(issues.contains { $0.pageIndex == nil && $0.category == "签名/签章" && $0.message.contains("Signatures.xml") })
        #expect(issues.contains { $0.pageIndex == nil && $0.category == "注释/批注" && $0.message.contains("Annot.xml") })
        // 文档服务打开时填充报告与摘要，使界面显示“保真报告”入口。
        let tab = DocumentService.shared.makeTab(for: url)
        #expect(tab.errorMessage == nil && tab.pageCount == 1)
        #expect(tab.fidelityIssues.count == issues.count && tab.fidelityIssues.count >= 8)
        #expect(tab.notice?.contains("保真报告") == true && tab.notice?.contains("渐变") == true)
    }

    private static func makeZip(_ entries: [(String, String)]) throws -> URL {
        var body = Data(), central = Data()
        let table: [UInt32] = (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            return c
        }
        func crc(_ data: Data) -> UInt32 {
            var v = UInt32(0xFFFF_FFFF)
            for b in data { v = table[Int((v ^ UInt32(b)) & 0xFF)] ^ (v >> 8) }
            return v ^ 0xFFFF_FFFF
        }
        func u16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func u32(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        for (name, text) in entries {
            let file = Data(text.utf8), nameData = Data(name.utf8), checksum = crc(file), offset = body.count
            body.append(u32(0x0403_4B50) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0x21))
            body.append(u32(Int(checksum)) + u32(file.count) + u32(file.count))
            body.append(u16(nameData.count) + u16(0) + nameData + file)
            central.append(u32(0x0201_4B50) + u16(20) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0x21))
            central.append(u32(Int(checksum)) + u32(file.count) + u32(file.count))
            central.append(u16(nameData.count) + u16(0) + u16(0) + u16(0) + u16(0))
            central.append(u32(0) + u32(offset) + nameData)
        }
        let dirOffset = body.count
        let archive = body + central + u32(0x0605_4B50) + u16(0) + u16(0) + u16(entries.count)
            + u16(entries.count) + u32(central.count) + u32(dirOffset) + u16(0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("OFDRes-\(UUID().uuidString).ofd")
        try archive.write(to: url)
        return url
    }

    private static func resourceFixture(location: String, resourceXML: String? = nil) throws -> URL {
        let header = "<ofd:OFD xmlns:ofd=\"http://www.ofdspec.org/2016\" Version=\"1.0\" DocType=\"OFD\"><ofd:DocBody><ofd:DocRoot>Doc_0/Document.xml</ofd:DocRoot></ofd:DocBody></ofd:OFD>"
        let doc = "<ofd:Document xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:CommonData><ofd:MaxUnitID>1000</ofd:MaxUnitID><ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea><ofd:DocumentRes>\(location)</ofd:DocumentRes></ofd:CommonData><ofd:Pages><ofd:Page ID=\"1\" BaseLoc=\"Pages/Page_0/Content.xml\"/></ofd:Pages></ofd:Document>"
        let page = "<ofd:Page xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:Content><ofd:Layer Type=\"Body\"><ofd:ImageObject Boundary=\"20 20 40 40\" ResourceID=\"img1\"/></ofd:Layer></ofd:Content></ofd:Page>"
        var entries: [(String, String)] = [("OFD.xml", header), ("Doc_0/Document.xml", doc), ("Doc_0/Pages/Page_0/Content.xml", page)]
        if let resourceXML { entries.append(("Doc_0/DocRes.xml", resourceXML)) }
        return try makeZip(entries)
    }

    @Test @MainActor func missingOrEscapingResourcesAndMediaAreReported() throws {
        let missing = try Self.resourceFixture(location: "MissingRes.xml")
        let escaping = try Self.resourceFixture(location: "../../outside.xml")
        let resXML = "<ofd:Res xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:MultiMedias><ofd:MultiMedia ID=\"img1\"><ofd:MediaFile>Media/missing.png</ofd:MediaFile></ofd:MultiMedia></ofd:MultiMedias></ofd:Res>"
        let brokenMedia = try Self.resourceFixture(location: "DocRes.xml", resourceXML: resXML)
        defer { [missing, escaping, brokenMedia].forEach { try? FileManager.default.removeItem(at: $0) } }

        for (url, expected) in [(missing, "MissingRes.xml"), (escaping, "outside.xml"), (brokenMedia, "Media/missing.png")] {
            let (raw, issues) = try Self.report(for: url)
            #expect(issues.contains { $0.category == "资源" && $0.message.contains(expected) }, "expected=\(expected) raw=\(raw)")
            #expect(issues.contains { $0.category == "图像" && $0.pageIndex == 0 }, "媒体/资源缺失后图像对象必须报告 raw=\(raw)")
            let tab = DocumentService.shared.makeTab(for: url)
            #expect(tab.fidelityIssues.contains { $0.category == "资源" } && tab.notice?.contains("保真报告") == true)
        }
    }

    private static func minimalPackage(with extra: [(String, String)]) throws -> URL {
        let header = "<ofd:OFD xmlns:ofd=\"http://www.ofdspec.org/2016\" Version=\"1.0\" DocType=\"OFD\"><ofd:DocBody><ofd:DocRoot>Doc_0/Document.xml</ofd:DocRoot></ofd:DocBody></ofd:OFD>"
        let doc = "<ofd:Document xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:CommonData><ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea></ofd:CommonData><ofd:Pages><ofd:Page ID=\"1\" BaseLoc=\"Pages/Page_0/Content.xml\"/></ofd:Pages></ofd:Document>"
        let page = "<ofd:Page xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:Content><ofd:Layer Type=\"Body\"/></ofd:Content></ofd:Page>"
        return try Self.makeZip([
            ("OFD.xml", header), ("Doc_0/Document.xml", doc),
            ("Doc_0/Pages/Page_0/Content.xml", page),
        ] + extra)
    }

    @Test @MainActor func ordinaryFilenamesWithSignSubstringAreNotReportedAsSignatures() throws {
        let url = try Self.minimalPackage(with: [
            ("Doc_0/media/design.png", "ignored"),
            ("Doc_0/media/assignment.txt", "ignored"),
            ("Doc_0/notes/design-annot.txt", "ignored"),
            ("Doc_0/SealOfApproval.txt", "ignored"),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let (raw, issues) = try Self.report(for: url)
        #expect(!raw.contains("电子签章/签名数据"), "raw=\(raw)")
        #expect(!issues.contains { $0.category == "签名/签章" }, "raw=\(raw)")
        #expect(issues.contains { $0.pageIndex == nil && $0.category == "注释/批注" && $0.message.contains("design-annot.txt") },
                "原批注检测范围不应缩窄：raw=\(raw)")
    }

    @Test @MainActor func canonicalAndNestedSignsDirectoriesAreReported() throws {
        let url = try Self.minimalPackage(with: [
            ("Signs/Sign_1/Signature.xml", "<ofd:Signature/>"),
            ("Signs/Signatures.xml", "<ofd:Signatures/>"),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let (raw, issues) = try Self.report(for: url)
        let signIssues = issues.filter { $0.pageIndex == nil && $0.category == "签名/签章" }
        #expect(signIssues.count == 1, "raw=\(raw)")
        #expect(signIssues.first?.message.contains("Signs/Signatures.xml") == true, "raw=\(raw)")

        let nested = try Self.minimalPackage(with: [
            ("Doc_0/Signs/Sign_1/Signature.xml", "<ofd:Signature/>"),
        ])
        defer { try? FileManager.default.removeItem(at: nested) }
        let (nestedRaw, nestedIssues) = try Self.report(for: nested)
        #expect(nestedIssues.contains {
            $0.pageIndex == nil && $0.category == "签名/签章"
                && $0.message.contains("Doc_0/Signs/Sign_1/Signature.xml")
        }, "raw=\(nestedRaw)")
    }
}
