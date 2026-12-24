import CoreGraphics
import Foundation

enum PageGeometry {
    static let fallbackWidth: CGFloat = 612
    static let fallbackHeight: CGFloat = 792

    static func finiteSize(_ size: CGSize) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return CGSize(width: fallbackWidth, height: fallbackHeight)
        }
        return size
    }

    static func snappedRotation(_ rotation: Int) -> Int {
        ((rotation % 360 + 360) % 360 + 45) / 90 * 90 % 360
    }

    static func clampScale(_ scale: CGFloat, for size: CGSize, maxSide: CGFloat, pixelBudget: Int) -> CGFloat {
        let safeSize = finiteSize(size)
        let dimensionLimit = maxSide / max(safeSize.width, safeSize.height)
        let budgetLimit = sqrt(CGFloat(pixelBudget) / (safeSize.width * safeSize.height))
        return min(scale.isFinite && scale > 0 ? scale : 1, dimensionLimit, budgetLimit)
    }
}
