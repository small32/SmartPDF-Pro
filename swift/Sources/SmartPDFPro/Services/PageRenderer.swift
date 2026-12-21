import AppKit
import Combine
import Foundation
import PDFKit

final class PageRenderer {
    static let shared = PageRenderer()

    private let cache = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var keysByDocument: [UUID: Set<String>] = [:]

    private init() {
        cache.countLimit = 64
    }

    static func cacheKey(for page: PDFPage, documentID: UUID, index: Int, size: CGSize) -> String {
        let bounds = PageGeometry.finiteSize(page.bounds(for: .cropBox).size)
        let rotation = Int(page.rotation) % 360
        let scale = PageGeometry.clampScale(1, for: bounds, maxSide: 2048, pixelBudget: 4_000_000)
        let target = CGSize(
            width: min(size.width, bounds.width * scale),
            height: min(size.height, bounds.height * scale)
        )
        return [
            documentID.uuidString,
            String(index),
            String(ObjectIdentifier(page).hashValue),
            "\(Int(bounds.width)),\(Int(bounds.height))",
            "\(rotation)",
            "\(Int(target.width))x\(Int(target.height))"
        ].joined(separator: "|")
    }

    func thumbnail(for page: PDFPage, documentID: UUID, index: Int, size: CGSize) -> NSImage {
        let bounds = PageGeometry.finiteSize(page.bounds(for: .cropBox).size)
        let rotation = Int(page.rotation) % 360
        let scale = PageGeometry.clampScale(1, for: bounds, maxSide: 2048, pixelBudget: 4_000_000)
        let target = CGSize(
            width: min(size.width, bounds.width * scale),
            height: min(size.height, bounds.height * scale)
        )
        let key = Self.cacheKey(for: page, documentID: documentID, index: index, size: size)

        lock.lock()
        if let cached = cache.object(forKey: key as NSString) {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let image = page.thumbnail(of: target, for: .cropBox)
        lock.lock()
        cache.setObject(image, forKey: key as NSString)
        var keys = keysByDocument[documentID] ?? []
        keys.insert(key)
        keysByDocument[documentID] = keys
        lock.unlock()
        return image
    }

    func invalidate(documentID: UUID) {
        lock.lock()
        let keys = keysByDocument[documentID] ?? []
        for key in keys {
            cache.removeObject(forKey: key as NSString)
        }
        keysByDocument[documentID] = nil
        lock.unlock()
    }

    func clear() {
        lock.lock()
        cache.removeAllObjects()
        keysByDocument.removeAll()
        lock.unlock()
    }
}

final class ThumbnailStore: ObservableObject {
    static let shared = ThumbnailStore()

    @Published private(set) var images: [String: NSImage] = [:]

    private let lock = NSLock()
    private var pending: Set<String> = []
    private var generations: [UUID: Int] = [:]

    func image(for page: PDFPage, documentID: UUID, index: Int, size: CGSize) -> NSImage? {
        let key = PageRenderer.cacheKey(for: page, documentID: documentID, index: index, size: size)
        if let cached = images[key] {
            return cached
        }
        request(page: page, documentID: documentID, index: index, size: size, key: key)
        return nil
    }

    func request(page: PDFPage, documentID: UUID, index: Int, size: CGSize) {
        let key = PageRenderer.cacheKey(for: page, documentID: documentID, index: index, size: size)
        request(page: page, documentID: documentID, index: index, size: size, key: key)
    }

    func invalidate(documentID: UUID) {
        let prefix = documentID.uuidString + "|"
        lock.lock()
        generations[documentID, default: 0] += 1
        let stale = Array(images.keys.filter { $0.hasPrefix(prefix) })
        for key in stale {
            pending.remove(key)
        }
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for key in stale {
                self.images.removeValue(forKey: key)
            }
        }
    }

    private func request(page: PDFPage, documentID: UUID, index: Int, size: CGSize, key: String) {
        lock.lock()
        let generation = generations[documentID, default: 0]
        if pending.contains(key) || images[key] != nil {
            lock.unlock()
            return
        }
        pending.insert(key)
        lock.unlock()

        // PDFKit 对象不保证跨线程安全：异步调度，但在主线程渲染。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let image = PageRenderer.shared.thumbnail(
                for: page,
                documentID: documentID,
                index: index,
                size: size
            )
            self.lock.lock()
            self.pending.remove(key)
            guard self.generations[documentID, default: 0] == generation else {
                self.lock.unlock()
                return
            }
            self.images[key] = image
            self.lock.unlock()
        }
    }
}
