// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// The paste window rules: paste where the focus is, even into a floating panel; other levels floating over the
/// target do not stop it; only a same-level window in front of the target, or the target gone, refuses.
final class PasteWindowTests: XCTestCase {
    // Front to back, as the window server lists them: a palette (level 3) over two documents (level 0).
    private let document: UInt32 = 10, other: UInt32 = 11, palette: UInt32 = 20, sheet: UInt32 = 30, tooltip: UInt32 = 40
    private var withPalette: [PasteWindow.Listed] { [(palette, 3), (document, 0), (other, 0)] }
    private func noSheets() -> [UInt32] { [] }

    func testAFocusedFloatingPanelTakesThePaste() {
        XCTAssertNil(PasteWindow.refusal(target: palette, windows: withPalette, sheets: noSheets))
    }

    func testAPaletteOverTheDocumentDoesNotStopIt() {
        XCTAssertNil(PasteWindow.refusal(target: document, windows: withPalette, sheets: noSheets))
    }

    func testAWindowBehindAnotherOfItsLevelIsRefused() {
        XCTAssertEqual(PasteWindow.refusal(target: other, windows: withPalette, sheets: noSheets), "window not in front")
    }

    func testTooltipsAndMenusAtOtherLevelsDoNotMatter() {
        let withTooltip: [PasteWindow.Listed] = [(tooltip, 101)] + withPalette
        XCTAssertNil(PasteWindow.refusal(target: document, windows: withTooltip, sheets: noSheets))
    }

    func testATargetThatLeftTheScreenIsRefused() {
        XCTAssertEqual(PasteWindow.refusal(target: document, windows: [(other, 0)], sheets: noSheets), "window not on screen")
        XCTAssertNotNil(PasteWindow.refusal(target: document, windows: [], sheets: noSheets))
    }

    func testASheetInFrontCountsAsItsWindow() {
        let windows: [PasteWindow.Listed] = [(sheet, 0), (document, 0)]
        XCTAssertNil(PasteWindow.refusal(target: document, windows: windows) { [sheet] })
        XCTAssertNotNil(PasteWindow.refusal(target: document, windows: windows, sheets: noSheets),
                        "without the accessibility link the sheet is another window")
        XCTAssertNil(PasteWindow.refusal(target: document, windows: [(sheet, 8), (palette, 3), (document, 0)], sheets: noSheets))
    }

    func testSheetsAreAskedForOnlyWhenNeeded() {
        var asked = false
        XCTAssertNil(PasteWindow.refusal(target: document, windows: withPalette) { asked = true; return [] })
        XCTAssertFalse(asked)
    }

    func testSeveralLevels() {
        XCTAssertTrue(PasteWindow.severalLevels(withPalette))
        XCTAssertFalse(PasteWindow.severalLevels([(document, 0), (other, 0)]))
        XCTAssertFalse(PasteWindow.severalLevels([]))
    }
}
