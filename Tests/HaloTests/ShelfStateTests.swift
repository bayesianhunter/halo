// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// When the clip queue's tag and shelf show.
final class ShelfStateTests: XCTestCase {
    var state = ShelfState()
    var presentation = ShelfState.Presentation.collapsed

    func update(batch: Int?, pending: Int, entries: Int? = nil) -> Bool {
        state.update(nextBatch: batch, pending: pending, entries: entries ?? pending, presentation: &presentation)
    }

    func testTheTagShowsFromARunsSecondCopyUntilItIsUsedUp() {
        XCTAssertFalse(update(batch: 1, pending: 1), "a single copy and ⌘V never bring it up")
        XCTAssertTrue(update(batch: 1, pending: 2))
        XCTAssertTrue(update(batch: 1, pending: 1), "it stays while the run is pasted out")
        XCTAssertFalse(update(batch: nil, pending: 0, entries: 2))
    }

    func testANewRunStartsHiddenAgain() {
        XCTAssertTrue(update(batch: 1, pending: 2))
        XCTAssertFalse(update(batch: 2, pending: 1, entries: 3))
        XCTAssertTrue(update(batch: 2, pending: 2, entries: 4))
    }

    func testAPinnedShelfClosesOnceItsRunIsPastedOut() {
        presentation = .pinned
        XCTAssertTrue(update(batch: 1, pending: 1))
        XCTAssertFalse(update(batch: nil, pending: 0, entries: 1))
        XCTAssertEqual(presentation, .collapsed)
    }

    func testAShelfPinnedWithNothingToPasteStaysOpen() {
        presentation = .pinned
        XCTAssertTrue(update(batch: nil, pending: 0, entries: 2), "opened from the menu, it shows earlier copies")
        XCTAssertTrue(update(batch: nil, pending: 0, entries: 2))
        XCTAssertEqual(presentation, .pinned)
    }

    func testAPreviewShowsWhateverIsThere() {
        presentation = .preview
        XCTAssertTrue(update(batch: nil, pending: 0, entries: 1))
        XCTAssertFalse(update(batch: nil, pending: 0, entries: 0))
    }
}
