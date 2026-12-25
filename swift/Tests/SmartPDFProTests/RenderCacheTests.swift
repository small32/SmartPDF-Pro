import AppKit
import Foundation
import PDFKit
import Testing
@testable import SmartPDFPro

@Suite("渲染缓存 LRU 淘汰")
struct RenderCacheTests {
    @Test func defaultBudgetsMatchDesign() {
        #expect(RenderLayer.document.defaultItemLimit + RenderLayer.thumbnail.defaultItemLimit == 32)
        #expect(
            RenderLayer.document.defaultPixelBudget + RenderLayer.thumbnail.defaultPixelBudget
                == 24_000_000
        )
        #expect(RenderLayer.document.defaultPixelBudget == 20_000_000)
        #expect(RenderLayer.thumbnail.defaultPixelBudget == 4_000_000)
    }

    @Test func evictsLeastRecentlyUsedByItemCount() {
        let cache = LRUPageCache<Int>(itemLimit: 3, pixelBudget: 10_000_000)
        cache.setValue(1, forKey: "a", pixels: 100)
        cache.setValue(2, forKey: "b", pixels: 100)
        cache.setValue(3, forKey: "c", pixels: 100)
        _ = cache.value(forKey: "a") // a 变为最近使用
        cache.setValue(4, forKey: "d", pixels: 100)
        #expect(cache.value(forKey: "a") == 1)
        #expect(cache.value(forKey: "b") == nil)
        #expect(cache.value(forKey: "c") == 3)
        #expect(cache.value(forKey: "d") == 4)
        #expect(cache.count == 3)
        #expect(cache.evictedCount == 1)
    }

    @Test func evictsByPixelBudget() {
        let cache = LRUPageCache<Int>(itemLimit: 100, pixelBudget: 1_000_000)
        cache.setValue(1, forKey: "a", pixels: 400_000)
        cache.setValue(2, forKey: "b", pixels: 400_000)
        cache.setValue(3, forKey: "c", pixels: 400_000) // 1.2M > 1M，淘汰最旧的 a
        #expect(cache.value(forKey: "a") == nil)
        #expect(cache.usedPixelCount == 800_000)
        #expect(cache.count == 2)
    }

    @Test func overwritingSameKeyReplacesInsteadOfDoubling() {
        let cache = LRUPageCache<Int>(itemLimit: 2, pixelBudget: 1_000)
        cache.setValue(1, forKey: "a", pixels: 500)
        cache.setValue(2, forKey: "a", pixels: 600)
        #expect(cache.count == 1)
        #expect(cache.usedPixelCount == 600)
        #expect(cache.evictedCount == 0)
    }

    @Test func oversizedEntryCannotExceedPixelBudget() {
        let cache = LRUPageCache<Int>(itemLimit: 2, pixelBudget: 1_000)
        cache.setValue(1, forKey: "a", pixels: 400)
        cache.setValue(2, forKey: "big", pixels: 50_000)
        #expect(cache.count == 1)
        #expect(cache.usedPixelCount == 1_000)
        #expect(cache.value(forKey: "a") == nil)
        #expect(cache.value(forKey: "big") == 2)
    }

    @Test func hitAndMissCounters() {
        let cache = LRUPageCache<Int>(itemLimit: 4, pixelBudget: 1_000)
        cache.setValue(1, forKey: "a", pixels: 10)
        _ = cache.value(forKey: "a")
        _ = cache.value(forKey: "a")
        _ = cache.value(forKey: "missing")
        let stats = cache.stats()
        #expect(stats.hitCount == 2)
        #expect(stats.missCount == 1)
    }

    @Test func layersEvictIndependently() {
        let image = NSImage()
        let cache = RenderCache(
            itemLimits: [.document: 2, .thumbnail: 1],
            pixelBudgets: [.document: 1_000_000, .thumbnail: 100_000]
        )
        cache.setImage(image, layer: .document, key: "doc|1", pixels: 500_000)
        cache.setImage(image, layer: .document, key: "doc|2", pixels: 400_000)
        cache.setImage(image, layer: .thumbnail, key: "thumb|1", pixels: 60_000)
        // 缩略图层再放一条 → 缩略图层超条数，淘汰 thumb|1，正文层不受影响。
        cache.setImage(image, layer: .thumbnail, key: "thumb|2", pixels: 60_000)
        #expect(cache.image(layer: .document, key: "doc|1") != nil)
        #expect(cache.image(layer: .document, key: "doc|2") != nil)
        #expect(cache.image(layer: .thumbnail, key: "thumb|1") == nil)
        #expect(cache.image(layer: .thumbnail, key: "thumb|2") != nil)
        #expect(cache.stats(layer: .document).evictedCount == 0)
        #expect(cache.stats(layer: .thumbnail).evictedCount == 1)
    }

    @Test func removeAllByDocumentPrefixAffectsBothLayers() {
        let image = NSImage()
        let cache = RenderCache()
        let docA = UUID()
        let docB = UUID()
        cache.setImage(image, layer: .document, key: "\(docA.uuidString)|document|0", pixels: 100)
        cache.setImage(image, layer: .thumbnail, key: "\(docA.uuidString)|thumbnail|0", pixels: 100)
        cache.setImage(image, layer: .thumbnail, key: "\(docB.uuidString)|thumbnail|1", pixels: 100)
        cache.removeAll(documentID: docA)
        #expect(cache.image(layer: .document, key: "\(docA.uuidString)|document|0") == nil)
        #expect(cache.image(layer: .thumbnail, key: "\(docA.uuidString)|thumbnail|0") == nil)
        #expect(cache.image(layer: .thumbnail, key: "\(docB.uuidString)|thumbnail|1") != nil)
    }
}

@Suite("渲染缓存共享实例", .serialized)
struct SharedRenderCacheTests {
    @MainActor @Test func memoryWarningClearsAllLayers() {
        // 使用独立实例验证与共享实例同一份 handleMemoryWarning 逻辑，避免并行测试套件
        // 正在等待后台缓存发布时被模拟内存警告清空共享缓存，造成假阴性。
        let cache = RenderCache()
        let image = NSImage()
        cache.setImage(image, layer: .document, key: UUID().uuidString + "|document|0", pixels: 10)
        cache.setImage(image, layer: .thumbnail, key: UUID().uuidString + "|thumbnail|0", pixels: 10)
        #expect(cache.stats(layer: .document).count == 1 && cache.stats(layer: .thumbnail).count == 1)
        cache.handleMemoryWarning()
        #expect(cache.stats(layer: .document).count == 0)
        #expect(cache.stats(layer: .thumbnail).count == 0)
        #expect(cache.stats(layer: .document).usedPixels == 0)
    }

    @MainActor @Test func cacheKeyIncludesDocumentPageGeometryAndTarget() {
        let doc = UUID()
        let bounds = CGSize(width: 595, height: 842)
        let keyA = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: doc, pageIndex: 3,
            pageBounds: bounds, rotation: 0, size: CGSize(width: 110, height: 150)
        )
        let keySame = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: doc, pageIndex: 3,
            pageBounds: bounds, rotation: 0, size: CGSize(width: 110, height: 150)
        )
        let keyRotated = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: doc, pageIndex: 3,
            pageBounds: bounds, rotation: 90, size: CGSize(width: 110, height: 150)
        )
        let keyOtherDoc = BackgroundPageStore.cacheKey(
            layer: .thumbnail, documentID: UUID(), pageIndex: 3,
            pageBounds: bounds, rotation: 0, size: CGSize(width: 110, height: 150)
        )
        let keyOtherLayer = BackgroundPageStore.cacheKey(
            layer: .document, documentID: doc, pageIndex: 3,
            pageBounds: bounds, rotation: 0, size: CGSize(width: 110, height: 150)
        )
        #expect(keyA == keySame)
        #expect(keyA != keyRotated)
        #expect(keyA != keyOtherDoc)
        #expect(keyA != keyOtherLayer)
        #expect(keyA.hasPrefix(doc.uuidString + "|"))
    }

    @Test func memoryPressureMonitorTargetsSharedCache() {
        #expect(RenderCache.isMonitoringSharedCache)
    }

    @Test func presentationPixelBoxReachesDocumentTier() {
        let size = BackgroundPageRenderer.contentTargetSize(
            pageBounds: CGSize(width: 612, height: 792), rotation: 0,
            maxPixelSize: PresentationPageView.maxPixelSize
        )
        #expect(size == CGSize(width: 2448, height: 3168))
        #expect(Int(size.width) * Int(size.height) <= RenderLayer.document.perPagePixelLimit)
    }

    @MainActor @Test func pageInvalidationDropsAnnotatedCompositeCache() throws {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        pdf.beginPDFPage(nil)
        pdf.endPDFPage()
        pdf.closePDF()
        let document = try #require(PDFDocument(data: data as Data))
        let page = try #require(document.page(at: 0))
        let note = PDFAnnotation(bounds: NSRect(x: 10, y: 10, width: 40, height: 20), forType: .square, withProperties: nil)
        note.color = .red
        page.addAnnotation(note)
        let documentID = UUID()
        defer { AnnotatedPageRenderer.shared.removeAll(documentID: documentID) }
        let pixelSize = CGSize(width: 200, height: 100)

        let first = try #require(AnnotatedPageRenderer.shared.image(
            documentID: documentID, revision: 1, pageIndex: 0, page: page, pixelSize: pixelSize
        ))
        let cached = try #require(AnnotatedPageRenderer.shared.image(
            documentID: documentID, revision: 1, pageIndex: 0, page: page, pixelSize: pixelSize
        ))
        #expect(first === cached)

        PageRenderer.shared.invalidate(documentID: documentID)
        let rebuilt = try #require(AnnotatedPageRenderer.shared.image(
            documentID: documentID, revision: 1, pageIndex: 0, page: page, pixelSize: pixelSize
        ))
        #expect(rebuilt !== first)
    }
}