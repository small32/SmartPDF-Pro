import AppKit
import Foundation
import ImageIO
import PDFKit

private enum CBZImageBudget {
    static let maxPages = 4096
    static let maxSide = 8192
    static let maxPixels = 16_000_000

    enum LoadResult {
        case image(NSImage)
        case tooLarge
        case unreadable
    }

    static func load(_ url: URL) -> LoadResult {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return .unreadable }
        guard width <= maxSide, height <= maxSide, width <= maxPixels / height else { return .tooLarge }
        guard let image = NSImage(contentsOf: url) else { return .unreadable }
        return .image(image)
    }
}

final class DocumentService {
    static let shared = DocumentService()

    /// 传入的 preferences 仅用于测试/调用方隔离；生产默认共享应用偏好。
    func makeTab(for url: URL, preferences: Preferences = Preferences.shared) -> DocumentTab {
        let tab = makeRawTab(for: url)
        preferences.applyViewSettings(to: tab)
        return tab
    }

    private func makeRawTab(for url: URL) -> DocumentTab {
        let kind = url.lastPathComponent.lowercased().hasSuffix(".fb2.zip") ? .fb2 : DocumentKind(pathExtension: url.pathExtension)
        let tab = DocumentTab(url: url, kind: kind)
        do {
            switch kind {
            case .pdf:
                let data = try Data(contentsOf: url)
                guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
                    tab.errorMessage = "无法打开 PDF 文件，文件可能损坏或已加密。"
                    return tab
                }
                let opened = DocumentTab(url: url, kind: kind, pdfDocument: document, sourceData: data)
                switch opened.signatureStatus.state {
                case .signed:
                    opened.notice = "文档包含数字签名，当前以只读方式打开；为避免签名失效，页面编辑、提取/合并与批注写入已禁用。如需编辑，可选择“创建未签名编辑副本…”。"
                case .unknown where !document.isEncrypted:
                    opened.notice = "无法确认文档是否包含数字签名，当前以只读保护方式打开；页面编辑、提取/合并与批注写入已禁用，也不提供未签名副本。“另存为 PDF 副本…”会保留原始文件字节。"
                case .unknown:
                    break
                case .unsigned:
                    break
                }
                return opened
            case .image, .svg:
                guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else {
                    tab.errorMessage = "无法读取图片。"
                    return tab
                }
                let document = PDFDocument()
                document.insert(page, at: 0)
                return DocumentTab(url: url, kind: kind, pdfDocument: document)
            case .cbz:
                let root = try DocumentArchive.extract(url)
                defer { try? FileManager.default.removeItem(at: root) }
                let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "tiff", "tif", "heic", "bmp", "webp"]
                let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
                    .filter { !$0.hasPrefix("__MACOSX/") && extensions.contains(($0 as NSString).pathExtension.lowercased()) }
                    .sorted(by: NaturalSort.compare)
                guard files.count <= CBZImageBudget.maxPages else {
                    tab.errorMessage = "CBZ 图片数量超过上限（\(CBZImageBudget.maxPages) 页）。"
                    return tab
                }
                let document = PDFDocument()
                for name in files {
                    switch CBZImageBudget.load(root.appendingPathComponent(name)) {
                    case .image(let image):
                        autoreleasepool {
                            guard let page = PDFPage(image: image) else { return }
                            document.insert(page, at: document.pageCount)
                        }
                    case .tooLarge:
                        tab.errorMessage = "CBZ 中包含超出像素上限的图片「\(name)」，已拒绝打开。"
                        return tab
                    case .unreadable:
                        continue
                    }
                }
                guard document.pageCount > 0 else {
                    tab.errorMessage = "CBZ 中没有可显示的图片。"
                    return tab
                }
                return DocumentTab(url: url, kind: kind, pdfDocument: document)
            case .epub:
                let root = try DocumentArchive.extract(url)
                tab.tempDirectory = root
                let book = try EPUBLibrary.load(rootURL: root)
                tab.epub = book
                tab.tocEntries = book.toc
                let saved = EPUBReadingPosition.savedChapterIndex(key: url.absoluteString) ?? 0
                tab.bookChapterIndex = min(max(saved, 0), max(book.chapters.count - 1, 0))
                tab.printURLs = book.chapters.map(\.fileURL)
                tab.webPageURL = tab.printURLs.first
            case .fb2:
                let source: URL
                if url.pathExtension.lowercased() == "zip" {
                    let extracted = try DocumentArchive.extract(url)
                    tab.tempDirectory = extracted
                    let files = try FileManager.default.subpathsOfDirectory(atPath: extracted.path)
                        .filter { !$0.hasPrefix("__MACOSX/") && $0.lowercased().hasSuffix(".fb2") }
                    guard files.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
                    source = extracted.appendingPathComponent(files[0])
                } else {
                    source = url
                }
                let book = try FB2Parser.parse(data: Data(contentsOf: source))
                tab.cleanupTempDirectory()
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SmartPDFPro-\(UUID())")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                tab.tempDirectory = folder
                let html = folder.appendingPathComponent("book.html")
                let exported = book.exportHTMLWithTOC()
                try exported.html.write(to: html, atomically: true, encoding: .utf8)
                tab.fb2 = book
                tab.tocEntries = exported.toc
                tab.printURLs = [html]
                tab.webPageURL = html
            case .mobi:
                let book = try MOBIReader.parse(data: Data(contentsOf: url, options: .mappedIfSafe))
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SmartPDFPro-\(UUID())")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                tab.tempDirectory = folder
                let annotated = MOBIHTMLTOC.extractAndAnnotate(book.html, fallbackTitle: tab.title)
                let html = folder.appendingPathComponent("book.html")
                try annotated.html.write(to: html, atomically: true, encoding: .utf8)
                tab.mobiHTML = annotated.html
                tab.tocEntries = annotated.toc
                tab.webPageURL = html
                tab.printURLs = [html]
                if !book.warnings.isEmpty { tab.notice = book.warnings.joined(separator: "；") }
            case .ofd, .xps:
                let root = try DocumentArchive.extract(url)
                defer { try? FileManager.default.removeItem(at: root) }
                var warnings: [String] = []
                let pdfData: Data
                if kind == .xps {
                    (pdfData, warnings) = try XPSReader.convert(root: root)
                } else {
                    let parsed = try OFDParser.parse(packageRoot: root, warnings: &warnings)
                    (pdfData, _) = try OFDRenderer.render(document: parsed, warnings: &warnings)
                }
                guard let document = PDFDocument(data: pdfData), document.pageCount > 0 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let converted = DocumentTab(url: url, kind: kind, pdfDocument: document, sourceData: pdfData)
                let issues = OFDRenderer.structuredIssues(from: warnings)
                converted.fidelityIssues = issues
                if !issues.isEmpty {
                    let categories = Set(issues.map(\.category)).sorted()
                    converted.notice = "\(kind.displayName) 部分内容已跳过或降级处理：共 \(issues.count) 条（\(categories.joined(separator: "、"))）。可在状态栏“保真报告”查看逐页明细并跳转核对。"
                }
                return converted
            case .unsupported:
                tab.webPageURL = url
                tab.notice = "Swift 版无法原生阅读 \(kind.displayName)，仅尝试系统快速查看。如无法预览，请使用 Rust 版或先转换为 PDF。"
            }
        } catch {
            tab.cleanupTempDirectory()
            tab.errorMessage = "无法打开 \(kind.displayName)：\(error.localizedDescription)"
        }
        return tab
    }
}
