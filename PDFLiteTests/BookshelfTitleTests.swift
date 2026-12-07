import XCTest

final class BookshelfTitleTests: XCTestCase {
    func testDropsTrailingArxivId() {
        XCTAssertEqual(BookshelfTitle.clean("DeepSeek-V3 Technical Report [2412.19437v2]"),
                       "DeepSeek-V3 Technical Report")
        XCTAssertEqual(BookshelfTitle.clean("FluidPD In-Place Elasticity [2610.06917]"),
                       "FluidPD In-Place Elasticity")
    }

    func testFileNameUnderscoresBecomeSpaces() {
        XCTAssertEqual(BookshelfTitle.clean("MiniMax_M4_Technical_Report"), "MiniMax M4 Technical Report")
    }

    func testLeavesOtherNamesAlone() {
        XCTAssertEqual(BookshelfTitle.clean("NVIDIA-Acknowledgement-Draft (1)"), "NVIDIA-Acknowledgement-Draft (1)")
        XCTAssertEqual(BookshelfTitle.clean("snake_case in a sentence"), "snake_case in a sentence")
        XCTAssertEqual(BookshelfTitle.clean("Notes [draft]"), "Notes [draft]")
    }
}
