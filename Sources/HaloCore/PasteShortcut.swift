// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A key and the modifiers held with it, as the person recorded it: the key is the physical key (a virtual key code),
/// so it stays the same key when the keyboard layout changes.
public struct KeyCombo: Codable, Equatable, Hashable {
    public struct Modifiers: OptionSet, Codable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let control = Modifiers(rawValue: 1)
        public static let option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)

        /// In the order macOS writes them in menus.
        public var symbols: String {
            [(Self.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { contains($0.0) }.map(\.1).joined()
        }
    }

    public var key: UInt16
    public var modifiers: Modifiers

    public init(key: UInt16, modifiers: Modifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Whether it can be a system-wide shortcut: two of ⌃ ⌥ ⌘, or ⌃ or ⌘ with ⇧. One modifier alone is what apps
    /// and typing use (⌘C, ⌃C in Terminal, ⌥ for accented letters), as is ⌥⇧, and a system-wide shortcut would take
    /// that key from every app.
    public var allowed: Bool {
        let main = [Modifiers.control, .option, .command].filter(modifiers.contains).count
        return main >= 2 || (modifiers.contains(.shift) && (modifiers.contains(.control) || modifiers.contains(.command)))
    }
}

/// Which keys paste the next copy of the clip queue's batch.
public enum PasteShortcut: Codable, Equatable {
    /// ⌃⌥ and the key that types V in the current layout, worked out each time it is registered.
    case standard
    case custom(KeyCombo)
    /// No shortcut: copies are picked from the shelf.
    case none

    /// A combination the rules no longer allow (saved by an earlier build) goes back to the standard one.
    public var validated: PasteShortcut {
        if case .custom(let combo) = self, !combo.allowed { return .standard }
        return self
    }
}
