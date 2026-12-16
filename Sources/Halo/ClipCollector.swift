// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon.HIToolbox
import ImageIO
import HaloCore
import UniformTypeIdentifiers

/// The clip queue: copies made on this Mac, kept to paste out in order or pick from the shelf. macOS posts nothing
/// when the clipboard changes, so its change count is polled while the queue is on.
final class ClipCollector {
    typealias Queue = ClipQueue<ClipCopy>

    private(set) var queue = Queue()
    /// Whether the paste shortcut could not be registered (another app holds it).
    private(set) var hotKeyTaken = false
    var shortcut: PasteShortcut = .standard {
        didSet {
            guard shortcut != oldValue else { return }
            if enabled { registerHotKey() }
            onChange?()
        }
    }
    var combo: KeyCombo? { shortcut.combo }
    /// As Settings shows it, such as ⌃⌥V; nil with none.
    var shortcutText: String? { combo.map(KeyLayout.text) }
    /// While Settings records a new shortcut, the old one must not fire, or it could not be typed again.
    var hotKeyPaused = false {
        didSet {
            guard hotKeyPaused != oldValue, enabled else { return }
            registerHotKey()
        }
    }
    /// Called whenever what the shelf shows changes.
    var onChange: (() -> Void)?
    var onKeyboardLayoutChanged: (() -> Void)?
    /// A privacy reset dismisses the shelf even if no copies were left.
    var onForget: (() -> Void)?
    /// The paired Mac's name when the clipboard at a change count is a clip Halo wrote from it.
    var origin: ((Int) -> String?)?
    var log: ((String) -> Void)?
    var onLocalCopy: ((Int) -> Void)?
    /// Whether the person copied something here since arriving, asked before a copy from the other Mac replaces it.
    var localClipboardChanged: (() -> Bool)?
    /// Halo put a copy from the other Mac back on the clipboard (pasted or clicked) at this change count: the clipboard
    /// between the Macs must not send it back there on leaving.
    var onPeerWrite: ((Int, String, Bool) -> Void)?

    private var watch = ClipWatch()
    /// What was carried over to the other Mac already, so a second crossing does not send it again.
    private var carried: Set<UUID> = []
    /// The change count the clipboard had when an entry was last taken in or written back, and which entry: whether
    /// the clipboard still holds one of the queue's copies.
    private var onClipboard: (count: Int, id: UUID)?
    private var timer: Timer?
    private var readWork: DispatchWorkItem?
    private var expireWork: DispatchWorkItem?
    private let hotKey = PasteHotKey()
    /// Where `Halo --clips` asks; it listens only while the queue is on.
    let server = ClipServer()
    private var era = ClipEra()
    private var observers: [NSObjectProtocol] = []
    /// Paste Next actions waiting for the modifier keys to be let go and the previous paste to finish.
    private var pastesDue: [PasteRequest] = []
    private var pasting = false
    private let away = AwayWatch()
    /// Ends whenever the other Mac's copies are dropped, so a batch from it still being previewed then is dropped too.
    private var peerEra = ClipEra()
    /// The shortcut's keys and how they read, as last worked out for the keyboard layout.
    private var layoutCombo: KeyCombo?
    /// Unknown (outer nil) until first worked out.
    private var layoutText: String?? = .none
    var canCollect: Bool { enabled && !away.away }

    private static let work = DispatchQueue(label: "halo.clipqueue", qos: .userInitiated)
    private static let poll: TimeInterval = 0.5

    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            enabled ? start() : stop()
        }
    }

    init() {
        hotKey.onPress = { [weak self] in self?.pasteNext() }
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            // Switching input method (Pinyin and ABC) posts this too: act only when the layout moves V or renames a key.
            guard let self else { return }
            let previousText = self.layoutText, wasTaken = self.hotKeyTaken
            let combo = self.combo
            if combo != self.layoutCombo, self.enabled, self.shortcut == .standard, !self.hotKeyPaused {
                self.registerHotKey()
            } else {
                self.noteLayout(combo)
            }
            guard previousText != self.layoutText || wasTaken != self.hotKeyTaken else { return }
            self.onKeyboardLayoutChanged?()
            if self.enabled { self.onChange?() }
        })
        away.onAway = { [weak self] in self?.forget() }
        away.onBack = { [weak self] in self?.resumeWatching() }
    }

    private func start() {
        // Copies are made at this Mac, so if macOS asks about reading the clipboard, the person is here to answer.
        if canCollect { ClipboardAccess.prime() }
        resumeWatching()
        let timer = Timer(timeInterval: Self.poll, repeats: true) { [weak self] _ in self?.check() }
        // Late by up to half the interval is fine; it lets macOS fold the wake-ups in with others.
        timer.tolerance = Self.poll / 2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        registerHotKey()
        server.start()
        onChange?()
    }

    private func registerHotKey() {
        let combo = combo
        let wasTaken = hotKeyTaken
        hotKey.unregister()
        hotKeyTaken = false
        noteLayout(combo)
        guard !hotKeyPaused, let combo else { return }
        hotKeyTaken = !hotKey.register(combo)
        if hotKeyTaken, !wasTaken { log?("clip queue: \(KeyLayout.text(combo)) is held by another app") }
    }

    private func noteLayout(_ combo: KeyCombo?) {
        layoutCombo = combo
        layoutText = .some(combo.map(KeyLayout.text))
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        hotKey.unregister()
        hotKeyTaken = false
        server.stop()
        forget()
    }

    /// What an agent last did with the queue, shown quietly on the shelf, in the menu and in Settings rather than as a
    /// notification. It goes with the copies: at lock, sleep, a clear, or once its copies would have expired.
    enum AgentAction { case read(Int), cleared }
    private(set) var agentTrace: (action: AgentAction, at: Date)?
    private(set) var readByAgent: Set<UUID> = []

    /// `count` is every copy the agent was answered about; `ids` only those whose content it saw.
    func noteAgent(read ids: [UUID], count: Int) {
        readByAgent.formUnion(ids)
        agentTrace = (.read(count), Date())
        onChange?()
    }

    func noteAgentCleared() {
        agentTrace = (.cleared, Date())
        onChange?()
    }

    var agentNote: String? {
        guard let (action, at) = agentTrace, Date().timeIntervalSince(at) < Queue.lifetime else { return nil }
        let time = at.formatted(date: .omitted, time: .shortened)
        switch action {
        case .read(1): return L("An agent read 1 copy · %@", time)
        case .read(let count): return L("An agent read %ld copies · %@", count, time)
        case .cleared: return L("An agent cleared the queue · %@", time)
        }
    }

    func forget() {
        let hadCopies = !queue.entries.isEmpty
        discardQueue()
        onForget?()
        if hadCopies { onChange?() }
    }

    private func resumeWatching() { watch.start(count: NSPasteboard.general.changeCount) }

    private func discardQueue() {
        era.end()
        readWork?.cancel()
        readWork = nil
        expireWork?.cancel()
        pastesDue.removeAll()
        carried.removeAll()
        onClipboard = nil
        queue.clear()
        readByAgent.removeAll()
        agentTrace = nil
        resumeWatching()
    }

    private func check() {
        guard enabled, !away.asleepOrLocked, readWork == nil else { return }
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard watch.changed(count: count) else { return }
        guard canCollect, ClipboardAccess.readAllowed else { return }
        let types = pasteboard.types?.map(\.rawValue) ?? []
        guard ClipFilter.mayShare(types), !ClipFilter.isConcealed(types) else { return }
        let pasteboardItems = pasteboard.pasteboardItems ?? []
        let from = origin?(count), at = Date(), began = era.current, peerBegan = peerEra.current
        // The data itself is read off the main thread, where the scroll tap lives: apps such as spreadsheets make
        // many formats only when asked, which can take a while.
        let work = DispatchWorkItem { [weak self] in
            defer {
                DispatchQueue.main.async {
                    guard let self, self.era.current == began else { return }
                    self.readWork = nil
                    self.check()
                }
            }
            guard !ClipboardAccess.screenLocked else { return }
            guard let read = Self.read(pasteboardItems) else {
                return DispatchQueue.main.async {
                    guard let self, self.canCollect, self.era.current == began else { return }
                    self.log?("clip queue: a copy over \(Queue.maxBytes / 1_048_576) MB was left out")
                }
            }
            // Verify the snapshot before potentially slow previews and image conversion. An empty copy has nothing to paste.
            guard read.bytes > 0, !ClipboardAccess.screenLocked, NSPasteboard.general.changeCount == count else { return }
            let hidden = ClipContent.holdsKey(read.items)
            let preview = hidden ? (nil, nil) : Self.preview(read.items)
            let dragImage = ImageDrag.Image.prepare(read.items, availableBytes: Queue.maxBytes - read.bytes)
            DispatchQueue.main.async {
                // A clip from the other Mac is dropped with the rest of its copies if sharing went off meanwhile.
                guard let self, self.canCollect, self.era.current == began, from == nil || self.peerEra.current == peerBegan else { return }
                // Types and sizes only; what was copied never goes into the log.
                self.log?("clip queue: kept\(hidden ? " hidden as a key" : "") \(read.items.flatMap { $0 }.map { "\($0.type) \($0.data.count)" }.joined(separator: ", "))")
                let copy = ClipCopy(items: read.items, from: from, preview: preview, file: Self.filePreview(read.items),
                                    preparedDragImage: dragImage, hidden: hidden)
                let entry = Queue.Entry(at: at, bytes: read.bytes + (dragImage?.data.count ?? 0), payload: copy)
                if self.queue.add(entry), NSPasteboard.general.changeCount == count {
                    self.onClipboard = (count, entry.id)
                    if from == nil { self.onLocalCopy?(count) }
                }
                self.scheduleExpiry()
                self.onChange?()
            }
        }
        readWork = work
        Self.work.async(execute: work)
    }

    /// Nil over the byte cap, so a copy is kept whole or not at all.
    private static func read(_ pasteboardItems: [NSPasteboardItem]) -> (items: [[(type: String, data: Data)]], bytes: Int)? {
        var items: [[(type: String, data: Data)]] = []
        var bytes = 0
        for item in pasteboardItems {
            var kept: [(type: String, data: Data)] = []
            let names = item.types.map(\.rawValue)
            for type in item.types where !ClipContent.skipped(type.rawValue, among: names) {
                guard let data = item.data(forType: type) else { continue }
                bytes += data.count
                guard bytes <= Queue.maxBytes else { return nil }
                kept.append((type.rawValue, data))
            }
            if !kept.isEmpty { items.append(kept) }
        }
        return (items, bytes)
    }

    // MARK: Taking copies out

    func pasteNext() {
        guard canCollect, AXIsProcessTrusted(), let entry = queue.pending.first,
              let app = NSWorkspace.shared.frontmostApplication else { return NSSound.beep() }
        guard pastesDue.count < queue.pending.count else { return }
        pastesDue.append(PasteRequest(app: app, batch: entry.batch))
        runPastes()
    }

    /// One paste at a time, each after the shortcut's modifier keys are let go: some apps read the modifier keys as
    /// they are when ⌘V arrives, and would take ⌃⌥⌘V for something else.
    private func runPastes() {
        guard !pasting, let request = pastesDue.first else { return }
        pasting = true
        let began = era.current
        waitForModifiers(until: .now() + 1.5) { [weak self] released in
            guard let self else { return }
            guard self.era.current == began, !self.pastesDue.isEmpty else { return self.pasteDone() }
            self.pastesDue.removeFirst()
            // Nothing is written or taken off the queue until the window is confirmed.
            request.confirm { [weak self] refused in
                guard let self else { return }
                // Forgotten while the window was checked (the queue went off, sleep): nothing to paste, no beep.
                guard self.era.current == began else { return self.pasteDone() }
                // The keys are down again for the next paste: wait for them once more rather than send ⌃⌥⌘V.
                if released, refused == nil, Self.modifiersHeld, !request.waitedAgain {
                    request.waitedAgain = true
                    self.pastesDue.insert(request, at: 0)
                    return self.pasteDone()
                }
                func cancel() {
                    NSSound.beep()
                    self.pasteDone()
                }
                if let refused { self.log?("clip queue: paste cancelled, \(refused)") }
                let events = Self.pasteEvents()
                guard released, refused == nil, !Self.modifiersHeld, self.canCollect, AXIsProcessTrusted(), let events,
                      let entry = self.queue.pending.first, entry.batch == request.batch,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == request.pid else { return cancel() }
                if let moved = request.stillFocused() {
                    self.log?("clip queue: paste cancelled, \(moved)")
                    return cancel()
                }
                // The app in front is asked again around the write, as that question may have taken a moment.
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == request.pid, self.write(entry),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == request.pid else { return cancel() }
                self.queue.remove(entry.id)
                for event in events { event.postToPid(request.pid) }
                self.onChange?()
                // Time for the app to read this one before the next replaces it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in self?.pasteDone() }
            }
        }
    }

    private func pasteDone() {
        pasting = false
        runPastes()
    }

    private static var modifiersHeld: Bool {
        !CGEventSource.flagsState(.combinedSessionState).intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand]).isEmpty
    }

    private func waitForModifiers(until deadline: DispatchTime, then: @escaping (Bool) -> Void) {
        let held = Self.modifiersHeld
        if !held || .now() >= deadline { return then(!held) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.waitForModifiers(until: deadline, then: then) }
    }

    private static func pasteEvents() -> [CGEvent]? {
        let source = CGEventSource(stateID: .combinedSessionState)
        let v = KeyLayout.code(for: "v")
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return [down, up]
    }

    /// A click on the shelf: the copy goes on the clipboard, for ⌘V. It stays on the shelf.
    func put(_ id: UUID) {
        guard canCollect, let entry = queue.entry(id) else { return }
        write(entry)
    }

    func remove(_ id: UUID) {
        guard queue.remove(id) != nil else { return }
        onChange?()
    }

    /// The other Mac's clips go when the clipboard between the Macs forgets what it holds (unpaired, switched off,
    /// sleep or lock), as everything else it brought does.
    func dropPeerCopies() {
        peerEra.end()
        // A clip from the other Mac stays on the clipboard. Not polled yet, it is not taken in afterwards either.
        let count = NSPasteboard.general.changeCount
        if origin?(count) != nil { watch.wrote(count: count) }
        if queue.removeAll(where: { $0.from != nil }) { onChange?() }
    }

    func clear() {
        discardQueue()
        onChange?()
    }

    @discardableResult
    private func write(_ entry: Queue.Entry) -> Bool {
        let copy = entry.payload
        let pasteboard = NSPasteboard.general
        let replacedLocalCopy = copy.from != nil && localClipboardChanged?() == true
        pasteboard.prepareForNewContents(with: copy.from != nil ? .currentHostOnly : [])
        guard pasteboard.writeObjects(copy.pasteboardItems()) else { return false }
        watch.wrote(count: pasteboard.changeCount)
        onClipboard = (pasteboard.changeCount, entry.id)
        if let from = copy.from { onPeerWrite?(pasteboard.changeCount, from, replacedLocalCopy) }
        return true
    }

    // MARK: Carrying a batch between the Macs

    /// A copy as the other Mac can take it.
    struct Carry {
        let id: UUID
        let age: Int
        let items: [(type: String, data: Data)]
        /// An image that is not PNG, converted off the main thread.
        let image: Data?
    }

    /// What is left of the current batch, oldest first.
    struct CarryBatch {
        let copies: [Carry]
        let clipboardInQueue: Bool
        let stillHeld: () -> Bool
    }

    /// Nil with nothing to carry. `stillHeld` turns false once the queue is turned off, cleared or forgotten, so the
    /// rest of a slow batch is not sent.
    func batchToCarry(at count: Int) -> CarryBatch? {
        guard canCollect else { return nil }
        let now = Date()
        let copies = queue.toCarry(carried: carried) { $0.from == nil && !$0.hidden }.compactMap { entry -> Carry? in
            // Text over the cap is left here rather than cut the batch short on the way. An image is judged once it is
            // a PNG: a screenshot's TIFF is many times larger.
            guard let first = entry.payload.items.first,
                  let (items, image) = ClipContent.carried(first, fallbackPNG: entry.payload.preparedDragImage?.data),
                  items.reduce(0, { $0 + $1.data.count }) <= LinkClip.maxTotal else { return nil }
            return Carry(id: entry.id, age: max(0, Int(now.timeIntervalSince(entry.at))), items: items, image: image)
        }
        guard !copies.isEmpty else { return nil }
        // One of this batch, or one the shortcut already pasted out; an older copy clicked on the shelf still follows.
        let inQueue = onClipboard.map { held in
            held.count == count && (copies.contains { $0.id == held.id } || queue.entry(held.id) == nil)
        } ?? false
        let began = era.current
        let stillHeld = { [weak self] in self.map { $0.canCollect && $0.era.current == began } ?? false }
        return CarryBatch(copies: Array(copies.suffix(LinkClip.Batch.maxCount)), clipboardInQueue: inQueue, stillHeld: stillHeld)
    }

    func markCarried(_ ids: [UUID]) {
        carried.formUnion(ids)
    }

    /// The clipboard between the Macs wrote the last copy of a batch it is handing over: not a new copy to take in.
    func ignoreWrite(count: Int) {
        watch.wrote(count: count)
    }

    /// A run of copies carried over from the other Mac: previewed off the main thread, then added as a batch of its own.
    /// False with the queue off, so the clipboard between the Macs takes just the last one, as it would without a queue.
    func takeBatch(_ parts: [ClipBatchAssembler.Part], from: String, current: @escaping () -> Bool) -> Bool {
        guard canCollect else { return false }
        let arrived = Date(), began = era.current, peerBegan = peerEra.current
        Self.work.async { [weak self] in
            guard !ClipboardAccess.screenLocked else { return }
            let entries = parts.map { part -> Queue.Entry in
                let items = [part.items]
                let hidden = ClipContent.holdsKey(items)
                let copy = ClipCopy(items: items, from: from, preview: hidden ? (nil, nil) : Self.preview(items), hidden: hidden)
                return Queue.Entry(at: arrived.addingTimeInterval(-TimeInterval(part.age)), bytes: part.bytes, payload: copy)
            }
            DispatchQueue.main.async {
                guard let self, self.canCollect, self.era.current == began, self.peerEra.current == peerBegan else { return }
                self.queue.addBatch(entries, arrived: arrived, current: current())
                let hidden = entries.filter(\.payload.hidden).count
                self.log?("clip queue: took \(entries.count) copies from the other Mac\(hidden > 0 ? ", \(hidden) hidden as keys" : "")")
                self.scheduleExpiry()
                self.onChange?()
            }
        }
        return true
    }

    private func scheduleExpiry() {
        expireWork?.cancel()
        guard let next = queue.nextExpiry else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.queue.expire(now: Date()) { self.onChange?() }
            self.scheduleExpiry()
        }
        expireWork = work
        // Wall-clock time: a Mac asleep in between does not stretch the lifetime (sleep forgets it all anyway).
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0, next.timeIntervalSinceNow), execute: work)
    }

    // MARK: Preview

    private static let textTypes = ["public.utf8-plain-text", "public.plain-text"]
    private static let imageTypes = ["public.png", "public.tiff", "public.jpeg", "public.heic", "com.compuserve.gif"]

    /// Made off the main thread: an image's thumbnail and the first line of text.
    private static func preview(_ items: [[(type: String, data: Data)]]) -> (title: String?, thumbnail: NSImage?) {
        let all = items.flatMap { $0 }
        let text = all.first { textTypes.contains($0.type) }.flatMap { String(data: $0.data, encoding: .utf8) }.flatMap(ClipContent.firstLine)
        let image = all.first { imageTypes.contains($0.type) }.flatMap { ClipPreview.image($0.data, side: 44)?.thumbnail }
        return (text, image)
    }

    /// A copied file's name and its kind's icon, made on the main thread (interface text and AppKit) from the path
    /// alone, so a file on the Desktop is never opened for it.
    private static func filePreview(_ items: [[(type: String, data: Data)]]) -> (title: String, icon: NSImage)? {
        let files = items.flatMap { $0 }.filter { $0.type == "public.file-url" }
            .compactMap { String(data: $0.data, encoding: .utf8).flatMap(URL.init(string:)) }
        guard let file = files.first else { return nil }
        let name = files.count > 1 ? L("%@ and %ld more", file.lastPathComponent, files.count - 1) : file.lastPathComponent
        return (name, NSWorkspace.shared.icon(for: UTType(filenameExtension: file.pathExtension) ?? .data))
    }
}
