// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon.HIToolbox
import HaloCore

/// A field that shows a shortcut and records a new one: click it, then press the keys. Esc leaves it as it was, and
/// Delete, or the × beside it, leaves no shortcut at all.
final class ShortcutRecorder: NSView {
    /// What it shows when not recording; nil shows that there is none.
    var text: String? { didSet { render() } }
    /// A new combination was pressed, or nil when it was cleared.
    var onChange: ((KeyCombo?) -> Void)?
    /// Recording started (true) or ended (false); the old shortcut is set aside meanwhile, so it can be pressed again.
    var onRecording: ((Bool) -> Void)?

    private(set) var recording = false {
        didSet {
            guard recording != oldValue else { return }
            onRecording?(recording)
            render()
        }
    }
    private let label = NSTextField(labelWithString: "")
    private let clear = NSButton()
    private var hint: String?
    private var hintWork: DispatchWorkItem?
    private var resignObserver: NSObjectProtocol?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        clear.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L("Clear Shortcut"))
        clear.isBordered = false
        clear.contentTintColor = .tertiaryLabelColor
        clear.target = self
        clear.action = #selector(clearShortcut)
        clear.toolTip = L("Clear Shortcut")
        clear.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        addSubview(clear)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            clear.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.widthAnchor.constraint(equalToConstant: 14),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        render()
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { toggle() }

    override func accessibilityPerformPress() -> Bool {
        toggle()
        return true
    }

    private func toggle() {
        if recording {
            recording = false
        } else {
            window?.makeFirstResponder(self)
            recording = true
        }
    }

    override func resignFirstResponder() -> Bool {
        recording = false
        return super.resignFirstResponder()
    }

    /// Recording ends when Settings is no longer the window typed into, so the old shortcut is never left set aside.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        guard let newWindow else { recording = false; return }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: newWindow,
                                                                queue: .main) { [weak self] _ in self?.recording = false }
    }

    override func keyDown(with event: NSEvent) {
        guard recording else {
            // Space or Return starts recording from the keyboard, as they press a button.
            if [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)),
               event.modifierFlags.intersection([.control, .option, .command, .shift]).isEmpty { return toggle() }
            return super.keyDown(with: event)
        }
        record(event)
    }

    /// ⌘ combinations come here rather than to keyDown; while recording they are the shortcut, not a menu command.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, window?.firstResponder === self, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        record(event)
        return true
    }

    /// When two or more modifiers went down while recording, and whether a key came before they were let go. Another
    /// app's shortcut is taken by that app before any window sees it, so keys held a while with nothing arriving
    /// most likely belong to one.
    private var heldSince: Date?
    private var keyWhileHeld = false

    override func flagsChanged(with event: NSEvent) {
        guard recording else { return super.flagsChanged(with: event) }
        let held = KeyCombo.Modifiers(event.modifierFlags)
        render(held: held)
        if held.rawValue.nonzeroBitCount >= 2, heldSince == nil {
            heldSince = Date()
            keyWhileHeld = false
        } else if held.isEmpty, let since = heldSince {
            heldSince = nil
            if !keyWhileHeld, Date().timeIntervalSince(since) > 0.4 { show(hint: L("No Key Arrived; Another App May Use It"), for: 3) }
        }
    }

    private func record(_ event: NSEvent) {
        keyWhileHeld = true
        let modifiers = KeyCombo.Modifiers(event.modifierFlags)
        if modifiers.isEmpty {
            switch Int(event.keyCode) {
            case kVK_Escape:
                recording = false
                return
            case kVK_Delete, kVK_ForwardDelete:
                recording = false
                onChange?(nil)
                return
            default: break
            }
        }
        let combo = KeyCombo(key: event.keyCode, modifiers: modifiers)
        guard combo.allowed else {
            NSSound.beep()
            show(hint: L("Add Another Modifier"))
            return
        }
        guard !SystemShortcuts.taken(combo) else {
            NSSound.beep()
            show(hint: L("macOS Uses These Keys"))
            return
        }
        recording = false
        onChange?(combo)
    }

    @objc private func clearShortcut() {
        recording = false
        onChange?(nil)
    }

    private func show(hint: String, for seconds: TimeInterval = 1.5) {
        hintWork?.cancel()
        self.hint = hint
        render()
        let work = DispatchWorkItem { [weak self] in
            self?.hint = nil
            self?.render()
        }
        hintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func render(held: KeyCombo.Modifiers = []) {
        let shown: String
        if recording {
            shown = hint ?? (held.isEmpty ? L("Type Shortcut") : held.symbols)
        } else {
            shown = text ?? L("None")
        }
        label.stringValue = shown
        label.textColor = recording || text == nil ? .secondaryLabelColor : .labelColor
        clear.isHidden = recording || text == nil
        setAccessibilityLabel(L("Paste Next Shortcut"))
        setAccessibilityValue(recording ? L("Type Shortcut") : (text ?? L("None")))
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = isDark
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(dark ? 0.10 : 0.06).cgColor
        // Recording shows by the accent ring macOS uses for a focused field.
        layer?.borderWidth = recording ? 2 : 0
        layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
    }
}
