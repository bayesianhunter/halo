// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import HaloCore

/// The clip queue's tag and shelf in the screen's corner. The panel never takes focus, so Paste Next pastes where the
/// shortcut would.
final class ClipShelf {
    private let collector: ClipCollector
    private var panel: NSPanel?
    private let shelf = ShelfView()
    private var displayObserver: NSObjectProtocol?
    private var imageDragPasteboards: [UUID: (name: NSPasteboard.Name, count: Int)] = [:]
    private var hoverWork: DispatchWorkItem?
    private var state = ShelfState()
    var isPinned: Bool { shelf.presentation == .pinned }

    init(collector: ClipCollector) {
        self.collector = collector
        shelf.onOpen = { [weak self] in self?.open() }
        shelf.onCollapse = { [weak self] in self?.collapse() }
        shelf.onPointerChanged = { [weak self] inside in self?.pointerChanged(inside: inside) }
        shelf.onPasteNext = { [weak self] in self?.collector.pasteNext() }
        shelf.onPut = { [weak self] id in
            self?.collector.put(id)
            self?.shelf.flash(id, L("On the clipboard"))
        }
        shelf.onRemove = { [weak self] id in self?.collector.remove(id) }
        shelf.onDrag = { [weak self] id in self?.collector.queue.entry(id)?.payload.draggingWriters(id: id) ?? [] }
        shelf.onImageDragEnded = { [weak self] id, board in
            guard let self else { return }
            self.imageDragPasteboards[id] = (board.name, board.changeCount)
            self.discardRemovedImageDrags()
        }
        shelf.onClear = { [weak self] in self?.collector.clear() }
        shelf.onToggleEarlier = { [weak self] in self?.update() }
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            self?.update()
        }
    }

    deinit {
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
    }

    func update() {
        discardRemovedImageDrags()
        let queue = collector.queue
        let pending = queue.pending
        var presentation = shelf.presentation
        let shown = state.update(nextBatch: pending.first?.batch, pending: pending.count, entries: queue.entries.count,
                                 presentation: &presentation)
        if presentation != shelf.presentation { shelf.presentation = presentation }
        guard collector.canCollect, shown else { return hide() }
        let screen = panel?.isVisible == true ? (panel?.screen ?? NSScreen.main)
            : NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 14
        shelf.shortcut = collector.hotKeyTaken ? nil : collector.combo.map(KeyLayout.readableText)
        shelf.render(entries: queue.entries, pending: Set(pending.map(\.id)), maxHeight: visible.height - 2 * margin,
                     agentNote: collector.agentNote, readByAgent: collector.readByAgent)
        show(in: visible, margin: margin)
    }

    /// Opened from the tag or the menu, including when only an earlier copy remains.
    func open() {
        guard collector.canCollect else { return }
        hoverWork?.cancel()
        shelf.presentation = .pinned
        update()
    }

    func collapse() {
        hoverWork?.cancel()
        shelf.presentation = .collapsed
        update()
    }

    private func pointerChanged(inside: Bool) {
        hoverWork?.cancel()
        let from: ShelfView.Presentation = inside ? .collapsed : .preview
        guard shelf.presentation == from else { return }
        // Resizing the panel and crossing its edge can produce a queued exit before the cursor settles.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shelf.presentation == from, let panel = self.panel, panel.isVisible,
                  panel.frame.contains(NSEvent.mouseLocation) == inside else { return }
            if inside {
                guard NSEvent.pressedMouseButtons == 0 else { return }
                self.shelf.presentation = .preview
                self.update()
            } else {
                // Not while a card is being dragged out: closing would take the card away from under the drag.
                if NSEvent.pressedMouseButtons != 0 { return self.pointerChanged(inside: false) }
                self.collapse()
            }
        }
        hoverWork = work
        // Leaving closes after a moment, so a pointer that slips off the edge does not lose the preview.
        DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? 0.18 : 0.2), execute: work)
    }

    /// Locking, sleeping and turning the queue off close even a pinned panel.
    func forget() {
        discardRemovedImageDrags()
        hide()
    }

    /// AppKit may materialize a requested native image in the drag pasteboard. Revoke that representation
    /// when the clip leaves the queue, as we do with the private drag file. A new drag can reuse the board.
    private func discardRemovedImageDrags() {
        let removed = imageDragPasteboards.keys.filter { collector.queue.entry($0) == nil }
        for id in removed {
            guard let (name, count) = imageDragPasteboards.removeValue(forKey: id), name != .general else { continue }
            let board = NSPasteboard(name: name)
            guard board.changeCount == count else { continue }
            board.clearContents()
        }
    }

    /// `defaults write com.liuzhekan.Halo ClipShelfCapturable -bool YES` lets screenshots show the shelf, to report how
    /// it looks; `defaults delete com.liuzhekan.Halo ClipShelfCapturable` restores the default sharing hint.
    private static var capturable: Bool { UserDefaults.standard.bool(forKey: "ClipShelfCapturable") }

    private func show(in visible: NSRect, margin: CGFloat) {
        let panel = self.panel ?? make()
        panel.sharingType = Self.capturable ? .readOnly : .none
        shelf.layoutSubtreeIfNeeded()
        let size = shelf.fittingSize
        panel.setFrame(NSRect(x: visible.maxX - size.width - margin, y: visible.minY + margin, width: size.width, height: size.height),
                       display: true)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func hide() {
        hoverWork?.cancel()
        shelf.presentation = .collapsed
        shelf.render(entries: [], pending: [])
        panel?.orderOut(nil)
    }

    private func make() -> NSPanel {
        let panel = Self.panel(for: shelf)
        self.panel = panel
        return panel
    }

    static func panel(for shelf: ShelfView) -> NSPanel {
        let panel = ClipShelfPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: 30),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        // Some capture paths honor this hint. It does not make the panel private during screen sharing.
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The glass draws its own edge and shadow; a window shadow on top of it doubles the edge.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = shelf
        return panel
    }
}

private final class ClipShelfPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// `Halo --preview-shelf`: the shelf closed, previewed and kept open with made-up copies, light above and dark below,
/// on screen for 20 seconds and capturable, so its glass and shape can be looked at without copying anything. The app
/// does not start.
enum ShelfPreview {
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let now = Date()
        var queue = ClipCollector.Queue()
        for (title, ago) in [("Halo 0.9.1", 600.0), ("brew install --cask bayesianhunter/tap/halo", 30), ("git status", 20), (nil, 12), ("Meeting at 3 pm", 5)] {
            queue.add(.init(at: now.addingTimeInterval(-ago), bytes: 1,
                            payload: ClipCopy(items: [], from: nil, title: title, thumbnail: nil, hidden: title == nil)))
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let states: [ShelfView.Presentation] = [.collapsed, .preview, .pinned]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            var x = screen.midX - 360
            for state in states {
                let view = ShelfView()
                view.appearance = NSAppearance(named: appearance)
                view.presentation = state
                view.render(entries: queue.entries, pending: Set(queue.pending.map(\.id)),
                            agentNote: L("An agent read %ld copies · %@", 2, now.formatted(date: .omitted, time: .shortened)),
                            readByAgent: Set(queue.entries.filter { !$0.payload.hidden }.suffix(2).map(\.id)))
                view.layoutSubtreeIfNeeded()
                let size = view.fittingSize
                let panel = ClipShelf.panel(for: view)
                panel.sharingType = .readOnly
                let y = appearance == .aqua ? screen.midY + 10 : screen.midY - 10 - size.height
                panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
                panel.orderFrontRegardless()
                print("window \(panel.windowNumber) \(appearance == .aqua ? "light" : "dark") \(state)")
                x += size.width + 40
            }
        }
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(0) }
        app.run()
        exit(0)
    }
}

/// The shelf's content: the tag, and above it the cards while open. Also drawn on its own for the docs.
final class ShelfView: NSView {
    typealias Presentation = ShelfState.Presentation

    static let cardWidth: CGFloat = 264
    var presentation: Presentation = .collapsed {
        didSet {
            if presentation == .collapsed { showEarlier = false }
            needsLayout = true
        }
    }
    private var expanded: Bool { presentation != .collapsed }
    /// Whether copies from before the current batch are listed too; they are folded into one row otherwise, so the
    /// cards shown match the number on the tag.
    private(set) var showEarlier = false
    /// The shortcut in words, or nil when clicking is the only way to paste in order.
    var shortcut: String? = "Control + Option + V"
    var onToggleEarlier: (() -> Void)?
    var onOpen: (() -> Void)?
    var onCollapse: (() -> Void)?
    var onPointerChanged: ((Bool) -> Void)?
    var onPasteNext: (() -> Void)?
    var onPut: ((UUID) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onDrag: ((UUID) -> [NSPasteboardWriting])?
    var onImageDragEnded: ((UUID, NSPasteboard) -> Void)?
    var onClear: (() -> Void)?

    /// Liquid Glass, as the system's own floating controls on macOS 26; it draws its own edge and adapts to what is
    /// behind it.
    private let background = ShelfGlass()
    private let stack = NSStackView()
    private var cards: [UUID: ClipCard] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.style = .regular
        background.cornerRadius = 18
        background.translatesAutoresizingMaskIntoConstraints = false
        // Clipped to circular corners: the glass draws continuous ones, which leave a short tag with straight sides
        // instead of round ends.
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .circular
        addSubview(background)
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        // The glass holds a plain view with the stack pinned inside it, so the padding and the shelf's size come from
        // these constraints rather than from how the glass lays out its content.
        let content = WashView()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        background.contentView = content
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor), background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor), background.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor), content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.topAnchor.constraint(equalTo: background.topAnchor), content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { onPointerChanged?(true) }
    override func mouseExited(with event: NSEvent) { onPointerChanged?(false) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return expanded || hit is NSButton ? hit : self
    }

    override func mouseDown(with event: NSEvent) {
        if expanded { super.mouseDown(with: event) }
        else { onOpen?() }
    }

    /// Closed, the tag is a capsule (half its height); open, the corners are concentric with the cards' (8 pt) at
    /// the 10 pt inset.
    static let openRadius: CGFloat = 18

    override func layout() {
        super.layout()
        background.capsule = !expanded
        let radius = expanded ? Self.openRadius : bounds.height / 2
        background.cornerRadius = radius
        layer?.cornerRadius = radius
        // A hairline edge, so the shelf does not melt into a background of its own shade.
        let dark = isDark
        layer?.borderWidth = 0.5
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.1)).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    /// Oldest at the top, as copied, so the next to paste is the first of the batch.
    func render(entries: [ClipCollector.Queue.Entry], pending ids: Set<UUID>, maxHeight: CGFloat = .greatestFiniteMagnitude,
                agentNote: String? = nil, readByAgent: Set<UUID> = []) {
        let pending = ids.count
        let next = entries.firstIndex { ids.contains($0.id) }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var kept: [UUID: ClipCard] = [:]
        guard expanded else {
            cards.removeAll()
            stack.addArrangedSubview(tag(pending))
            return
        }

        let summary: String
        if entries.isEmpty {
            summary = L("No Copies Yet")
        } else if pending == 0 {
            summary = L("This Run Is Pasted")
        } else if let next, let from = entries[next].payload.from,
                  entries.allSatisfy({ !ids.contains($0.id) || $0.payload.from == from }) {
            summary = L("From %@ · %ld to paste", from, pending)
        } else {
            summary = L("%ld to paste", pending)
        }
        stack.addArrangedSubview(header(summary, agentNote: agentNote))
        var ordered: [ClipCard] = []
        func add(_ entry: ClipCollector.Queue.Entry, next: Bool, older: Bool) {
            let card = makeCard(entry, next: next, older: older, read: readByAgent.contains(entry.id))
            kept[entry.id] = card
            ordered.append(card)
        }
        // With the run pasted out, what is left are earlier copies, shown as such: still there to click or drag.
        for (index, entry) in entries.enumerated() where pending == 0 || ids.contains(entry.id) {
            add(entry, next: index == next, older: pending == 0)
        }
        if pending > 0 { stack.addArrangedSubview(pasteControls()) }
        if !entries.isEmpty {
            let earlier = pending > 0 ? entries.filter { !ids.contains($0.id) } : []
            stack.addArrangedSubview(footer(earlier: earlier.count))
            if showEarlier {
                for entry in earlier { add(entry, next: false, older: true) }
            }
        }
        // Keep the click target in the same corner while the rest of the shelf opens above it, saying what a click does:
        // a preview closes when the pointer leaves.
        if presentation == .preview {
            let hint = NSTextField(labelWithString: L("Click to Keep Open"))
            hint.font = .systemFont(ofSize: 11)
            hint.textColor = .secondaryLabelColor
            let row = NSStackView(views: [hint, tag(pending)])
            row.alignment = .centerY
            row.spacing = 4
            stack.addArrangedSubview(row)
        }
        if !ordered.isEmpty { insertCards(ordered, maxHeight: maxHeight) }
        cards = kept
    }

    func flash(_ id: UUID, _ text: String) { cards[id]?.flash(text) }

    private func makeCard(_ entry: ClipCollector.Queue.Entry, next: Bool, older: Bool, read: Bool) -> ClipCard {
        let card = cards[entry.id] ?? ClipCard()
        card.show(entry, next: next, older: older, read: read)
        let id = entry.id
        card.onPut = { [weak self] in self?.onPut?(id) }
        card.onRemove = { [weak self] in self?.onRemove?(id) }
        card.onDrag = { [weak self] in self?.onDrag?(id) ?? [] }
        card.onImageDragEnded = { [weak self] board in self?.onImageDragEnded?(id, board) }
        card.onDragEnded = { [weak self] in self?.onPointerChanged?(false) }
        return card
    }

    /// The header and actions are always visible. Only the cards scroll on a short screen.
    private func insertCards(_ cards: [ClipCard], maxHeight: CGFloat) {
        let list = NSStackView(views: cards)
        list.orientation = .vertical
        list.spacing = stack.spacing
        let naturalHeight = list.fittingSize.height
        let available = max(0, maxHeight - 18 - stack.fittingSize.height - stack.spacing)
        guard naturalHeight > available else {
            stack.insertArrangedSubview(list, at: 1)
            return
        }
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        let document = NSView(frame: NSRect(x: 0, y: 0, width: Self.cardWidth, height: naturalHeight))
        list.frame = document.bounds
        document.addSubview(list)
        scroll.documentView = document
        // The document view is unflipped, so scroll to its top to show the next copy.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, naturalHeight - available)))
        scroll.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: available).isActive = true
        stack.insertArrangedSubview(scroll, at: 1)
    }

    private func header(_ summary: String, agentNote: String?) -> NSView {
        let title = NSTextField(labelWithString: L("Clip Queue"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let count = NSTextField(labelWithString: summary)
        count.font = .systemFont(ofSize: 11)
        count.textColor = .labelColor
        count.lineBreakMode = .byTruncatingTail
        count.toolTip = summary
        count.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var lines: [NSView] = [title, count]
        if let agentNote {
            let note = NSTextField(labelWithString: agentNote)
            note.font = .systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            note.lineBreakMode = .byTruncatingTail
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            lines.append(note)
        }
        let heading = NSStackView(views: lines)
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 2
        // Kept open, the corner button closes it. A preview closes by itself, so it has none: the tag says what a click does.
        let collapse = FirstClickButton(title: "", target: self, action: #selector(collapseQueue))
        collapse.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        collapse.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        collapse.isBordered = false
        collapse.toolTip = L("Collapse Clip Queue")
        collapse.setAccessibilityLabel(L("Collapse Clip Queue"))
        collapse.isHidden = presentation != .pinned
        collapse.widthAnchor.constraint(equalToConstant: 24).isActive = true
        let row = NSStackView(views: [heading, NSView(), collapse])
        row.alignment = .top
        row.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        return row
    }

    private func pasteControls() -> NSView {
        let paste = FirstClickButton(title: L("Paste Next"), target: self, action: #selector(pasteNext))
        paste.bezelStyle = .rounded
        paste.font = .systemFont(ofSize: 12, weight: .semibold)
        paste.toolTip = L("Pastes the next copy where you’re typing")
        let controls = NSStackView(views: [paste])
        controls.orientation = .vertical
        controls.spacing = 2
        controls.alignment = .centerX
        controls.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        paste.widthAnchor.constraint(equalTo: controls.widthAnchor).isActive = true
        if let shortcut {
            let keys = NSTextField(labelWithString: shortcut)
            keys.font = .systemFont(ofSize: 11)
            keys.textColor = .labelColor
            controls.addArrangedSubview(keys)
        }
        return controls
    }

    private func footer(earlier: Int) -> NSView {
        let clear = FirstClickButton(title: L("Clear All"), target: self, action: #selector(clearAll))
        clear.isBordered = false
        clear.font = .systemFont(ofSize: 11, weight: .medium)
        clear.toolTip = L("Clears all copies, including earlier ones")
        let row = NSStackView()
        if earlier > 0 {
            let toggle = FirstClickButton(title: showEarlier ? L("Hide Earlier") : L("Earlier (%ld)", earlier),
                                          target: self, action: #selector(toggleEarlier))
            toggle.isBordered = false
            toggle.font = .systemFont(ofSize: 11)
            toggle.image = NSImage(systemSymbolName: showEarlier ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
            toggle.imagePosition = .imageLeading
            toggle.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
            toggle.toolTip = L("Copies are forgotten 30 minutes after they were made, and at sleep or lock.")
            row.addArrangedSubview(toggle)
        }
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(clear)
        row.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        return row
    }

    private func tag(_ pending: Int) -> NSView {
        let preview = presentation == .preview
        let button = FirstClickButton(title: pending > 0 ? "\(pending)" : "", target: self, action: #selector(openQueue))
        // The same tag as when closed, so what sits under the pointer does not change when the shelf opens above it.
        button.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)
        button.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        button.imagePosition = pending > 0 ? .imageLeading : .imageOnly
        button.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        button.isBordered = false
        let title = preview ? L("Keep Clip Queue Open") : L("Open Clip Queue")
        button.toolTip = title
        button.setAccessibilityLabel(!preview && pending > 0 ? L("Open Clip Queue, %ld to paste", pending) : title)
        return button
    }

    @objc private func openQueue() { onOpen?() }
    @objc private func collapseQueue() { onCollapse?() }
    @objc private func pasteNext() { onPasteNext?() }
    @objc private func clearAll() { onClear?() }

    @objc private func toggleEarlier() {
        showEarlier.toggle()
        onToggleEarlier?()
    }
}

final class ClipCard: NSView, NSDraggingSource {
    var onPut: (() -> Void)?
    var onRemove: (() -> Void)?
    var onDrag: (() -> [NSPasteboardWriting])?
    var onImageDragEnded: ((NSPasteboard) -> Void)?
    var onDragEnded: (() -> Void)?
    private var draggingImage = false
    private let thumb = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let close = FirstClickButton()
    private var downAt: NSPoint?
    private var flashWork: DispatchWorkItem?
    private var detailText = ""

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 5
        thumb.layer?.masksToBounds = true
        title.font = .systemFont(ofSize: 12)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .systemFont(ofSize: 10.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L("Remove"))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(removeCard)
        close.setButtonType(.momentaryChange)
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        // The text takes the room left over, so × sits at the card's right edge whatever the title's length.
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        close.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [thumb, text, close])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: ShelfView.cardWidth),
            // A fixed height with the 32 pt thumbnail centred leaves it 8 pt clear of the top and bottom, as on the left.
            heightAnchor.constraint(equalToConstant: 48),
            thumb.widthAnchor.constraint(equalToConstant: 44), thumb.heightAnchor.constraint(equalToConstant: 32),
            close.widthAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ entry: ClipCollector.Queue.Entry, next: Bool, older: Bool, read: Bool = false) {
        let copy = entry.payload
        if let thumbnail = copy.thumbnail {
            thumb.image = thumbnail
            thumb.imageScaling = .scaleProportionallyUpOrDown
            thumb.contentTintColor = nil
            symbolTile = false
        } else {
            thumb.image = NSImage(systemSymbolName: copy.symbol, accessibilityDescription: nil)
            // A symbol keeps its own size in the middle of the tile rather than being stretched to fill it.
            thumb.imageScaling = .scaleNone
            thumb.symbolConfiguration = .init(pointSize: 14, weight: .regular)
            thumb.contentTintColor = .secondaryLabelColor
            symbolTile = true
        }
        title.stringValue = copy.title ?? (copy.thumbnail != nil ? L("Image") : L("Clipboard"))
        let age = Language.current.ageText(entry.at)
        detailText = [next ? L("First to Paste") : nil, age, copy.from, read ? L("Read by Agent") : nil].compactMap { $0 }.joined(separator: " · ")
        detail.stringValue = detailText
        // The next one stands out by a deeper fill and plain text, not by colour.
        detail.textColor = next ? .labelColor : .secondaryLabelColor
        isNext = next
        needsDisplay = true
        // Copied before the current batch: still there to click or drag, but the shortcut does not reach it.
        alphaValue = older ? 0.6 : 1
        toolTip = L("Click to put it on the clipboard, or drag it into another app")
    }

    private var isNext = false
    /// Whether the thumbnail is a symbol on a tile of its own rather than a picture.
    private var symbolTile = false

    override var wantsUpdateLayer: Bool { true }

    /// Dark, the cards are lighter wells in the glass. Light, a well barely shows against the white, so the cards
    /// are white tiles lifted off a grey shelf by a soft shadow; the next one is lifted most.
    override func updateLayer() {
        guard let layer else { return }
        let dark = isDark
        // The symbol's tile, a step off the card in either appearance.
        thumb.layer?.backgroundColor = symbolTile
            ? (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.06)).cgColor : nil
        if dark {
            layer.backgroundColor = NSColor.white.withAlphaComponent(isNext ? 0.14 : 0.06).cgColor
            layer.borderWidth = 0
            layer.shadowOpacity = 0
        } else {
            layer.backgroundColor = NSColor.white.withAlphaComponent(isNext ? 1 : 0.78).cgColor
            layer.borderWidth = 0.5
            layer.borderColor = NSColor.black.withAlphaComponent(isNext ? 0.1 : 0.05).cgColor
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = isNext ? 0.14 : 0.07
            layer.shadowRadius = isNext ? 4 : 2
            layer.shadowOffset = CGSize(width: 0, height: -1)
            layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
        }
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    func flash(_ text: String) {
        flashWork?.cancel()
        detail.stringValue = text
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.detail.stringValue = self.detailText
        }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === close || hit?.isDescendant(of: close) == true ? hit : (frame.contains(point) ? self : nil)
    }

    override func mouseDown(with event: NSEvent) { downAt = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard let downAt, hypot(event.locationInWindow.x - downAt.x, event.locationInWindow.y - downAt.y) > 4,
              let writers = onDrag?(), !writers.isEmpty else { return }
        self.downAt = nil
        draggingImage = writers.first is ImageDrag
        let items = writers.map { item -> NSDraggingItem in
            let dragging = NSDraggingItem(pasteboardWriter: item)
            dragging.setDraggingFrame(thumb.frame.offsetBy(dx: thumb.superview?.frame.minX ?? 0, dy: thumb.superview?.frame.minY ?? 0),
                                      contents: thumb.image)
            return dragging
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard downAt != nil else { return }
        downAt = nil
        onPut?()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        defer { onDragEnded?() }
        guard draggingImage else { return }
        draggingImage = false
        onImageDragEnded?(session.draggingPasteboard)
    }

    @objc private func removeCard() { onRemove?() }
}

/// A button that takes the first click, though the shelf's panel never becomes key and Halo is not in front.
final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The shelf's glass. Its `cornerRadius` alone stops short of a capsule on a short view, leaving straight sides on the
/// closed tag; on macOS 27 the corner configuration asks for a true capsule instead.
final class ShelfGlass: NSGlassEffectView {
    var capsule = false {
        didSet {
            guard capsule != oldValue else { return }
            #if compiler(>=6.4)
            if #available(macOS 27.0, *) { invalidateCornerConfiguration() }
            #endif
        }
    }

    #if compiler(>=6.4)
    @available(macOS 27.0, *)
    override var cornerConfiguration: NSViewCornerConfiguration? {
        capsule ? .capsule : .uniformCorners(radius: .fixed(ShelfView.openRadius))
    }
    #endif
}

/// Inside the glass: a dark wash in dark mode and a light one in light mode, so the text stays readable whatever is
/// behind the shelf. (The glass's own tint shifts its hue more than its brightness.)
final class WashView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = isDark
        // Light, a cool grey rather than white, so the white cards on it stand out.
        layer?.backgroundColor = (dark ? NSColor.black.withAlphaComponent(0.45) : NSColor(white: 0.9, alpha: 0.7)).cgColor
    }
}
