import AppKit
import Foundation

/// 渲染层：正文层与缩略图层各自独立淘汰，预算互不挤占。
/// 默认合计 32 项、2400 万像素，与 Rust 版（正文 2000 万 + 缩略图 400 万）一致，可通过 init 配置。
enum RenderLayer: String, CaseIterable, Sendable {
    case document
    case thumbnail

    var defaultItemLimit: Int { 16 }

    var defaultPixelBudget: Int {
        switch self {
        case .document: return 20_000_000
        case .thumbnail: return 4_000_000
        }
    }

    /// 单页允许占用的最大像素数。正文层允许单页最高约 1200 万像素（Letter 200% Retina
    /// 需约 776 万像素）；层总预算仍由 `defaultPixelBudget` 约束。缩略图沿用预算的 1/8。
    var perPagePixelLimit: Int {
        switch self {
        case .document: return 12_000_000
        case .thumbnail: return defaultPixelBudget / 8
        }
    }
}

struct RenderCacheStats: Equatable {
    var count: Int
    var usedPixels: Int
    var itemLimit: Int
    var pixelBudget: Int
    var hitCount: Int
    var missCount: Int
    var evictedCount: Int
}

/// 通用线程安全 LRU 缓存：条数与像素双约束，命中更新访问顺序，超限淘汰最久未使用项。
/// 线程安全策略：所有状态由内部 NSLock 保护，可在任意线程调用。
final class LRUPageCache<V> {
    private struct Entry {
        let value: V
        let pixels: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    /// LRU 顺序：最旧在前，最近使用在后。
    private var order: [String] = []
    private var usedPixels = 0

    let itemLimit: Int
    let pixelBudget: Int
    private(set) var hitCount = 0
    private(set) var missCount = 0
    private(set) var evictedCount = 0

    init(itemLimit: Int, pixelBudget: Int) {
        precondition(itemLimit > 0 && pixelBudget > 0, "LRU 上限与预算必须为正")
        self.itemLimit = itemLimit
        self.pixelBudget = pixelBudget
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return order.count
    }

    var usedPixelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return usedPixels
    }

    /// 读取命中会把该键标记为最近使用。
    func value(forKey key: String) -> V? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else {
            missCount += 1
            return nil
        }
        hitCount += 1
        touch(key)
        return entry.value
    }

    func setValue(_ value: V, forKey key: String, pixels: Int) {
        lock.lock()
        defer { lock.unlock() }
        let cost = min(max(0, pixels), pixelBudget)
        removeUnlocked(key)
        while order.count >= itemLimit || usedPixels + cost > pixelBudget {
            guard let oldest = order.first else { break }
            order.removeFirst()
            releaseUnlocked(oldest)
            evictedCount += 1
        }
        entries[key] = Entry(value: value, pixels: cost)
        order.append(key)
        usedPixels += cost
    }

    func removeValue(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        removeUnlocked(key)
    }

    func removeAll(matching predicate: (String) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        for key in order where predicate(key) {
            removeUnlocked(key)
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        order.removeAll()
        usedPixels = 0
    }

    func stats() -> RenderCacheStats {
        lock.lock()
        defer { lock.unlock() }
        return RenderCacheStats(
            count: order.count,
            usedPixels: usedPixels,
            itemLimit: itemLimit,
            pixelBudget: pixelBudget,
            hitCount: hitCount,
            missCount: missCount,
            evictedCount: evictedCount
        )
    }

    // 调用方必须持有锁。

    private func touch(_ key: String) {
        guard let index = order.firstIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }

    private func removeUnlocked(_ key: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        usedPixels -= entry.pixels
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
    }

    private func releaseUnlocked(_ key: String) {
        if let entry = entries.removeValue(forKey: key) {
            usedPixels -= entry.pixels
        }
    }
}

/// 双层渲染缓存（正文层 / 缩略图层）。键约定以 "<documentUUID>|" 开头，便于按文档失效。
final class RenderCache {
    static let shared: RenderCache = {
        let cache = RenderCache()
        cache.installMemoryPressureMonitor()
        return cache
    }()

    private let lock = NSLock()
    private var caches: [RenderLayer: LRUPageCache<NSImage>]
    private static var memoryPressureSource: DispatchSourceMemoryPressure?
    private static weak var memoryPressureTarget: RenderCache?
    static var isMonitoringSharedCache: Bool { memoryPressureTarget === shared }

    init(
        itemLimits: [RenderLayer: Int]? = nil,
        pixelBudgets: [RenderLayer: Int]? = nil
    ) {
        var layers: [RenderLayer: LRUPageCache<NSImage>] = [:]
        for layer in RenderLayer.allCases {
            layers[layer] = LRUPageCache<NSImage>(
                itemLimit: itemLimits?[layer] ?? layer.defaultItemLimit,
                pixelBudget: pixelBudgets?[layer] ?? layer.defaultPixelBudget
            )
        }
        caches = layers
    }

    func image(layer: RenderLayer, key: String) -> NSImage? {
        cache(for: layer).value(forKey: key)
    }

    func setImage(_ image: NSImage, layer: RenderLayer, key: String, pixels: Int) {
        cache(for: layer).setValue(image, forKey: key, pixels: pixels)
    }

    func removeValue(layer: RenderLayer, key: String) {
        cache(for: layer).removeValue(forKey: key)
    }

    /// 移除某文档在两层缓存中的全部条目。
    func removeAll(documentID: UUID) {
        let prefix = documentID.uuidString + "|"
        lock.lock()
        let targets = Array(caches.values)
        lock.unlock()
        for cache in targets {
            cache.removeAll(matching: { $0.hasPrefix(prefix) })
        }
    }

    func clear() {
        lock.lock()
        let targets = Array(caches.values)
        lock.unlock()
        for cache in targets {
            cache.removeAll()
        }
    }

    func stats(layer: RenderLayer) -> RenderCacheStats {
        cache(for: layer).stats()
    }

    /// 内存警告 / 内存压力时清空两层缓存。
    func handleMemoryWarning() {
        clear()
    }

    private func cache(for layer: RenderLayer) -> LRUPageCache<NSImage> {
        lock.lock()
        defer { lock.unlock() }
        return caches[layer]!
    }

    private func installMemoryPressureMonitor() {
        Self.lockShared.once {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue(label: "com.smartpdf.cache.memoryPressure")
            )
            source.setEventHandler { self.handleMemoryWarning() }
            source.resume()
            Self.memoryPressureTarget = self
            Self.memoryPressureSource = source
        }
    }

    private static let lockShared = OnceToken()
}

/// 极简 once 语义，避免依赖额外库。
final class OnceToken {
    private let lock = NSLock()
    private var done = false

    func once(_ block: () -> Void) {
        lock.lock()
        let first = !done
        if first { done = true }
        lock.unlock()
        if first { block() }
    }
}