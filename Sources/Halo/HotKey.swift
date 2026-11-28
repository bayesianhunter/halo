// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon.HIToolbox
import HaloCore

final class PasteHotKey {
    var onPress: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// False when another app already holds the combination.
    func register(_ combo: KeyCombo) -> Bool {
        guard ref == nil else { return true }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let me = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let hotKey = Unmanaged<PasteHotKey>.fromOpaque(context).takeUnretainedValue()
                DispatchQueue.main.async { hotKey.onPress?() }
                return noErr
            }, 1, &spec, me, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x48414C4F) /* HALO */, id: 1)
        let status = RegisterEventHotKey(UInt32(combo.key), UInt32(combo.modifiers.carbon), id, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { ref = nil }
        return status == noErr
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

/// The key that types a character in the person's keyboard layout, so the standard ⌃⌥V and the ⌘V Halo presses are
/// the V key on Dvorak or AZERTY too. With an input method (Pinyin, say) the ASCII layout it types Latin letters with is used.
enum KeyLayout {
    static var standardCombo: KeyCombo { KeyCombo(key: code(for: "v"), modifiers: [.control, .option]) }

    static func code(for character: Character) -> CGKeyCode {
        withLayout { translate in
            (0..<128).first { translate(UInt16($0)) == String(character) }.map(CGKeyCode.init)
        } ?? CGKeyCode(kVK_ANSI_V)
    }

    /// A shortcut as menus write it: the modifiers, then the key as the current layout labels it, such as ⌃⌥V.
    static func text(_ combo: KeyCombo) -> String { combo.modifiers.symbols + name(of: combo.key) }

    /// On the shelf there is room to name the keys, which is easier to read when learning the shortcut.
    static func readableText(_ combo: KeyCombo) -> String {
        let names = [(KeyCombo.Modifiers.control, "Control"), (.option, "Option"), (.shift, "Shift"), (.command, "Command")]
        let modifiers = names.filter { combo.modifiers.contains($0.0) }.map(\.1)
        return (modifiers + [name(of: combo.key)]).joined(separator: " + ")
    }

    /// Keys that type nothing, or only space, have names of their own.
    private static let named: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
        kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ANSI_KeypadEnter: "⌤",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    static func name(of key: UInt16) -> String {
        if let name = named[Int(key)] { return name }
        return withLayout { translate in translate(key)?.uppercased() } ?? "#\(key)"
    }

    /// Calls `body` with a function that gives what a key types, alone, in the ASCII-capable layout in use.
    private static func withLayout<Result>(_ body: ((UInt16) -> String?) -> Result?) -> Result? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        return data.withUnsafeBytes { raw -> Result? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            return body { code in
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
                guard status == noErr, length > 0 else { return nil }
                let text = String(utf16CodeUnits: chars, count: length)
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            }
        }
    }
}

/// The keyboard shortcuts macOS itself has turned on (Spotlight, screenshots, input sources, Mission Control and the
/// rest under Keyboard Shortcuts in System Settings), read when a new shortcut is recorded. Another app's shortcuts
/// cannot be listed; they never reach the recorder at all.
enum SystemShortcuts {
    static func taken(_ combo: KeyCombo) -> Bool {
        var array: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&array) == noErr, let list = array?.takeRetainedValue() as? [[String: Any]] else { return false }
        let modifiers = combo.modifiers.carbon
        // Only the four modifiers: arrows and function keys also carry a flag of their own.
        let mask = controlKey | optionKey | shiftKey | cmdKey
        return list.contains { item in
            (item["kHISymbolicHotKeyEnabled"] as? Bool) == true
                && (item["kHISymbolicHotKeyCode"] as? Int) == Int(combo.key)
                && ((item["kHISymbolicHotKeyModifiers"] as? Int) ?? -1) & mask == modifiers
        }
    }
}

extension PasteShortcut {
    /// The keys it stands for in the current layout; nil with none.
    var combo: KeyCombo? {
        switch self {
        case .standard: return KeyLayout.standardCombo
        case .custom(let combo): return combo
        case .none: return nil
        }
    }

    var logText: String {
        switch self {
        case .standard: return "standard"
        case .none: return "none"
        case .custom(let combo): return KeyLayout.text(combo)
        }
    }
}

extension KeyCombo.Modifiers {
    private static let pairs: [(KeyCombo.Modifiers, carbon: Int, event: NSEvent.ModifierFlags)] = [
        (.control, controlKey, .control), (.option, optionKey, .option), (.shift, shiftKey, .shift), (.command, cmdKey, .command),
    ]

    /// The four modifiers as a Carbon hot key takes them.
    var carbon: Int { Self.pairs.filter { contains($0.0) }.reduce(0) { $0 | $1.carbon } }

    /// The four modifiers held in an event; other flags (caps lock, function) are left out.
    init(_ flags: NSEvent.ModifierFlags) {
        self = Self(Self.pairs.filter { flags.contains($0.event) }.map(\.0))
    }
}
