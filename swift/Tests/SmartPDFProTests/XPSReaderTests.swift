import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
@testable import SmartPDFPro

// MARK: - 夹具构建

private let xpsNS = "http://schemas.microsoft.com/xps/2005/06"
private let relStartType = "http://schemas.microsoft.com/xps/2005/06/fixedrepresentation"

private func relationshipsXML(_ entries: [(id: String, type: String, target: String)]) -> String {
    let rows = entries.map { "  <Relationship Id=\"\($0.id)\" Type=\"\($0.type)\" Target=\"\($0.target)\"/>" }
        .joined(separator: "\n")
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
    \(rows)
    </Relationships>
    """
}

private func contentTypesXML() -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
      <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
      <Default Extension="xml" ContentType="application/xml"/>
    </Types>
    """
}

private func sequenceXML(_ sources: [String]) -> String {
    let rows = sources.map { "    <DocumentReference Source=\"\($0)\"/>" }.joined(separator: "\n")
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <FixedDocumentSequence xmlns="\(xpsNS)">
      <DocumentSequence.DocReferences>
    \(rows)
      </DocumentSequence.DocReferences>
    </FixedDocumentSequence>
    """
}

private func documentXML(_ pageSources: [String]) -> String {
    let rows = pageSources.map { "  <PageContent Source=\"\($0)\"/>" }.joined(separator: "\n")
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <FixedDocument xmlns="\(xpsNS)">
    \(rows)
    </FixedDocument>
    """
}

private func pageXML(body: String, width: String = "816", height: String = "1056") -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <FixedPage xmlns="\(xpsNS)" Width="\(width)" Height="\(height)" xml:lang="zh-CN">
    \(body)
    </FixedPage>
    """
}

/// 最小合法 XPS 包：序列 → 文档 → 单页。files 里补充额外部件。
private func makePackage(sequence: [String] = ["/Documents/1/FixedDocument.fdoc"],
                         documents: [String: String] = [:],
                         extraFiles: [String: Data] = [:],
                         rootFiles: [String: Data] = [:]) throws -> URL {
    var files: [String: Data] = [
        "[Content_Types].xml": Data(contentTypesXML().utf8),
        "_rels/.rels": Data(relationshipsXML([(id: "rseq", type: relStartType,
                                              target: "/\(sequencePartPath)")]).utf8),
        sequencePartPath: Data(sequenceXML(sequence).utf8),
    ]
    for (path, xml) in documents { files[path] = Data(xml.utf8) }
    for (path, data) in extraFiles { files[path] = data }
    for (path, data) in rootFiles { files[path] = data }
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("XPSReaderTest-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for (path, data) in files {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    return root
}

private let defaultDocument = documentXML(["/Pages/1/P1.wppage"])
private let defaultPage = pageXML(body: "  <Canvas/>")

private func convert(_ root: URL) throws -> (pdfData: Data, warnings: [String]) {
    try XPSReader.convert(root: root)
}

private let sequencePartPath = "Documents/FixedDocumentSequence.fpxs"

// MARK: - 像素采样

private struct XPSBitmap {
    let width: Int
    let height: Int
    let pixels: [UInt8]
    static let dipToPt = 72.0 / 96.0

    /// 以“设备无关单位（1/96 英寸，原点左上）”取样。
    func colorAt(_ xDIP: Double, _ yDIP: Double) -> (r: Int, g: Int, b: Int) {
        let x = min(max(Int((xDIP * Self.dipToPt).rounded()), 0), width - 1)
        let y = min(max(Int((yDIP * Self.dipToPt).rounded()), 0), height - 1)
        let base = y * width * 4 + x * 4
        return (Int(pixels[base]), Int(pixels[base + 1]), Int(pixels[base + 2]))
    }

    func anyPixel(in x0: Double, _ y0: Double, _ x1: Double, _ y1: Double,
                  _ predicate: (Int, Int, Int) -> Bool) -> Bool {
        let startX = min(max(Int((x0 * Self.dipToPt).rounded()), 0), width)
        let endX = min(max(Int((x1 * Self.dipToPt).rounded()) + 1, startX + 1), width)
        let startY = min(max(Int((y0 * Self.dipToPt).rounded()), 0), height)
        let endY = min(max(Int((y1 * Self.dipToPt).rounded()) + 1, startY + 1), height)
        for y in startY..<endY {
            for x in startX..<endX {
                let base = y * width * 4 + x * 4
                if predicate(Int(pixels[base]), Int(pixels[base + 1]), Int(pixels[base + 2])) { return true }
            }
        }
        return false
    }

    func isReddish(_ xDIP: Double, _ yDIP: Double) -> Bool {
        let c = colorAt(xDIP, yDIP)
        return c.r > 200 && c.g < 130 && c.b < 130
    }

    func isBluish(_ xDIP: Double, _ yDIP: Double) -> Bool {
        let c = colorAt(xDIP, yDIP)
        return c.b > 180 && c.r < 130 && c.g < 130
    }

    func hasDark(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, threshold: Int = 120) -> Bool {
        anyPixel(in: x0, y0, x1, y1) { $0 < threshold && $1 < threshold && $2 < threshold }
    }

    func isWhiteish(_ xDIP: Double, _ yDIP: Double) -> Bool {
        let c = colorAt(xDIP, yDIP)
        return c.r > 230 && c.g > 230 && c.b > 230
    }
}

private func renderBitmap(_ pdf: PDFDocument, page index: Int) throws -> XPSBitmap {
    let page = try #require(pdf.page(at: index))
    let bounds = page.bounds(for: .mediaBox)
    let width = Int(bounds.width.rounded())
    let height = Int(bounds.height.rounded())
    // bytesPerRow 显式等于 width*4，避免 CoreGraphics 行对齐导致采样错位。
    guard width > 0, height > 0,
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw NSError(domain: "XPSReaderTests", code: 1)
    }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    page.draw(with: .mediaBox, to: ctx)
    let image = try #require(ctx.makeImage())
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    guard let data = image.dataProvider?.data else { throw NSError(domain: "XPSReaderTests", code: 2) }
    CFDataGetBytes(data, CFRange(location: 0, length: pixels.count), &pixels)
    return XPSBitmap(width: width, height: height, pixels: pixels)
}

/// 2×2 纯蓝 PNG。
private func bluePNGData() throws -> Data {
    let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    let image = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "XPSReaderTests", code: 3) }
    return data as Data
}

/// 4×4 PNG：左半红、右半绿，用于检验 ImageBrush Viewbox 裁剪。
private func halfRedHalfGreenPNGData() throws -> Data {
    let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 4))
    ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 2, y: 0, width: 2, height: 4))
    let image = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "XPSReaderTests", code: 4) }
    return data as Data
}

/// 300×300 像素、300 DPI 的红绿各半 PNG：自然尺寸为 96×96 DIP。
private func highDPIHalfRedHalfGreenPNGData() throws -> Data {
    let ctx = try #require(CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 150, height: 300))
    ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 150, y: 0, width: 150, height: 300))
    let image = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "XPSReaderTests", code: 5) }
    return data as Data
}

/// 4×2 纯蓝 PNG，用于检验 UniformToFill 超出 Viewport 的部分被裁掉。
private func wideBluePNGData() throws -> Data {
    let ctx = try #require(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
    let image = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "XPSReaderTests", code: 6) }
    return data as Data
}

// MARK: - 测试

@Suite("XPSReader")
struct XPSReaderTests {

    @Test func recursiveDictionariesKeepValidSiblingResources() throws {
        let nested = String(repeating: "<ResourceDictionary>", count: 105) + String(repeating: "</ResourceDictionary>", count: 105)
        let body = """
        <FixedPage.Resources><ResourceDictionary Source="/a.res"/></FixedPage.Resources>
        <Canvas><Canvas.Resources>\(nested)</Canvas.Resources>
          <Path Fill="{StaticResource red}" Data="M 0,0 L 200,0 200,200 0,200 Z"/>
        </Canvas>
        """
        let root = try makePackage(sequence: ["/d.fdoc"], documents: ["d.fdoc": documentXML(["/p.fpage"])], extraFiles: [
            "p.fpage": Data(pageXML(body: body).utf8),
            "a.res": Data("<ResourceDictionary><ResourceDictionary Source=\"b.res\"/><SolidColorBrush Key=\"red\" Color=\"#FFFF0000\"/></ResourceDictionary>".utf8),
            "b.res": Data("<ResourceDictionary><ResourceDictionary Source=\"a.res\"/></ResourceDictionary>".utf8)
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (data, warnings) = try convert(root)
        #expect(warnings.contains { $0.contains("资源字典循环") })
        #expect(warnings.contains { $0.contains("资源字典嵌套") })
        let bitmap = try renderBitmap(try #require(PDFDocument(data: data)), page: 0)
        #expect(bitmap.isReddish(100, 100))
    }

    @Test func xpsPageOrderAndDedup() throws {
        // 文档 1：P1（重复引用去重）+ P3；文档 2：相对路径跨目录引用 P2。
        let root = try makePackage(
            sequence: ["/Documents/1/FixedDocument.fdoc", "/Documents/2/FixedDocument.fdoc"],
            documents: [
                "Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P1.wppage", "/Pages/1/P1.wppage", "/Pages/1/P3.wppage"]),
                "Documents/2/FixedDocument.fdoc": documentXML(["../../Pages/2/P2.wppage"]),
            ],
            extraFiles: [
                "Pages/1/P1.wppage": Data(pageXML(body: "  <Canvas/>", width: "100", height: "100").utf8),
                "Pages/1/P3.wppage": Data(pageXML(body: "  <Canvas/>", width: "200", height: "200").utf8),
                "Pages/2/P2.wppage": Data(pageXML(body: "  <Canvas/>", width: "200", height: "150").utf8),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        #expect(pdf.pageCount == 3)
        #expect(warnings.isEmpty)
        let sizes: [(Double, Double)] = [
            (pdf.page(at: 0)!.bounds(for: .mediaBox).width, pdf.page(at: 0)!.bounds(for: .mediaBox).height),
            (pdf.page(at: 1)!.bounds(for: .mediaBox).width, pdf.page(at: 1)!.bounds(for: .mediaBox).height),
            (pdf.page(at: 2)!.bounds(for: .mediaBox).width, pdf.page(at: 2)!.bounds(for: .mediaBox).height),
        ]
        // 100px→75pt、200px→150pt、200×150px→150×112.5pt，页序 = 文档序。
        #expect(abs(sizes[0].0 - 75) < 0.5 && abs(sizes[0].1 - 75) < 0.5)
        #expect(abs(sizes[1].0 - 150) < 0.5 && abs(sizes[1].1 - 150) < 0.5)
        #expect(abs(sizes[2].0 - 150) < 0.5 && abs(sizes[2].1 - 112.5) < 0.5)
    }

    @Test func xpsUnitConversion() throws {
        // cm 单位：A4 210×297mm ≈ 595×842pt；in 单位：Letter 612×792pt。
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/CM.wppage", "/Pages/1/IN.wppage"])],
            extraFiles: [
                "Pages/1/CM.wppage": Data(pageXML(body: "  <Canvas/>", width: "21cm", height: "29.7cm").utf8),
                "Pages/1/IN.wppage": Data(pageXML(body: "  <Canvas/>", width: "8.5in", height: "11in").utf8),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, _) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        #expect(pdf.pageCount == 2)
        let cm = pdf.page(at: 0)!.bounds(for: .mediaBox)
        #expect(abs(cm.width - 595.3) < 1.0 && abs(cm.height - 841.9) < 1.0)
        let inch = pdf.page(at: 1)!.bounds(for: .mediaBox)
        #expect(abs(inch.width - 612) < 0.5 && abs(inch.height - 792) < 0.5)
    }

    @Test func xpsDefaultPageSizeWarning() throws {
        // 缺少 Width/Height：回退 Letter 并告警。
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: [
                "Pages/1/P.wppage": Data(pageXML(body: "  <Canvas/>", width: "", height: "").utf8),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        // width="" 会让夹具产生 Width=""，直接换成缺失属性版本。
        let bare = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FixedPage xmlns="\(xpsNS)">
          <Canvas/>
        </FixedPage>
        """
        try Data(bare.utf8).write(to: root.appendingPathComponent("Pages/1/P.wppage"))
        let (pdfData, warnings) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bounds = pdf.page(at: 0)!.bounds(for: .mediaBox)
        #expect(abs(bounds.width - 612) < 0.5 && abs(bounds.height - 792) < 0.5)
        #expect(warnings.contains { $0.hasPrefix("第 1 页：") && $0.contains("Width") })
    }

    @Test func xpsPathFillAndStrokePixels() throws {
        let body = """
          <Canvas>
            <Path Fill="#FFFF0000" Data="F0 M 50,50 L 150,50 L 150,150 L 50,150 Z"/>
            <Path Stroke="#FF000000" StrokeThickness="4" Data="F0 M 200,200 L 400,200"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bitmap = try renderBitmap(pdf, page: 0)
        // 红色矩形内部与外部。
        #expect(bitmap.isReddish(100, 100))
        #expect(bitmap.isWhiteish(30, 30))
        // 黑色描边线与线外区域。
        #expect(bitmap.hasDark(290, 196, 310, 204))
        #expect(bitmap.isWhiteish(300, 230))
    }

    @Test func xpsMiniLanguageRepeatAndArc() throws {
        // 重复 L 指令矩形 + 双弧整圆（验证端点→中心参数化）。
        let body = """
          <Canvas>
            <Path Fill="#FF0000FF" Data="F0 M 10,10 L 110,10 110,110 10,110 Z"/>
            <Path Fill="#FF00FF00" Data="F1 M 30,350 A 20,20 0 1 1 70,350 A 20,20 0 1 1 30,350 Z"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, _) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bitmap = try renderBitmap(pdf, page: 0)
        #expect(bitmap.isBluish(60, 60))
        #expect(bitmap.isWhiteish(5, 5))
        // 圆心 (50,350) 半径 20：内部有绿色，外部 (50,300) 无。
        #expect(bitmap.anyPixel(in: 40, 340, 60, 360) { r, g, _ in r < 130 && g > 150 })
        #expect(bitmap.isWhiteish(50, 300))
    }

    @Test func xpsGlyphsRenderingWithFontFallback() throws {
        let body = """
          <Canvas>
            <Glyphs FontUri="/Resources/Fonts/missing.ttf" FontRenderingEmSize="24" Origin="50,100"
                    UnicodeString="XPS 测试" Fill="#FF000000"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bitmap = try renderBitmap(pdf, page: 0)
        // 基线 y=100，字形向上延伸；缺字体应告警并回退。
        #expect(bitmap.hasDark(48, 70, 220, 102))
        #expect(warnings.contains { $0.contains("回退系统字体") })
        // 文本应可被 PDFKit 提取。
        let text = pdf.page(at: 0)?.string ?? ""
        #expect(text.contains("XPS"))
        // 告警格式与结构化解析。
        #expect(warnings.contains { $0.hasPrefix("第 1 页：") })
        let issues = XPSReader.structuredIssues(from: warnings)
        #expect(issues.first?.pageIndex == 0)
        #expect(issues.first?.message.hasPrefix("第 1 页：") != true)
    }

    @Test func xpsImageBrushFill() throws {
        let body = """
          <Canvas>
            <Path Data="F0 M 10,10 L 110,10 L 110,110 L 10,110 Z">
              <Path.Fill>
                <ImageBrush ImageSource="/Resources/Images/blue.png" Stretch="Fill"/>
              </Path.Fill>
            </Path>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: [
                "Pages/1/P.wppage": Data(pageXML(body: body).utf8),
                "Resources/Images/blue.png": try bluePNGData(),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bitmap = try renderBitmap(pdf, page: 0)
        #expect(bitmap.isBluish(60, 60))
        #expect(bitmap.isWhiteish(150, 150))
    }

    @Test func xpsRejectsPathsOutsidePackage() throws {
        // 正常页 + 越界页引用；页面里再引用越界图像。
        // 包外真实放置哨兵文件：若实现未做词法钳制，越界目标会被真的读到。
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("XPSReaderSec-\(UUID())")
        let root = base.appendingPathComponent("pkg", isDirectory: true)
        let sentinel = base.appendingPathComponent("evilpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sentinel, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let greenPage = pageXML(body: "  <Canvas><Path Fill=\"#FF00FF00\" Data=\"F0 M 0,0 L 800,0 L 800,1000 Z\"/></Canvas>")
        try greenPage.data(using: .utf8)!.write(to: sentinel.appendingPathComponent("P2.wppage"))
        try bluePNGData().write(to: sentinel.appendingPathComponent("blue.png"))

        let body = """
          <Canvas>
            <Path Data="F0 M 10,10 L 60,10 L 60,60 Z">
              <Path.Fill>
                <ImageBrush ImageSource="../../evilpkg/blue.png" Stretch="Fill"/>
              </Path.Fill>
            </Path>
          </Canvas>
        """
        let files: [String: Data] = [
            "_rels/.rels": Data(relationshipsXML([(id: "rseq", type: relStartType,
                                                  target: "/\(sequencePartPath)")]).utf8),
            sequencePartPath: Data(sequenceXML(["/Documents/1/FixedDocument.fdoc"]).utf8),
            "Documents/1/FixedDocument.fdoc": Data(documentXML(["/Pages/1/P.wppage", "../../../evilpkg/P2.wppage"]).utf8),
            "Pages/1/P.wppage": Data(pageXML(body: body).utf8),
        ]
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        let (pdfData, warnings) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        // 越界页面被拒绝，只保留合法页；绿色哨兵页不得出现。
        #expect(pdf.pageCount == 1)
        #expect(warnings.contains { $0.contains("越出包范围") })
        let bitmap = try renderBitmap(pdf, page: 0)
        #expect(!bitmap.anyPixel(in: 0, 0, 800, 1000) { $1 > 150 && $0 < 130 && $2 < 130 })
    }

    @Test func xpsCorruptInputsThrow() throws {
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("XPSReaderEmpty-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(throws: XPSReaderError.self) { try convert(empty) }

        // 有 .rels 但没有起始部件关系。
        let wrong = try makePackage(documents: [:], rootFiles: [
            "_rels/.rels": Data(relationshipsXML([(id: "x", type: "http://example.com/other", target: "a.xml")]).utf8),
        ])
        defer { try? FileManager.default.removeItem(at: wrong) }
        #expect(throws: XPSReaderError.self) { try convert(wrong) }

        // 序列部件不引用任何文档。
        let noDocs = try makePackage(sequence: [], documents: [:])
        defer { try? FileManager.default.removeItem(at: noDocs) }
        #expect(throws: XPSReaderError.self) { try convert(noDocs) }
    }

    @Test func xpsTransformAndOpacity() throws {
        let body = """
          <Canvas>
            <Path Fill="#FFFF0000" RenderTransform="1,0,0,1,100,100" Data="F0 M 0,0 L 100,0 L 100,100 L 0,100 Z"/>
            <Path Fill="#FFFF0000" Opacity="0.5" Data="F0 M 200,200 L 300,200 L 300,300 L 200,300 Z"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, _) = try convert(root)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bitmap = try renderBitmap(pdf, page: 0)
        // 平移后的矩形 (100..200, 100..200)：内部红、原位白。
        #expect(bitmap.isReddish(150, 150))
        #expect(bitmap.isWhiteish(50, 50))
        // 50% 红覆盖白底 → 粉红。
        let c = bitmap.colorAt(250, 250)
        #expect(c.r > 200 && c.g > 80 && c.g < 190 && c.b > 80 && c.b < 190)
    }

    @Test func xpsStaticResourceGridAndAlternateContent() throws {
        let body = """
          <FixedPage.Resources>
            <ResourceDictionary>
              <SolidColorBrush x:Key="myred" Color="#FFFF0000"/>
            </ResourceDictionary>
          </FixedPage.Resources>
          <Grid>
            <Canvas>
              <Path Fill="{StaticResource myred}" Data="F0 M 20,20 L 120,20 L 120,120 L 20,120 Z"/>
              <AlternateContent>
                <Choice Requires="xps">
                  <Path Fill="#FF0000FF" Data="F0 M 200,200 L 300,200 L 300,300 L 200,300 Z"/>
                </Choice>
                <Fallback>
                  <Path Fill="#FF00FF00" Data="F0 M 200,200 L 300,200 L 300,300 L 200,300 Z"/>
                </Fallback>
              </AlternateContent>
            </Canvas>
          </Grid>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let pdf = try #require(PDFDocument(data: pdfData))
        let bitmap = try renderBitmap(pdf, page: 0)
        #expect(bitmap.isReddish(70, 70))
        #expect(bitmap.isBluish(250, 250))
        #expect(bitmap.isWhiteish(250, 350))
    }

    @Test func xpsDowngradeWarningsForUnsupportedBrushes() throws {
        let body = """
          <Canvas>
            <Path Data="F0 M 10,10 L 60,10 L 60,60 Z">
              <Path.Fill>
                <VisualBrush/>
              </Path.Fill>
            </Path>
            <Path Fill="sc#1,0,0,0" Data="F0 M 100,100 L 150,100 L 150,150 Z"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        // 不支持的特性只降级为告警，不崩溃且仍产出合法 PDF。
        #expect(warnings.contains { $0.contains("第 1 页：") && $0.contains("VisualBrush") })
        #expect(warnings.contains { $0.contains("无法识别颜色") })
        let pdf = try #require(PDFDocument(data: pdfData))
        #expect(pdf.pageCount == 1)
    }

    static func clippedPageFixture() -> Data {
        let files: [(path: String, data: Data)] = [
            (path: "[Content_Types].xml", data: Data(contentTypesXML().utf8)),
            (path: "_rels/.rels", data: Data(relationshipsXML([(id: "rseq", type: relStartType,
                                                               target: "/\(sequencePartPath)")]).utf8)),
            (path: sequencePartPath, data: Data(sequenceXML(["/Documents/1/FixedDocument.fdoc"]).utf8)),
            (path: "Documents/1/FixedDocument.fdoc", data: Data(documentXML(["/Pages/1/P.wppage"]).utf8)),
            (path: "Pages/1/P.wppage", data: Data(pageXML(body: """
              <Canvas Clip="F0 M 50,50 L 150,50 150,150 50,150 Z M 60,60 L 80,60 80,80 60,80 Z">
                <Path Fill="#FFFF0000" Clip="F0 M 50,50 L 150,50 150,150 50,150 Z M 120,120 L 140,120 140,140 120,140 Z" Data="F0 M 50,50 L 150,50 L 150,150 L 50,150 Z"/>
              </Canvas>
            """).utf8)),
        ]
        return Self.makeZipData(files: files)
    }

    @Test func xpsMiniLanguageImplicitLineAfterMove() throws {
        let body = """
          <Canvas>
            <Path Fill="#FF0000FF" Data="F0 M 10,10 110,10 110,110 10,110 Z"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let bitmap = try renderBitmap(try #require(PDFDocument(data: pdfData)), page: 0)
        #expect(bitmap.isBluish(60, 60))
        #expect(bitmap.isWhiteish(5, 5))
    }

    @Test func xpsImageBrushHonorsViewbox() throws {
        let body = """
          <Canvas>
            <Path Data="F0 M 10,10 L 110,10 L 110,110 L 10,110 Z">
              <Path.Fill>
                <ImageBrush ImageSource="/Resources/Images/half.png" Viewbox="0,0,0.5,1"
                            Viewport="0,0,1,1" Stretch="Fill"/>
              </Path.Fill>
            </Path>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: [
                "Pages/1/P.wppage": Data(pageXML(body: body).utf8),
                "Resources/Images/half.png": try halfRedHalfGreenPNGData(),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let bitmap = try renderBitmap(try #require(PDFDocument(data: pdfData)), page: 0)
        #expect(bitmap.isReddish(60, 60))
        #expect(!bitmap.anyPixel(in: 20, 20, 100, 100) { $1 > 150 && $0 < 130 && $2 < 130 })
    }

    @Test func xpsImageBrushAbsoluteViewboxConvertsDPI() throws {
        let body = """
          <Canvas>
            <Path Data="F0 M 10,10 L 110,10 L 110,110 L 10,110 Z">
              <Path.Fill>
                <ImageBrush ImageSource="/Resources/Images/hires.png" Viewbox="0,0,96,96"
                            ViewboxUnits="Absolute" Viewport="0,0,1,1" Stretch="Fill"/>
              </Path.Fill>
            </Path>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: [
                "Pages/1/P.wppage": Data(pageXML(body: body).utf8),
                "Resources/Images/hires.png": try highDPIHalfRedHalfGreenPNGData(),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let bitmap = try renderBitmap(try #require(PDFDocument(data: pdfData)), page: 0)
        #expect(bitmap.isReddish(45, 60), "300 DPI 图像的 96 DIP Viewbox 应覆盖整张图左半：\(bitmap.colorAt(45, 60))")
        let right = bitmap.colorAt(85, 60)
        #expect(right.g > 180 && right.r < 60, "300 DPI 图像的 96 DIP Viewbox 应覆盖右半绿色：\(right)")
    }

    @Test func xpsImageBrushClipsOverflowingDestinationToViewport() throws {
        let body = """
          <Canvas>
            <Path Data="F0 M 20,20 L 220,20 L 220,120 L 20,120 Z">
              <Path.Fill>
                <ImageBrush ImageSource="/Resources/Images/wide.png" Viewport="20,20,100,100"
                            ViewportUnits="Absolute" Stretch="UniformToFill"/>
              </Path.Fill>
            </Path>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: [
                "Pages/1/P.wppage": Data(pageXML(body: body).utf8),
                "Resources/Images/wide.png": try wideBluePNGData(),
            ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let bitmap = try renderBitmap(try #require(PDFDocument(data: pdfData)), page: 0)
        #expect(bitmap.isBluish(70, 70), "Viewport 内应显示图像：\(bitmap.colorAt(70, 70))")
        #expect(bitmap.isWhiteish(150, 70), "UniformToFill 超出 Viewport 的绘制不得溢出到路径其余区域：\(bitmap.colorAt(150, 70))")
    }

    @Test func xpsPathDataStaticResourceGeometry() throws {
        let body = """
          <FixedPage.Resources>
            <ResourceDictionary>
              <SolidColorBrush x:Key="red" Color="#FFFF0000"/>
              <PathGeometry x:Key="square" Figures="F0 M 20,20 L 120,20 L 120,120 L 20,120 Z"/>
            </ResourceDictionary>
          </FixedPage.Resources>
          <Canvas>
            <Path Fill="{StaticResource red}" Data="{StaticResource square}"/>
          </Canvas>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(pageXML(body: body).utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let bitmap = try renderBitmap(try #require(PDFDocument(data: pdfData)), page: 0)
        #expect(bitmap.isReddish(70, 70))
        #expect(bitmap.isWhiteish(200, 200))
    }

    @Test func xpsBleedAndContentBoxDowngradeWarning() throws {
        let body = """
          <Canvas><Path Fill="#FFFF0000" Data="F0 M 20,20 L 100,20 L 100,100 L 20,100 Z"/></Canvas>
        """
        let page = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FixedPage xmlns="\(xpsNS)" Width="816" Height="1056" BleedBox="0,0,816,1056" ContentBox="10,10,796,1036">
        \(body)
        </FixedPage>
        """
        let root = try makePackage(
            documents: ["Documents/1/FixedDocument.fdoc": documentXML(["/Pages/1/P.wppage"])],
            extraFiles: ["Pages/1/P.wppage": Data(page.utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(PDFDocument(data: pdfData)?.pageCount == 1)
        #expect(warnings.contains { $0.hasPrefix("第 1 页：") && $0.contains("BleedBox") })
        #expect(XPSReader.structuredIssues(from: warnings).contains { $0.pageIndex == 0 })
    }

    @Test func xpsFidelityReportViaDocumentService() throws {
        let page = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FixedPage xmlns="\(xpsNS)" Width="816" Height="1056" BleedBox="0,0,816,1056" ContentBox="10,10,796,1036">
          <Canvas><Path Fill="#FFFF0000" Data="F0 M 20,20 L 100,20 L 100,100 L 20,100 Z"/></Canvas>
        </FixedPage>
        """
        let zip = Self.makeZipData(files: [
            ("[Content_Types].xml", Data(contentTypesXML().utf8)),
            ("_rels/.rels", Data(relationshipsXML([(id: "rseq", type: relStartType,
                                                    target: "/\(sequencePartPath)")]).utf8)),
            (sequencePartPath, Data(sequenceXML(["/Documents/1/FixedDocument.fdoc"]).utf8)),
            ("Documents/1/FixedDocument.fdoc", Data(documentXML(["/Pages/1/P.wppage"]).utf8)),
            ("Pages/1/P.wppage", Data(page.utf8)),
        ])
        let zipURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XPSReaderFidelity-\(UUID()).xps")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }
        let tab = DocumentService.shared.makeTab(for: zipURL)
        defer { tab.cleanupTempDirectory() }
        #expect(tab.errorMessage == nil && tab.pageCount == 1)
        #expect(tab.tempDirectory == nil)
        #expect(tab.fidelityIssues.contains { $0.pageIndex == 0 && $0.message.contains("BleedBox") })
        #expect(tab.notice?.contains("保真报告") == true)
    }

    @Test func xpsZipIntegrationViaDocumentArchive() throws {
        let zip = Self.clippedPageFixture()
        let zipURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XPSReaderTest-\(UUID()).xps")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }
        let tab = DocumentService.shared.makeTab(for: zipURL)
        #expect(tab.kind == .xps && tab.errorMessage == nil && tab.webPageURL == nil)
        #expect(tab.renderData != nil && tab.pageCount == 1)
        let opened = try #require(tab.pdfDocument)
        let openedBitmap = try renderBitmap(opened, page: 0)
        #expect(openedBitmap.isReddish(100, 100))
        #expect(openedBitmap.isWhiteish(70, 70))
        #expect(openedBitmap.isWhiteish(130, 130))
        let root = try DocumentArchive.extract(zipURL)
        defer { try? FileManager.default.removeItem(at: root) }
        let (pdfData, warnings) = try convert(root)
        #expect(warnings.isEmpty)
        let pdf = try #require(PDFDocument(data: pdfData))
        #expect(pdf.pageCount == 1)
        let bitmap = try renderBitmap(pdf, page: 0)
        #expect(bitmap.isReddish(100, 100))
    }

    // MARK: store 方式 zip 构造（与 OFD 测试同格式的独立副本）

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    private static func zipCRC32(_ data: Data) -> UInt32 {
        var crc = UInt32(0xFFFFFFFF)
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFFFFFF
    }

    private static func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
    private static func le32(_ v: Int) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }

    static func makeZipData(files: [(path: String, data: Data)]) -> Data {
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
}