import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SmartPDFPro

@Suite("FB2 原生解析")
struct FB2Tests {
    @Test func parsesMetadataSectionsAndEscapesHTML() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
          <description><title-info>
            <author><first-name>张</first-name><last-name>三</last-name></author>
            <book-title>测试书籍</book-title><lang>zh</lang>
          </title-info></description>
          <body>
            <section><title>第一章</title><p>正常文本 &amp; <emphasis>强调</emphasis> <strong>加粗</strong></p>
              <p>&lt;script&gt;alert(1)&lt;/script&gt;</p>
            </section>
          </body>
        </FictionBook>
        """
        let book = try FB2Parser.parse(data: Data(xml.utf8))
        #expect(book.title == "测试书籍")
        #expect(book.authors.contains("张 三"))
        #expect(!book.sections.isEmpty)
        let html = book.exportHTML()
        #expect(html.contains("第一章"))
        #expect(html.contains("正常文本 &amp;"))
        #expect(html.contains("<em>强调</em>"))
        #expect(!html.contains("<script>alert(1)</script>"))
        #expect(html.contains("&lt;script&gt;"))
    }

    private static func onePixelPNG() throws -> Data {
        let ctx = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let image = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test func maliciousBinaryMIMECannotInjectMarkupOrRemoteResources() throws {
        let base64 = try Self.onePixelPNG().base64EncodedString()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
          <body><section><title>图片</title><image l:href="#img1"/></section></body>
          <binary id="img1" content-type='image/png" onerror="alert(1)' >\(base64)</binary>
        </FictionBook>
        """
        let book = try FB2Parser.parse(data: Data(xml.utf8))
        let html = book.exportHTML()
        #expect(!html.contains("onerror"))
        #expect(!html.contains("alert(1)"))
        #expect(html.components(separatedBy: "<img").count - 1 == 1)
        // 虽然声明被污染，真实字节是 PNG：降级为白名单位图类型后安全嵌入。
        #expect(html.contains("src=\"data:image/png;base64,\(base64)\""))
        #expect(html.contains("Content-Security-Policy"))
        #expect(html.contains("default-src 'none'"))
        #expect(html.contains("img-src data:"))
    }

    @Test func activeOrUnknownImageTypesAreOmitted() throws {
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>".utf8).base64EncodedString()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
          <body><section><image l:href="#s"/><p>纯文本仍保留</p></section></body>
          <binary id="s" content-type="image/svg+xml">\(svg)</binary>
        </FictionBook>
        """
        let book = try FB2Parser.parse(data: Data(xml.utf8))
        let html = book.exportHTML()
        #expect(!html.contains("<img"))
        #expect(!html.contains("data:image/svg"))
        #expect(!html.contains("<script>alert"))
        #expect(html.contains("纯文本仍保留"))
    }

    @Test func rejectsNonFB2AndMalformedXML() {
        #expect(throws: FB2ParserError.self) { try FB2Parser.parse(data: Data("<html/>".utf8)) }
        #expect(throws: FB2ParserError.self) { try FB2Parser.parse(data: Data("<FictionBook>".utf8)) }
    }

    @MainActor @Test func repeatedNavigationFinishesOnlyRestoreScrollOnce() {
        let key = "fb2-scroll-\(UUID().uuidString)"
        UserDefaults.standard.set(0.4, forKey: "SmartPDFPro.FB2Scroll.\(key)")
        defer { UserDefaults.standard.removeObject(forKey: "SmartPDFPro.FB2Scroll.\(key)") }
        let coordinator = FB2HTMLCoordinator(storageKey: key)
        coordinator.loadIfNeeded(html: "<html><body><p>正文</p></body></html>")
        coordinator.webView(coordinator.webView, didFinish: nil)
        coordinator.webView(coordinator.webView, didFinish: nil)
        #expect(coordinator.scrollRestoreCount == 1)
    }
}
