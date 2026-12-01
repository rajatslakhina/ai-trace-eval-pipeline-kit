import XCTest
@testable import AITrace

final class TraceBufferTests: XCTestCase {
    func testFullBufferEvictsTheOldestHeadTraceFirst() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 3, maxBytes: 1_000))
        _ = buffer.admit(makeUpload("h1"), bytes: 10, priority: .head)
        _ = buffer.admit(makeUpload("t1", reason: .failure, probability: 1), bytes: 10, priority: .tail)
        _ = buffer.admit(makeUpload("h2"), bytes: 10, priority: .head)
        XCTAssertEqual(try buffer.admit(makeUpload("h3"), bytes: 10, priority: .head).get(), ["h1"])
        XCTAssertEqual(buffer.ids, ["t1", "h2", "h3"])
    }

    func testHeadNewcomerNeverEvictsATailTrace() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 2, maxBytes: 1_000))
        _ = buffer.admit(makeUpload("t1", reason: .failure, probability: 1), bytes: 10, priority: .tail)
        _ = buffer.admit(makeUpload("t2", reason: .failure, probability: 1), bytes: 10, priority: .tail)
        XCTAssertEqual(buffer.admit(makeUpload("h1"), bytes: 10, priority: .head), .failure(.fullOfHigherPriority))
        XCTAssertEqual(buffer.ids, ["t1", "t2"])
    }

    func testTailNewcomerEvictsTheOldestTailWhenNoHeadIsLeft() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 2, maxBytes: 1_000))
        _ = buffer.admit(makeUpload("t1", reason: .failure, probability: 1), bytes: 10, priority: .tail)
        _ = buffer.admit(makeUpload("t2", reason: .failure, probability: 1), bytes: 10, priority: .tail)
        XCTAssertEqual(try buffer.admit(makeUpload("t3", reason: .failure, probability: 1), bytes: 10, priority: .tail).get(), ["t1"])
    }

    func testLeasedTracesAreNeverEvicted() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 2, maxBytes: 1_000))
        _ = buffer.admit(makeUpload("h1"), bytes: 10, priority: .head)
        _ = buffer.admit(makeUpload("h2"), bytes: 10, priority: .head)
        XCTAssertEqual(buffer.lease(maxCount: 2), ["h1", "h2"])
        XCTAssertEqual(buffer.admit(makeUpload("t1", reason: .failure, probability: 1), bytes: 10, priority: .tail),
                       .failure(.fullInFlight))
        XCTAssertEqual(buffer.count, 2)
    }

    func testByteCapEvictsUntilItFitsAndAdmissionIsAllOrNothing() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 100, maxBytes: 100))
        _ = buffer.admit(makeUpload("t1", reason: .failure, probability: 1), bytes: 60, priority: .tail)
        _ = buffer.admit(makeUpload("h1"), bytes: 30, priority: .head)
        // Needs 50: evicting h1 (30) is not enough and t1 is off-limits to a head
        // newcomer, so nothing may be evicted.
        XCTAssertEqual(buffer.admit(makeUpload("h2"), bytes: 50, priority: .head), .failure(.fullOfHigherPriority))
        XCTAssertEqual(buffer.ids, ["t1", "h1"])
        XCTAssertEqual(buffer.totalBytes, 90)
        // A tail newcomer may evict both.
        XCTAssertEqual(try buffer.admit(makeUpload("t2", reason: .failure, probability: 1), bytes: 50, priority: .tail).get(),
                       ["h1", "t1"])
        XCTAssertEqual(buffer.totalBytes, 50)
    }

    func testOversizedAndDuplicateTracesAreRefused() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 10, maxBytes: 100))
        XCTAssertEqual(buffer.admit(makeUpload("big"), bytes: 101, priority: .tail), .failure(.oversized))
        _ = buffer.admit(makeUpload("a"), bytes: 10, priority: .head)
        XCTAssertEqual(buffer.admit(makeUpload("a"), bytes: 10, priority: .head), .failure(.duplicateID))
        XCTAssertEqual(buffer.count, 1)
    }

    func testLeaseReleaseAndExhaustionTrackDeliveryAttempts() {
        var buffer = TraceBuffer(limits: BufferLimits())
        _ = buffer.admit(makeUpload("a"), bytes: 10, priority: .head)
        _ = buffer.admit(makeUpload("b"), bytes: 10, priority: .head)
        for _ in 0..<3 {
            XCTAssertEqual(buffer.lease(maxCount: 1), ["a"])
            XCTAssertEqual(buffer.removeExhausted(maxAttempts: 3), []) // leased entries are not swept
            buffer.release(["a"])
        }
        XCTAssertEqual(buffer.removeExhausted(maxAttempts: 3), ["a"])
        XCTAssertEqual(buffer.ids, ["b"])
        XCTAssertEqual(buffer.lease(maxCount: 0), [])
    }

    func testStripContentRecomputesBytes() {
        var buffer = TraceBuffer(limits: BufferLimits())
        var upload = makeUpload("a")
        upload.content = TraceContent(prompt: "p", response: "r")
        _ = buffer.admit(upload, bytes: 80, priority: .head)
        XCTAssertEqual(buffer.stripContent { _ in 30 }, 1)
        XCTAssertNil(buffer.upload(for: "a")?.content)
        XCTAssertEqual(buffer.totalBytes, 30)
        XCTAssertEqual(buffer.stripContent { _ in 1 }, 0) // nothing left to strip
    }

    /// A hostile `resize` cannot grow a trace past its old size, so the byte
    /// cap still holds and the next admission cannot overflow.
    func testStripContentCannotGrowBytesOrBreakTheCap() {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 10, maxBytes: 100))
        var upload = makeUpload("a")
        upload.content = TraceContent(prompt: "p", response: "r")
        _ = buffer.admit(upload, bytes: 80, priority: .head)
        buffer.stripContent { _ in .max }
        XCTAssertEqual(buffer.totalBytes, 80)
        XCTAssertEqual(try buffer.admit(makeUpload("b"), bytes: 40, priority: .head).get(), ["a"])
        XCTAssertLessThanOrEqual(buffer.totalBytes, 100)
    }

    // MARK: Eviction invariant, checked against the real order and a broken one

    /// Fills a buffer with a mix of head and tail traces, then admits tail
    /// newcomers, and reports any step where a tail trace was evicted while a
    /// head trace was still evictable.
    static func tailEvictedBeforeHead(order: (TraceBuffer, TraceBuffer.Priority) -> [Int]) -> Int {
        var buffer = TraceBuffer(limits: BufferLimits(maxCount: 6, maxBytes: 10_000))
        for (i, isTail) in [true, false, true, false, true, false].enumerated() {
            _ = buffer.admit(makeUpload("seed-\(i)", reason: isTail ? .failure : .head, probability: isTail ? 1 : 0.1),
                             bytes: 10, priority: isTail ? .tail : .head)
        }
        var violations = 0
        for i in 0..<6 {
            let candidates = order(buffer, .tail)
            guard let victim = candidates.first, buffer.entries.indices.contains(victim) else { break }
            let headsLeft = buffer.entries.contains { $0.priority == .head && !$0.leased }
            if buffer.entries[victim].priority == .tail && headsLeft { violations += 1 }
            let victimID = buffer.entries[victim].upload.id
            buffer.remove([victimID])
            _ = buffer.admit(makeUpload("new-\(i)", reason: .failure, probability: 1), bytes: 10, priority: .tail)
        }
        return violations
    }

    func testEvictionInvariantHoldsForTheRealOrder() {
        XCTAssertEqual(Self.tailEvictedBeforeHead { $0.evictionCandidates(forNewcomer: $1) }, 0)
    }

    func testEvictionInvariantCatchesPlainFIFO() {
        // Plain oldest-first eviction, ignoring priority: the bug a simple ring buffer has.
        let fifo: (TraceBuffer, TraceBuffer.Priority) -> [Int] = { buffer, _ in
            buffer.entries.indices.sorted { buffer.entries[$0].sequence < buffer.entries[$1].sequence }
        }
        XCTAssertGreaterThan(Self.tailEvictedBeforeHead(order: fifo), 0)
    }
}
