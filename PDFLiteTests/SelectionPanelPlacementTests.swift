import AppKit
import XCTest

final class SelectionPanelPlacementTests: XCTestCase {
    private let size = NSSize(width: 186, height: 32)
    private let viewport = NSRect(x: 0, y: 0, width: 1200, height: 800)

    private func frame(_ selection: NSRect, first: CGFloat, last: CGFloat) -> NSRect {
        let anchor = SelectionPanelAnchor(bounds: selection, firstLineMidX: first, lastLineMidX: last)
        let origin = SelectionPanelController.panelOrigin(size: size, anchor: anchor, bounds: viewport)
        return NSRect(origin: origin, size: size)
    }

    func testCentersOnFirstLineInsteadOfWholeParagraph() {
        let selection = NSRect(x: 100, y: 300, width: 900, height: 80)
        let menu = frame(selection, first: 720, last: 210)
        XCTAssertEqual(menu.midX, 720)
        XCTAssertEqual(menu.minY, selection.maxY + 7)
    }

    func testFlipsBelowAndCentersOnLastLineWhenNoRoomAbove() {
        let selection = NSRect(x: 100, y: 700, width: 900, height: 80)
        let menu = frame(selection, first: 720, last: 210)
        XCTAssertEqual(menu.midX, 210)
        XCTAssertEqual(menu.maxY, selection.minY - 7)
    }

    func testClampedAtBothViewportEdges() {
        let right = NSRect(x: 1140, y: 300, width: 50, height: 20)
        XCTAssertEqual(frame(right, first: 1165, last: 1165).maxX, viewport.maxX - 4)
        let left = NSRect(x: 10, y: 300, width: 50, height: 20)
        XCTAssertEqual(frame(left, first: 35, last: 35).minX, viewport.minX + 4)
    }

    func testUsesLessObstructedSideWhenSelectionFillsViewport() {
        let selection = NSRect(x: 100, y: -80, width: 900, height: 860)
        let menu = frame(selection, first: 720, last: 210)
        XCTAssertEqual(menu.midX, 720)
        XCTAssertEqual(menu.maxY, viewport.maxY - 4)
    }
}
