// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The clip queue's rules, generic over what an entry holds so they can be tested without a pasteboard. The paste
/// shortcut reaches only the current batch; a batch is settled when a copy comes in, so taking an entry off the
/// shelf does not split it.
public struct ClipQueue<Payload> {
    public struct Entry {
        public let id: UUID
        public let at: Date
        public let bytes: Int
        public let payload: Payload
        /// Which run of copies it belongs to; set when it is added.
        public internal(set) var batch = 0

        public init(id: UUID = UUID(), at: Date, bytes: Int, payload: Payload) {
            self.id = id
            self.at = at
            self.bytes = bytes
            self.payload = payload
        }
    }

    public static var maxCount: Int { 10 }
    public static var maxBytes: Int { 64 * 1024 * 1024 }
    public static var lifetime: TimeInterval { 30 * 60 }
    public static var batchGap: TimeInterval { 2 * 60 }

    /// Oldest first, as copied.
    public private(set) var entries: [Entry] = []
    private var currentBatch = 0
    private var sideBatch = 0
    /// When the last copy came in, kept even once it is pasted, taken off or dropped: the next copy's batch is decided
    /// from it.
    private var lastCopy: Date?

    public init() {}

    public var totalBytes: Int { entries.reduce(0) { $0 + $1.bytes } }

    /// Adds a copy at the end, dropping the oldest ones past the count or the byte cap. An entry over the cap on its
    /// own is not kept; returns whether it was.
    @discardableResult
    public mutating func add(_ entry: Entry) -> Bool {
        guard entry.bytes <= Self.maxBytes else { return false }
        if lastCopy.map({ entry.at.timeIntervalSince($0) > Self.batchGap }) ?? true { currentBatch += 1 }
        lastCopy = entry.at
        var entry = entry
        entry.batch = currentBatch
        entries.append(entry)
        trim(sparingCurrent: false)
        return true
    }

    /// Adds a run of copies carried over from the other Mac as a batch of its own, oldest first, so the shortcut pastes
    /// them next rather than mixing them into a run copied here. Each keeps when it was copied there, for its lifetime;
    /// a copy made here soon after they arrived carries on their batch. With `current` false (something was copied
    /// here since the person arrived) they go in as an older batch instead, so the shortcut keeps pasting what was
    /// copied here.
    public mutating func addBatch(_ batch: [Entry], arrived: Date, current: Bool = true) {
        let reserved = current ? 0 : pending.reduce(0) { $0 + $1.bytes }
        let kept = batch.filter { $0.bytes <= Self.maxBytes - reserved }
        guard !kept.isEmpty else { return }
        let number: Int
        if current {
            currentBatch += 1
            number = currentBatch
            lastCopy = arrived
        } else {
            // Numbered apart from the batches copied here, which count up.
            sideBatch -= 1
            number = sideBatch
        }
        for var entry in kept {
            entry.batch = number
            entries.append(entry)
        }
        trim(sparingCurrent: !current)
    }

    /// Drops the oldest entries past the count or the byte cap; `sparingCurrent` takes the current batch's last.
    private mutating func trim(sparingCurrent: Bool) {
        while entries.count > Self.maxCount || totalBytes > Self.maxBytes {
            let oldest = sparingCurrent ? entries.firstIndex(where: { $0.batch != currentBatch }) ?? entries.startIndex
                : entries.startIndex
            entries.remove(at: oldest)
        }
    }

    /// What to carry over to the other Mac on leaving: what is left of the current batch, but not what was already
    /// carried or what `carryable` turns down (a copy that came from the other Mac, or one with nothing it can take).
    public func toCarry(carried: Set<UUID>, where carryable: (Payload) -> Bool) -> [Entry] {
        pending.filter { !carried.contains($0.id) && carryable($0.payload) }
    }

    /// Drops what is past its lifetime; returns whether anything went.
    @discardableResult
    public mutating func expire(now: Date) -> Bool {
        let before = entries.count
        entries.removeAll { now.timeIntervalSince($0.at) >= Self.lifetime }
        return entries.count != before
    }

    /// When the next entry expires, for one timer rather than a repeating one.
    public var nextExpiry: Date? { entries.map { $0.at.addingTimeInterval(Self.lifetime) }.min() }

    /// What the paste shortcut still pastes, in order: what is left of the current batch.
    public var pending: [Entry] { entries.filter { $0.batch == currentBatch } }

    @discardableResult
    public mutating func remove(_ id: UUID) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries.remove(at: index)
    }

    /// Drops every entry whose payload matches, such as everything that came from the other Mac once it is unpaired.
    @discardableResult
    public mutating func removeAll(where match: (Payload) -> Bool) -> Bool {
        let before = entries.count
        entries.removeAll { match($0.payload) }
        return entries.count != before
    }

    public func entry(_ id: UUID) -> Entry? { entries.first { $0.id == id } }

    public mutating func clear() {
        entries.removeAll()
        lastCopy = nil
    }
}

/// Which clipboard changes are new copies to take in. The queue notes the change counts of its own writes (an entry
/// put back or pasted out), so they are not taken in again.
public struct ClipWatch {
    private var seen: Int?
    private var own: Set<Int> = []
    public init() {}

    /// Starts from the clipboard as it is: what was there before watching is not a new copy.
    public mutating func start(count: Int) {
        seen = count
        own.removeAll()
    }

    /// Halo wrote the clipboard and it now has this change count.
    public mutating func wrote(count: Int) {
        own.insert(count)
        // Only the latest few matter; a long session must not grow this.
        if own.count > 16, let oldest = own.min() { own.remove(oldest) }
    }

    /// Whether the clipboard at `count` is a new copy to take in; the same count is never answered twice.
    public mutating func changed(count: Int) -> Bool {
        guard let seen, count != seen else { return false }
        self.seen = count
        return !own.contains(count)
    }
}
