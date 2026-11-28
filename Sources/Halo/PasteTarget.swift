// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import HaloCore

/// Where the paste was asked for: the app in front and its focused window. The window, not the focused element: apps
/// built on Chromium (Claude, Slack) answer the first accessibility question with the page and the next with the
/// text field in it. When the app exposes no focused window, a single on-screen window can identify the target. The
/// app's windows are read from the window server the moment the paste is asked for, as a late answer may name a
/// window the person moved to since (`PasteWindow`).
final class PasteRequest {
    /// What the app says has focus.
    private enum Answer {
        case focused(AXUIElement)
        case none
        case unknown(String)
    }

    private enum Window {
        case focused(AXUIElement, CGWindowID)
        /// The app answered: it has no focused window it shows to accessibility.
        case none
        /// No answer in time, an error, or a window that was not in front when the paste was asked for.
        case unknown(String)
    }

    let pid: pid_t
    let batch: Int
    /// Already put back once to wait for the modifier keys again.
    var waitedAgain = false
    /// The only on-screen window when the paste was asked for, if there was exactly one.
    private let singleWindowAtRequest: CGWindowID?
    private var window = Window.unknown("no answer")
    private static let questions = DispatchQueue(label: "halo.clipqueue.focus", qos: .userInitiated)
    private static let timeout: Float = 0.25
    /// Longer than an app takes to answer when idle, shorter than a person takes to click another window.
    private static let prompt: TimeInterval = 0.15

    init(app: NSRunningApplication, batch: Int) {
        pid = app.processIdentifier
        self.batch = batch
        let windows = Self.windows(of: pid)
        singleWindowAtRequest = windows.count == 1 ? windows[0].id : nil
        let asked = Date()
        Self.questions.async { [self] in
            switch Self.focusedWindowRetrying(in: pid) {
            case .focused(let element):
                if Date().timeIntervalSince(asked) > Self.prompt, PasteWindow.severalLevels(windows) {
                    window = .unknown("focused window answered late")
                } else if Self.getWindow == nil {
                    window = .unknown("window numbers unavailable")
                } else if let number = Self.windowNumber(of: element) {
                    let refused = PasteWindow.refusal(target: number, windows: windows) { sheets(of: element) }
                    window = refused.map { .unknown($0) } ?? .focused(element, number)
                } else {
                    window = .unknown("window number unknown")
                }
            case .none:
                window = .none
            case .unknown(let why):
                window = .unknown(why)
            }
        }
    }

    /// Whether the same window still has focus and is in front in its level, or why not; answered on the main
    /// thread.
    func confirm(_ then: @escaping (String?) -> Void) {
        Self.questions.async { [self] in
            var refused: String?
            var check: ([PasteWindow.Listed]) -> String? = { _ in nil }
            switch window {
            case .none:
                if let single = singleWindowAtRequest, case .none = Self.focusedWindowRetrying(in: pid) {
                    check = { $0.count == 1 && $0[0].id == single ? nil : "window changed" }
                } else {
                    refused = "focused window not confirmed"
                }
            case .unknown(let why):
                refused = why
            case .focused(let asked, let number):
                if case .focused(let current) = Self.focusedWindowRetrying(in: pid) {
                    if CFEqual(asked, current) {
                        // Ask for the sheets here, off the main thread, and only if needed.
                        var sheets: [CGWindowID]?
                        refused = PasteWindow.refusal(target: number, windows: Self.windows(of: pid)) {
                            sheets = self.sheets(of: current)
                            return sheets ?? []
                        }
                        check = { PasteWindow.refusal(target: number, windows: $0) { sheets ?? [] } }
                    } else {
                        refused = "focused window changed"
                    }
                } else {
                    refused = "focused window not confirmed"
                }
            }
            let finalCheck = check
            DispatchQueue.main.async { [self] in
                then(refused ?? finalCheck(Self.windows(of: pid)))
            }
        }
    }

    /// Asked on the main thread after `confirm` passed, just before the copy is written: whether the same window
    /// still has focus. The person may have moved to a floating panel of the app since, which leaves the window order
    /// as it was. One short question, so a busy app cannot hold up Halo; no answer in time cancels the paste.
    func stillFocused() -> String? {
        switch window {
        case .focused(let asked, _):
            guard case .focused(let current) = Self.focusedWindow(in: pid, timeout: Self.lastLook) else {
                return "focused window not confirmed before ⌘V"
            }
            return CFEqual(asked, current) ? nil : "focused window changed before ⌘V"
        case .none:
            if case .none = Self.focusedWindow(in: pid, timeout: Self.lastLook) { return nil }
            return "focused window changed before ⌘V"
        case .unknown(let why):
            return why
        }
    }

    private static let lastLook: Float = 0.1

    private func sheets(of element: AXUIElement) -> [CGWindowID] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement] else { return [] }
        return children.compactMap { child -> CGWindowID? in
            AXUIElementSetMessagingTimeout(child, Self.timeout)
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
                  (role as? String) == kAXSheetRole else { return nil }
            return Self.windowNumber(of: child)
        }
    }

    private static func windows(of pid: pid_t) -> [PasteWindow.Listed] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid, let level = info[kCGWindowLayer as String] as? Int,
                  let number = info[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return (number, level)
        }
    }

    private static func windowNumber(of element: AXUIElement) -> CGWindowID? {
        var number = kCGNullWindowID
        guard let getWindow, getWindow(element, &number) == .success, number != kCGNullWindowID else { return nil }
        return number
    }

    /// The window server's number for an accessibility window. Look up this private API at runtime so Halo can
    /// still launch if macOS removes it. Without it a reported window cannot be confirmed, and the paste is
    /// cancelled with that reason in the event log.
    private static let getWindow: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self) }

    /// A Chromium app can turn on its accessibility support when first asked.
    private static func focusedWindowRetrying(in pid: pid_t) -> Answer {
        let first = focusedWindow(in: pid)
        if case .unknown = first { return focusedWindow(in: pid) }
        return first
    }

    private static func focusedWindow(in pid: pid_t, timeout: Float = timeout) -> Answer {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unknown("no focus window") }
            let window = value as! AXUIElement
            // The timeout is per element: the window's own questions (its sheet) get the same.
            AXUIElementSetMessagingTimeout(window, timeout)
            return .focused(window)
        case .attributeUnsupported, .notImplemented:
            return .none
        default:
            return .unknown("no answer")
        }
    }
}
