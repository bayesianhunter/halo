// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// Which combinations can paste the clip queue's next copy, how they are written, and how the choice is saved.
final class PasteShortcutTests: XCTestCase {
    let v: UInt16 = 9

    func testACombinationNeedsTwoModifiersThatDoNotType() {
        XCTAssertTrue(KeyCombo(key: v, modifiers: [.control, .option]).allowed)
        XCTAssertTrue(KeyCombo(key: v, modifiers: [.option, .command]).allowed)
        XCTAssertTrue(KeyCombo(key: v, modifiers: [.shift, .command]).allowed)
        XCTAssertTrue(KeyCombo(key: v, modifiers: [.control, .shift]).allowed)
        XCTAssertFalse(KeyCombo(key: v, modifiers: [.command]).allowed, "⌘V would take paste itself from every app")
        XCTAssertFalse(KeyCombo(key: v, modifiers: [.control]).allowed, "⌃C interrupts in Terminal")
        XCTAssertFalse(KeyCombo(key: v, modifiers: [.option]).allowed, "⌥ types accented letters")
        XCTAssertFalse(KeyCombo(key: v, modifiers: [.option, .shift]).allowed, "so does ⌥⇧")
        XCTAssertFalse(KeyCombo(key: v, modifiers: [.shift]).allowed, "⇧V types a capital V")
        XCTAssertFalse(KeyCombo(key: v, modifiers: []).allowed)
    }

    func testModifiersAreWrittenInMenuOrder() {
        XCTAssertEqual(KeyCombo.Modifiers([.command, .shift, .option, .control]).symbols, "⌃⌥⇧⌘")
        XCTAssertEqual(KeyCombo.Modifiers([.command, .option]).symbols, "⌥⌘")
    }

    func testEveryChoiceSurvivesSaving() throws {
        for shortcut in [PasteShortcut.standard, .none, .custom(KeyCombo(key: 40, modifiers: [.control, .shift]))] {
            let data = try JSONEncoder().encode(shortcut)
            XCTAssertEqual(try JSONDecoder().decode(PasteShortcut.self, from: data), shortcut)
        }
    }

    func testASavedCombinationTheRulesNoLongerAllowGoesBackToStandard() {
        let allowed = PasteShortcut.custom(KeyCombo(key: v, modifiers: [.control, .shift]))
        XCTAssertEqual(allowed.validated, allowed)
        XCTAssertEqual(PasteShortcut.custom(KeyCombo(key: v, modifiers: [.option])).validated, .standard)
        XCTAssertEqual(PasteShortcut.none.validated, .none)
        XCTAssertEqual(PasteShortcut.standard.validated, .standard)
    }
}
