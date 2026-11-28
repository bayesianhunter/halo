// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Window-server evidence for a paste target, from the app's on-screen windows listed front to back.
///
/// The target only has to be in front within its own level: a palette or picture-in-picture window at a higher
/// level does not stop a paste into the document under it, and a focused palette is itself in front at its level.
/// Only another window of the same level moving in front of the target, or the target leaving the screen,
/// refuses it. Windows that come and go at other levels (tooltips, menus) do not matter.
public enum PasteWindow {
    public typealias Listed = (id: UInt32, level: Int)

    /// Whether more than one level has a window. When the app's answer arrives late, it may name a window the
    /// person moved to after asking; that is caught within one level, but not across levels.
    public static func severalLevels(_ windows: [Listed]) -> Bool {
        Set(windows.map(\.level)).count > 1
    }

    /// Nil when `target` is in front within its level; else why not, for the event log. `sheets` (the window
    /// numbers of the target's sheets, which sit in front of it) is asked for only when the target alone does
    /// not settle it.
    public static func refusal(target: UInt32, windows: [Listed], sheets: () -> [UInt32]) -> String? {
        guard let index = windows.firstIndex(where: { $0.id == target }) else { return "window not on screen" }
        let level = windows[index].level
        let ahead = windows[..<index].filter { $0.level == level }.map(\.id)
        if ahead.isEmpty { return nil }
        return Set(ahead).isSubset(of: sheets()) ? nil : "window not in front"
    }
}
