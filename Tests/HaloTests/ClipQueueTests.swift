// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// The clip queue's rules without a pasteboard: caps, lifetime, which copies the paste shortcut pastes, and which changes are copies.
final class ClipQueueTests: XCTestCase {
    typealias Queue = ClipQueue<String>
    let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func entry(_ name: String, at seconds: TimeInterval, bytes: Int = 10) -> Queue.Entry {
        Queue.Entry(at: t0.addingTimeInterval(seconds), bytes: bytes, payload: name)
    }

    /// What the paste shortcut does: the next entry of the current batch comes out.
    func takeNext(_ queue: inout Queue) -> Queue.Entry? {
        queue.pending.first.flatMap { queue.remove($0.id) }
    }

    func testARunOfCopiesPastesOutInOrder() {
        var queue = Queue()
        queue.add(entry("a", at: 0))
        queue.add(entry("b", at: 20))
        queue.add(entry("c", at: 45))
        XCTAssertEqual(queue.pending.map(\.payload), ["a", "b", "c"])
        XCTAssertEqual(takeNext(&queue)?.payload, "a")
        XCTAssertEqual(queue.pending.map(\.payload), ["b", "c"])
        XCTAssertEqual(takeNext(&queue)?.payload, "b")
        XCTAssertEqual(takeNext(&queue)?.payload, "c")
        XCTAssertNil(takeNext(&queue))
    }

    func testAPauseStartsANewBatchAndOlderCopiesStayToClick() {
        var queue = Queue()
        // Copied and pasted with ⌘V earlier; Halo cannot tell, so they stay.
        queue.add(entry("old1", at: 0))
        queue.add(entry("old2", at: 60))
        // Five minutes later, a batch.
        queue.add(entry("x", at: 360))
        queue.add(entry("y", at: 400))
        XCTAssertEqual(queue.pending.map(\.payload), ["x", "y"])
        XCTAssertEqual(queue.entries.firstIndex { $0.id == queue.pending.first?.id }, 2)
        XCTAssertEqual(takeNext(&queue)?.payload, "x")
        XCTAssertEqual(takeNext(&queue)?.payload, "y")
        XCTAssertEqual(queue.entries.map(\.payload), ["old1", "old2"], "older copies are still on the shelf")
        // With the batch used up, the paste shortcut stops rather than paste what was copied before it.
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertNil(takeNext(&queue))
        // A copy soon after the last one carries on that batch, even though it was used up.
        queue.add(entry("z", at: 450))
        XCTAssertEqual(queue.pending.map(\.payload), ["z"])
    }

    func testTakingACopyOffTheShelfDoesNotSplitTheBatch() {
        var queue = Queue()
        let b = entry("b", at: 100)
        queue.add(entry("a", at: 0))
        queue.add(b)
        queue.add(entry("c", at: 200))
        queue.remove(b.id)
        XCTAssertEqual(queue.pending.map(\.payload), ["a", "c"], "a gap of 200 s left by removing b does not start a new batch")
    }

    func testAGapOfExactlyTheLimitKeepsTheBatchTogether() {
        var queue = Queue()
        queue.add(entry("a", at: 0))
        queue.add(entry("b", at: Queue.batchGap))
        XCTAssertEqual(queue.pending.map(\.payload), ["a", "b"])
        queue.add(entry("c", at: Queue.batchGap * 2 + 1))
        XCTAssertEqual(queue.pending.map(\.payload), ["c"])
    }

    func testTheOldestGoPastTheCountOrTheByteCap() {
        var queue = Queue()
        for index in 0..<(Queue.maxCount + 2) { queue.add(entry("\(index)", at: TimeInterval(index))) }
        XCTAssertEqual(queue.entries.count, Queue.maxCount)
        XCTAssertEqual(queue.entries.first?.payload, "2")

        queue.clear()
        queue.add(entry("small", at: 0, bytes: 1))
        queue.add(entry("big", at: 1, bytes: Queue.maxBytes - 1))
        queue.add(entry("one more", at: 2, bytes: 2))
        XCTAssertEqual(queue.entries.map(\.payload), ["one more"])
        XCTAssertFalse(queue.add(entry("too big", at: 3, bytes: Queue.maxBytes + 1)))
        XCTAssertEqual(queue.entries.map(\.payload), ["one more"])
    }

    func testEntriesExpire() {
        var queue = Queue()
        queue.add(entry("a", at: 0))
        queue.add(entry("b", at: 100))
        XCTAssertEqual(queue.nextExpiry, t0.addingTimeInterval(Queue.lifetime))
        XCTAssertFalse(queue.expire(now: t0.addingTimeInterval(Queue.lifetime - 1)))
        XCTAssertTrue(queue.expire(now: t0.addingTimeInterval(Queue.lifetime)))
        XCTAssertEqual(queue.entries.map(\.payload), ["b"])
    }

    func testRemoveByIDAndByPayload() {
        var queue = Queue()
        let b = entry("b", at: 1)
        queue.add(entry("a", at: 0))
        queue.add(b)
        queue.add(entry("peer:c", at: 2))
        XCTAssertEqual(queue.remove(b.id)?.payload, "b")
        XCTAssertNil(queue.remove(b.id))
        XCTAssertTrue(queue.removeAll { $0.hasPrefix("peer:") })
        XCTAssertFalse(queue.removeAll { $0.hasPrefix("peer:") })
        XCTAssertEqual(queue.entries.map(\.payload), ["a"])
    }

    func testHalosOwnWritesAreNotCopies() {
        var watch = ClipWatch()
        XCTAssertFalse(watch.changed(count: 5), "nothing before start")
        watch.start(count: 5)
        XCTAssertFalse(watch.changed(count: 5), "what was there before watching")
        XCTAssertTrue(watch.changed(count: 6))
        XCTAssertFalse(watch.changed(count: 6), "the same change once")
        watch.wrote(count: 7)
        XCTAssertFalse(watch.changed(count: 7), "Halo put it there")
        XCTAssertTrue(watch.changed(count: 9), "a copy after Halo's write, even with a skipped count")
    }
}
