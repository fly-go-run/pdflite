import CoreGraphics
import Foundation

/// Pure geometry and threshold math for the zoom-driven multi-column page overview grid.
/// Kept independent of AppKit/SwiftUI so zoom transitions and column sizing stay deterministic
/// and directly unit-testable.
enum OverviewGridLayout {
    static let minColumns = 3
    static let maxColumns = 8
    static let horizontalPadding: CGFloat = 24
    static let columnSpacing: CGFloat = 18
    static let verticalSpacing: CGFloat = 20
    static let defaultCardAspectRatio: CGFloat = 0.7727 // US Letter (612 / 792)

    /// Minimum page count required for zoom-out to automatically enter multi-column overview.
    static let minPagesForAutoOverview = 3
    /// Minimum page count required to manually open multi-column overview.
    static let minPagesForManualOverview = 2

    /// Width of each page card when displaying `columns` columns inside `viewportWidth`.
    static func cardWidth(forColumns columns: Int, viewportWidth: CGFloat) -> CGFloat {
        let clamped = max(minColumns, min(maxColumns, columns))
        let usable = max(120, viewportWidth - horizontalPadding * 2 - columnSpacing * CGFloat(clamped - 1))
        return floor(usable / CGFloat(clamped))
    }

    /// `PDFView.scaleFactor` below which zooming out smoothly transitions into the 3-column
    /// overview grid. Adapts automatically to both window width and PDF page width.
    static func enterThresholdScale(viewportWidth: CGFloat, pageWidth: CGFloat) -> CGFloat {
        guard viewportWidth > 200, pageWidth > 1 else { return 0.45 }
        let threeColWidth = cardWidth(forColumns: minColumns, viewportWidth: viewportWidth)
        let raw = (threeColWidth / pageWidth) * 0.95
        return min(max(raw, 0.28), 0.72)
    }

    /// Slightly above `enterThresholdScale` (hysteresis) so zooming back in exits cleanly
    /// without bouncing across the boundary.
    static func exitThresholdScale(viewportWidth: CGFloat, pageWidth: CGFloat) -> CGFloat {
        enterThresholdScale(viewportWidth: viewportWidth, pageWidth: pageWidth) * 1.12
    }

    /// Minimum virtual scale supported inside overview mode (corresponds to `maxColumns`).
    static func minOverviewScale(viewportWidth: CGFloat, pageWidth: CGFloat) -> CGFloat {
        guard viewportWidth > 200, pageWidth > 1 else { return 0.12 }
        let maxColCardWidth = cardWidth(forColumns: maxColumns, viewportWidth: viewportWidth)
        return max(0.08, (maxColCardWidth / pageWidth) * 0.85)
    }

    /// Default virtual scale when the user opens overview manually from the toolbar or menu
    /// (targets a balanced 4-column layout on standard desktop widths, 3 on narrow windows).
    static func defaultManualScale(viewportWidth: CGFloat, pageWidth: CGFloat) -> CGFloat {
        guard viewportWidth > 200, pageWidth > 1 else { return 0.40 }
        let preferredCols = viewportWidth >= 1480 ? 5 : (viewportWidth >= 960 ? 4 : 3)
        let width = cardWidth(forColumns: preferredCols, viewportWidth: viewportWidth)
        return min(enterThresholdScale(viewportWidth: viewportWidth, pageWidth: pageWidth) * 0.92,
                   max(minOverviewScale(viewportWidth: viewportWidth, pageWidth: pageWidth), width / pageWidth))
    }

    /// Map a virtual overview zoom scale to a column count in `minColumns...maxColumns`.
    /// Smaller scale -> narrower target card -> more columns.
    static func columnCount(forScale scale: CGFloat, viewportWidth: CGFloat, pageWidth: CGFloat) -> Int {
        guard viewportWidth > 200, pageWidth > 1, scale > 0 else { return 4 }
        let desiredCardWidth = max(80, pageWidth * scale)
        let usable = max(120, viewportWidth - horizontalPadding * 2)
        let raw = Int(floor((usable + columnSpacing) / (desiredCardWidth + columnSpacing)))
        return min(max(raw, minColumns), maxColumns)
    }

    /// Virtual scale corresponding to a specific column count (used by +/- step buttons in
    /// overview mode so each click cleanly steps column count by 1).
    static func scale(forColumns columns: Int, viewportWidth: CGFloat, pageWidth: CGFloat) -> CGFloat {
        guard viewportWidth > 200, pageWidth > 1 else { return 0.40 }
        let clamped = max(minColumns, min(maxColumns, columns))
        let targetWidth = cardWidth(forColumns: clamped, viewportWidth: viewportWidth)
        return max(minOverviewScale(viewportWidth: viewportWidth, pageWidth: pageWidth),
                   targetWidth / pageWidth)
    }

    /// Quantized render pixel width bucket so minor window resizes reuse cached page bitmaps
    /// instead of re-rasterizing every visible card on every pixel.
    static func quantizedRenderPixelWidth(cardPointWidth: CGFloat, backingScale: CGFloat) -> Int {
        let raw = max(160, cardPointWidth * max(1, backingScale))
        let buckets = [240, 360, 520, 720, 960]
        return buckets.first(where: { CGFloat($0) >= raw }) ?? 960
    }
}
