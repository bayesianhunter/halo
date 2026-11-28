// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

/// A clipboard handed to the paired Mac: what it holds and how big each part is, followed by the bytes in chunks.
/// It lives only in memory on both Macs.
public struct LinkClip: Codable, Equatable {
    /// A screenshot of a large display fits; anything bigger is not sent.
    public static let maxTotal = 16 * 1024 * 1024
    /// Raw bytes per chunk: base64 inside JSON makes it about 43 KB, well under the 64 KB frame cap.
    public static let chunkSize = 32 * 1024
    /// Text, rich text, web text and images. Files and anything an app made up stay behind.
    public static let types = ["public.utf8-plain-text", "public.rtf", "public.html", "public.png"]

    public struct Item: Codable, Equatable {
        public var type: String
        public var size: Int

        public init(type: String, size: Int) {
            self.type = type
            self.size = size
        }
    }

    /// One of a run of copies carried over together from the sender's clip queue, sent one after another in the
    /// order they were copied. A Halo that does not know it never gets one: batches go only to a Mac whose snapshot
    /// says its clip queue is on.
    public struct Batch: Codable, Equatable {
        public static let maxCount = 10
        public var id: String
        public var index: Int
        public var count: Int
        /// Seconds since it was copied: the two Macs' clocks may differ, and the queue's lifetime runs from the copy.
        public var age: Int

        public init(id: String, index: Int, count: Int, age: Int) {
            self.id = id
            self.index = index
            self.count = count
            self.age = age
        }

        var valid: Bool {
            UUID(uuidString: id) != nil && (1...Self.maxCount).contains(count) && (0..<count).contains(index) && (0...86_400).contains(age)
        }
    }

    public var id: String
    public var items: [Item]
    /// Of all items' bytes in order, checked once the last chunk is in.
    public var sha256: Data
    /// Marked as a password by the app it came from: the receiver keeps the mark, shows no preview and clears it soon.
    public var concealed: Bool?
    public var batch: Batch?
    /// Set on a manual fetch reply, never on an automatic handoff.
    public var requestID: UUID?

    public var total: Int { items.reduce(0) { $0 + $1.size } }

    /// The batch it is part of: a password never is, whatever its mark says, so it is always taken on its own.
    public var joinedBatch: Batch? { concealed == true ? nil : batch }

    public init(id: String, items: [Item], sha256: Data, concealed: Bool? = nil, batch: Batch? = nil, requestID: UUID? = nil) {
        self.id = id
        self.items = items
        self.sha256 = sha256
        self.concealed = concealed
        self.batch = batch
        self.requestID = requestID
    }

    /// Refuses a header that cannot describe a real clip before a single chunk is kept. A type this version does not
    /// know is allowed, since a newer Halo may send one; the assembler leaves it out.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        items = try c.decode([Item].self, forKey: .items)
        sha256 = try c.decode(Data.self, forKey: .sha256)
        concealed = try? c.decodeIfPresent(Bool.self, forKey: .concealed)
        // A batch mark that does not make sense is dropped, and the clip taken on its own.
        batch = (try? c.decodeIfPresent(Batch.self, forKey: .batch)).flatMap { $0?.valid == true ? $0 : nil }
        requestID = try? c.decodeIfPresent(UUID.self, forKey: .requestID)
        let types = items.map(\.type)
        // Each size is bounded before they are added up, so a hostile header cannot overflow the sum.
        guard UUID(uuidString: id) != nil, (1...8).contains(items.count), Set(types).count == types.count,
              types.allSatisfy({ (1...200).contains($0.count) }), items.allSatisfy({ (1...Self.maxTotal).contains($0.size) }),
              total <= Self.maxTotal, sha256.count == 32 else {
            throw DecodingError.dataCorruptedError(forKey: .items, in: c, debugDescription: "bad clip")
        }
    }

    /// The header and the chunks for these items; nil when there is nothing to send or it is over the cap.
    public static func pack(_ items: [(type: String, data: Data)], concealed: Bool = false,
                            batch: Batch? = nil, requestID: UUID? = nil) -> (clip: LinkClip, chunks: [LinkClipChunk])? {
        let items = items.filter { types.contains($0.type) && !$0.data.isEmpty }
        let bytes = items.reduce(into: Data()) { $0.append($1.data) }
        guard !items.isEmpty, bytes.count <= maxTotal else { return nil }
        let clip = LinkClip(id: UUID().uuidString, items: items.map { Item(type: $0.type, size: $0.data.count) },
                            sha256: Data(SHA256.hash(data: bytes)), concealed: concealed ? true : nil, batch: batch, requestID: requestID)
        let chunks = stride(from: 0, to: bytes.count, by: chunkSize).enumerated().map { index, start in
            LinkClipChunk(id: clip.id, index: index, data: bytes.subdata(in: start..<min(start + chunkSize, bytes.count)))
        }
        return (clip, chunks)
    }
}

public struct LinkClipChunk: Codable, Equatable {
    public var id: String
    public var index: Int
    public var data: Data

    public init(id: String, index: Int, data: Data) {
        self.id = id
        self.index = index
        self.data = data
    }
}

/// Puts a clip back together from its header and chunks, in order, and hands over the items once the hash matches.
public struct ClipAssembler {
    public enum Failure: Error { case unexpected, oversized, corrupt }

    private var clip: LinkClip?
    private var buffer = Data()
    private var digest = SHA256()
    private var next = 0
    /// The clip given up on: its remaining chunks are let pass quietly, so one broken transfer is one failure, not
    /// one per chunk.
    private var abandoned: String?
    public init() {}

    /// A new header drops whatever was still arriving.
    public mutating func begin(_ clip: LinkClip) {
        // A header sent again starts that clip afresh.
        if clip.id == abandoned { abandoned = nil }
        self.clip = clip
        buffer = Data()
        buffer.reserveCapacity(clip.total)
        digest = SHA256()
        next = 0
    }

    /// The items this Mac knows once this chunk completes the clip (empty when it knows none), nil while more are due
    /// or when the chunk belongs to a clip already given up on. Throws, and gives the clip up, when the chunk does not
    /// fit it.
    public mutating func add(_ chunk: LinkClipChunk) throws -> [(type: String, data: Data)]? {
        if chunk.id == abandoned { return nil }
        guard let clip, chunk.id == clip.id, chunk.index == next else { abandon(chunk.id); throw Failure.unexpected }
        guard chunk.data.count <= LinkClip.chunkSize, buffer.count + chunk.data.count <= clip.total else {
            abandon(clip.id)
            throw Failure.oversized
        }
        buffer.append(chunk.data)
        digest.update(data: chunk.data)
        next += 1
        guard buffer.count == clip.total else { return nil }
        defer { reset() }
        guard Data(digest.finalize()) == clip.sha256 else { throw Failure.corrupt }
        var offset = buffer.startIndex
        return clip.items.compactMap { item in
            defer { offset += item.size }
            return LinkClip.types.contains(item.type) ? (item.type, buffer[offset..<offset + item.size]) : nil
        }
    }

    private mutating func reset() {
        clip = nil
        buffer = Data()
        digest = SHA256()
        next = 0
    }

    private mutating func abandon(_ id: String) {
        reset()
        abandoned = id
    }
}

/// Collects the clips of a batch as each one is complete, and hands them over, in order, once the last is in. A clip
/// out of order, one of another batch or one on its own drops what was collected: the batch was cut short.
public struct ClipBatchAssembler {
    private static let maxBytes = ClipQueue<Data>.maxBytes

    public struct Part {
        public let items: [(type: String, data: Data)]
        public let age: Int
        public let bytes: Int
    }

    private var batch: (id: String, count: Int)?
    private var nextIndex = 0
    private var parts: [Part] = []
    public private(set) var bufferedBytes = 0
    public init() {}

    public var collecting: Bool { batch != nil }

    /// Reserve room for the next wire clip before allocating its buffer. Keep the latest copies, as the queue does.
    public mutating func prepare(_ mark: LinkClip.Batch, bytes: Int) {
        if mark.index == 0 { reset() }
        guard mark.index == 0 || (mark.id == batch?.id && mark.count == batch?.count && mark.index == nextIndex) else {
            reset()
            return
        }
        makeRoom(for: bytes)
    }

    /// A complete clip with its batch mark: the whole batch once this was its last clip, else nil.
    public mutating func add(_ items: [(type: String, data: Data)], batch: LinkClip.Batch, wireBytes: Int? = nil) -> [Part]? {
        let part = Part(items: items, age: batch.age, bytes: wireBytes ?? items.reduce(0) { $0 + $1.data.count })
        prepare(batch, bytes: part.bytes)
        if batch.index == 0 { self.batch = (batch.id, batch.count) }
        guard collecting else { return nil }
        nextIndex += 1
        if !items.isEmpty, part.bytes <= Self.maxBytes {
            parts.append(part)
            bufferedBytes += part.bytes
        }
        guard nextIndex == batch.count else { return nil }
        defer { reset() }
        return parts
    }

    public mutating func reset() {
        batch = nil
        nextIndex = 0
        bufferedBytes = 0
        parts = []
    }

    private mutating func makeRoom(for bytes: Int) {
        while !parts.isEmpty, bytes > Self.maxBytes - bufferedBytes {
            bufferedBytes -= parts.removeFirst().bytes
        }
    }
}

/// Why a Mac kept its clipboard: something an app put there for a moment or forwarded, a locked screen, over the cap,
/// macOS not letting Halo read it without asking, nothing Halo carries, or a change while it was read.
public enum ClipDecline: String, Codable, Error {
    case privateContents = "private", locked, tooLarge, notAllowed, empty, changed
}

/// Decided from the clipboard's types alone (the markers of nspasteboard.org, older names included), never its contents.
public enum ClipFilter {
    /// What an app put there for a moment or made up itself, rather than something the person copied, and what
    /// Universal Clipboard already brought in from another device. None of it goes to the other Mac.
    public static let kept: Set<String> = [
        "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "de.petermaurer.TransientPasteboardType",
        "com.typeit4me.clipping", "Pasteboard generator type", "com.apple.is-remote-clipboard",
    ]
    /// A password copied from a password manager. It does go over, since the person may well mean to paste it there.
    public static let concealed: Set<String> = ["org.nspasteboard.ConcealedType", "com.agilebits.onepassword"]

    public static func mayShare(_ types: [String]) -> Bool {
        !types.isEmpty && kept.isDisjoint(with: types)
    }

    public static func isConcealed(_ types: [String]) -> Bool {
        !concealed.isDisjoint(with: types)
    }
}

/// Tracks the clipboard over one stay on this Mac: what it was when the person arrived, so on leaving Halo knows
/// whether they copied something here. Halo's own writes move the baseline, so they never count as a copy.
public struct ClipVisit {
    private var baseline: Int?
    private var earlierLocalCopy = false
    public init() {}

    public mutating func arrived(count: Int) {
        baseline = count
        earlierLocalCopy = false
    }

    public mutating func wrote(count: Int, replacedLocalCopy: Bool = false) {
        baseline = count
        earlierLocalCopy = earlierLocalCopy || replacedLocalCopy
    }

    public mutating func notedLocalCopy() { earlierLocalCopy = true }

    /// Whether the person copied something here since arriving, or since Halo last wrote the clipboard.
    public func copied(count: Int) -> Bool { baseline.map { $0 != count } ?? false }

    public func copiedDuringVisit(onLocalClipboard: Bool) -> Bool { earlierLocalCopy || onLocalClipboard }

    /// On leaving: whether the clipboard changed since the person arrived or Halo last wrote it.
    public mutating func left(count: Int, onLocalClipboard: Bool? = nil) -> Bool {
        defer { arrived(count: count) }
        return copiedDuringVisit(onLocalClipboard: onLocalClipboard ?? copied(count: count))
    }
}

/// What a clipboard handed to a background job may still do when the job is done. Sleep, a locked screen, the switch
/// turned off or unpairing start a new era; a job from an earlier one is dropped, even if the switch is back on by then.
public struct ClipEra {
    public private(set) var current = 0
    public init() {}

    /// Everything from before this is gone.
    public mutating func end() { current &+= 1 }

    /// Whether a job begun in `era` may still send or write: the same era, sharing on, the screen not locked.
    public func allows(_ era: Int, enabled: Bool, locked: Bool) -> Bool {
        era == current && enabled && !locked
    }
}

/// What goes to the other Mac once the clip being sent is through. Leaving, the clipboard is taken as it is then: by
/// the time a slow batch is through the person may be back and have copied something else, which must not go over
/// without them crossing again. Asked for, the clipboard goes as it is when it is sent, which is what was asked.
public struct ClipFollowUp<Content> {
    public enum Next {
        /// Read the clipboard now: the other Mac asked for it.
        case current(UUID?)
        /// What the clipboard held when the person left.
        case snapshot(Content)
        case nothing
    }

    private var request: Next?
    private var left: Content?
    /// The batch holds the clipboard already: it goes on its own only if the batch is cut short.
    private var onlyIfCut = false

    public init() {}

    /// Leaving with a batch: the clipboard as it is now follows it, unless the batch already holds it.
    public static func leaving(with content: Content, inBatch: Bool) -> Self {
        var followUp = Self()
        followUp.left = content
        followUp.onlyIfCut = inBatch
        return followUp
    }

    /// Leaving again while something is still on its way: the clipboard as it is now replaces what was kept.
    public mutating func leftAgain(with content: Content) {
        left = content
        onlyIfCut = false
    }

    public mutating func askedFor(_ id: UUID? = nil) { request = .current(id) }

    /// The batch stopped short: the clipboard goes on its own after all.
    public mutating func batchCut() { onlyIfCut = false }

    public var next: Next {
        if let request { return request }
        guard let left, !onlyIfCut else { return .nothing }
        return .snapshot(left)
    }
}

/// One outstanding manual clipboard request. The reply can arrive after an automatic batch and after a newer fetch.
/// It may come long after the request (a slow batch ahead of it), so it replaces the clipboard only if nothing was
/// copied here since asking: a copy made while waiting is what the person has moved on to.
public struct ClipFetch {
    public enum Response: Equatable {
        case automatic, reply(UUID), stale
    }

    private var pending: (id: UUID, legacyUntil: Date?, count: Int)?

    public init() {}

    /// `count`: the clipboard's change count when the person asked.
    public mutating func begin(allowsLegacy: Bool, count: Int, at now: Date = Date()) -> UUID {
        let id = UUID()
        pending = (id, allowsLegacy ? now.addingTimeInterval(15) : nil, count)
        return id
    }

    public mutating func clear() { pending = nil }

    /// Halo wrote the clipboard itself while waiting (something else from the other Mac): not a copy made here.
    public mutating func wrote(count: Int) { pending?.count = count }

    /// Whether the clipboard changed since the person asked, other than by Halo's own writes. Ask before `complete`.
    public func copiedSinceAsking(count: Int) -> Bool { pending.map { $0.count != count } ?? false }

    /// Classify at the header so a legacy peer has time to finish sending an image. Batch headers are always pushes.
    public func classify(requestID: UUID?, batched: Bool = false, at now: Date = Date()) -> Response {
        if batched { return .automatic }
        if let requestID { return pending?.id == requestID ? .reply(requestID) : .stale }
        if let pending, let until = pending.legacyUntil, now < until { return .reply(pending.id) }
        return .automatic
    }

    /// Called when the reply is ready to use. An earlier reply may have been superseded while it was being previewed.
    public mutating func complete(_ response: Response) -> Bool? {
        switch response {
        case .automatic: return false
        case .reply(let id) where pending?.id == id:
            clear()
            return true
        case .reply, .stale: return nil
        }
    }
}
