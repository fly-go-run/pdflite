import AppKit
import XCTest

/// The selection card sits above the selection, aligned to where it starts, so it never covers
/// the text the reader reads next; it flips below only when there's no room above.
final class SelectionPanelPlacementTests: XCTestCase {
    private let size = NSSize(width: 300, height: 44)
    private let viewport = NSRect(x: 0, y: 0, width: 1200, height: 800)

    func testSitsAboveSelectionAlignedToItsStart() {
        let selection = NSRect(x: 100, y: 300, width: 900, height: 80)
        let origin = SelectionPanelController.panelOrigin(
            size: size, selection: selection, startX: 420, bounds: viewport)
        XCTAssertEqual(origin.x, 420)
        XCTAssertEqual(origin.y, selection.maxY + 6)
    }

    func testFlipsBelowWhenNoRoomAbove() {
        let selection = NSRect(x: 100, y: 700, width: 900, height: 80)
        let origin = SelectionPanelController.panelOrigin(
            size: size, selection: selection, startX: 420, bounds: viewport)
        XCTAssertEqual(origin.y, selection.minY - size.height - 6)
    }

    func testClampedInsideViewport() {
        let selection = NSRect(x: 1000, y: 300, width: 190, height: 20)
        let origin = SelectionPanelController.panelOrigin(
            size: size, selection: selection, startX: 1100, bounds: viewport)
        XCTAssertEqual(origin.x, viewport.maxX - size.width - 4)
    }

    func testFallsBackToSelectionLeftEdgeWithoutStart() {
        let selection = NSRect(x: 100, y: 300, width: 900, height: 80)
        let origin = SelectionPanelController.panelOrigin(
            size: size, selection: selection, startX: nil, bounds: viewport)
        XCTAssertEqual(origin.x, 100)
    }
}
