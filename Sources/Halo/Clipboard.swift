// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import ImageIO
import HaloCore
import notify

/// Which Mac the person is at, from Universal Control's own notification: it is posted whenever the shared pointer or
/// keyboard moves between Macs, and its state says which of them is away. The name is undocumented (read from
/// Universal Control's log); if it never fires, the clipboard just does not follow, and the menu can still fetch it.
final class PointerWatch {
    /// Set while this Mac's pointer is on the other Mac; 0x1 is the keyboard, which follows on the next click.
    private static let pointerAway: UInt64 = 0x2
    private var token = NOTIFY_TOKEN_INVALID
    /// Whether the pointer is on this Mac; nil while not watching.
    private(set) var here: Bool?
    var onArrive: (() -> Void)?
    var onLeave: (() -> Void)?

    func start() {
        guard token == NOTIFY_TOKEN_INVALID else { return }
        let status = notify_register_dispatch("user.uid.\(getuid()).com.apple.universalcontrol.inputstate", &token, .main) { [weak self] token in
            self?.update(token)
        }
        guard status == NOTIFY_STATUS_OK else { token = NOTIFY_TOKEN_INVALID; return }
        here = state(token).map { $0 & Self.pointerAway == 0 } ?? true
    }

    func stop() {
        if token != NOTIFY_TOKEN_INVALID { notify_cancel(token) }
        token = NOTIFY_TOKEN_INVALID
        here = nil
    }

    private func state(_ token: Int32) -> UInt64? {
        var state: UInt64 = 0
        return notify_get_state(token, &state) == NOTIFY_STATUS_OK ? state : nil
    }

    private func update(_ token: Int32) {
        guard let state = state(token) else { return }
        let now = state & Self.pointerAway == 0
        guard now != here else { return }
        here = now
        now ? onArrive?() : onLeave?()
    }
}

/// Sleep and a locked screen, when both clipboard features forget what they hold. Each owner sets `onAway` and
/// `onBack`; the flags are already set when they run.
final class AwayWatch {
    private(set) var sleeping = false
    private(set) var locked = false
    var onAway: (() -> Void)?
    var onBack: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    /// Asleep or locked, as the notifications said.
    var asleepOrLocked: Bool { sleeping || locked }
    /// Also a screen macOS reports as locked without having said so (Halo started while it was).
    var away: Bool { asleepOrLocked || ClipboardAccess.screenLocked }

    init() {
        let workspace = NSWorkspace.shared.notificationCenter, distributed = DistributedNotificationCenter.default()
        let changes: [(NotificationCenter, Notification.Name, (AwayWatch) -> Void)] = [
            (workspace, NSWorkspace.willSleepNotification, { $0.sleeping = true; $0.onAway?() }),
            (workspace, NSWorkspace.didWakeNotification, { $0.sleeping = false; $0.onBack?() }),
            (distributed, .init("com.apple.screenIsLocked"), { $0.locked = true; $0.onAway?() }),
            (distributed, .init("com.apple.screenIsUnlocked"), { $0.locked = false; $0.onBack?() }),
        ]
        observers = changes.map { center, name, change in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self.map(change) }
        }
    }
}

/// Whether macOS lets Halo read the clipboard without a paste and without asking, shared by the clipboard between
/// Macs and the clip queue.
enum ClipboardAccess {
    static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// The clipboard was read once with macOS still at its default and nothing asked: reading does not prompt here.
    private static var readQuietly = false

    /// Asked on a Mac the person is not at, the question would wait there unseen, and asked on every copy it would be
    /// in the way, so Halo reads only once it is allowed, or once a read at the default setting passed without a question.
    static var readAllowed: Bool {
        let behavior = NSPasteboard.general.accessBehavior
        return behavior == .alwaysAllow || (behavior == .default && readQuietly)
    }

    /// Whether the person has to allow Halo in System Settings before it can read the clipboard.
    static var readNeedsSettings: Bool {
        let behavior = NSPasteboard.general.accessBehavior
        return behavior == .ask || behavior == .alwaysDeny
    }

    /// Reads the clipboard once while the person is at this Mac, so if macOS asks, the question comes now, here.
    static func prime() {
        guard NSPasteboard.general.accessBehavior == .default, !readQuietly else { return }
        if let type = NSPasteboard.general.pasteboardItems?.first?.types.first { _ = NSPasteboard.general.data(forType: type) }
        readQuietly = NSPasteboard.general.accessBehavior == .default
    }
}

/// The clipboard following the person between the two Macs. Leaving a Mac after copying there sends what was copied;
/// the other Mac writes it to its clipboard once it has all of it and the person is there, so ⌘V never waits on the
/// network. Nothing is polled and nothing touches the disk: the clipboard is read once on leaving, and what arrives
/// stays in memory until the next one, sleep or a locked screen. It never interrupts: what did not come over is noted
/// in the menu, not announced. Packing, hashing and thumbnails run off the main thread, where the scroll tap lives.
final class ClipboardShare {
    struct Received {
        let from: String
        let at: Date
        let items: [(type: String, data: Data)]
        /// The first line of text, for the menu; nil for a password or a key.
        let text: String?
        let thumbnail: NSImage?
        let pixels: NSSize?
        let concealed: Bool
        /// What looks like an API key or a private key: pasted as it is, never shown.
        var hidden = false
        /// The last copy of a batch the clip queue already holds: writing it is not a new copy for the queue.
        var queued = false

        /// What the menu calls it: its first line, else what kind of thing it is.
        var title: String { hidden ? L("Key · Hidden") : text ?? (thumbnail != nil ? L("Image") : L("Clipboard")) }
    }

    /// A password stays on the receiving Mac's clipboard this long, as password managers clear their own.
    static let concealedLifetime: TimeInterval = 90
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let work = DispatchQueue(label: "halo.clipboard", qos: .userInitiated)

    private(set) var received: Received?
    /// Why the last clipboard did not come over, for the menu; cleared when one does.
    private(set) var problem: String?
    var log: ((String) -> Void)?
    /// Called whenever everything from the other Mac is forgotten, so the clip queue drops its clips too.
    var onForget: (() -> Void)?
    /// The clip queue's batch to carry over on leaving.
    var batchToCarry: ((Int) -> ClipCollector.CarryBatch?)?
    /// The other Mac took the whole batch.
    var onCarried: (([UUID]) -> Void)?
    /// A batch came over; false when the clip queue here is off and only the last copy is taken. `current` is false
    /// when something was copied here since arriving, which the batch must not push aside.
    var takeBatch: (([ClipBatchAssembler.Part], String, @escaping () -> Bool) -> Bool)?
    /// Drops a batch whose rest stopped coming (the link dropped, the sender gave up), rather than hold its copies.
    private var batchStale: DispatchWorkItem?
    private var batchLastActivity: DispatchTime?
    /// The last copy of a batch was written to the clipboard at this change count; the queue has it already.
    var onQueuedWrite: ((Int) -> Void)?
    private var batchAssembler = ClipBatchAssembler()
    private let link: HaloLink
    private let watch = PointerWatch()
    private var visit = ClipVisit()
    private var assembler = ClipAssembler()
    /// Arrived while the person was at the other Mac; written when they come over.
    private var pending: Received?
    /// The clip being assembled, and how its header relates to the outstanding manual fetch.
    private var incoming: LinkClip?
    private var incomingResponse = ClipFetch.Response.automatic
    /// A clip being sent. What is to follow it waits in `queued`, the clipboard as it was on leaving included.
    private var sending = false
    private var queued: ClipFollowUp<Result<Read, ClipDecline>>?
    /// The clipboard change count right after Halo wrote a password, so only that write is ever cleared.
    private var concealedWrite: Int?
    private var clearWork: DispatchWorkItem?
    /// Drops a password from the menu and from `pending` when its lifetime is up, written or not.
    private var expireWork: DispatchWorkItem?
    private var fetchRequest = ClipFetch()
    /// The clipboard change count of Halo's last write of a clip from the other Mac, and that Mac's name, so the clip
    /// queue knows where it came from and writes it back for this Mac only.
    private var lastWrite: (count: Int, from: String)?
    /// Ends whenever everything is forgotten, so a clipboard still being packed or previewed then goes nowhere.
    private var era = ClipEra()
    private let away = AwayWatch()
    private var unavailable: Bool { away.away }

    /// This Mac's clipboard switch.
    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            if enabled {
                watch.start()
                visit.arrived(count: NSPasteboard.general.changeCount)
            } else {
                watch.stop()
                forget()
            }
        }
    }

    /// Whether the paired Mac sends and takes clipboards: nil while no snapshot has come, false with its switch off.
    var peerClipboard: Bool? { link.peer?.snapshot?.clipboard }
    /// Whether the paired Mac's clip queue is on, so it takes a run of copies as a batch.
    private var peerQueue: Bool { link.peer?.snapshot?.clipQueue == true }

    /// The clip queue wrote a copy that came from the other Mac: leaving now does not send it back.
    func peerCopyWritten(count: Int, from: String, replacedLocalCopy: Bool) {
        visit.wrote(count: count, replacedLocalCopy: replacedLocalCopy)
        lastWrite = (count, from)
    }

    func notedLocalCopy(count: Int) {
        guard enabled, !unavailable, watch.here != false, visit.copied(count: count) else { return }
        visit.notedLocalCopy()
    }

    init(link: HaloLink) {
        self.link = link
        watch.onArrive = { [weak self] in self?.arrived() }
        watch.onLeave = { [weak self] in self?.left() }
        away.onAway = { [weak self] in self?.forget() }
        away.onBack = { [weak self] in self?.visit.arrived(count: NSPasteboard.general.changeCount) }
    }

    /// Asks the paired Mac for its clipboard now, from the menu.
    func fetch() {
        guard enabled else { return }
        let id = fetchRequest.begin(allowsLegacy: link.peer?.snapshot?.clipRequestIDs != true,
                                    count: NSPasteboard.general.changeCount)
        if !link.send([.clipRequest(id)]) {
            fetchRequest.clear()
            note(L("Not connected to %@", link.peer?.name ?? ""))
        }
    }

    func connectionChanged() {
        if !link.online { fetchRequest.clear() }
    }


    /// The paired Mac's name when the clipboard at `count` is a clip Halo wrote from it.
    func origin(of count: Int) -> String? {
        lastWrite.flatMap { $0.count == count ? $0.from : nil }
    }

    /// Puts the last clipboard from the other Mac back, after something else was copied here.
    func reuse() {
        guard let received else { return }
        write(received)
    }

    func handle(_ message: LinkMessage) {
        guard enabled else { return }
        let blocked: Bool
        if case .clipChunk = message {
            // The header and final write check the session too. Avoid a WindowServer query for every 32 KiB chunk.
            blocked = away.asleepOrLocked
        } else {
            blocked = unavailable
        }
        if blocked {
            if case .clipRequest(let id) = message, peerClipboard == true { decline(.locked, requestID: id) }
            return
        }
        switch message {
        case .clipRequest(let id):
            send(.requested(id))
        case .clipDeclined(let code, let id):
            let response = fetchRequest.classify(requestID: id)
            guard fetchRequest.complete(response) != nil else { return }
            let name = link.peer?.name ?? ""
            log?("clipboard declined: \(code)")
            switch ClipDecline(rawValue: code) {
            case .privateContents: note(L("%@’s clipboard holds something temporary or forwarded", name))
            case .locked: note(L("%@ is locked", name))
            case .tooLarge: note(L("%@’s clipboard is over 16 MB", name))
            case .notAllowed: note(L("Halo on %@ can’t read the clipboard yet", name))
            case .empty: note(L("%@’s clipboard has no text or image", name))
            case .changed, nil: note(L("%@ didn’t send its clipboard", name))
            }
        case .clip(let clip):
            if let batch = clip.joinedBatch {
                batchAssembler.prepare(batch, bytes: clip.total)
                armBatchStale()
            } else {
                batchAssembler.reset()
                cancelBatchStale()
            }
            incoming = clip
            incomingResponse = fetchRequest.classify(requestID: clip.requestID, batched: clip.joinedBatch != nil)
            assembler.begin(clip)
        case .clipChunk(let chunk):
            // A batch's next copy is still coming in, however slowly: its wait starts again.
            if incoming?.batch != nil { armBatchStale() }
            // The rest of a clip whose start was forgotten (sleep, a locked screen): nothing to say about it.
            guard incoming != nil else { return log?("clipboard dropped: its start was forgotten") ?? () }
            do {
                guard let items = try assembler.add(chunk) else { return }
                let completed = incoming
                let concealed = completed?.concealed == true
                incoming = nil
                if let batch = completed?.joinedBatch, let completed {
                    guard let parts = batchAssembler.add(items, batch: batch, wireBytes: completed.total) else {
                        if !batchAssembler.collecting { cancelBatchStale() }
                        return
                    }
                    cancelBatchStale()
                    return tookBatch(parts)
                }
                // Only types a newer Halo added: nothing to write, and writing nothing would empty the clipboard.
                guard !items.isEmpty else { return log?("clipboard dropped: no type this version knows") ?? () }
                took(items, concealed: concealed, response: incomingResponse)
            } catch {
                incoming = nil
                guard fetchRequest.complete(incomingResponse) != nil else { return }
                log?("clipboard dropped: \(error)")
                note(L("%@ didn’t send its clipboard", link.peer?.name ?? ""))
            }
        default:
            break
        }
    }

    private func arrived() {
        guard !unavailable else { return }
        let preserveLocal = copiedHere
        visit.arrived(count: NSPasteboard.general.changeCount)
        ClipboardAccess.prime()
        if let pending {
            self.pending = nil
            if !preserveLocal { write(pending) }
        }
    }

    /// On leaving, a run of copies goes over as a batch when the other Mac's clip queue takes one; the clipboard as it
    /// is then follows it if it is something else (a password, or an older copy clicked on the shelf).
    private func left() {
        guard enabled, !unavailable else { return }
        let count = NSPasteboard.general.changeCount
        let onLocalClipboard = localClipboardChanged(at: count)
        guard visit.left(count: count, onLocalClipboard: onLocalClipboard),
              peerClipboard == true else { return }
        // Not connected (just woken, say): the ordinary path says so, and the batch waits for a crossing that can take it.
        if peerQueue, !sending, link.online, let batch = batchToCarry?(count) {
            sendBatch(batch.copies, stillHeld: batch.stillHeld)
            if onLocalClipboard { queued = .leaving(with: readNow(at: count), inBatch: batch.clipboardInQueue) }
            return
        }
        if onLocalClipboard { send(.leaving(readNow(at: count))) }
    }

    /// One copy at a time, each packed off the main thread and the next only once the network took it, so the link's
    /// other messages are not held behind the whole batch. A copy too large, or the link dropping, cuts it short; the
    /// other Mac then drops what it collected.
    private func sendBatch(_ copies: [ClipCollector.Carry], stillHeld: @escaping () -> Bool) {
        sending = true
        // Whatever happens on the way, these are not tried again on the next crossing: a failure would only repeat.
        onCarried?(copies.map(\.id))
        log?("sending \(copies.count) copies as a batch")
        sendPart(of: copies, at: 0, id: UUID().uuidString, began: era.current, stillHeld: stillHeld)
    }

    private func sendPart(of copies: [ClipCollector.Carry], at index: Int, id: String, began: Int,
                          stillHeld: @escaping () -> Bool) {
        guard index < copies.count else {
            // The last copy's send also ends when the connection closes; only a link still up means it was taken.
            log?(link.online ? "sent \(copies.count) copies as a batch" : "batch cut short: the connection closed")
            return sent()
        }
        let copy = copies[index]
        let batch = LinkClip.Batch(id: id, index: index, count: copies.count, age: copy.age)
        Self.work.async { [weak self] in
            let frames = Self.frames(Read(items: copy.items, tiff: copy.image, concealed: false), batch: batch)
            DispatchQueue.main.async {
                guard let self else { return }
                // The clip queue here turned off or cleared on the way: what is left of the batch is not sent either.
                guard self.era.allows(began, enabled: self.enabled, locked: self.unavailable), self.peerClipboard == true, self.peerQueue,
                      stillHeld() else {
                    self.log?("batch not sent: forgotten, turned off, cleared, locked or no longer taken while packed")
                    return self.sent()
                }
                guard let frames else {
                    // The clipboard still goes, on its own, as it would without a batch.
                    self.log?("batch cut short: copy \(index + 1) is over \(LinkClip.maxTotal / 1_048_576) MB")
                    self.queued?.batchCut()
                    return self.sent()
                }
                let sent = self.link.send(frames: frames.data) { [weak self] in
                    self?.sendPart(of: copies, at: index + 1, id: id, began: began, stillHeld: stillHeld)
                }
                if sent {
                    self.log?("sent batch copy \(index + 1)/\(copies.count): \(frames.summary)")
                } else {
                    self.notConnected(to: self.link.peer?.name ?? "")
                }
            }
        }
    }

    /// Whether the person copied something here since arriving. What Apple's Universal Clipboard brought in from
    /// another device does not count: with it on, the copy made on the other Mac often lands here first, before Halo's.
    var localClipboardChanged: Bool { localClipboardChanged(at: NSPasteboard.general.changeCount) }

    private func localClipboardChanged(at count: Int) -> Bool {
        guard visit.copied(count: count) else { return false }
        return NSPasteboard.general.changeCount == count && !fromAnotherDevice
    }

    /// The clipboard came in through Universal Clipboard: not copied here.
    private var fromAnotherDevice: Bool {
        guard ClipboardAccess.readAllowed else { return false }
        return NSPasteboard.general.types?.contains(.init("com.apple.is-remote-clipboard")) ?? false
    }

    private var copiedHere: Bool { visit.copiedDuringVisit(onLocalClipboard: localClipboardChanged) }

    /// One timer per in-progress batch, even when thousands of wire chunks extend its deadline.
    private func armBatchStale() {
        let now = DispatchTime.now()
        batchLastActivity = now
        if batchStale == nil { scheduleBatchStale(at: now + 60) }
    }

    private func scheduleBatchStale(at deadline: DispatchTime) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, let last = self.batchLastActivity else { return }
            let expires = last + 60
            if .now() < expires { return self.scheduleBatchStale(at: expires) }
            self.cancelBatchStale()
            self.batchAssembler.reset()
            self.assembler = ClipAssembler()
            self.incoming = nil
            self.log?("batch dropped: the rest did not come")
        }
        batchStale = work
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
    }

    private func cancelBatchStale() {
        batchStale?.cancel()
        batchStale = nil
        batchLastActivity = nil
    }

    /// A batch is in: the clip queue takes all of it, and the last copy goes on the clipboard as a single clip would.
    private func tookBatch(_ parts: [ClipBatchAssembler.Part]) {
        guard !unavailable, let last = parts.last else { return }
        // Copied here since arriving (and the person is here): the batch goes in behind that, not ahead of it.
        let hadLocalCopy = copiedHere
        let queued = takeBatch?(parts, link.peer?.name ?? "") { [weak self] in
            guard let self else { return false }
            return !hadLocalCopy && !self.copiedHere
        } ?? false
        log?("received a batch of \(parts.count) copies\(queued ? "" : "; the clip queue is off, so only the last is kept")")
        took(last.items, concealed: false, queued: queued)
    }

    private enum Outgoing {
        case requested(UUID?)
        case leaving(Result<Read, ClipDecline>)
    }

    /// Sends the clipboard, or says why not: always when asked; on leaving only when the person would otherwise wonder
    /// why ⌘V brings nothing, not for something an app only put there for a moment.
    private func send(_ outgoing: Outgoing) {
        guard peerClipboard == true else { return }
        guard !sending else {
            var waiting = queued ?? ClipFollowUp()
            switch outgoing {
            case .requested(let id): waiting.askedFor(id)
            case .leaving(let snapshot): waiting.leftAgain(with: snapshot)
            }
            queued = waiting
            return
        }
        let asked: Bool, requestID: UUID?, outcome: Result<Read, ClipDecline>
        switch outgoing {
        case .requested(let id):
            asked = true
            requestID = id
            outcome = readNow(at: NSPasteboard.general.changeCount)
        case .leaving(let snapshot):
            asked = false
            requestID = nil
            outcome = snapshot
        }
        guard case .success(let read) = outcome else {
            if case .failure(let reason) = outcome {
                log?("clipboard kept: \(reason.rawValue) (\(asked ? "asked" : "left"))")
                if asked || reason == .tooLarge || reason == .notAllowed { decline(reason, requestID: requestID) }
            }
            return
        }
        sending = true
        let peer = link.peer?.name ?? "", began = era.current
        Self.work.async { [weak self] in
            let frames = Self.frames(read, requestID: requestID)
            DispatchQueue.main.async {
                guard let self else { return }
                // Turned off, locked or asleep while it was packed, or the other Mac stopped taking clipboards: not sent.
                guard self.era.allows(began, enabled: self.enabled, locked: self.unavailable), self.peerClipboard == true else {
                    self.log?("clipboard not sent: forgotten, turned off, locked or no longer taken while packed (\(asked ? "asked" : "left"))")
                    return self.sent()
                }
                guard let frames else {
                    self.decline(.tooLarge, requestID: requestID)
                    return self.sent()
                }
                let sent = self.link.send(frames: frames.data) { [weak self] in self?.sent() }
                if sent {
                    // Sizes only; what was copied never goes into the log.
                    self.log?("sent clipboard: \(frames.summary) (\(asked ? "asked" : "left"))")
                } else {
                    self.notConnected(to: peer)
                }
            }
        }
    }

    /// The link was gone when a clip was to go: nothing waiting goes either.
    private func notConnected(to peer: String) {
        queued = nil
        sending = false
        note(L("Not connected to %@", peer))
    }

    /// One send is over; a clipboard wanted meanwhile goes now, as it is now.
    private func sent() {
        sending = false
        guard let waiting = queued else { return }
        queued = nil
        // The switch may have gone off, or the screen locked, while the first one was on its way.
        guard enabled, !unavailable else { return }
        switch waiting.next {
        case .current(let id): send(.requested(id))
        case .snapshot(let left): send(.leaving(left))
        case .nothing: break
        }
    }

    private func readNow(at count: Int) -> Result<Read, ClipDecline> { unavailable ? .failure(.locked) : read(at: count) }

    /// The wire frames for a read clipboard, the image turned into PNG first if it came as TIFF; nil over the cap.
    private static func frames(_ read: Read, batch: LinkClip.Batch? = nil, requestID: UUID? = nil) -> (data: [Data], summary: String)? {
        var items = read.items
        if let tiff = read.tiff, let png = ClipPreview.png(for: tiff) {
            items.append((NSPasteboard.PasteboardType.png.rawValue, png))
        }
        while items.reduce(0, { $0 + $1.data.count }) > LinkClip.maxTotal,
              let extra = items.lastIndex(where: { $0.type == "public.html" || $0.type == "public.rtf" }) {
            items.remove(at: extra)
        }
        guard let packed = LinkClip.pack(items, concealed: read.concealed, batch: batch, requestID: requestID),
              let frames = try? ([.clip(packed.clip)] + packed.chunks.map(LinkMessage.clipChunk)).map(LinkFrame.encode) else { return nil }
        return (frames, packed.clip.items.map { "\($0.type) \($0.size)" }.joined(separator: ", "))
    }

    private func decline(_ reason: ClipDecline, requestID: UUID?) {
        link.send([.clipDeclined(reason.rawValue, requestID: requestID)])
    }

    private struct Read {
        var items: [(type: String, data: Data)]
        /// An image only as TIFF, converted off the main thread.
        var tiff: Data?
        var concealed: Bool
    }

    /// What may go to the other Mac: nothing an app only put there for a moment, that came in from another device or
    /// that is a copied file; else its text, rich text, web text and image, and whether it is a password.
    private func read(at count: Int) -> Result<Read, ClipDecline> {
        guard ClipboardAccess.readAllowed else { return .failure(.notAllowed) }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == count else { return .failure(.changed) }
        guard origin(of: count) == nil else { return .failure(.privateContents) }
        let types = pasteboard.types?.map(\.rawValue) ?? []
        guard !types.isEmpty else { return .failure(.empty) }
        guard ClipFilter.mayShare(types) else { return .failure(.privateContents) }
        // Each item's own types: Finder also offers the icon as TIFF for the whole clipboard.
        guard !ClipContent.holdsOnlyFiles(pasteboard.pasteboardItems?.map { $0.types.map(\.rawValue) } ?? []) else {
            log?("clipboard holds a copied file: not sent")
            return .failure(.empty)
        }
        let items: [(type: String, data: Data)] = LinkClip.types.compactMap { type in
            types.contains(type) ? pasteboard.data(forType: .init(type)).map { (type, $0) } : nil
        }
        let tiff = types.contains(NSPasteboard.PasteboardType.png.rawValue) ? nil : pasteboard.data(forType: .tiff)
        // A clipboard owner can change in another process while we read. The privacy markers and data must match.
        guard pasteboard.changeCount == count else { return .failure(.changed) }
        guard !items.isEmpty || tiff != nil else { return .failure(.empty) }
        return .success(Read(items: items, tiff: tiff, concealed: ClipFilter.isConcealed(types)))
    }

    /// The preview is made off the main thread; then the clip is written, unless the person is still at the other Mac
    /// (written when they come over) or already copied something here since arriving (kept in the menu instead). An
    /// answer to `fetch` is written at once, the person asked for it here, unless they copied something here while
    /// waiting for it.
    private func took(_ items: [(type: String, data: Data)], concealed: Bool, response: ClipFetch.Response = .automatic,
                      queued: Bool = false) {
        guard !unavailable, response != .stale else { return }
        let from = link.peer?.name ?? "", at = Date(), began = era.current
        log?("received clipboard: \(items.map { "\($0.type) \($0.data.count)" }.joined(separator: ", "))\(concealed ? " (concealed)" : "")")
        Self.work.async { [weak self] in
            // A password or a key gets no preview, here or in the menu.
            let hidden = !concealed && ClipContent.holdsKey([items])
            let shown = !concealed && !hidden
            let text = shown ? items.first { $0.type == "public.utf8-plain-text" }.flatMap { String(data: $0.data, encoding: .utf8) } : nil
            let image = shown ? items.first { $0.type == "public.png" }.flatMap { ClipPreview.image($0.data) } : nil
            let received = Received(from: from, at: at, items: items, text: text.flatMap(ClipContent.firstLine),
                                    thumbnail: image?.thumbnail, pixels: image?.pixels, concealed: concealed, hidden: hidden,
                                    queued: queued)
            DispatchQueue.main.async {
                // Forgotten (sleep, a locked screen, the switch, unpairing) while the preview was made: it stays forgotten.
                guard let self, self.era.allows(began, enabled: self.enabled, locked: self.unavailable) else { return }
                let copiedSinceAsking = self.fetchRequest.copiedSinceAsking(count: NSPasteboard.general.changeCount)
                    && !self.fromAnotherDevice
                guard let asked = self.fetchRequest.complete(response) else { return }
                self.received = received
                self.problem = nil
                if concealed { self.expire(received) }
                if asked {
                    // An older clip waiting for the person to come over would replace this one on arrival.
                    self.pending = nil
                    if copiedSinceAsking {
                        self.log?("clipboard kept in the menu: something was copied here since asking")
                    } else {
                        self.write(received)
                    }
                } else if self.watch.here == false {
                    self.pending = received
                } else if self.copiedHere {
                    self.log?("clipboard kept in the menu: something was copied here since arriving")
                } else {
                    self.write(received)
                }
            }
        }
    }

    /// Only on this Mac: Universal Clipboard does not pass it on to the other devices. A password keeps its mark, so
    /// clipboard managers here leave it alone too, and is cleared again after a while unless something replaced it.
    private func write(_ clip: Received) {
        guard !unavailable else { return }
        // A password's 90 seconds run from when it came over, not from when it is written.
        let left = clip.at.addingTimeInterval(Self.concealedLifetime).timeIntervalSinceNow
        if clip.concealed, left <= 0 { return }
        let pasteboard = NSPasteboard.general
        let replacedLocalCopy = localClipboardChanged
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem(clip.items)
        if clip.concealed { item.setData(Data(), forType: Self.concealedType) }
        pasteboard.writeObjects([item])
        peerCopyWritten(count: pasteboard.changeCount, from: clip.from, replacedLocalCopy: replacedLocalCopy)
        fetchRequest.wrote(count: pasteboard.changeCount)
        if clip.queued { onQueuedWrite?(pasteboard.changeCount) }
        clearWork?.cancel()
        concealedWrite = clip.concealed ? pasteboard.changeCount : nil
        guard clip.concealed else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.clearConcealed()
            if let received = self.received, received.concealed, received.at == clip.at {
                self.received = nil
            }
        }
        clearWork = work
        // Wall-clock time: a Mac asleep in between does not stretch the 90 seconds.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + left, execute: work)
    }

    /// A password not yet written (waiting for the person to come over) or kept in the menu goes when its lifetime is
    /// up, as one on the clipboard does.
    private func expire(_ clip: Received) {
        expireWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let received = self.received, received.concealed, received.at == clip.at { self.received = nil }
            if let pending = self.pending, pending.at == clip.at { self.pending = nil }
        }
        expireWork = work
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0, clip.at.addingTimeInterval(Self.concealedLifetime).timeIntervalSinceNow),
                                      execute: work)
    }

    /// Clears a password Halo wrote, if it is still what the clipboard holds.
    private func clearConcealed() {
        let pasteboard = NSPasteboard.general
        guard let written = concealedWrite, pasteboard.changeCount == written else { return }
        pasteboard.clearContents()
        visit.wrote(count: pasteboard.changeCount)
        fetchRequest.wrote(count: pasteboard.changeCount)
        concealedWrite = nil
    }

    private func note(_ text: String) {
        problem = text
    }

    /// Sleep, a locked screen, the switch turned off or unpairing: everything Halo holds from the other Mac goes, and a
    /// concealed password it wrote is cleared if the clipboard still holds it. Text or an image already written to the
    /// clipboard stays there.
    private func forget() {
        onForget?()
        era.end()
        clearWork?.cancel()
        expireWork?.cancel()
        fetchRequest.clear()
        clearConcealed()
        visit.arrived(count: NSPasteboard.general.changeCount)
        queued = nil
        incoming = nil
        assembler = ClipAssembler()
        batchAssembler.reset()
        cancelBatchStale()
        guard received != nil || pending != nil || problem != nil else { return }
        received = nil
        pending = nil
        problem = nil
    }
}

/// Images for the menu and the clip queue's shelf, made off the main thread.
enum ClipPreview {
    /// Check dimensions before decoding a compressed image at full size.
    static func png(for data: Data) -> Data? {
        let maxPixels = 32 * 1024 * 1024
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height else { return nil }
        return NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }

    /// The image's size and a thumbnail at twice `side` (the tile's by default), made by ImageIO without decoding the
    /// full image, so neither a large screenshot nor a crafted one costs more than the thumbnail.
    static func image(_ data: Data, side: CGFloat = RoundTile.side) -> (thumbnail: NSImage, pixels: NSSize)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: Int(side * 2)]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let scale = side / CGFloat(max(width, height))
        let size = NSSize(width: max(1, (CGFloat(width) * scale).rounded()), height: max(1, (CGFloat(height) * scale).rounded()))
        return (NSImage(cgImage: thumbnail, size: size), NSSize(width: width, height: height))
    }
}
