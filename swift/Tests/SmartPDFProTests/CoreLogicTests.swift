import XCTest
@testable import SmartPDFPro

final class CoreLogicTests: XCTestCase {
    func testVersionCompare() {
        XCTAssertTrue(VersionCompare.isNewer("0.6.1", than: "0.6.0"))
        XCTAssertFalse(VersionCompare.isNewer("0.6.0", than: "0.6.0"))
        XCTAssertFalse(VersionCompare.isNewer("0.5.9", than: "0.6.0"))
        XCTAssertFalse(VersionCompare.isNewer("0.6.0-beta.1", than: "0.6.0"))
    }

    func testNaturalSort() {
        let files = ["page10.png", "page2.png", "page1.png"]
        let sorted = files.sorted(by: NaturalSort.compare)
        XCTAssertEqual(sorted, ["page1.png", "page2.png", "page10.png"])
    }

    func testFinitePageSizeFallback() {
        let size = PageGeometry.finiteSize(CGSize(width: CGFloat.nan, height: -1))
        XCTAssertEqual(size.width, 612)
        XCTAssertEqual(size.height, 792)
    }

    func testRotationSnap() {
        XCTAssertEqual(PageGeometry.snappedRotation(60), 90)
        XCTAssertEqual(PageGeometry.snappedRotation(350), 0)
        XCTAssertEqual(PageGeometry.snappedRotation(180), 180)
    }

    func testRenderScaleClamp() {
        let scale = PageGeometry.clampScale(10, for: CGSize(width: 4000, height: 6000), maxSide: 2048, pixelBudget: 4_000_000)
        XCTAssertLessThanOrEqual(scale, 2048.0 / 6000.0)
    }

    func testDocumentKindRouting() {
        XCTAssertEqual(DocumentKind(pathExtension: "PDF"), .pdf)
        XCTAssertEqual(DocumentKind(pathExtension: "cbz"), .cbz)
        XCTAssertEqual(DocumentKind(pathExtension: "unknown"), .unsupported)
        XCTAssertFalse(DocumentKind(pathExtension: "djvu").isSupported)
    }
}
