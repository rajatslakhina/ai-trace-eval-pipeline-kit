import XCTest
@testable import AITrace

final class TracePipelineTests: XCTestCase {
    private func pipeline(
        _ sink: any TraceSink,
        headRate: Double = 1,
        limits: BufferLimits = BufferLimits(),
        retry: RetryPolicy = RetryPolicy(maxAttemptsPerFlush: 3, maxDeliveryAttempts: 3),
        batchSize: Int = 10,
        consent: ConsentState = .metadataOnly,
        sleeper: any Sleeper = ImmediateSleeper(),
        restoring: [UploadTrace] = []
    ) -> TracePipeline {
        TracePipeline(
            sink: sink, sampling: SamplingPolicy(headRate: headRate), limits: limits, retry: retry,
            batchSize: batchSize, consent: consent, sleeper: sleeper, jitter: { 1 }, restoring: restoring
        )
    }

    func testFlushDeliversEverythingInBatchesAndCountersBalance() async {
        let sink = ScriptedSink()
        let p = pipeline(sink, batchSize: 4)
        for i in 0..<10 { await p.record(makeRecord(id: "t\(i)")) }
        let result = await p.flush()
        XCTAssertEqual(result, .drained(sent: 10))
        let batchSizes = await sink.batches.map(\.count)
        XCTAssertEqual(batchSizes, [4, 4, 2])
        let stats = await p.stats
        XCTAssertEqual(stats.delivered, 10)
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    func testInvalidIDsAndSampledOutTracesAreCountedNotBuffered() async {
        let p = pipeline(ScriptedSink(), headRate: 0)
        let invalid = await p.record(makeRecord(id: "not a valid id"))
        let dropped = await p.record(makeRecord(id: "ok-id"))
        XCTAssertEqual(invalid, .invalidID)
        XCTAssertEqual(dropped, .sampledOut)
        let stats = await p.stats
        XCTAssertEqual(stats.rejectedInvalidID, 1)
        XCTAssertEqual(stats.sampledOut, 1)
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    /// At-least-once delivery plus an idempotent sink: a lost acknowledgement
    /// makes the client resend, and the ledger still stores each trace once.
    func testLostAcknowledgementsAreAbsorbedAsDuplicates() async {
        let ledger = InMemoryIngestLedger(faults: FaultPlan(lostAckProbability: 0.5, seed: 3))
        let p = pipeline(ledger, retry: RetryPolicy(maxAttemptsPerFlush: 50, maxDeliveryAttempts: 50))
        for i in 0..<200 { await p.record(makeRecord(id: "t\(i)")) }
        while await p.bufferedCount > 0 { _ = await p.flush() }

        let stats = await p.stats
        let ledgerStats = await ledger.stats
        let ids = await ledger.traces.map(\.id)
        XCTAssertGreaterThan(ledgerStats.lostAcks, 0, "the fault plan must actually fire")
        XCTAssertGreaterThan(stats.acknowledgedDuplicates, 0)
        XCTAssertEqual(ids.count, 200)
        XCTAssertEqual(Set(ids).count, 200, "no trace stored twice")
        XCTAssertEqual(stats.delivered + stats.acknowledgedDuplicates, 200)
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    func testSecondFlushWhileOneIsSuspendedReturnsImmediatelyAndRecordingContinues() async {
        let sink = GateSink()
        let p = pipeline(sink)
        await p.record(makeRecord(id: "first"))
        let firstFlush = Task { await p.flush() }
        await waitUntil { await sink.isHolding }

        let second = await p.flush()
        XCTAssertEqual(second, .alreadyFlushing)
        let outcome = await p.record(makeRecord(id: "during-flush")) // actor re-entered mid-flush
        XCTAssertEqual(outcome, .buffered(reason: .head, evicted: 0))

        await sink.release()
        let first = await firstFlush.value
        XCTAssertEqual(first, .drained(sent: 2), "the trace recorded mid-flush goes out in the same flush")
        do { let actual = await p.bufferedCount; XCTAssertEqual(actual, 0) }
    }

    /// Consent revoked while a batch is suspended on the network: the retry
    /// must not resend the text, because the payload is rebuilt per attempt.
    func testConsentRevokedMidRetryStripsTextFromTheNextAttempt() async {
        let sink = GateSink(firstOutcome: .failure(.transient("timeout")))
        let p = pipeline(sink, consent: .contentSharing)
        await p.record(tailRecord("t1", content: TraceContent(prompt: "hello", response: "world")))
        let flush = Task { await p.flush() }
        await waitUntil { await sink.isHolding }

        await p.updateConsent(.metadataOnly)
        await sink.release()
        _ = await flush.value

        let batches = await sink.batches
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(batches.first?.first?.content?.prompt, "hello", "first attempt was built before revocation")
        XCTAssertEqual(batches.last?.count, 1)
        XCTAssertNil(batches.last?.first?.content, "the retry must not resend revoked text")
        do { let actual = await p.stats.contentStripped; XCTAssertEqual(actual, 1) }
    }

    func testPermanentErrorDropsTheBatchAndCountsIt() async {
        let p = pipeline(ScriptedSink([.fail(.permanent("400 bad schema"))]), batchSize: 2)
        for i in 0..<3 { await p.record(makeRecord(id: "t\(i)")) }
        do { let actual = await p.flush(); XCTAssertEqual(actual, .drained(sent: 1)) }
        let stats = await p.stats
        XCTAssertEqual(stats.rejectedByServer, 2)
        XCTAssertEqual(stats.delivered, 1)
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    func testReceiptsSettleOnlyTheIdsTheyNameAndIgnoreForeignIds() async {
        let receipt = IngestReceipt(accepted: ["a", "stranger"], duplicates: ["b"], rejected: ["c": "bad"])
        let p = pipeline(ScriptedSink([.receipt(receipt)]), batchSize: 4)
        for id in ["a", "b", "c", "d"] { await p.record(makeRecord(id: id)) }
        // The receipt settles a, b and c; d is unmentioned, so it stays buffered
        // for the next flush instead of being re-sent within this one.
        do { let actual = await p.flush(); XCTAssertEqual(actual, .drained(sent: 3)) }
        let stats = await p.stats
        XCTAssertEqual(stats.delivered, 1)
        XCTAssertEqual(stats.acknowledgedDuplicates, 1)
        XCTAssertEqual(stats.rejectedByServer, 1)
        do { let actual = await p.pendingSnapshot().map(\.id); XCTAssertEqual(actual, ["d"]) }
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    func testTraceThatIsNeverAcknowledgedIsDroppedAfterMaxDeliveryAttempts() async {
        let silent = ScriptedSink(Array(repeating: .receipt(IngestReceipt()), count: 20))
        let p = pipeline(silent, retry: RetryPolicy(maxAttemptsPerFlush: 1, maxDeliveryAttempts: 3))
        await p.record(makeRecord(id: "ghost"))
        // Each flush offers it once. The third lease is its third delivery
        // attempt; when that flush releases it, the same flush's next sweep
        // drops it as undeliverable.
        for _ in 0..<2 { _ = await p.flush() }
        do { let actual = await p.stats.droppedUndeliverable; XCTAssertEqual(actual, 0, "two attempts are not enough") }
        _ = await p.flush()
        let stats = await p.stats
        XCTAssertEqual(stats.droppedUndeliverable, 1)
        do { let actual = await silent.batches.count; XCTAssertEqual(actual, 3) }
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    func testPersistentTransientFailureGivesUpWithTracesStillBuffered() async {
        let sink = ScriptedSink(Array(repeating: .fail(.transient("503")), count: 10))
        let sleeper = CountingSleeper()
        let p = pipeline(sink, retry: RetryPolicy(maxAttemptsPerFlush: 3, baseDelayMilliseconds: 100), sleeper: sleeper)
        await p.record(makeRecord(id: "a"))
        do { let actual = await p.flush(); XCTAssertEqual(actual, .gaveUp(sent: 0)) }
        do { let actual = await p.stats.transientFailures; XCTAssertEqual(actual, 3) }
        do { let actual = await sleeper.sleeps; XCTAssertEqual(actual, [100, 200], "jitter pinned to 1: two backoffs between three attempts") }
        do { let actual = await p.bufferedCount; XCTAssertEqual(actual, 1) }
        do { let actual = await p.flush(); XCTAssertEqual(actual, .gaveUp(sent: 0), "released, so the next flush can lease it again") }
    }

    func testCancellationDuringBackoffReleasesTheBatch() async {
        let sink = ScriptedSink([.fail(.transient("503"))])
        let p = pipeline(sink, sleeper: CountingSleeper(blockForever: true))
        await p.record(makeRecord(id: "a"))
        let flush = Task { await p.flush() }
        await waitUntil { await sink.batches.count == 1 }
        flush.cancel()
        do { let actual = await flush.value; XCTAssertEqual(actual, .cancelled(sent: 0)) }
        do { let actual = await p.flush(); XCTAssertEqual(actual, .drained(sent: 1), "the cancelled batch was released, not lost") }
    }

    func testSinkThrowingCancellationErrorReleasesTheBatch() async {
        let p = pipeline(ScriptedSink([.failWith(CancellationError())]))
        await p.record(makeRecord(id: "a"))
        do { let actual = await p.flush(); XCTAssertEqual(actual, .cancelled(sent: 0)) }
        do { let actual = await p.bufferedCount; XCTAssertEqual(actual, 1) }
    }

    func testFullBufferRejectionsAreCountedByReason() async {
        let p = pipeline(ScriptedSink(), limits: BufferLimits(maxCount: 2, maxBytes: 1_000_000))
        await p.record(tailRecord("t1"))
        await p.record(tailRecord("t2"))
        do { let actual = await p.record(makeRecord(id: "h1")); XCTAssertEqual(actual, .rejected(.fullOfHigherPriority)) }
        do { let actual = await p.record(tailRecord("t1")); XCTAssertEqual(actual, .rejected(.duplicateID)) }
        let stats = await p.stats
        XCTAssertEqual(stats.rejectedAtAdmission, [.fullOfHigherPriority: 1, .duplicateID: 1])
        assertConservation(stats, buffered: await p.bufferedCount)
    }

    /// A snapshot is untrusted input: it goes back through the wire boundary.
    func testRestoreRevalidatesSnapshotTraces() async {
        var prose = makeUpload("ok-1", reason: .failure, probability: 1)
        prose.feature = "user typed this"
        prose.content = TraceContent(prompt: "mail ann@example.com", response: "r")
        let badID = UploadTrace(
            id: "not an id", feature: "f", modelID: "m", promptVersion: "v", outcome: .failure, errorCode: nil,
            ttftMilliseconds: 0, totalMilliseconds: 0, inputTokens: 0, outputTokens: 0, toolCallCount: 0,
            feedback: .unrated, recordedAt: Date(timeIntervalSince1970: 0), samplingReason: .failure,
            inclusionProbability: 1, content: nil
        )
        var badWeight = makeUpload("ok-2")
        badWeight.inclusionProbability = 0
        var future = makeUpload("ok-3", reason: .failure, probability: 1)
        future.schemaVersion = 99
        // A tail reason with a head-style probability: the sampler never produces it.
        let impossibleTail = makeUpload("ok-4", reason: .negativeFeedback, probability: 0.1)
        var negativeCounts = makeUpload("ok-5", reason: .head, probability: 0.1)
        negativeCounts.inputTokens = -50
        negativeCounts.totalMilliseconds = -1

        let p = pipeline(ScriptedSink(), consent: .contentSharing,
                         restoring: [prose, badID, badWeight, future, impossibleTail, negativeCounts])
        let snapshot = await p.pendingSnapshot()
        XCTAssertEqual(snapshot.map(\.id), ["ok-1", "ok-5"])
        XCTAssertEqual(snapshot.first?.feature, Identifier.invalid)
        XCTAssertEqual(snapshot.first?.content?.prompt, "mail [email]", "content is re-scrubbed on restore")
        XCTAssertEqual(snapshot.last?.inputTokens, 0, "negative counts are clamped like a fresh record's")
        XCTAssertEqual(snapshot.last?.totalMilliseconds, 0)
        let stats = await p.stats
        XCTAssertEqual(stats.restored, 2)
        XCTAssertEqual(stats.rejectedOnRestore, 4)
    }

    /// Revoking in memory leaves a saved snapshot's text on disk; the
    /// combined call overwrites it.
    func testRevokeContentSharingAlsoRewritesTheSnapshotOnDisk() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aitrace-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = FileSnapshotStore(url: url)
        let p = pipeline(ScriptedSink(), consent: .contentSharing)
        await p.record(tailRecord("t1", content: TraceContent(prompt: "secret", response: "r")))
        try store.save(await p.pendingSnapshot())

        await p.updateConsent(.metadataOnly)
        XCTAssertEqual(try store.load().first?.content?.prompt, "secret", "updateConsent alone leaves the file as it was")

        try await p.revokeContentSharing(persistingTo: store)
        XCTAssertEqual(try store.load().count, 1)
        XCTAssertNil(try store.load().first?.content)
        do { let actual = await p.currentConsent; XCTAssertEqual(actual, .metadataOnly) }
    }

    func testSnapshotRoundTripsThroughAFileAndRestoreHonoursConsentAndLimits() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aitrace-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = FileSnapshotStore(url: url)
        XCTAssertEqual(try store.load(), [], "a missing file is an empty snapshot")

        let first = pipeline(ScriptedSink(), consent: .contentSharing)
        for i in 0..<5 { await first.record(tailRecord("t\(i)", content: TraceContent(prompt: "p\(i)", response: "r"))) }
        try store.save(await first.pendingSnapshot())

        let loaded = try store.load()
        do { let expected = await first.pendingSnapshot(); XCTAssertEqual(loaded, expected) }

        let restored = pipeline(ScriptedSink(), limits: BufferLimits(maxCount: 3), consent: .metadataOnly, restoring: loaded)
        let snapshot = await restored.pendingSnapshot()
        XCTAssertEqual(snapshot.map(\.id), ["t2", "t3", "t4"], "tail newcomers evict the oldest tail when limits shrink")
        XCTAssertTrue(snapshot.allSatisfy { $0.content == nil }, "consent is re-checked on restore")
        let stats = await restored.stats
        XCTAssertEqual(stats.restored + stats.rejectedOnRestore, loaded.count)
        do { let actual = await restored.flush(); XCTAssertEqual(actual, .drained(sent: 3)) }
        assertConservation(await restored.stats, buffered: await restored.bufferedCount)
    }
}
