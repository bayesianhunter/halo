// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// A run of copies carried to the other Mac: the wire mark, putting the batch back together, and the queue's side.
final class ClipBatchTests: XCTestCase {
    typealias Queue = ClipQueue<String>
    let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let id = UUID().uuidString

    func text(_ value: String) -> [(type: String, data: Data)] { [("public.utf8-plain-text", Data(value.utf8))] }

    func testABatchMarkCrossesTheWireAndANonsenseOneIsDropped() throws {
        let mark = LinkClip.Batch(id: id, index: 1, count: 3, age: 42)
        let packed = try XCTUnwrap(LinkClip.pack(text("b"), batch: mark))
        let decoded = try LinkFrame.decode(body: LinkFrame.encode(.clip(packed.clip)).dropFirst(4))
        guard case .clip(let clip) = decoded else { return XCTFail("not a clip") }
        XCTAssertEqual(clip.batch, mark)

        for bad in [LinkClip.Batch(id: "x", index: 0, count: 3, age: 0), LinkClip.Batch(id: id, index: 3, count: 3, age: 0),
                    LinkClip.Batch(id: id, index: 0, count: 0, age: 0), LinkClip.Batch(id: id, index: 0, count: 11, age: 0),
                    LinkClip.Batch(id: id, index: 0, count: 2, age: -1)] {
            let packed = try XCTUnwrap(LinkClip.pack(text("x"), batch: bad))
            guard case .clip(let clip) = try LinkFrame.decode(body: LinkFrame.encode(.clip(packed.clip)).dropFirst(4)) else {
                return XCTFail("not a clip")
            }
            XCTAssertNil(clip.batch, "\(bad) is taken as a clip on its own")
        }
    }

    func testABatchIsHandedOverWholeAndInOrder() {
        var assembler = ClipBatchAssembler()
        XCTAssertNil(assembler.add(text("a"), batch: .init(id: id, index: 0, count: 3, age: 30)))
        XCTAssertNil(assembler.add(text("b"), batch: .init(id: id, index: 1, count: 3, age: 20)))
        let parts = assembler.add(text("c"), batch: .init(id: id, index: 2, count: 3, age: 10))
        XCTAssertEqual(parts?.map { String(data: $0.items[0].data, encoding: .utf8) }, ["a", "b", "c"])
        XCTAssertEqual(parts?.map(\.age), [30, 20, 10])
        XCTAssertFalse(assembler.collecting)
    }

    func testABatchCutShortIsDropped() {
        var assembler = ClipBatchAssembler()
        XCTAssertNil(assembler.add(text("a"), batch: .init(id: id, index: 0, count: 3, age: 0)))
        // Copy 2 never came.
        XCTAssertNil(assembler.add(text("c"), batch: .init(id: id, index: 2, count: 3, age: 0)))
        XCTAssertFalse(assembler.collecting)
        // Another batch's later copy is not this one's.
        XCTAssertNil(assembler.add(text("a"), batch: .init(id: id, index: 0, count: 2, age: 0)))
        XCTAssertNil(assembler.add(text("b"), batch: .init(id: UUID().uuidString, index: 1, count: 2, age: 0)))
        XCTAssertFalse(assembler.collecting)
        // A new first copy starts over.
        XCTAssertNil(assembler.add(text("a"), batch: .init(id: id, index: 0, count: 2, age: 0)))
        XCTAssertNotNil(assembler.add(text("b"), batch: .init(id: id, index: 1, count: 2, age: 0)))
    }

    func testABatchMakesRoomBeforeReceivingAnotherLargeCopy() {
        var assembler = ClipBatchAssembler()
        let data = Data(repeating: 1, count: LinkClip.maxTotal)
        var result: [ClipBatchAssembler.Part]?
        for index in 0..<5 {
            let mark = LinkClip.Batch(id: id, index: index, count: 5, age: 5 - index)
            assembler.prepare(mark, bytes: data.count)
            XCTAssertLessThanOrEqual(assembler.bufferedBytes + data.count, Queue.maxBytes)
            result = assembler.add([("public.png", data)], batch: mark, wireBytes: data.count)
        }
        XCTAssertEqual(result?.map(\.age), [4, 3, 2, 1])
        XCTAssertEqual(result?.reduce(0) { $0 + $1.bytes }, Queue.maxBytes)
        XCTAssertEqual(assembler.bufferedBytes, 0)
    }

    func testABatchCannotChangeItsPartCount() {
        var assembler = ClipBatchAssembler()
        XCTAssertNil(assembler.add(text("a"), batch: .init(id: id, index: 0, count: 3, age: 3)))
        XCTAssertNil(assembler.add(text("b"), batch: .init(id: id, index: 1, count: 2, age: 2)))
        XCTAssertFalse(assembler.collecting)
    }

    func testACarriedBatchIsPastedNextAndACopyMadeSoonAfterJoinsIt() {
        var queue = Queue()
        queue.add(.init(at: t0, bytes: 1, payload: "here"))
        let arrived = t0.addingTimeInterval(30)
        // Copied on the other Mac ten and five minutes before arriving.
        queue.addBatch([.init(at: arrived.addingTimeInterval(-600), bytes: 1, payload: "there1"),
                        .init(at: arrived.addingTimeInterval(-300), bytes: 1, payload: "there2")], arrived: arrived)
        XCTAssertEqual(queue.pending.map(\.payload), ["there1", "there2"], "not mixed into the copy made here 30 s before")
        queue.add(.init(at: arrived.addingTimeInterval(20), bytes: 1, payload: "more"))
        XCTAssertEqual(queue.pending.map(\.payload), ["there1", "there2", "more"])
        // Each keeps its lifetime from when it was copied there.
        XCTAssertEqual(queue.nextExpiry, arrived.addingTimeInterval(-600 + Queue.lifetime))
    }

    func testABatchArrivingAfterSomethingWasCopiedHereGoesInBehindIt() {
        var queue = Queue()
        queue.add(.init(at: t0, bytes: 1, payload: "here1"))
        queue.add(.init(at: t0.addingTimeInterval(10), bytes: 1, payload: "here2"))
        queue.addBatch([.init(at: t0, bytes: 1, payload: "there")], arrived: t0.addingTimeInterval(20), current: false)
        XCTAssertEqual(queue.pending.map(\.payload), ["here1", "here2"], "the shortcut keeps pasting what was copied here")
        XCTAssertEqual(queue.entries.map(\.payload), ["here1", "here2", "there"], "the batch is on the shelf, under Earlier")
        queue.add(.init(at: t0.addingTimeInterval(30), bytes: 1, payload: "here3"))
        XCTAssertEqual(queue.pending.map(\.payload), ["here1", "here2", "here3"])
    }

    func testAnEarlierBatchCannotEvictTheCurrentLocalCopies() {
        var queue = Queue()
        queue.add(.init(at: t0, bytes: 1, payload: "local"))
        let remote = (0..<Queue.maxCount).map { Queue.Entry(at: t0, bytes: 1, payload: "remote \($0)") }
        queue.addBatch(remote, arrived: t0, current: false)
        XCTAssertEqual(queue.pending.map(\.payload), ["local"])
        XCTAssertEqual(queue.entries.count, Queue.maxCount)
        XCTAssertFalse(queue.entries.contains { $0.payload == "remote 0" })

        queue.addBatch([.init(at: t0, bytes: Queue.maxBytes, payload: "large remote")], arrived: t0, current: false)
        XCTAssertEqual(queue.pending.map(\.payload), ["local"])
        XCTAssertEqual(queue.entries.count, Queue.maxCount)
        XCTAssertFalse(queue.entries.contains { $0.payload == "large remote" })
    }

    func testOnlyWhatIsLeftOfTheBatchAndNotYetCarriedGoesOver() {
        var queue = Queue()
        queue.add(.init(at: t0, bytes: 1, payload: "old"))
        let a = Queue.Entry(at: t0.addingTimeInterval(600), bytes: 1, payload: "a")
        queue.add(a)
        queue.add(.init(at: t0.addingTimeInterval(610), bytes: 1, payload: "peer:b"))
        queue.add(.init(at: t0.addingTimeInterval(620), bytes: 1, payload: "c"))
        let carry = { (queue: Queue, carried: Set<UUID>) in
            queue.toCarry(carried: carried) { !$0.hasPrefix("peer:") }.map(\.payload)
        }
        XCTAssertEqual(carry(queue, []), ["a", "c"], "not the earlier batch, nor what came from the other Mac")
        XCTAssertEqual(carry(queue, [a.id]), ["c"])
    }

    func testASnapshotSaysWhetherTheQueueIsOnAndAnOldOneSaysNothing() throws {
        let on = LinkSnapshot(computer: "A", active: true, devices: [], clipQueue: true)
        XCTAssertEqual(try JSONDecoder().decode(LinkSnapshot.self, from: JSONEncoder().encode(on)).clipQueue, true)
        let old = Data(#"{"computer":"A","active":true,"devices":[],"settings":[],"clipboard":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(LinkSnapshot.self, from: old).clipQueue)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(LinkSnapshot(computer: "A", active: true, devices: [])), as: UTF8.self)
            .contains("clipQueue"), "a Mac with its queue off sends no field an old Halo would have to skip")
    }
}
