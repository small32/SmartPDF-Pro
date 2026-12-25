import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import Testing
@testable import SmartPDFPro

// MARK: - 测试辅助

/// 走与 DocumentService .ofd 分支一致的链路：zip → 解包 → 解析 → 渲染。
private func convertOFD(_ url: URL) throws -> OFDConversionResult {
    let root = try DocumentArchive.extract(url)
    defer { try? FileManager.default.removeItem(at: root) }
    var warnings: [String] = []
    let parsed = try OFDParser.parse(packageRoot: root, warnings: &warnings)
    let (pdfData, sizes) = try OFDRenderer.render(document: parsed, warnings: &warnings)
    return OFDConversionResult(pdfData: pdfData, pageCount: parsed.pages.count,
                               pageSizes: sizes, titles: parsed.titles, warnings: warnings)
}

private let mmToPt = 72.0 / 25.4

private let crcTable: [UInt32] = (0..<256).map { i in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    return c
}

private func zipCRC32(_ data: Data) -> UInt32 {
    var crc = UInt32(0xFFFFFFFF)
    for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    return crc ^ 0xFFFFFFFF
}

private func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
private func le32(_ v: Int) -> Data {
    Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
}

/// 构造 store（不压缩）方式的合法 zip，供 DocumentArchive 解包。
private func makeZip(files: [(path: String, text: String)]) -> Data {
    makeZipData(files: files.map { (path: $0.path, data: Data($0.text.utf8)) })
}

private func makeZipData(files: [(path: String, data: Data)]) -> Data {
    var body = Data()
    var central = Data()
    for file in files {
        let name = Data(file.path.utf8)
        let offset = body.count
        let crc = zipCRC32(file.data)
        var local = le32(0x04034b50) + le16(20)
        local += le16(0) + le16(0) + le16(0) + le16(0x21)
        local += le32(Int(crc)) + le32(file.data.count) + le32(file.data.count)
        local += le16(name.count) + le16(0) + name + file.data
        body += local
        var dir = le32(0x02014b50) + le16(20) + le16(20)
        dir += le16(0) + le16(0) + le16(0) + le16(0x21)
        dir += le32(Int(crc)) + le32(file.data.count) + le32(file.data.count)
        dir += le16(name.count) + le16(0) + le16(0) + le16(0) + le16(0)
        dir += le32(0) + le32(offset) + name
        central += dir
    }
    let directoryOffset = body.count
    return body + central + le32(0x06054b50) + le16(0) + le16(0)
        + le16(files.count) + le16(files.count) + le32(central.count) + le32(directoryOffset) + le16(0)
}

private func writeTempZip(_ zip: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("OFDTest-\(UUID()).ofd")
    try zip.write(to: url)
    return url
}

/// 把 PDF 页渲染为 RGBA 位图（行序自上而下）。
private struct PageBitmap {
    let width: Int
    let height: Int
    let pixels: [UInt8]
    var pxPerMM: Double = 72.0 / 25.4

    /// 以“距页面顶部的毫米”为坐标取样。
    func colorAt(xMM: Double, yMM: Double) -> (r: Int, g: Int, b: Int) {
        let pxPerMM = self.pxPerMM
        let x = min(max(Int(xMM * pxPerMM), 0), width - 1)
        let y = min(max(Int(yMM * pxPerMM), 0), height - 1)
        let base = y * width * 4 + x * 4
        return (Int(pixels[base]), Int(pixels[base + 1]), Int(pixels[base + 2]))
    }

    /// 区域内是否存在接近黑色的描边像素（三个通道都低；纯红填充不会误判）。
    func hasBlackPixel(xMM: Double, yMM: Double, wMM: Double, hMM: Double, threshold: Int = 100) -> Bool {
        let pxPerMM = self.pxPerMM
        let x0 = min(max(Int(xMM * pxPerMM), 0), width - 1)
        let y0 = min(max(Int(yMM * pxPerMM), 0), height - 1)
        let x1 = min(max(Int((xMM + wMM) * pxPerMM), 0), width)
        let y1 = min(max(Int((yMM + hMM) * pxPerMM), 0), height)
        for y in y0..<y1 {
            for x in x0..<x1 {
                let base = y * width * 4 + x * 4
                if pixels[base] < threshold && pixels[base + 1] < threshold && pixels[base + 2] < threshold {
                    return true
                }
            }
        }
        return false
    }

    func hasBluePixel(xMM: Double, yMM: Double, wMM: Double, hMM: Double) -> Bool {
        let pxPerMM = self.pxPerMM
        let x0 = min(max(Int(xMM * pxPerMM), 0), width - 1)
        let y0 = min(max(Int(yMM * pxPerMM), 0), height - 1)
        let x1 = min(max(Int((xMM + wMM) * pxPerMM), 0), width)
        let y1 = min(max(Int((yMM + hMM) * pxPerMM), 0), height)
        for y in y0..<y1 {
            for x in x0..<x1 {
                let base = y * width * 4 + x * 4
                if pixels[base] < 100 && pixels[base + 1] < 100 && pixels[base + 2] > 180 { return true }
            }
        }
        return false
    }

    /// 区域内是否存在暗于 threshold 的像素（用于文字/线条存在性）。
    func hasDarkPixel(xMM: Double, yMM: Double, wMM: Double, hMM: Double, threshold: Int = 200) -> Bool {
        let pxPerMM = self.pxPerMM
        let x0 = min(max(Int(xMM * pxPerMM), 0), width - 1)
        let y0 = min(max(Int(yMM * pxPerMM), 0), height - 1)
        let x1 = min(max(Int((xMM + wMM) * pxPerMM), 0), width)
        let y1 = min(max(Int((yMM + hMM) * pxPerMM), 0), height)
        for y in y0..<y1 {
            for x in x0..<x1 {
                let base = y * width * 4 + x * 4
                if pixels[base] < threshold || pixels[base + 1] < threshold || pixels[base + 2] < threshold {
                    return true
                }
            }
        }
        return false
    }
}

private func renderBitmap(_ pdf: PDFDocument, page index: Int,
                          scale: CGFloat = 1, contentWidthMM: Double? = nil) throws -> PageBitmap {
    let page = try #require(pdf.page(at: index))
    let bounds = page.bounds(for: .mediaBox)
    let width = Int((bounds.width * scale).rounded())
    let height = Int((bounds.height * scale).rounded())
    // bytesPerRow 必须显式等于 width*4：默认 0 会被 CoreGraphics 对齐填充，
    // 而下面的 PageBitmap 采样按紧密行距读取，否则像素会整体错位。
    guard width > 0, height > 0,
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw NSError(domain: "OFDTests", code: 1)
    }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if scale != 1 { ctx.scaleBy(x: scale, y: scale) }
    page.draw(with: .mediaBox, to: ctx)
    let image = try #require(ctx.makeImage())
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    guard let data = image.dataProvider?.data else {
        throw NSError(domain: "OFDTests", code: 2)
    }
    CFDataGetBytes(data, CFRange(location: 0, length: pixels.count), &pixels)
    let pxPerMM = contentWidthMM.map { Double(width) / $0 } ?? mmToPt * Double(scale)
    return PageBitmap(width: width, height: height, pixels: pixels, pxPerMM: pxPerMM)
}

private let ofdHeader = """
<?xml version="1.0" encoding="UTF-8"?>
<ofd:OFD xmlns:ofd="http://www.ofdspec.org/2016" Version="1.0" DocType="OFD">
  <ofd:DocBody>
    <ofd:DocInfo><ofd:Title>测试文档</ofd:Title></ofd:DocInfo>
    <ofd:DocRoot>Doc_0/Document.xml</ofd:DocRoot>
  </ofd:DocBody>
</ofd:OFD>
"""

private func documentXML(body: String) -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ofd:Document xmlns:ofd="http://www.ofdspec.org/2016">
      <ofd:CommonData>
        <ofd:MaxUnitID>1000</ofd:MaxUnitID>
        <ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea>\(body)
      </ofd:CommonData>
      <ofd:Pages>
        <ofd:Page ID="1" BaseLoc="Pages/Page_0/Content.xml"/>
      </ofd:Pages>
    </ofd:Document>
    """
}

private func pageXML(layerXML: String, prefix: String = "") -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
    \(prefix)<ofd:Content>
      <ofd:Layer Type="Body">
    \(layerXML)
      </ofd:Layer>
    </ofd:Content>
    </ofd:Page>
    """
}

/// 上蓝下红的 PNG，用于检验图像方向与像素预算。
private func twoTonePNGData(width: Int = 2, height: Int = 2) throws -> Data {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: (height + 1) / 2))
    ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
    let image = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "OFDTests", code: 3) }
    return data as Data
}

// MARK: - 测试

@Suite("OFD 解析与渲染")
struct OFDTests {
    private var samples: URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("samples/sample.ofd")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return dir.appendingPathComponent("samples")
            }
            dir = dir.deletingLastPathComponent()
        }
        preconditionFailure("找不到 samples 目录")
    }

    @Test func sampleOfdPageCountAndSizes() throws {
        let result = try convertOFD(samples.appendingPathComponent("sample.ofd"))
        #expect(result.pageCount == 2)
        #expect(result.titles == ["SmartPDF OFD 样本"])
        // 第 1 页用文档默认区域 210×297mm（A4 ≈ 595×842pt），第 2 页 100×200mm。
        let a4 = result.pageSizes[0]
        #expect(abs(a4.width - 210 * mmToPt) < 0.5)
        #expect(abs(a4.height - 297 * mmToPt) < 0.5)
        let small = result.pageSizes[1]
        #expect(abs(small.width - 100 * mmToPt) < 0.5)
        #expect(abs(small.height - 200 * mmToPt) < 0.5)
        #expect(result.warnings.isEmpty)
        let pdf = try #require(result.pdfDocument)
        #expect(pdf.pageCount == 2)
        #expect(abs(pdf.page(at: 0)!.bounds(for: .mediaBox).width - 210 * mmToPt) < 1)
    }

    @Test func multiDocumentBodiesConcatenatedInOrder() throws {
        let result = try convertOFD(samples.appendingPathComponent("multi-document.ofd"))
        #expect(result.pageCount == 4)
        #expect(result.titles == ["SmartPDF OFD 样本", "SmartPDF Second Document 样本"])
        // 第 1 文档体 A4 → 100×200；第 2 文档体 148×210 → 100×200，顺序不可颠倒。
        #expect(abs(result.pageSizes[0].width - 210 * mmToPt) < 0.5)
        #expect(abs(result.pageSizes[1].height - 200 * mmToPt) < 0.5)
        #expect(abs(result.pageSizes[2].width - 148 * mmToPt) < 0.5)
        #expect(abs(result.pageSizes[2].height - 210 * mmToPt) < 0.5)
        #expect(abs(result.pageSizes[3].height - 200 * mmToPt) < 0.5)
    }

    @Test func textObjectRendersAndIsSelectable() throws {
        let layer = """
        <ofd:TextObject Boundary="20 20 150 12" Size="5">
          <ofd:FillColor Value="0 0 0"/>
          <ofd:TextCode X="0" Y="10" DX="5.5" DY="0">OFD中文测试</ofd:TextCode>
          <ofd:TextCode X="0" Y="18" DX="5.5" DY="0">第二行文字</ofd:TextCode>
        </ofd:TextObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty)
        let pdf = try #require(result.pdfDocument)
        let page = try #require(pdf.page(at: 0))
        let text = page.string ?? ""
        let bitmap = try renderBitmap(pdf, page: 0)
        // 文字应可选中（可提取），至少也要渲染出非空像素。
        #expect(text.contains("OFD") || text.contains("测试") || bitmap.hasDarkPixel(xMM: 18, yMM: 24, wMM: 60, hMM: 14))
        if text.contains("OFD") {
            #expect(text.contains("中文测试"))
        }
        // 基线在 y=30mm，字形向上延伸；该区域内必须有墨迹（验证坐标翻转正确）。
        #expect(bitmap.hasDarkPixel(xMM: 18, yMM: 23, wMM: 62, hMM: 9))
    }

    @Test func unknownFontFallsBackWithWarning() throws {
        let layer = """
        <ofd:TextObject Boundary="20 20 80 12" Size="5" Font="不存在的字型XYZ">
          <ofd:TextCode X="0" Y="10" DX="5.5" DY="0">回退</ofd:TextCode>
        </ofd:TextObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("系统字体替代") })
    }

    @Test func textStrokeRendersOutlineInsteadOfSkipping() throws {
        let layer = """
        <ofd:TextObject Boundary="15 15 180 260" Size="6" Font="Helvetica" Stroke="true" Fill="true" LineWidth="1.2">
          <ofd:FillColor Value="255 255 255"/>
          <ofd:StrokeColor Value="255 0 0"/>
          <ofd:TextCode X="0" Y="20" DX="12" DY="0">HH</ofd:TextCode>
        </ofd:TextObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.pageCount == 1)
        let pdf = try #require(result.pdfDocument)
        let bitmap = try renderBitmap(pdf, page: 0)
        var redCount = 0
        for y in 0..<bitmap.height {
            for x in 0..<bitmap.width {
                let base = y * bitmap.width * 4 + x * 4
                let r = Int(bitmap.pixels[base]), g = Int(bitmap.pixels[base + 1]), b = Int(bitmap.pixels[base + 2])
                if r > 180 && g < 100 && b < 100 { redCount += 1 }
            }
        }
        #expect(redCount > 80, "勾边文字应出现红色描边像素，实际=\(redCount)")
        #expect(!result.warnings.contains { $0.contains("文字勾边暂不支持") }, "已支持的文字勾边不应再报告跳过：\(result.warnings)")
    }

    @Test func pathObjectRendersFillAndArcStroke() throws {
        let layer = """
        <ofd:PathObject Boundary="30 30 40 20" Stroke="true" Fill="true" LineWidth="1">
          <ofd:FillColor Value="255 0 0"/>
          <ofd:AbbreviatedData>S 0 0 L 40 0 L 40 20 L 0 20 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="30 70 40 10" Stroke="true">
          <ofd:StrokeColor Value="0 0 255"/>
          <ofd:AbbreviatedData>S 0 5 A 20 5 0 0 1 40 5</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="110 30 30 20" Stroke="true" Fill="true" LineWidth="1">
          <ofd:StrokeColor Value="0 0 255"/>
          <ofd:AbbreviatedData>S 0 0 L 30 0 L 30 20 L 0 20 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        let pdf = try #require(result.pdfDocument)
        let bitmap = try renderBitmap(pdf, page: 0)
        let center = bitmap.colorAt(xMM: 50, yMM: 40)
        #expect(center.r > 200 && center.g < 60 && center.b < 60)
        // Fill+Stroke：红色填充之后必须仍绘制默认黑色边框（四条边中心附近有黑暗像素，内部没有）。
        #expect(bitmap.hasBlackPixel(xMM: 48, yMM: 28, wMM: 4, hMM: 5), "top border missing")
        #expect(bitmap.hasBlackPixel(xMM: 48, yMM: 47, wMM: 4, hMM: 5), "bottom border missing")
        #expect(bitmap.hasBlackPixel(xMM: 28, yMM: 38, wMM: 5, hMM: 4), "left border missing")
        #expect(bitmap.hasBlackPixel(xMM: 67, yMM: 38, wMM: 5, hMM: 4), "right border missing")
        #expect(!bitmap.hasBlackPixel(xMM: 40, yMM: 34, wMM: 20, hMM: 12), "interior should stay pure red fill")
        // Fill=true 但未提供填充色：按透明跳过填充，但已请求的蓝色描边仍必须出现。
        #expect(bitmap.hasBluePixel(xMM: 118, yMM: 28, wMM: 14, hMM: 5), "blue stroke missing when fill color absent")
        let unfilledInterior = bitmap.colorAt(xMM: 125, yMM: 40)
        #expect(unfilledInterior.r > 240 && unfilledInterior.g > 240 && unfilledInterior.b > 240)
        // 弧线（A 命令）不得崩溃，且附近出现蓝色笔画。
        #expect(bitmap.hasDarkPixel(xMM: 30, yMM: 68, wMM: 40, hMM: 12) ||
                bitmap.hasDarkPixel(xMM: 30, yMM: 58, wMM: 40, hMM: 22))
    }

    @Test func imageObjectDrawsWithCorrectOrientation() throws {
        let png = try twoTonePNGData()
        let res = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:MultiMedias>
            <ofd:MultiMedia ID="img1"><ofd:MediaFile>media/img.png</ofd:MediaFile></ofd:MultiMedia>
          </ofd:MultiMedias>
        </ofd:Res>
        """
        let layer = "<ofd:ImageObject BoundBox=\"40 30 60 40\" ResourceID=\"img1\"/>"
        let url = try writeTempZip(makeZipData(files: [
            ("OFD.xml", Data(ofdHeader.utf8)),
            ("Doc_0/Document.xml", Data(documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>").utf8)),
            ("Doc_0/Pages/Page_0/Content.xml", Data(pageXML(layerXML: layer).utf8)),
            ("Doc_0/Res.xml", Data(res.utf8)),
            ("Doc_0/media/img.png", png),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty)
        let pdf = try #require(result.pdfDocument)
        let bitmap = try renderBitmap(pdf, page: 0)
        // 图像位于 x 40–100mm、y 30–70mm；上半应为蓝色、下半红色（y 向下语义）。
        let top = bitmap.colorAt(xMM: 70, yMM: 35)
        #expect(top.b > 200 && top.r < 60)
        let bottom = bitmap.colorAt(xMM: 70, yMM: 65)
        #expect(bottom.r > 200 && bottom.g < 60)
    }

    @Test func compositeImageInheritsParentMatrixAndClip() throws {
        let png = try twoTonePNGData()
        let res = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:MultiMedias>
            <ofd:MultiMedia ID="img1"><ofd:MediaFile>media/img.png</ofd:MediaFile></ofd:MultiMedia>
          </ofd:MultiMedias>
          <ofd:CompositeGraphicUnits>
            <ofd:CompositeGraphicUnit ID="unit1"><ofd:Content><ofd:Layer Type="Body">
              <ofd:ImageObject Boundary="0 0 40 40" ResourceID="img1">
                <ofd:Clips><ofd:Clip><ofd:Area><ofd:Path Boundary="0 0 20 40">
                  <ofd:AbbreviatedData>M 0 0 L 20 0 L 20 40 L 0 40 C</ofd:AbbreviatedData>
                </ofd:Path></ofd:Area></ofd:Clip></ofd:Clips>
              </ofd:ImageObject>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
            <ofd:CompositeGraphicUnit ID="unit2"><ofd:Content><ofd:Layer Type="Body">
              <ofd:ImageObject Boundary="0 0 40 40" ResourceID="img1"/>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
          </ofd:CompositeGraphicUnits>
        </ofd:Res>
        """
        let layer = """
        <ofd:CompositeObject Boundary="100 40 40 40" CTM="0.5 0 0 0.5 0 0" ResourceID="unit1"/>
        <ofd:CompositeObject Boundary="140 40 40 40" ResourceID="unit2"/>
        """
        let url = try writeTempZip(makeZipData(files: [
            ("OFD.xml", Data(ofdHeader.utf8)),
            ("Doc_0/Document.xml", Data(documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>").utf8)),
            ("Doc_0/Pages/Page_0/Content.xml", Data(pageXML(layerXML: layer).utf8)),
            ("Doc_0/Res.xml", Data(res.utf8)),
            ("Doc_0/media/img.png", png),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let topLeft = bitmap.colorAt(xMM: 105, yMM: 45)
        let bottomLeft = bitmap.colorAt(xMM: 105, yMM: 55)
        #expect(topLeft.b > 200 && topLeft.r < 60, "复合对象内图片应继承父级平移与缩放：\(topLeft)")
        #expect(bottomLeft.r > 200 && bottomLeft.g < 60, "图片上下方向应保持：\(bottomLeft)")
        let clippedRight = bitmap.colorAt(xMM: 115, yMM: 45)
        let clippedBottomRight = bitmap.colorAt(xMM: 115, yMM: 55)
        #expect(clippedRight.r > 240 && clippedRight.g > 240 && clippedRight.b > 240,
                "图片与裁剪必须共用同一父级变换链：\(clippedRight)")
        #expect(clippedBottomRight.r > 240 && clippedBottomRight.b > 240)
        let translatedTop = bitmap.colorAt(xMM: 155, yMM: 50)
        let translatedBottom = bitmap.colorAt(xMM: 155, yMM: 70)
        #expect(translatedTop.b > 200 && translatedTop.r < 60, "仅平移的复合对象图片应落在父级边界内：\(translatedTop)")
        #expect(translatedBottom.r > 200 && translatedBottom.g < 60)
    }

    @Test func largePixelImageIsDownsampledWithinOutputBudget() throws {
        let png = try twoTonePNGData(width: 2400, height: 1600)
        let res = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:MultiMedias>
            <ofd:MultiMedia ID="img1"><ofd:MediaFile>media/img.png</ofd:MediaFile></ofd:MultiMedia>
          </ofd:MultiMedias>
        </ofd:Res>
        """
        let url = try writeTempZip(makeZipData(files: [
            ("OFD.xml", Data(ofdHeader.utf8)),
            ("Doc_0/Document.xml", Data(documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>").utf8)),
            ("Doc_0/Pages/Page_0/Content.xml", Data(pageXML(layerXML:
                "<ofd:ImageObject BoundBox=\"40 30 60 40\" ResourceID=\"img1\"/>").utf8)),
            ("Doc_0/Res.xml", Data(res.utf8)),
            ("Doc_0/media/img.png", png),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        let downsample = result.warnings.first { $0.contains("降采样") && $0.contains("img1") }
        #expect(downsample?.contains("2400×1600") == true, "warnings=\(result.warnings)")
        #expect(OFDRenderer.structuredIssues(from: result.warnings).contains {
            $0.pageIndex == 0 && $0.category == "图像" && $0.message.contains("降采样")
        })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let top = bitmap.colorAt(xMM: 70, yMM: 35)
        let bottom = bitmap.colorAt(xMM: 70, yMM: 65)
        #expect(top.b > 200 && top.r < 60, "降采样后仍应保持上蓝：\(top)")
        #expect(bottom.r > 200 && bottom.g < 60, "降采样后仍应保持下红：\(bottom)")
    }

    @Test func imageSamplingBudgetBoundsExtremeGeometryAndUnknownMetadata() {
        let budget = OFDImageSamplingBudget.self
        let maxPixels = Double(budget.maxSourcePixels)
        let huge = budget.plan(widthPt: 1e300, heightPt: 1e300, sourceWidth: 100_000, sourceHeight: 100_000)
        #expect(!huge.directDecode)
        #expect(huge.maxPixelSize >= 1 && huge.maxPixelSize <= budget.maxSide)
        #expect(Double(huge.maxPixelSize) * Double(huge.maxPixelSize) <= maxPixels)

        let tinySource = budget.plan(widthPt: 1e300, heightPt: 1e300, sourceWidth: 2, sourceHeight: 2)
        #expect(tinySource.directDecode)

        // 总像素 1MP 未超 16MP，但单边 10000 > 8192，必须禁止直接解码。
        let wide = budget.plan(widthPt: 4_000, heightPt: 2_000, sourceWidth: 10_000, sourceHeight: 100)
        #expect(!wide.directDecode, "单边超过 8192 的源图不能直接解码")
        #expect(wide.maxPixelSize >= 1 && wide.maxPixelSize <= budget.maxSide)
        #expect(Double(wide.maxPixelSize) * Double(wide.maxPixelSize) <= maxPixels)

        let unknown = budget.plan(widthPt: 100_000, heightPt: 100_000, sourceWidth: nil, sourceHeight: nil)
        #expect(!unknown.directDecode)
        #expect(unknown.maxPixelSize >= 1)
        #expect(Double(unknown.maxPixelSize) * Double(unknown.maxPixelSize) <= maxPixels,
                "未知元数据回退也不得超过 16MP：\(unknown.maxPixelSize)")
        #expect(unknown.maxPixelSize <= Int(sqrt(maxPixels)))

        let normal = budget.plan(widthPt: 170, heightPt: 113, sourceWidth: 2, sourceHeight: 2)
        #expect(normal.directDecode)
    }

    @Test func wideImageOverSideLimitIsDownsampled() throws {
        let png = try twoTonePNGData(width: 10_000, height: 100)
        let res = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:MultiMedias>
            <ofd:MultiMedia ID="img1"><ofd:MediaFile>media/img.png</ofd:MediaFile></ofd:MultiMedia>
          </ofd:MultiMedias>
        </ofd:Res>
        """
        let url = try writeTempZip(makeZipData(files: [
            ("OFD.xml", Data(ofdHeader.utf8)),
            ("Doc_0/Document.xml", Data(documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>").utf8)),
            ("Doc_0/Pages/Page_0/Content.xml", Data(pageXML(layerXML:
                "<ofd:ImageObject BoundBox=\"20 20 100 40\" ResourceID=\"img1\"/>").utf8)),
            ("Doc_0/Res.xml", Data(res.utf8)),
            ("Doc_0/media/img.png", png),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("10000×100") && $0.contains("降采样") },
                "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let top = bitmap.colorAt(xMM: 70, yMM: 30)
        let bottom = bitmap.colorAt(xMM: 70, yMM: 50)
        #expect(top.b > 200 && top.r < 60, "超单边图像降采样后仍保持上蓝：\(top)")
        #expect(bottom.r > 200 && bottom.g < 60, "超单边图像降采样后仍保持下红：\(bottom)")
    }

    @Test func extremeImageScaleDoesNotOverflowBudget() throws {
        let png = try twoTonePNGData()
        let res = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:MultiMedias>
            <ofd:MultiMedia ID="img1"><ofd:MediaFile>media/img.png</ofd:MediaFile></ofd:MultiMedia>
          </ofd:MultiMedias>
        </ofd:Res>
        """
        let url = try writeTempZip(makeZipData(files: [
            ("OFD.xml", Data(ofdHeader.utf8)),
            ("Doc_0/Document.xml", Data(documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>").utf8)),
            ("Doc_0/Pages/Page_0/Content.xml", Data(pageXML(layerXML:
                "<ofd:ImageObject BoundBox=\"20 20 20 20\" CTM=\"1e20 0 0 1e20 0 0\" ResourceID=\"img1\"/>").utf8)),
            ("Doc_0/Res.xml", Data(res.utf8)),
            ("Doc_0/media/img.png", png),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.pageCount == 1)
        #expect(!result.warnings.contains { $0.contains("图像 img1") }, "warnings=\(result.warnings)")
    }

    @Test func oversizedPageScalesCanvasAndContentUniformly() throws {
        let content = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:Area><ofd:PhysicalBox>0 0 6000 3000</ofd:PhysicalBox></ofd:Area>
          <ofd:Content><ofd:Layer Type="Body">
            <ofd:PathObject Boundary="5900 100 50 50" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 50 0 L 50 50 L 0 50 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:Layer></ofd:Content>
        </ofd:Page>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", content),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(abs(result.pageSizes[0].width - 14_000) < 1, "sizes=\(result.pageSizes)")
        #expect(abs(result.pageSizes[0].height - 7_000) < 1, "sizes=\(result.pageSizes)")
        #expect(result.warnings.contains { $0.contains("第 1 页：") && $0.contains("等比缩放") },
                "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0,
                                      scale: 0.05, contentWidthMM: 6000)
        let corner = bitmap.colorAt(xMM: 5925, yMM: 125)
        #expect(corner.r > 180 && corner.g < 60 && corner.b < 60,
                "等比缩放后右边缘内容必须仍在页面内：\(corner)")
        let empty = bitmap.colorAt(xMM: 100, yMM: 100)
        #expect(empty.r > 240 && empty.g > 240 && empty.b > 240)
    }

    @Test func multiDocumentBodyWarningsUseGlobalPageNumbers() throws {
        let ofd = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:OFD xmlns:ofd="http://www.ofdspec.org/2016" Version="1.0" DocType="OFD">
          <ofd:DocBody><ofd:DocInfo><ofd:Title>第一文档体</ofd:Title></ofd:DocInfo>
            <ofd:DocRoot>Doc_0/Document.xml</ofd:DocRoot></ofd:DocBody>
          <ofd:DocBody><ofd:DocInfo><ofd:Title>第二文档体</ofd:Title></ofd:DocInfo>
            <ofd:DocRoot>Doc_1/Document.xml</ofd:DocRoot></ofd:DocBody>
        </ofd:OFD>
        """
        let doc0 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Document xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CommonData><ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea></ofd:CommonData>
          <ofd:Pages>
            <ofd:Page ID="1" BaseLoc="Pages/Page_0/Content.xml"/>
            <ofd:Page ID="2" BaseLoc="Pages/Page_1/Content.xml"/>
          </ofd:Pages>
        </ofd:Document>
        """
        let doc1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Document xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CommonData><ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea></ofd:CommonData>
          <ofd:Pages><ofd:Page ID="3" BaseLoc="Pages/Page_0/Content.xml"/></ofd:Pages>
        </ofd:Document>
        """
        let secondBodyPage = pageXML(layerXML: """
        <ofd:UnknownThing/>
        <ofd:TextObject Boundary="20 20 80 12" Size="5" Font="不存在字型XYZ">
          <ofd:TextCode X="0" Y="10">回退</ofd:TextCode>
        </ofd:TextObject>
        """)
        let emptyPage = pageXML(layerXML: "")
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofd),
            ("Doc_0/Document.xml", doc0),
            ("Doc_1/Document.xml", doc1),
            ("Doc_0/Pages/Page_0/Content.xml", emptyPage),
            ("Doc_0/Pages/Page_1/Content.xml", emptyPage),
            ("Doc_1/Pages/Page_0/Content.xml", secondBodyPage),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.pageCount == 3)
        #expect(result.warnings.contains { $0.hasPrefix("第 3 页：") && $0.contains("UnknownThing") },
                "warnings=\(result.warnings)")
        #expect(!result.warnings.contains { $0.hasPrefix("第 1 页：") && $0.contains("UnknownThing") })
        #expect(result.warnings.contains { $0.hasPrefix("第 3 页：") && $0.contains("系统字体替代") },
                "warnings=\(result.warnings)")
        let issues = OFDRenderer.structuredIssues(from: result.warnings)
        #expect(issues.filter { $0.message.contains("UnknownThing") }.map(\.pageIndex) == [2])
        #expect(issues.filter { $0.message.contains("系统字体替代") }.map(\.pageIndex) == [2])
    }

    @Test func templatesRenderInZOrder() throws {
        let redPath = """
        <ofd:PathObject Boundary="30 30 40 20" Stroke="false" Fill="true">
          <ofd:FillColor Value="255 0 0"/>
          <ofd:AbbreviatedData>S 0 0 L 40 0 L 40 20 L 0 20 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let bluePath = """
        <ofd:PathObject Boundary="40 35 20 10" Stroke="false" Fill="true">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>S 0 0 L 20 0 L 20 10 L 0 10 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let files: [(path: String, text: String)] = [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: """
            \n        <ofd:TemplatePage ID="tplBg" BaseLoc="Templates/bg.xml"/>
              <ofd:TemplatePage ID="tplFg" BaseLoc="Templates/fg.xml" ZOrder="Foreground"/>
            """)),
            ("Doc_0/Pages/Page_0/Content.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
              <ofd:Template TemplateID="tplBg"/>
              <ofd:Template TemplateID="tplFg"/>
              <ofd:Content><ofd:Layer Type="Body"/></ofd:Content>
            </ofd:Page>
            """),
            ("Doc_0/Templates/bg.xml", pageXML(layerXML: redPath)),
            ("Doc_0/Templates/fg.xml", pageXML(layerXML: bluePath)),
        ]
        let url = try writeTempZip(makeZip(files: files))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty)
        let pdf = try #require(result.pdfDocument)
        let bitmap = try renderBitmap(pdf, page: 0)
        // 前景蓝色小矩形覆盖在背景红色大矩形上。
        let inside = bitmap.colorAt(xMM: 50, yMM: 40)
        #expect(inside.b > 200 && inside.r < 60)
        let outside = bitmap.colorAt(xMM: 65, yMM: 47)
        #expect(outside.r > 200 && outside.b < 60)
    }

    @Test func nonFiniteGeometryIsRejectedBeforeRendering() throws {
        #expect(OFDParser.array("1 0 0 1 1e999 0") == nil)
        #expect(OFDParser.array("2 NaN") == nil)
        #expect(OFDParser.parseDeltas("g 3 inf 2") == [])
        #expect(OFDParser.parseDeltas("g 90000 1 g 90000 2") == [])
        let layer = """
        <ofd:PathObject Boundary="0 0 100 100"><ofd:AbbreviatedData>M 0 0 L 1e999 2</ofd:AbbreviatedData></ofd:PathObject>
        <ofd:PathObject Boundary="0 0 100 100" Fill="true" Stroke="false"><ofd:FillColor Value="0 0 255"/><ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData></ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("路径坐标无效") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(bitmap.colorAt(xMM: 5, yMM: 5).r < 30)
        #expect(bitmap.colorAt(xMM: 5, yMM: 5).b > 220)
    }

    @Test func invalidAreaFallsBackToA4() throws {
        let content = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:Area><ofd:PhysicalBox>0 0 -5 0</ofd:PhysicalBox></ofd:Area>
          <ofd:Content><ofd:Layer Type="Body"/></ofd:Content>
        </ofd:Page>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", content),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.pageSizes[0].width == 210 * mmToPt || abs(result.pageSizes[0].width - 210 * mmToPt) < 0.01)
        #expect(abs(result.pageSizes[0].height - 297 * mmToPt) < 0.01)
        #expect(result.warnings.contains { $0.contains("回退 A4") })
    }

    @Test func corruptZipGivesChineseError() throws {
        let junk = Data(repeating: 0xA5, count: 200)
        let url = try writeTempZip(junk)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try convertOFD(url)
            Issue.record("损坏 zip 应抛出错误")
        } catch {
            #expect(error.localizedDescription.contains("压缩文档损坏"))
        }
    }

    @Test func nonOfdZipGivesChineseError() throws {
        let url = try writeTempZip(makeZip(files: [("readme.txt", "not an ofd")]))
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try convertOFD(url)
            Issue.record("非 OFD 包应抛出错误")
        } catch let error as OFDError {
            #expect(error.localizedDescription.hasPrefix("不是有效的 OFD 文件"))
        }
    }

    @Test func deltaRunLengthAndBoxParsing() {
        #expect(OFDParser.parseDeltas("g 3 2.5 1") == [2.5, 2.5, 2.5, 1.0])
        #expect(OFDParser.parseDeltas("1 2 3") == [1.0, 2.0, 3.0])
        #expect(OFDParser.box("0 0 210 297") == OFDBox(x: 0, y: 0, width: 210, height: 297))
        #expect(OFDParser.box("garbage") == nil)
    }

    @Test func grayColorSpaceAndColorAlphaRenderCorrectly() throws {
        let res = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:ColorSpaces><ofd:ColorSpace ID="CSGray" Type="GRAY" BitsPerComponent="8"/></ofd:ColorSpaces>
        </ofd:Res>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 40 30" Fill="true" Stroke="false">
          <ofd:FillColor Value="128" ColorSpace="CSGray"/>
          <ofd:AbbreviatedData>S 0 0 L 40 0 L 40 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="90 20 40 30" Fill="true" Stroke="false">
          <ofd:FillColor Value="128" ColorSpace="CSGray" Alpha="64"/>
          <ofd:AbbreviatedData>S 0 0 L 40 0 L 40 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
            ("Doc_0/Res.xml", res),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("颜色空间") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let opaque = bitmap.colorAt(xMM: 40, yMM: 35)
        // 标准 GRAY 单分量 128 必须是中性灰，不能落进 RGB 分支变成纯红。
        #expect(abs(opaque.r - opaque.g) <= 4 && abs(opaque.g - opaque.b) <= 4, "GRAY opaque=\(opaque)")
        #expect(opaque.r >= 132 && opaque.r <= 160, "GRAY opaque brightness=\(opaque)")
        let translucent = bitmap.colorAt(xMM: 110, yMM: 35)
        // Alpha=64 叠在白底：按实际灰度约146混合后约227；忽略 Alpha 会得到与不透明相同的约146。
        #expect(abs(translucent.r - translucent.g) <= 4 && abs(translucent.g - translucent.b) <= 4, "GRAY alpha=\(translucent)")
        #expect(translucent.r >= 205 && translucent.r <= 245, "Color Alpha 未生效，实际=\(translucent)")
    }

    @Test func textStrokeWidthUsesMillimeterRatioNotPointSize() throws {
        func redPixelCount(lineWidth: String) throws -> Int {
            let layer = """
            <ofd:TextObject Boundary="15 15 180 260" Size="6" Font="Helvetica" Stroke="true" Fill="true" LineWidth="\(lineWidth)">
              <ofd:FillColor Value="255 255 255"/>
              <ofd:StrokeColor Value="255 0 0"/>
              <ofd:TextCode X="0" Y="20" DX="12" DY="0">HH</ofd:TextCode>
            </ofd:TextObject>
            """
            let url = try writeTempZip(makeZip(files: [
                ("OFD.xml", ofdHeader),
                ("Doc_0/Document.xml", documentXML(body: "")),
                ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
            ]))
            defer { try? FileManager.default.removeItem(at: url) }
            let result = try convertOFD(url)
            #expect(!result.warnings.contains { $0.contains("勾边") })
            let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
            var count = 0
            for y in 0..<bitmap.height {
                for x in 0..<bitmap.width {
                    let base = y * bitmap.width * 4 + x * 4
                    let r = Int(bitmap.pixels[base]), g = Int(bitmap.pixels[base + 1]), b = Int(bitmap.pixels[base + 2])
                    if r > 170 && g < 110 && b < 110 { count += 1 }
                }
            }
            return count
        }
        // LineWidth 1.2mm / Size 6mm = 20%；0.4mm = 6.67%，描边像素面积应近似 3 倍。
        // 错误地除以 sizePt(6*2.835=17pt) 会让两者同比例缩小且不改变比值，
        // 因此再用绝对覆盖率与像素数下限确保确实按 mm/mm 放大。
        let thick = try redPixelCount(lineWidth: "1.2")
        let thin = try redPixelCount(lineWidth: "0.4")
        #expect(thick > 120 && thin > 30, "thick=\(thick) thin=\(thin)")
        // 抗锯齿与相邻笔画覆盖使实测面积比略低于名义 3 倍；超过 1.8 倍即可区分正确换算与旧实现（约 1 倍）。
        #expect(thick > Int(Double(thin) * 1.8), "1.2mm 描边应明显粗于 0.4mm：thick=\(thick) thin=\(thin)")
    }

    @Test func textSizeMatchesMillimeterGeometryWithoutDoubleScaling() throws {
        // 6mm 字号由 pageMatrix(2.8346 px/mm) 换算后帽高约 12px（72 DPI 输出）。
        // 旧实现把字号先乘 mmToPt 再经 pageMatrix 二次缩放，H 会约 34×35px。
        let layer = """
        <ofd:TextObject Boundary="20 20 180 40" Size="6">
          <ofd:FillColor Value="0 0 0"/>
          <ofd:TextCode X="0" Y="20">H</ofd:TextCode>
        </ofd:TextObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let bitmap = try renderBitmap(try #require(convertOFD(url).pdfDocument), page: 0)
        var minX = bitmap.width, maxX = -1, minY = bitmap.height, maxY = -1, ink = 0
        for y in 0..<bitmap.height {
            for x in 0..<bitmap.width {
                let base = y * bitmap.width * 4 + x * 4
                let r = Int(bitmap.pixels[base]), g = Int(bitmap.pixels[base + 1]), b = Int(bitmap.pixels[base + 2])
                if r < 110 && g < 110 && b < 110 {
                    ink += 1
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        let inkWidth = maxX - minX + 1
        let inkHeight = maxY - minY + 1
        #expect(ink > 25, "ink=\(ink)")
        #expect((8...20).contains(inkWidth), "6mm H 宽度应约12px，实际=\(inkWidth)")
        #expect((8...20).contains(inkHeight), "6mm H 帽高应约12px，实际=\(inkHeight)")
        // 位置：左边界20mm≈57px，基线距页顶40mm≈113px，字形向上延伸。
        #expect((50...66).contains(minX), "minX=\(minX)")
        #expect((54...72).contains(maxX), "maxX=\(maxX)")
        #expect((94...108).contains(minY), "minY=\(minY)")
        #expect((106...118).contains(maxY), "maxY=\(maxY)")
    }

    @Test func pathClipsApplyAreaUnionClipIntersectionAndAreaCTM() throws {
        let rect: (String, String, String) -> String = { boundary, width, height in
            "\(boundary)|M 0 0 L \(width) 0 L \(width) \(height) L 0 \(height) C"
        }
        func clipArea(_ boundary: String, _ width: Int, _ height: Int) -> String {
            "<ofd:Area CTM=\"1 0 0 1 0 0\"><ofd:Path Boundary=\"\(boundary) \(width) \(height)\"><ofd:AbbreviatedData>M 0 0 L \(width) 0 L \(width) \(height) L 0 \(height) C</ofd:AbbreviatedData></ofd:Path></ofd:Area>"
        }
        _ = rect
        let layer = """
        <ofd:PathObject Boundary="20 20 100 60" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 60 L 0 60 C</ofd:AbbreviatedData>
          <ofd:Clips TransFlag="false">
            <ofd:Clip>\(clipArea("0 0", 60, 60))</ofd:Clip>
            <ofd:Clip>\(clipArea("0 0", 30, 60))</ofd:Clip>
          </ofd:Clips>
        </ofd:PathObject>
        <ofd:PathObject Boundary="20 100 100 30" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 30 L 0 30 C</ofd:AbbreviatedData>
          <ofd:Clips>
            <ofd:Clip>\(clipArea("0 0", 20, 30))\(clipArea("60 0", 20, 30))</ofd:Clip>
          </ofd:Clips>
        </ofd:PathObject>
        <ofd:PathObject Boundary="140 20 60 60" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>M 0 0 L 60 0 L 60 60 L 0 60 C</ofd:AbbreviatedData>
          <ofd:Clips>
            <ofd:Clip><ofd:Area CTM="0 1 -1 0 60 0"><ofd:Path Boundary="0 0 30 60"><ofd:AbbreviatedData>M 0 0 L 30 0 L 30 60 L 0 60 C</ofd:AbbreviatedData></ofd:Path></ofd:Area></ofd:Clip>
          </ofd:Clips>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("裁剪") && $0.contains("不支持") || $0.contains("无法解析") || $0.contains("暂不支持裁剪") }, "有效裁剪不应告警：\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        func isBlue(_ x: Double, _ y: Double) -> Bool {
            let c = bitmap.colorAt(xMM: x, yMM: y)
            return c.b > 180 && c.r < 90 && c.g < 90
        }
        // 两个 Clip 求交：仅保留对象局部 x∈[0,30]，x=65 不应着色。
        #expect(isBlue(35, 50), "Clip 交集内应着色")
        #expect(!isBlue(65, 50), "Clip 交集外仍被绘制（未应用第二个 Clip）")
        // 单个 Clip 两个 Area 求并：x=30 与 x=90 着色，中间 x=60 空白。
        #expect(isBlue(30, 115) && isBlue(90, 115), "Clip 内多个 Area 应取并集：c30=\(bitmap.colorAt(xMM: 30, yMM: 115)) c90=\(bitmap.colorAt(xMM: 90, yMM: 115)) c60=\(bitmap.colorAt(xMM: 60, yMM: 115)) warn=\(result.warnings)")
        #expect(!isBlue(60, 115), "Areas 间空隙不应着色")
        // Area CTM 顺时针旋转局部 30×60 区域为 60×30：y=35 着色，y=65 不应着色。
        #expect(isBlue(170, 35), "Area CTM 旋转后保留区域应着色")
        #expect(!isBlue(170, 65), "Area CTM 旋转后应裁掉下半区")
    }

    @Test func compositeGraphicUnitsRenderRecursivelyWithTransformAlphaAndCycleGuard() throws {
        let rect = "<ofd:AbbreviatedData>M 0 0 L 20 0 L 20 20 L 0 20 C</ofd:AbbreviatedData>"
        let res = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CompositeGraphicUnits>
            <ofd:CompositeGraphicUnit ID="unit1"><ofd:Content><ofd:Layer Type="Body">
              <ofd:PathObject Boundary="0 0 20 20" Fill="true" Stroke="false"><ofd:FillColor Value="0 0 255"/>\(rect)</ofd:PathObject>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
            <ofd:CompositeGraphicUnit ID="unit2"><ofd:Content><ofd:Layer Type="Body">
              <ofd:CompositeObject Boundary="10 10 20 20" ResourceID="unit1"/>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
            <ofd:CompositeGraphicUnit ID="cycle"><ofd:Content><ofd:Layer Type="Body">
              <ofd:CompositeObject Boundary="0 0 20 20" ResourceID="cycle"/>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
            <ofd:CompositeGraphicUnit ID="ext1" BaseLoc="Units/ext1.xml"/>
          </ofd:CompositeGraphicUnits>
        </ofd:Res>
        """
        let ext = """
        <ofd:CompositeGraphicUnit xmlns:ofd="http://www.ofdspec.org/2016"><ofd:Content><ofd:Layer Type="Body">
          <ofd:PathObject Boundary="0 0 20 20" Fill="true" Stroke="false"><ofd:FillColor Value="0 0 255"/>\(rect)</ofd:PathObject>
        </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
        """
        let layer = """
        <ofd:CompositeObject Boundary="100 60 20 20" CTM="0.5 0 0 0.5 0 0" ResourceID="unit1"/>
        <ofd:CompositeObject Boundary="140 60 20 20" ResourceID="unit1" Alpha="128"/>
        <ofd:CompositeObject Boundary="60 60 20 20" ResourceID="unit2"/>
        <ofd:CompositeObject Boundary="170 100 20 20" ResourceID="ext1"/>
        <ofd:CompositeObject Boundary="100 140 20 20" ResourceID="missing"/>
        <ofd:CompositeObject Boundary="30 140 20 20" ResourceID="cycle"/>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>")),
            ("Doc_0/Res.xml", res),
            ("Doc_0/Units/ext1.xml", ext),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("missing") && $0.contains("CompositeGraphicUnit") })
        #expect(result.warnings.contains { $0.contains("安全深度") })
        #expect(!result.warnings.contains { $0.contains("暂不支持渲染") || $0.contains("不支持的资源组") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        func color(_ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int) { bitmap.colorAt(xMM: x, yMM: y) }
        func isBlue(_ c: (r: Int, g: Int, b: Int)) -> Bool { c.b > 210 && c.r < 90 && c.g < 120 }
        // CompositeObject CTM 0.5：unit1 的 20×20mm 路径缩为 10×10mm，绘制在 (100,60)..(110,70)。
        var blueMinX = bitmap.width, blueMaxX = -1, blueMinY = bitmap.height, blueMaxY = -1, blueCount = 0
        for y in 0..<bitmap.height {
            for x in 0..<bitmap.width {
                let base = y * bitmap.width * 4 + x * 4
                let r = Int(bitmap.pixels[base]), g = Int(bitmap.pixels[base + 1]), b = Int(bitmap.pixels[base + 2])
                if b > 180 && r < 100 && g < 130 { blueCount += 1; blueMinX = min(blueMinX, x); blueMaxX = max(blueMaxX, x); blueMinY = min(blueMinY, y); blueMaxY = max(blueMaxY, y) }
            }
        }
        #expect(isBlue(color(105, 65)), "复合对象 CTM 缩放后应在 (105,65) 着色，实际=\(color(105, 65)) warnings=\(result.warnings) blueCount=\(blueCount) bbox=\(blueMinX)..\(blueMaxX),\(blueMinY)..\(blueMaxY)")
        #expect(color(115, 65).r > 240 && color(115, 65).g > 240, "缩放后边界外不应着色")
        // 分组 Alpha=128/255≈0.5：蓝路径与白底混合，通道升高但保持蓝色倾向。
        let half = color(150, 70)
        #expect(half.b > 220 && half.r > 85 && half.g > 100 && half.r < 230 && half.g < 230,
                "Alpha=128 应产生半透明混合，实际=\(half)")
        // 嵌套：page Composite(60,60) → unit2 内 Composite(10,10) → unit1 路径 (0..20)。
        #expect(isBlue(color(80, 80)), "递归复合单元应组合父子变换，实际=\(color(80, 80))")
        #expect(color(65, 65).r > 240, "嵌套变换外区域应保持白色")
        // BaseLoc 外部资源文件中的单元同样可递归渲染。
        #expect(isBlue(color(180, 110)), "BaseLoc 外置 CompositeGraphicUnit 应正常渲染，实际=\(color(180, 110))")
        // 循环引用触发深度保护，不崩溃且不凭空着色。
        #expect(color(35, 145).r > 240 && color(35, 145).g > 240)
    }

    @Test func periodicGradientsReverseAlternateBandsAndClipLastBand() throws {
        func band(_ y: Int, _ mode: String, _ unit: String) -> String {
            """
            <ofd:PathObject Boundary="10 \(y) 70 12" Fill="true" Stroke="false">
              <ofd:FillColor><ofd:AxialShd StartPoint="0 0" EndPoint="50 0" MapType="\(mode)" MapUnit="\(unit)" Extend="2">
                <ofd:Segment><ofd:Color Value="255 0 0"/></ofd:Segment>
                <ofd:Segment><ofd:Color Value="0 0 255"/></ofd:Segment>
              </ofd:AxialShd></ofd:FillColor>
              <ofd:AbbreviatedData>M 0 0 L 70 0 L 70 12 L 0 12 C</ofd:AbbreviatedData>
            </ofd:PathObject>
            """
        }
        let layer = band(10, "Repeat", "20") + band(30, "Reflect", "20") + band(50, "Repeat", "0.000001")
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(result.warnings.contains { $0.contains("周期数量") })
        for y in [16.0, 36.0] {
            #expect(bitmap.colorAt(xMM: 13, yMM: y).r > 190)
            #expect(bitmap.colorAt(xMM: 27, yMM: y).b > 190)
            #expect(bitmap.colorAt(xMM: 53, yMM: y).r > 190)
            let tail = bitmap.colorAt(xMM: 70, yMM: y)
            let midpoint = bitmap.colorAt(xMM: 20, yMM: y)
            #expect(abs(tail.r - tail.b) < 15 && tail.r > tail.g && tail.b > tail.g)
            #expect(abs(tail.g - midpoint.g) < 15)
            #expect(abs(tail.r - midpoint.r) < 15 && abs(tail.b - midpoint.b) < 15)
        }
        #expect(bitmap.colorAt(xMM: 33, yMM: 16).r > 190)
        #expect(bitmap.colorAt(xMM: 33, yMM: 36).b > 190)
        #expect(bitmap.colorAt(xMM: 33, yMM: 56).r < 165)
    }

    @Test func textGradientsRespectGlyphCountersAndStrokeOnly() throws {
        let gradient = """
        <ofd:AxialShd StartPoint="0 0" EndPoint="31 0" Extend="3">
          <ofd:Segment><ofd:Color Value="255 0 0"/></ofd:Segment>
          <ofd:Segment><ofd:Color Value="0 0 255"/></ofd:Segment>
        </ofd:AxialShd>
        """
        let layer = """
        <ofd:TextObject Boundary="20 20 50 50" Size="40" Font="F" Fill="true" Stroke="false">
          <ofd:FillColor>\(gradient)</ofd:FillColor><ofd:TextCode X="0" Y="35">O</ofd:TextCode>
        </ofd:TextObject>
        <ofd:TextObject Boundary="100 20 50 50" Size="40" Font="F" Fill="false" Stroke="true" LineWidth="1">
          <ofd:StrokeColor>\(gradient)</ofd:StrokeColor><ofd:TextCode X="0" Y="35">O</ofd:TextCode>
        </ofd:TextObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "<ofd:DocumentRes>Res.xml</ofd:DocumentRes>")),
            ("Doc_0/Res.xml", "<Res><Fonts><Font ID=\"F\" FontName=\"Arial\"/></Fonts></Res>"),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("渐变") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        func ink(_ x: Double) -> Int {
            (0..<80).filter { i in
                let c = bitmap.colorAt(xMM: x + Double(i) / 10, yMM: 41)
                return c.r > 160 && c.b < 120 && c.g < 80
            }.count
        }
        for x in [20.0, 100.0] {
            #expect(ink(x) > 5)
            #expect(bitmap.hasBluePixel(xMM: x + 23, yMM: 39, wMM: 9, hMM: 4))
            #expect(bitmap.colorAt(xMM: x + 15, yMM: 41).g > 240)
        }
        #expect(ink(20) > ink(100))
    }

    @Test func ellipticalGradientRotatesAroundOffsetCenter() throws {
        func ellipse(_ x: Int, _ angle: Int) -> String {
            """
            <ofd:PathObject Boundary="\(x) 20 80 80" Fill="true" Stroke="false">
              <ofd:FillColor><ofd:RadialShd StartPoint="35 40" EndPoint="35 40" StartRadius="0" EndRadius="30" Eccentricity="0.8" Angle="\(angle)">
                <ofd:Segment><ofd:Color Value="255 0 0"/></ofd:Segment>
                <ofd:Segment><ofd:Color Value="0 0 255"/></ofd:Segment>
              </ofd:RadialShd></ofd:FillColor>
              <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
            </ofd:PathObject>
            """
        }
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: ellipse(20, 0) + ellipse(110, 90)))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("渐变") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        for x in [55.0, 145.0] {
            let center = bitmap.colorAt(xMM: x, yMM: 60)
            #expect(center.r > 190 && center.b < 90)
        }
        for (x, y) in [(79.0, 60.0), (145.0, 84.0)] {
            let major = bitmap.colorAt(xMM: x, yMM: y)
            #expect(major.b > 150 && major.r < 140)
        }
        for (x, y) in [(55.0, 84.0), (169.0, 60.0)] {
            let outside = bitmap.colorAt(xMM: x, yMM: y)
            #expect(outside.r > 240 && outside.g > 240 && outside.b > 240)
        }
    }

    @Test func axialRadialAndStrokeGradientsRenderWithExtendModes() throws {
        func axial(_ start: String, _ end: String, _ extra: String = "") -> String {
            "<ofd:AxialShd StartPoint=\"\(start)\" EndPoint=\"\(end)\" \(extra)><ofd:Segment Position=\"0\"><ofd:Color Value=\"255 0 0\"/></ofd:Segment><ofd:Segment Position=\"1\"><ofd:Color Value=\"0 0 255\"/></ofd:Segment></ofd:AxialShd>"
        }
        let radial = "<ofd:RadialShd StartPoint=\"30 30\" EndPoint=\"30 30\" StartRadius=\"0\" EndRadius=\"30\"><ofd:Segment Position=\"0\"><ofd:Color Value=\"255 0 0\"/></ofd:Segment><ofd:Segment Position=\"1\"><ofd:Color Value=\"0 0 255\"/></ofd:Segment></ofd:RadialShd>"
        let layer = """
        <ofd:PathObject Boundary="20 20 100 40" Fill="true" Stroke="false">
          <ofd:FillColor>\(axial("0 0", "100 0"))</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="20 80 100 30" Fill="true" Stroke="false">
          <ofd:FillColor>\(axial("0 0", "20 0", "Extend=\"2\""))</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="130 20 60 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(radial)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 60 0 L 60 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="20 130 100 40" Fill="false" Stroke="true" LineWidth="4">
          <ofd:StrokeColor>\(axial("0 0", "100 0"))</ofd:StrokeColor>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("渐变") }, "Direct 渐变不应告警：\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let left = bitmap.colorAt(xMM: 25, yMM: 40), mid = bitmap.colorAt(xMM: 70, yMM: 40), right = bitmap.colorAt(xMM: 115, yMM: 40)
        #expect(left.r > 180 && left.b < 120, "线性渐变起点应偏红：\(left)")
        #expect(right.b > 180 && right.r < 120, "线性渐变终点应偏蓝：\(right)")
        #expect(mid.r > 50 && mid.b > 50 && mid.r < 235 && mid.b < 235, "线性渐变中点应为过渡色：\(mid)")
        #expect(mid.r < left.r && mid.b > left.b, "渐变应沿轴向单调变化 left=\(left) mid=\(mid)")
        // Extend=2：渐变终点在局部 x=20mm，x=50mm 必须继续绘制结束蓝色。
        let extended = bitmap.colorAt(xMM: 70, yMM: 95)
        #expect(extended.b > 180 && extended.r < 120, "Extend=2 应在结束后延伸蓝色：\(extended)")
        // 径向：中心红，中间过渡，默认 Extend=0 半径外保持白底。
        let center = bitmap.colorAt(xMM: 160, yMM: 50), halo = bitmap.colorAt(xMM: 180, yMM: 50), beyond = bitmap.colorAt(xMM: 188, yMM: 25)
        #expect(center.r > 170 && center.b < 130, "径向中心应偏红：\(center)")
        #expect(halo.b > 65 && halo.r > 65 && halo.b > center.b, "半径中部应为过渡色：\(halo)")
        #expect(beyond.r > 240 && beyond.g > 240 && beyond.b > 240, "Extend=0 径向范围外应为白底：\(beyond)")
        // 渐变描边：矩形上边 y=130mm，4mm 宽；左段偏红、右段偏蓝。
        let strokeLeft = bitmap.colorAt(xMM: 40, yMM: 130), strokeRight = bitmap.colorAt(xMM: 100, yMM: 130)
        #expect(strokeLeft.r > 160 && strokeLeft.b < 140, "渐变描边左侧应偏红：\(strokeLeft)")
        #expect(strokeRight.b > 160 && strokeRight.r < 140, "渐变描边右侧应偏蓝：\(strokeRight)")
    }

    @Test func textClipKeepsCounterAndAppliesAreaTranslation() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 100 60" Fill="true" Stroke="false">
          <ofd:Clips><ofd:Clip><ofd:Area CTM="1 0 0 1 30 0">
            <ofd:Text Boundary="5 5 50 45" Size="40" Font="F">
              <ofd:TextCode X="0" Y="35">O</ofd:TextCode>
            </ofd:Text>
          </ofd:Area></ofd:Clip></ofd:Clips>
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "<ofd:DocumentRes>Res.xml</ofd:DocumentRes>")),
            ("Doc_0/Res.xml", "<Res><Fonts><Font ID=\"F\" FontName=\"Arial\"/></Fonts></Res>"),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("裁剪") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(bitmap.hasBluePixel(xMM: 55, yMM: 43, wMM: 8, hMM: 6))
        #expect(bitmap.hasBluePixel(xMM: 78, yMM: 43, wMM: 9, hMM: 6))
        #expect(!bitmap.hasBluePixel(xMM: 68, yMM: 43, wMM: 5, hMM: 6))
        #expect(!bitmap.hasBluePixel(xMM: 25, yMM: 43, wMM: 10, hMM: 6))
    }

    @Test func gradientFallbackPreservesStrokeAndParentAlpha() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 40 40" Fill="true" Stroke="true" LineWidth="4">
          <ofd:FillColor Alpha="128"><ofd:AxialShd/></ofd:FillColor>
          <ofd:StrokeColor><ofd:AxialShd><ofd:Segment><ofd:Color Value="0 0 255"/></ofd:Segment></ofd:AxialShd></ofd:StrokeColor>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="80 20 40 40" Fill="true" Stroke="false" Alpha="128">
          <ofd:FillColor Alpha="128"><ofd:AxialShd StartPoint="0 0" EndPoint="40 0">
            <ofd:Segment><ofd:Color Value="255 0 0"/></ofd:Segment>
            <ofd:Segment><ofd:Color Value="0 0 255"/></ofd:Segment>
          </ofd:AxialShd></ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(result.warnings.contains { $0.contains("至少需要两个色标") })
        #expect(result.warnings.contains { $0.contains("渐变缺少 StartPoint") })
        let edge = bitmap.colorAt(xMM: 40, yMM: 20)
        #expect(edge.b > 220 && edge.r < 40)
        #expect((110...145).contains(bitmap.colorAt(xMM: 40, yMM: 40).g))
        #expect((175...210).contains(bitmap.colorAt(xMM: 100, yMM: 40).g))
    }

    @Test func cgTransformDrawsMappedGlyphsAndFallsBackOnInvalidMapping() throws {
        let fontURL = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
        let fontData = try Data(contentsOf: fontURL)
        let descriptors = try #require(CTFontManagerCreateFontDescriptorsFromData(fontData as CFData) as? [CTFontDescriptor])
        let probeFont = CTFontCreateWithFontDescriptor(try #require(descriptors.first), 12, nil)
        func glyphIDs(_ string: String) -> [CGGlyph] {
            var utf16 = Array(string.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
            let mapped = utf16.withUnsafeMutableBufferPointer { chars in
                glyphs.withUnsafeMutableBufferPointer { output in
                    CTFontGetGlyphsForCharacters(probeFont, chars.baseAddress!, output.baseAddress!, chars.count)
                }
            }
            #expect(mapped)
            return glyphs
        }
        let gB = glyphIDs("B")[0], gC = glyphIDs("C")[0]
        #expect(gB != 0 && gC != 0 && gB != gC)

        func fixture(text: String, transform: String?, delta: String = "8") throws -> URL {
            let res = "<ofd:Res BaseLoc=\"Res\" xmlns:ofd=\"http://www.ofdspec.org/2016\"><ofd:Fonts><ofd:Font ID=\"F1\" FontName=\"Arial\"><ofd:FontFile>test.ttf</ofd:FontFile></ofd:Font></ofd:Fonts></ofd:Res>"
            let layer = """
            <ofd:TextObject Boundary="20 20 180 40" Size="12" Font="F1" Fill="true" Stroke="false">
              <ofd:FillColor Value="0 0 0"/>
              <ofd:TextCode X="0" Y="20" DeltaX="\(delta)">\(text)</ofd:TextCode>
              \(transform ?? "")
            </ofd:TextObject>
            """
            let entries: [(String, Data)] = [
                ("OFD.xml", Data(ofdHeader.utf8)),
                ("Doc_0/Document.xml", Data(documentXML(body: "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>").utf8)),
                ("Doc_0/Res.xml", Data(res.utf8)),
                ("Doc_0/Res/test.ttf", fontData),
                ("Doc_0/Pages/Page_0/Content.xml", Data(pageXML(layerXML: layer).utf8))
            ]
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("CGTransform-\(UUID().uuidString).ofd")
            try makeZipData(files: entries).write(to: url)
            return url
        }
        func render(_ url: URL) throws -> PageBitmap {
            let result = try convertOFD(url)
            return try renderBitmap(try #require(result.pdfDocument), page: 0)
        }
        func diff(_ a: PageBitmap, _ b: PageBitmap) -> Int {
            var total = 0
            for i in stride(from: 0, to: min(a.pixels.count, b.pixels.count), by: 4) {
                total += abs(Int(a.pixels[i]) - Int(b.pixels[i])) + abs(Int(a.pixels[i + 1]) - Int(b.pixels[i + 1])) + abs(Int(a.pixels[i + 2]) - Int(b.pixels[i + 2]))
            }
            return total
        }
        func ink(_ bitmap: PageBitmap) -> Int {
            var count = 0
            for i in stride(from: 0, to: bitmap.pixels.count, by: 4) where bitmap.pixels[i] < 120 && bitmap.pixels[i + 1] < 120 && bitmap.pixels[i + 2] < 120 { count += 1 }
            return count
        }
        let oneToOne = "<ofd:CGTransform CodePosition=\"0\" CodeCount=\"2\" GlyphCount=\"2\"><ofd:Glyphs>\(gB) \(gC)</ofd:Glyphs></ofd:CGTransform>"
        let multiToOne = "<ofd:CGTransform CodePosition=\"0\" CodeCount=\"2\" GlyphCount=\"1\"><ofd:Glyphs>\(gB)</ofd:Glyphs></ofd:CGTransform>"
        let invalid = "<ofd:CGTransform CodePosition=\"0\" CodeCount=\"2\" GlyphCount=\"2\"><ofd:Glyphs>\(gB) 99999</ofd:Glyphs></ofd:CGTransform>"
        let oneToMany = "<ofd:CGTransform CodePosition=\"0\" CodeCount=\"1\" GlyphCount=\"2\"><ofd:Glyphs>\(gB) \(gC)</ofd:Glyphs></ofd:CGTransform>"
        let urls: [URL] = [
            try fixture(text: "AB", transform: oneToOne),
            try fixture(text: "BC", transform: nil),
            try fixture(text: "AB", transform: nil),
            try fixture(text: "AB", transform: multiToOne),
            try fixture(text: "B", transform: nil),
            try fixture(text: "AB", transform: invalid),
            try fixture(text: "AB", transform: oneToOne, delta: ""),
            try fixture(text: "BC", transform: nil, delta: ""),
            try fixture(text: "AB", transform: oneToOne.replacingOccurrences(of: "CodePosition=\"0\"", with: "CodePosition=\"\(Int.max)\"")),
            try fixture(text: "AX", transform: oneToMany, delta: ""),
            try fixture(text: "BCX", transform: nil, delta: "")
        ]
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let mapped = try render(urls[0]), targetBC = try render(urls[1]), plainAB = try render(urls[2])
        let ligature = try render(urls[3]), singleB = try render(urls[4]), invalidFallback = try render(urls[5])
        let natural = try render(urls[6]), naturalTarget = try render(urls[7])
        #expect(diff(natural, naturalTarget) < 20_000)
        #expect(natural.hasDarkPixel(xMM: 30, yMM: 30, wMM: 6, hMM: 11))
        let overflow = try convertOFD(urls[8])
        #expect(overflow.warnings.contains { $0.contains("回退 Unicode") })
        #expect(ink(mapped) > 200 && ink(targetBC) > 200)
        let diffToTarget = diff(mapped, targetBC), diffToPlain = diff(mapped, plainAB)
        func stats(_ b: PageBitmap) -> String {
            var minX = b.width, maxX = -1, minY = b.height, maxY = -1, n = 0
            for y in 0..<b.height { for x in 0..<b.width { let i = (y * b.width + x) * 4; if b.pixels[i] < 120 && b.pixels[i + 1] < 120 && b.pixels[i + 2] < 120 { n += 1; minX = min(minX,x); maxX=max(maxX,x); minY=min(minY,y); maxY=max(maxY,y) } } }
            return "ink=\(n) bbox=\(minX)..\(maxX),\(minY)..\(maxY)"
        }
        #expect(diffToTarget * 5 < diffToPlain, "CGTransform 一对一变码应绘制 B/C 而不是 A/B：diffTarget=\(diffToTarget) diffPlain=\(diffToPlain) mapped=\(stats(mapped)) target=\(stats(targetBC)) plain=\(stats(plainAB))")
        #expect(diff(mapped, targetBC) < 20_000, "显式字形路径应与目标字形渲染基本一致：diff=\(diff(mapped, targetBC))")
        let mappedWarnings = try convertOFD(urls[0]).warnings
        #expect(!mappedWarnings.contains { $0.contains("CGTransform") }, "warnings=\(mappedWarnings)")

        // 多对一：两字符映射一个字形，在首字符处绘制一次，不绘制第二字符。
        let ligatureToSingle = diff(ligature, singleB), ligatureToPlain = diff(ligature, plainAB)
        #expect(ligatureToSingle * 5 < ligatureToPlain, "多对一连字应只绘制首字形：toSingle=\(ligatureToSingle) toPlain=\(ligatureToPlain)")
        let ligatureWarnings = try convertOFD(urls[3]).warnings
        #expect(!ligatureWarnings.contains { $0.contains("CGTransform") }, "warnings=\(ligatureWarnings)")

        // 越界 Glyph ID：必须告警并回退 Unicode 渲染为普通 A/B，不能画出错误字形。
        let invalidResult = try convertOFD(urls[5])
        #expect(invalidResult.warnings.contains { $0.contains("CGTransform") && $0.contains("回退 Unicode") })
        #expect(diff(invalidFallback, plainAB) < 20_000, "非法映射回退后应与普通 A/B 渲染一致：diff=\(diff(invalidFallback, plainAB))")

        // 一对多：单个码位依次绘制 B/C，后续 X 应排在整簇之后，与自然排版的 BCX 一致。
        let expanded = try render(urls[9]), expandedTarget = try render(urls[10])
        let expandedDiff = diff(expanded, expandedTarget)
        #expect(ink(expanded) > 200 && expandedDiff < 20_000, "一对多映射应绘制完整 B/C 并正确推进：diff=\(expandedDiff) expanded=\(stats(expanded)) target=\(stats(expandedTarget))")
        let expandedWarnings = try convertOFD(urls[9]).warnings
        #expect(!expandedWarnings.contains { $0.contains("CGTransform") }, "warnings=\(expandedWarnings)")
    }

    @Test func patternFillTilesStepsAppliesCTMAndRespectsGaps() throws {
        let pattern = """
        <ofd:Pattern Width="10" Height="10" XStep="20" YStep="20" CTM="1 0 0 1 5 0">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 10 10" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 70 40" Fill="true" Stroke="false">
          <ofd:FillColor>\(pattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 70 0 L 70 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("图案填充") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        for (x, y) in [(30.0, 25.0), (50.0, 25.0), (30.0, 45.0), (70.0, 45.0)] {
            let color = bitmap.colorAt(xMM: x, yMM: y)
            #expect(color.r > 220 && color.g < 40 && color.b < 40, "应命中红色单元：(\(x),\(y)) -> \(color)")
        }
        for (x, y) in [(40.0, 25.0), (30.0, 35.0), (40.0, 45.0)] {
            let color = bitmap.colorAt(xMM: x, yMM: y)
            #expect(color.r > 240 && color.g > 240 && color.b > 240, "单元间隙应保持透明：\(color)")
        }
    }

    @Test func patternReflectRowAndColumnMirrorsWithinCells() throws {
        let pattern = """
        <ofd:Pattern Width="20" Height="20" ReflectMethod="RowAndColumn">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 6 6" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 6 0 L 6 6 L 0 6 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 80 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(pattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("图案填充") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        for (x, y) in [(23.0, 23.0), (57.0, 23.0), (23.0, 57.0), (57.0, 57.0)] {
            let color = bitmap.colorAt(xMM: x, yMM: y)
            #expect(color.r > 220 && color.g < 40 && color.b < 40, "翻转后红色块位置错误：(\(x),\(y)) -> \(color)")
        }
        for (x, y) in [(37.0, 37.0), (43.0, 23.0), (23.0, 43.0), (43.0, 43.0)] {
            let color = bitmap.colorAt(xMM: x, yMM: y)
            #expect(color.g > 240 && color.b > 240, "非红色角应保持白底：\(color)")
        }
    }

    @Test func patternRelativeToPageAnchorsLatticeAtPageOrigin() throws {
        let pattern = """
        <ofd:Pattern Width="10" Height="10" XStep="20" YStep="20" RelativeTo="Page">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 10 10" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let layer = """
        <ofd:PathObject Boundary="50 80 60 30" Fill="true" Stroke="false">
          <ofd:FillColor>\(pattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 60 0 L 60 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let bitmap = try renderBitmap(try #require(try convertOFD(url).pdfDocument), page: 0)
        for (x, y) in [(65.0, 85.0), (105.0, 85.0), (65.0, 105.0)] {
            let color = bitmap.colorAt(xMM: x, yMM: y)
            #expect(color.r > 220 && color.g < 40 && color.b < 40, "Page 相对定位应落在页面栅格上：(\(x),\(y)) -> \(color)")
        }
        for (x, y) in [(55.0, 85.0), (65.0, 95.0), (85.0, 95.0)] {
            let color = bitmap.colorAt(xMM: x, yMM: y)
            #expect(color.g > 240 && color.b > 240, "页面栅格间隙应保持白底：\(color)")
        }
    }

    @Test func gouraudMeshInterpolatesTrianglesAndBackColor() throws {
        func triangle(extend: Int, back: String = "") -> String {
            """
            <ofd:GouraudShd Extend="\(extend)">
              <ofd:Point X="0" Y="0"><ofd:Color Value="255 0 0"/></ofd:Point>
              <ofd:Point X="80" Y="0"><ofd:Color Value="0 255 0"/></ofd:Point>
              <ofd:Point X="0" Y="80"><ofd:Color Value="0 0 255"/></ofd:Point>
              \(back)
            </ofd:GouraudShd>
            """
        }
        let layer = """
        <ofd:PathObject Boundary="20 20 80 80" Fill="true" Stroke="false">
          <ofd:FillColor>\(triangle(extend: 0))</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="120 20 80 80" Fill="true" Stroke="false">
          <ofd:FillColor>\(triangle(extend: 1, back: "<ofd:BackColor Value=\"255 255 0\"/>"))</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("网格渐变") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let red = bitmap.colorAt(xMM: 20.5, yMM: 20.5)
        #expect(red.r > 210 && red.g < 60 && red.b < 60, "红顶点附近应为红色：\(red)")
        let green = bitmap.colorAt(xMM: 94, yMM: 21)
        #expect(green.g > 210 && green.r < 60 && green.b < 60, "绿顶点附近应为绿色：\(green)")
        let blue = bitmap.colorAt(xMM: 21, yMM: 94)
        #expect(blue.b > 210 && blue.r < 60 && blue.g < 60, "蓝顶点附近应为蓝色：\(blue)")
        let center = bitmap.colorAt(xMM: 46.7, yMM: 46.7)
        #expect(center.r > 55 && center.r < 120 && center.g > 55 && center.g < 120 && center.b > 55 && center.b < 120,
                "三角形重心应为三色线性混合：\(center)")
        let outside = bitmap.colorAt(xMM: 90, yMM: 90)
        #expect(outside.r > 240 && outside.g > 240 && outside.b > 240, "Extend=0 范围外应透明：\(outside)")
        let backed = bitmap.colorAt(xMM: 190, yMM: 90)
        #expect(backed.r > 220 && backed.g > 220 && backed.b < 50, "Extend=1 范围外应使用 BackColor：\(backed)")
        let insideBacked = bitmap.colorAt(xMM: 124, yMM: 24)
        #expect(insideBacked.r > 210 && insideBacked.g < 60 && insideBacked.b < 60, "BackColor 不应覆盖三角形内部：\(insideBacked)")
    }

    @Test func gouraudEdgeFlagsBuildDiamondAndParallelogramTriangles() throws {
        let diamond = """
        <ofd:GouraudShd>
          <ofd:Point X="40" Y="0"><ofd:Color Value="255 0 0"/></ofd:Point>
          <ofd:Point X="0" Y="30"><ofd:Color Value="0 255 0"/></ofd:Point>
          <ofd:Point X="80" Y="30"><ofd:Color Value="0 0 255"/></ofd:Point>
          <ofd:Point X="40" Y="60" EdgeFlag="1"><ofd:Color Value="255 255 0"/></ofd:Point>
        </ofd:GouraudShd>
        """
        let parallelogram = """
        <ofd:GouraudShd>
          <ofd:Point X="0" Y="0"><ofd:Color Value="255 0 0"/></ofd:Point>
          <ofd:Point X="0" Y="40"><ofd:Color Value="0 255 0"/></ofd:Point>
          <ofd:Point X="40" Y="40"><ofd:Color Value="0 0 255"/></ofd:Point>
          <ofd:Point X="40" Y="0" EdgeFlag="2"><ofd:Color Value="255 255 0"/></ofd:Point>
        </ofd:GouraudShd>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 80 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(diamond)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="120 20 40 40" Fill="true" Stroke="false">
          <ofd:FillColor>\(parallelogram)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("网格渐变") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let top = bitmap.colorAt(xMM: 60, yMM: 24)
        #expect(top.r > 190 && top.g < 90 && top.b < 90, "菱形顶顶点应为红色：\(top)")
        let bottom = bitmap.colorAt(xMM: 60, yMM: 76)
        #expect(bottom.r > 190 && bottom.g > 190 && bottom.b < 90, "EdgeFlag=1 应生成含底顶点的第二个三角形：\(bottom)")
        let tr = bitmap.colorAt(xMM: 156, yMM: 24)
        #expect(tr.r > 190 && tr.g > 190 && tr.b < 90, "EdgeFlag=2 应生成右上顶点所在的第二个三角形：\(tr)")
        let bl = bitmap.colorAt(xMM: 124, yMM: 56)
        #expect(bl.g > 190 && bl.r < 90 && bl.b < 90, "平行四边形左下顶点应为绿色：\(bl)")
    }

    @Test func latticeMeshInterpolatesCellsAndUsesDiagonalTriangulation() throws {
        let mesh = """
        <ofd:LaGouraudShd VerticesPerRow="3" Extend="0">
          <ofd:Point X="0" Y="0"><ofd:Color Value="255 0 0"/></ofd:Point>
          <ofd:Point X="40" Y="0"><ofd:Color Value="0 255 0"/></ofd:Point>
          <ofd:Point X="80" Y="0"><ofd:Color Value="255 255 0"/></ofd:Point>
          <ofd:Point X="0" Y="60"><ofd:Color Value="0 0 255"/></ofd:Point>
          <ofd:Point X="40" Y="60"><ofd:Color Value="0 255 255"/></ofd:Point>
          <ofd:Point X="80" Y="60"><ofd:Color Value="255 0 255"/></ofd:Point>
        </ofd:LaGouraudShd>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 80 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(mesh)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("网格渐变") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        func average(x: Double, y: Double, w: Double, h: Double) -> (r: Double, g: Double, b: Double) {
            let s = 72.0 / 25.4
            let x0 = Int(x * s), x1 = Int((x + w) * s), y0 = Int(y * s), y1 = Int((y + h) * s)
            var r = 0.0, g = 0.0, b = 0.0, n = 0.0
            for py in y0..<y1 {
                for px in x0..<x1 {
                    let i = (py * bitmap.width + px) * 4
                    r += Double(bitmap.pixels[i]); g += Double(bitmap.pixels[i + 1]); b += Double(bitmap.pixels[i + 2]); n += 1
                }
            }
            return (r / n, g / n, b / n)
        }
        let topLeft = bitmap.colorAt(xMM: 20.5, yMM: 20.5)
        #expect(topLeft.r > 200 && topLeft.g < 60 && topLeft.b < 60, "格构左上角应为红色：\(topLeft)")
        let topRight = bitmap.colorAt(xMM: 99.5, yMM: 20.5)
        #expect(topRight.r > 200 && topRight.g > 200 && topRight.b < 60, "格构右上角应为黄色：\(topRight)")
        let bottomLeft = bitmap.colorAt(xMM: 20.5, yMM: 79.5)
        #expect(bottomLeft.b > 200 && bottomLeft.r < 60 && bottomLeft.g < 60, "格构左下角应为蓝色：\(bottomLeft)")
        let bottomRight = bitmap.colorAt(xMM: 98, yMM: 78)
        #expect(bottomRight.r > 200 && bottomRight.b > 200 && bottomRight.g < 110
                && bottomRight.r - bottomRight.g > 130 && bottomRight.b - bottomRight.g > 130,
                "格构右下角应为品红：\(bottomRight)")
        let leftCenter = average(x: 39, y: 49, w: 2, h: 2)
        #expect(leftCenter.r < 100 && leftCenter.g > 80 && leftCenter.g < 180 && leftCenter.b > 80 && leftCenter.b < 180,
                "左网格中心沿左下—右上对角线应为蓝绿混合：\(leftCenter)")
        let rightCenter = average(x: 79, y: 49, w: 2, h: 2)
        #expect(rightCenter.g > 220 && abs(rightCenter.r - rightCenter.b) < 45
                && rightCenter.r > 85 && rightCenter.r < 170, "右网格中心应为青/黄中间色（约 127,255,127）：\(rightCenter)")
    }

    @Test func patternAndMeshHonorAlphaAndReportMalformedInputs() throws {
        let redTile = """
        <ofd:Pattern Width="10" Height="10">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 10 10" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let mesh = """
        <ofd:GouraudShd>
          <ofd:Point X="0" Y="0"><ofd:Color Value="255 0 0" Alpha="128"/></ofd:Point>
          <ofd:Point X="60" Y="0"><ofd:Color Value="255 0 0" Alpha="128"/></ofd:Point>
          <ofd:Point X="0" Y="60"><ofd:Color Value="255 0 0" Alpha="128"/></ofd:Point>
        </ofd:GouraudShd>
        """
        let invalidPattern = """
        <ofd:Pattern Width="0" Height="10">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 10 10" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let invalidMesh = """
        <ofd:GouraudShd>
          <ofd:Point X="0" Y="0"><ofd:Color Value="0 255 0"/></ofd:Point>
          <ofd:Point X="60" Y="0"><ofd:Color Value="0 255 0"/></ofd:Point>
        </ofd:GouraudShd>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 40 40" Fill="true" Stroke="false">
          <ofd:FillColor Alpha="128">\(redTile)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="80 20 60 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(mesh)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 60 0 L 60 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="20 100 40 40" Fill="true" Stroke="false">
          <ofd:FillColor>\(invalidPattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="80 100 60 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(invalidMesh)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 60 0 L 60 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", documentXML(body: "")),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("图案填充") })
        #expect(result.warnings.contains { $0.contains("网格渐变") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let patternPixel = bitmap.colorAt(xMM: 25, yMM: 25)
        #expect(patternPixel.r > 240 && patternPixel.g > 105 && patternPixel.g < 150
                && patternPixel.b > 105 && patternPixel.b < 150, "半透明图案应与白底合成粉色：\(patternPixel)")
        let meshPixel = bitmap.colorAt(xMM: 85, yMM: 25)
        #expect(meshPixel.r > 240 && meshPixel.g > 105 && meshPixel.g < 150
                && meshPixel.b > 105 && meshPixel.b < 150, "半透明网格顶点应与白底合成粉色：\(meshPixel)")
        let skippedPattern = bitmap.colorAt(xMM: 25, yMM: 105)
        #expect(skippedPattern.r > 240 && skippedPattern.g > 240 && skippedPattern.b > 240,
                "无效图案应跳过填充而不是绘制黑块：\(skippedPattern)")
        let fallbackMesh = bitmap.colorAt(xMM: 85, yMM: 105)
        #expect(fallbackMesh.g > 200 && fallbackMesh.r < 60 && fallbackMesh.b < 60,
                "控制点不足的网格应告警并回退首控制点绿色：\(fallbackMesh)")
    }

    private func writeComplexPaintOFD(layer: String, resources: String = "") throws -> URL {
        let body = resources.isEmpty ? "" : "\n        <ofd:DocumentRes>Res.xml</ofd:DocumentRes>"
        var files = [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: body)),
            ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer))
        ]
        if !resources.isEmpty { files.append(("Doc_0/Res.xml", resources)) }
        return try writeTempZip(makeZip(files: files))
    }

    private func isRed(_ color: (r: Int, g: Int, b: Int)) -> Bool {
        color.r > 210 && color.g < 60 && color.b < 60
    }

    private func isBlue(_ color: (r: Int, g: Int, b: Int)) -> Bool {
        color.b > 210 && color.r < 60 && color.g < 60
    }

    private func isWhite(_ color: (r: Int, g: Int, b: Int)) -> Bool {
        color.r > 240 && color.g > 240 && color.b > 240
    }

    @Test func patternNestingRendersInnerPatternInsideCellContent() throws {
        let inner = """
        <ofd:Pattern Width="10" Height="10">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 6 6" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 6 0 L 6 6 L 0 6 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let outer = """
        <ofd:Pattern Width="20" Height="20">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 20 20" Fill="true" Stroke="false">
              <ofd:FillColor>\(inner)</ofd:FillColor>
              <ofd:AbbreviatedData>M 0 0 L 20 0 L 20 20 L 0 20 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 80 40" Fill="true" Stroke="false">
          <ofd:FillColor>\(outer)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty, "合法嵌套图案不应产生降级告警：\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        for (x, y) in [(23.0, 23.0), (33.0, 23.0), (23.0, 33.0), (43.0, 23.0), (33.0, 33.0)] {
            #expect(isRed(bitmap.colorAt(xMM: x, yMM: y)), "嵌套内层红块应出现于 (\(x),\(y))")
        }
        for (x, y) in [(28.0, 28.0), (38.0, 28.0), (28.0, 38.0), (28.0, 23.0)] {
            #expect(isWhite(bitmap.colorAt(xMM: x, yMM: y)), "嵌套内层间隙应保持白底：(\(x),\(y))")
        }
    }

    @Test func patternNestingDepthLimitsWarnAndDegrade() throws {
        func nestedFill(_ depth: Int) -> String {
            guard depth > 0 else { return #"<ofd:FillColor Value="255 0 0"/>"# }
            return """
            <ofd:FillColor><ofd:Pattern Width="10" Height="10">
              <ofd:CellContent>
                <ofd:PathObject Boundary="0 0 10 10" Fill="true" Stroke="false">
                  \(nestedFill(depth - 1))
                  <ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData>
                </ofd:PathObject>
              </ofd:CellContent>
            </ofd:Pattern></ofd:FillColor>
            """
        }
        let layer = """
        <ofd:PathObject Boundary="20 20 40 40" Fill="true" Stroke="false">
          \(nestedFill(18))
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("图案填充嵌套超过安全深度，已跳过更深层内容") },
                "解析深度上限应产生告警：\(result.warnings)")
        #expect(result.warnings.contains { $0.contains("图案填充嵌套超过安全深度 8") },
                "渲染深度上限应产生告警：\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        for (x, y) in [(25.0, 25.0), (40.0, 40.0), (55.0, 55.0)] {
            #expect(isWhite(bitmap.colorAt(xMM: x, yMM: y)), "超深嵌套应降级跳过而非误绘：(\(x),\(y))")
        }
    }

    private func asymmetricMirrorLayer(_ mode: String) -> String {
        let pattern = """
        <ofd:Pattern Width="20" Height="20" XStep="20" YStep="20" ReflectMethod="\(mode)">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 6 6" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 6 0 L 6 6 L 0 6 C</ofd:AbbreviatedData>
            </ofd:PathObject>
            <ofd:PathObject Boundary="14 0 6 6" Fill="true" Stroke="false">
              <ofd:FillColor Value="0 0 255"/>
              <ofd:AbbreviatedData>M 0 0 L 6 0 L 6 6 L 0 6 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        return """
        <ofd:PathObject Boundary="20 20 80 60" Fill="true" Stroke="false">
          <ofd:FillColor>\(pattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 60 L 0 60 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
    }

    @Test func patternRowMirrorFlipsVerticalAxisOnly() throws {
        let url = try writeComplexPaintOFD(layer: asymmetricMirrorLayer("Row"))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("图案填充") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        // 第 0 行正常：左上红、右上蓝。
        #expect(isRed(bitmap.colorAt(xMM: 23, yMM: 23)))
        #expect(isBlue(bitmap.colorAt(xMM: 37, yMM: 23)))
        // 第 1 行仅沿 Y 翻转：红/蓝移到单元底部，X 轴保持不变。
        #expect(isWhite(bitmap.colorAt(xMM: 23, yMM: 43)))
        #expect(isWhite(bitmap.colorAt(xMM: 37, yMM: 43)))
        #expect(isRed(bitmap.colorAt(xMM: 23, yMM: 57)))
        #expect(isBlue(bitmap.colorAt(xMM: 37, yMM: 57)))
        #expect(isRed(bitmap.colorAt(xMM: 43, yMM: 57)))
        #expect(isBlue(bitmap.colorAt(xMM: 57, yMM: 57)))
    }

    @Test func patternColumnMirrorFlipsHorizontalAxisOnly() throws {
        let url = try writeComplexPaintOFD(layer: asymmetricMirrorLayer("Column"))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("图案填充") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        // 第 0 列正常：左上红、右上蓝。
        #expect(isRed(bitmap.colorAt(xMM: 23, yMM: 23)))
        #expect(isBlue(bitmap.colorAt(xMM: 37, yMM: 23)))
        // 第 1 列仅沿 X 翻转：红/蓝互换左右，Y 轴保持不变。
        #expect(isRed(bitmap.colorAt(xMM: 57, yMM: 23)))
        #expect(isBlue(bitmap.colorAt(xMM: 43, yMM: 23)))
        #expect(isRed(bitmap.colorAt(xMM: 23, yMM: 43)))
        #expect(isBlue(bitmap.colorAt(xMM: 37, yMM: 43)))
        #expect(isRed(bitmap.colorAt(xMM: 57, yMM: 43)))
        #expect(isBlue(bitmap.colorAt(xMM: 43, yMM: 43)))
    }

    @Test func patternMalformedCTMLengthIsReported() throws {
        let pattern = """
        <ofd:Pattern Width="10" Height="10" CTM="1 0 0 1 5">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 10 10" Fill="true" Stroke="false">
              <ofd:FillColor Value="255 0 0"/>
              <ofd:AbbreviatedData>M 0 0 L 10 0 L 10 10 L 0 10 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 40 40" Fill="true" Stroke="false">
          <ofd:FillColor>\(pattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("CTM 需为 6 个有限数值") })
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 23, yMM: 23)), "非法 CTM 应按单位矩阵平铺")
        #expect(isRed(bitmap.colorAt(xMM: 33, yMM: 23)))
    }

    private func gouraudTriangleMesh() -> String {
        """
        <ofd:GouraudShd>
          <ofd:Point X="0" Y="0"><ofd:Color Value="255 0 0"/></ofd:Point>
          <ofd:Point X="80" Y="0"><ofd:Color Value="0 255 0"/></ofd:Point>
          <ofd:Point X="0" Y="80"><ofd:Color Value="0 0 255"/></ofd:Point>
        </ofd:GouraudShd>
        """
    }

    private func assertShiftedGouraudTriangle(_ bitmap: PageBitmap) {
        #expect(isRed(bitmap.colorAt(xMM: 53, yMM: 23)), "红顶点应随变换平移")
        #expect(bitmap.colorAt(xMM: 125, yMM: 23).g > 210 && bitmap.colorAt(xMM: 125, yMM: 23).r < 60,
                "绿顶点应随变换平移")
        #expect(isBlue(bitmap.colorAt(xMM: 53, yMM: 95)), "蓝顶点应随变换平移")
        let center = bitmap.colorAt(xMM: 76.7, yMM: 46.7)
        #expect(center.r > 55 && center.r < 120 && center.g > 55 && center.g < 120 && center.b > 55 && center.b < 120,
                "重心应保持三色线性混合：\(center)")
        #expect(isWhite(bitmap.colorAt(xMM: 21, yMM: 21)), "变换前原点不应残留颜色")
    }

    @Test func gouraudMeshHonorsObjectCTM() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 80 80" CTM="1 0 0 1 30 0" Fill="true" Stroke="false">
          <ofd:FillColor>\(gouraudTriangleMesh())</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("网格渐变") })
        assertShiftedGouraudTriangle(try renderBitmap(try #require(result.pdfDocument), page: 0))
    }

    @Test func gouraudMeshAlignsInsideCompositeObject() throws {
        let resources = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CompositeGraphicUnits>
            <ofd:CompositeGraphicUnit ID="meshUnit"><ofd:Content><ofd:Layer Type="Body">
              <ofd:PathObject Boundary="0 0 80 80" Fill="true" Stroke="false">
                <ofd:FillColor>\(gouraudTriangleMesh())</ofd:FillColor>
                <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
              </ofd:PathObject>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
          </ofd:CompositeGraphicUnits>
        </ofd:Res>
        """
        let layer = #"<ofd:CompositeObject Boundary="20 20 80 80" CTM="1 0 0 1 30 0" ResourceID="meshUnit"/>"#
        let url = try writeComplexPaintOFD(layer: layer, resources: resources)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("网格渐变") })
        assertShiftedGouraudTriangle(try renderBitmap(try #require(result.pdfDocument), page: 0))
    }

    @Test func gouraudMeshAlignsInsidePatternCellContentWithObjectCTM() throws {
        let pattern = """
        <ofd:Pattern Width="80" Height="80">
          <ofd:CellContent>
            <ofd:PathObject Boundary="0 0 80 80" Fill="true" Stroke="false">
              <ofd:FillColor>\(gouraudTriangleMesh())</ofd:FillColor>
              <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
            </ofd:PathObject>
          </ofd:CellContent>
        </ofd:Pattern>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 80 80" CTM="1 0 0 1 30 0" Fill="true" Stroke="false">
          <ofd:FillColor>\(pattern)</ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 80 0 L 80 80 L 0 80 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("网格渐变") })
        #expect(!result.warnings.contains { $0.contains("图案填充") })
        assertShiftedGouraudTriangle(try renderBitmap(try #require(result.pdfDocument), page: 0))
    }

    @Test func foregroundLayersDrawAfterForegroundTemplates() throws {
        let bluePath = """
        <ofd:PathObject Boundary="30 30 40 20" Stroke="false" Fill="true">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>S 0 0 L 40 0 L 40 20 L 0 20 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let redPath = """
        <ofd:PathObject Boundary="40 35 20 10" Stroke="false" Fill="true">
          <ofd:FillColor Value="255 0 0"/>
          <ofd:AbbreviatedData>S 0 0 L 20 0 L 20 10 L 0 10 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let files: [(path: String, text: String)] = [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: """
            \n        <ofd:TemplatePage ID="tplFg" BaseLoc="Templates/fg.xml" ZOrder="Foreground"/>
            """)),
            ("Doc_0/Pages/Page_0/Content.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
              <ofd:Template TemplateID="tplFg"/>
              <ofd:Content><ofd:Layer Type="Foreground">\(redPath)</ofd:Layer></ofd:Content>
            </ofd:Page>
            """),
            ("Doc_0/Templates/fg.xml", pageXML(layerXML: bluePath)),
        ]
        let url = try writeTempZip(makeZip(files: files))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 50, yMM: 40)), "前景层应绘制在前景模板之上")
        #expect(isBlue(bitmap.colorAt(xMM: 65, yMM: 40)))
    }

    @Test func pageAreaInheritsFromFirstReferencedTemplate() throws {
        func templateArea(_ box: String) -> String {
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
              <ofd:Area><ofd:PhysicalBox>\(box)</ofd:PhysicalBox></ofd:Area>
              <ofd:Content><ofd:Layer Type="Body"/></ofd:Content>
            </ofd:Page>
            """
        }
        let files: [(path: String, text: String)] = [
            ("OFD.xml", ofdHeader),
            ("Doc_0/Document.xml", documentXML(body: """
            \n        <ofd:TemplatePage ID="tplA" BaseLoc="Templates/a.xml"/>
            \n        <ofd:TemplatePage ID="tplB" BaseLoc="Templates/b.xml"/>
            """)),
            ("Doc_0/Pages/Page_0/Content.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
              <ofd:Template TemplateID="tplA"/>
              <ofd:Template TemplateID="tplB"/>
              <ofd:Content><ofd:Layer Type="Body"/></ofd:Content>
            </ofd:Page>
            """),
            ("Doc_0/Templates/a.xml", templateArea("0 0 100 200")),
            ("Doc_0/Templates/b.xml", templateArea("0 0 120 180")),
        ]
        let url = try writeTempZip(makeZip(files: files))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty, "warnings=\(result.warnings)")
        #expect(abs(result.pageSizes[0].width - 100 * mmToPt) < 0.5, "sizes=\(result.pageSizes)")
        #expect(abs(result.pageSizes[0].height - 200 * mmToPt) < 0.5)
    }

    @Test func defaultCSChildElementAppliesToUnqualifiedColors() throws {
        let res = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:ColorSpaces><ofd:ColorSpace ID="CSGray" Type="GRAY" BitsPerComponent="8"/></ofd:ColorSpaces>
        </ofd:Res>
        """
        let layer = """
        <ofd:PathObject Boundary="20 20 40 30" Fill="true" Stroke="false">
          <ofd:FillColor Value="128"/>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let doc = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Document xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CommonData>
            <ofd:MaxUnitID>1000</ofd:MaxUnitID>
            <ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea>
            <ofd:DocumentRes>Res.xml</ofd:DocumentRes>
            <ofd:DefaultCS>CSGray</ofd:DefaultCS>
          </ofd:CommonData>
          <ofd:Pages><ofd:Page ID="1" BaseLoc="Pages/Page_0/Content.xml"/></ofd:Pages>
        </ofd:Document>
        """
        let url = try writeTempZip(makeZip(files: [
            ("OFD.xml", ofdHeader), ("Doc_0/Document.xml", doc),
            ("Doc_0/Res.xml", res), ("Doc_0/Pages/Page_0/Content.xml", pageXML(layerXML: layer)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("颜色空间") }, "warnings=\(result.warnings)")
        let gray = try renderBitmap(try #require(result.pdfDocument), page: 0).colorAt(xMM: 40, yMM: 35)
        #expect(abs(gray.r - gray.g) <= 4 && abs(gray.g - gray.b) <= 4, "DefaultCS gray=\(gray)")
        #expect(gray.r >= 132 && gray.r <= 160)
    }

    @Test func paletteIndexedColorResolvesCVEntries() throws {
        let res = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:ColorSpaces>
            <ofd:ColorSpace ID="CSIdx" Type="RGB" BitsPerComponent="8">
              <ofd:Palette><ofd:CV>0 0 255</ofd:CV><ofd:CV>255 0 0</ofd:CV></ofd:Palette>
            </ofd:ColorSpace>
          </ofd:ColorSpaces>
        </ofd:Res>
        """
        func rect(_ x: Int, _ index: Int) -> String {
            """
            <ofd:PathObject Boundary="\(x) 20 40 30" Fill="true" Stroke="false">
              <ofd:FillColor Index="\(index)" ColorSpace="CSIdx"/>
              <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 30 L 0 30 C</ofd:AbbreviatedData>
            </ofd:PathObject>
            """
        }
        let url = try writeComplexPaintOFD(layer: rect(20, 0) + rect(80, 1) + rect(140, 9), resources: res)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("颜色索引 9") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isBlue(bitmap.colorAt(xMM: 40, yMM: 35)))
        #expect(isRed(bitmap.colorAt(xMM: 100, yMM: 35)))
        let invalid = bitmap.colorAt(xMM: 160, yMM: 35)
        #expect(invalid.r < 30 && invalid.g < 30 && invalid.b < 30, "invalid=\(invalid)")
    }

    @Test func compositeObjectClipsApplyInParentSpace() throws {
        let res = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CompositeGraphicUnits>
            <ofd:CompositeGraphicUnit ID="unit1"><ofd:Content><ofd:Layer Type="Body">
              <ofd:PathObject Boundary="0 0 40 40" Fill="true" Stroke="false">
                <ofd:FillColor Value="255 0 0"/>
                <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
              </ofd:PathObject>
            </ofd:Layer></ofd:Content></ofd:CompositeGraphicUnit>
          </ofd:CompositeGraphicUnits>
        </ofd:Res>
        """
        let layer = """
        <ofd:CompositeObject Boundary="20 20 40 40" ResourceID="unit1">
          <ofd:Clips><ofd:Clip><ofd:Area>
            <ofd:Path Boundary="0 0 20 40"><ofd:AbbreviatedData>M 0 0 L 20 0 L 20 40 L 0 40 C</ofd:AbbreviatedData></ofd:Path>
          </ofd:Area></ofd:Clip></ofd:Clips>
        </ofd:CompositeObject>
        """
        let url = try writeComplexPaintOFD(layer: layer, resources: res)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("Clips") || $0.contains("裁剪") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 30, yMM: 40)))
        #expect(isWhite(bitmap.colorAt(xMM: 50, yMM: 40)), "复合对象裁剪区外不应绘制")
    }

    @Test func invisibleGraphicUnitsAreNotRendered() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 40 40" Visible="false" Fill="true" Stroke="false">
          <ofd:FillColor Value="255 0 0"/>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="30 30 20 20" Visible="0" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 255 0"/>
          <ofd:AbbreviatedData>M 0 0 L 20 0 L 20 20 L 0 20 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="80 20 40 40" Visible="true" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isWhite(bitmap.colorAt(xMM: 25, yMM: 25)), "Visible=false 对象不应绘制")
        #expect(isWhite(bitmap.colorAt(xMM: 40, yMM: 40)), "Visible=0 对象不应绘制")
        #expect(isBlue(bitmap.colorAt(xMM: 100, yMM: 40)))
    }

    @Test func gradientSegmentPositionOutOfRangeUsesUniformDistribution() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 100 40" Fill="true" Stroke="false">
          <ofd:FillColor><ofd:AxialShd StartPoint="0 0" EndPoint="100 0">
            <ofd:Segment Position="2"><ofd:Color Value="255 0 0"/></ofd:Segment>
            <ofd:Segment Position="0.5"><ofd:Color Value="0 255 0"/></ofd:Segment>
            <ofd:Segment Position="-1"><ofd:Color Value="0 0 255"/></ofd:Segment>
          </ofd:AxialShd></ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("渐变") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 25, yMM: 40)), "Position=2 应按缺省均匀分布，首色标为红：\(bitmap.colorAt(xMM: 25, yMM: 40))")
        #expect(bitmap.colorAt(xMM: 70, yMM: 40).g > 180, "中点应为绿色")
        let edge = bitmap.colorAt(xMM: 118, yMM: 40)
        #expect(edge.b > 200 && edge.r < 30 && edge.b > edge.g * 2, "Position=-1 应按缺省均匀分布，接近末端应明显偏蓝：\(edge)")
    }

    @Test func repeatGradientWithoutMapUnitHasNoDegradationWarning() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 100 40" Fill="true" Stroke="false">
          <ofd:FillColor><ofd:AxialShd StartPoint="0 0" EndPoint="100 0" MapType="Repeat">
            <ofd:Segment><ofd:Color Value="255 0 0"/></ofd:Segment>
            <ofd:Segment><ofd:Color Value="0 0 255"/></ofd:Segment>
          </ofd:AxialShd></ofd:FillColor>
          <ofd:AbbreviatedData>M 0 0 L 100 0 L 100 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(!result.warnings.contains { $0.contains("渐变") || $0.contains("MapUnit") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 25, yMM: 40)))
        #expect(isBlue(bitmap.colorAt(xMM: 115, yMM: 40)))
    }

    @Test func unsupportedReadDirectionAndPathCommandAreReported() throws {
        let layer = """
        <ofd:TextObject Boundary="20 20 80 12" Size="5" ReadDirection="90" Font="Helvetica">
          <ofd:TextCode X="0" Y="10" DeltaX="5.5" DeltaY="0">ABC</ofd:TextCode>
        </ofd:TextObject>
        <ofd:PathObject Boundary="20 40 40 40" Fill="true" Stroke="false">
          <ofd:FillColor Value="255 0 0"/>
          <ofd:AbbreviatedData>M 0 0 X 5 5 L 40 0 L 40 40 L 0 40 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="80 40 40 40" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 0 255"/>
          <ofd:AbbreviatedData>INVALID 1 2</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.contains { $0.contains("第 1 页：") && $0.contains("ReadDirection=90 暂不支持") },
                "warnings=\(result.warnings)")
        #expect(result.warnings.contains { $0.contains("路径缩写指令 X 暂不支持") }, "warnings=\(result.warnings)")
        #expect(result.warnings.contains { $0.contains("缺少有效的起始指令或几何数据") }, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 40, yMM: 60)))
        #expect(isWhite(bitmap.colorAt(xMM: 100, yMM: 60)))
    }

    @Test func pageResFallsBackToDocumentBodyDirectory() throws {
        let png = try twoTonePNGData()
        let pageRes = """
        <ofd:Res xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:MultiMedias><ofd:MultiMedia ID="img1"><ofd:MediaFile>../../media/img.png</ofd:MediaFile></ofd:MultiMedia></ofd:MultiMedias>
        </ofd:Res>
        """
        let doc = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Document xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:CommonData>
            <ofd:MaxUnitID>1000</ofd:MaxUnitID>
            <ofd:PageArea><ofd:PhysicalBox>0 0 210 297</ofd:PhysicalBox></ofd:PageArea>
          </ofd:CommonData>
          <ofd:Pages><ofd:Page ID="1" BaseLoc="Pages/Page_0/Content.xml"/></ofd:Pages>
        </ofd:Document>
        """
        let page = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ofd:Page xmlns:ofd="http://www.ofdspec.org/2016">
          <ofd:PageRes>Pages/Page_0/PageRes.xml</ofd:PageRes>
          <ofd:Content><ofd:Layer Type="Body">
            <ofd:ImageObject Boundary="40 30 60 40" ResourceID="img1"/>
          </ofd:Layer></ofd:Content>
        </ofd:Page>
        """
        let url = try writeTempZip(makeZipData(files: [
            ("OFD.xml", Data(ofdHeader.utf8)),
            ("Doc_0/Document.xml", Data(doc.utf8)),
            ("Doc_0/Pages/Page_0/Content.xml", Data(page.utf8)),
            ("Doc_0/Pages/Page_0/PageRes.xml", Data(pageRes.utf8)),
            ("Doc_0/media/img.png", png),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        #expect(result.warnings.isEmpty, "warnings=\(result.warnings)")
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        let top = bitmap.colorAt(xMM: 70, yMM: 35)
        let bottom = bitmap.colorAt(xMM: 70, yMM: 65)
        #expect(top.b > 200 && top.r < 60, "top=\(top)")
        #expect(bottom.r > 200 && bottom.g < 60, "bottom=\(bottom)")
    }

    @Test func alphaOutOfRangeIsTreatedAsOpaque() throws {
        let layer = """
        <ofd:PathObject Boundary="20 20 40 30" Fill="true" Stroke="false">
          <ofd:FillColor Value="255 0 0" Alpha="300"/>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        <ofd:PathObject Boundary="80 20 40 30" Fill="true" Stroke="false">
          <ofd:FillColor Value="0 0 255" Alpha="-1"/>
          <ofd:AbbreviatedData>M 0 0 L 40 0 L 40 30 L 0 30 C</ofd:AbbreviatedData>
        </ofd:PathObject>
        """
        let url = try writeComplexPaintOFD(layer: layer)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try convertOFD(url)
        let bitmap = try renderBitmap(try #require(result.pdfDocument), page: 0)
        #expect(isRed(bitmap.colorAt(xMM: 40, yMM: 35)), "Alpha=300 超出范围应按不透明处理")
        #expect(isBlue(bitmap.colorAt(xMM: 100, yMM: 35)), "Alpha=-1 超出范围应按不透明处理")
    }
}
