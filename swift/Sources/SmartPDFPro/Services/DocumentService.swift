import AppKit
import Foundation
import PDFKit

final class DocumentService {
    static let shared = DocumentService()

    func makeTab(for url: URL) -> DocumentTab {
        let kind = DocumentKind(pathExtension: url.pathExtension)
        switch kind {
        case .pdf:
            guard let data = try? Data(contentsOf: url), let document = PDFDocument(data: data) else {
                return DocumentTab(url: url, kind: .pdf, errorMessage: "无法打开 PDF 文件，文件可能损坏或已加密。")
            }
            return DocumentTab(url: url, kind: .pdf, pdfDocument: document)

        case .image:
            guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else {
                return DocumentTab(url: url, kind: .image, errorMessage: "无法读取图片。")
            }
            let document = PDFDocument()
            document.insert(page, at: 0)
            return DocumentTab(url: url, kind: .image, pdfDocument: document)

        case .cbz:
            return makeCBZTab(url: url)

        case .epub:
            return makeEPUBTab(url: url)

        case .svg, .fb2:
            return DocumentTab(url: url, kind: kind, webPageURL: url)

        case .xps, .mobi, .ofd, .unsupported:
            return DocumentTab(
                url: url,
                kind: kind,
                webPageURL: url,
                errorMessage: "Swift 版暂不直接解析 \(kind.displayName)，已尝试交给系统快速查看。"
            )
        }
    }

    private func makeCBZTab(url: URL) -> DocumentTab {
        guard let temp = makeTemporaryDirectory(for: url) else {
            return DocumentTab(url: url, kind: .cbz, errorMessage: "无法创建临时目录。")
        }
        guard let staged = stageArchive(url, in: temp), unzip(staged, to: temp) else {
            return DocumentTab(url: url, kind: .cbz, errorMessage: "无法解压 CBZ 文件。", tempDirectory: temp)
        }
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "tiff", "tif", "heic", "bmp", "webp"]
        let files = (try? FileManager.default.subpathsOfDirectory(atPath: temp.path)) ?? []
        let images = files
            .filter { imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted(by: NaturalSort.compare)
            .compactMap { NSImage(contentsOf: temp.appendingPathComponent($0)) }
        guard !images.isEmpty else {
            return DocumentTab(url: url, kind: .cbz, errorMessage: "CBZ 中没有可显示的图片。", tempDirectory: temp)
        }
        let document = PDFDocument()
        for image in images {
            guard let page = PDFPage(image: image) else { continue }
            document.insert(page, at: document.pageCount)
        }
        return DocumentTab(url: url, kind: .cbz, pdfDocument: document, tempDirectory: temp)
    }

    private func makeEPUBTab(url: URL) -> DocumentTab {
        guard let temp = makeTemporaryDirectory(for: url) else {
            return DocumentTab(url: url, kind: .epub, errorMessage: "无法创建临时目录。")
        }
        guard let staged = stageArchive(url, in: temp), unzip(staged, to: temp), let chapter = EPUBParser.firstChapter(in: temp) else {
            return DocumentTab(url: url, kind: .epub, errorMessage: "无法解析 EPUB 目录。", tempDirectory: temp)
        }
        return DocumentTab(url: url, kind: .epub, webPageURL: chapter, tempDirectory: temp)
    }

    private func makeTemporaryDirectory(for url: URL) -> URL? {
        let name = "SmartPDFPro-" + UUID().uuidString
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    private func stageArchive(_ url: URL, in directory: URL) -> URL? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let staged = directory.appendingPathComponent("source." + url.pathExtension)
        do {
            try data.write(to: staged, options: .atomic)
            return staged
        } catch {
            return nil
        }
    }

    private func unzip(_ archive: URL, to destination: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-o", "-qq", archive.path, "-d", destination.path]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

private final class EPUBParser: NSObject, XMLParserDelegate {
    private var rootFilePath: String?
    private var manifest: [String: String] = [:]
    private var spine: [String] = []
    private var currentElement = ""
    private var currentAttributes: [String: String] = [:]
    private var isRootFile = false

    static func firstChapter(in directory: URL) -> URL? {
        let container = directory.appendingPathComponent("META-INF/container.xml")
        guard let parser = XMLParser(contentsOf: container) else { return nil }
        let delegate = EPUBParser()
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.rootFilePath else { return nil }
        let opf = directory.appendingPathComponent(root)
        guard let opfParser = XMLParser(contentsOf: opf) else { return nil }
        let opfDelegate = EPUBParser()
        opfDelegate.rootFilePath = root
        opfParser.delegate = opfDelegate
        guard opfParser.parse(), let firstID = opfDelegate.spine.first, let href = opfDelegate.manifest[firstID] else {
            return nil
        }
        return opf.deletingLastPathComponent().appendingPathComponent(href)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = localName(elementName)
        currentAttributes = attributeDict
        if currentElement == "rootfile" {
            rootFilePath = attributeDict["full-path"]
            isRootFile = true
        } else if currentElement == "item" {
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                manifest[id] = href
            }
        } else if currentElement == "itemref" {
            if let idref = attributeDict["idref"] {
                spine.append(idref)
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        currentElement = ""
        currentAttributes = [:]
        if localName(elementName) == "rootfile" { isRootFile = false }
    }

    private func localName(_ name: String) -> String {
        name.components(separatedBy: ":").last ?? name
    }
}
