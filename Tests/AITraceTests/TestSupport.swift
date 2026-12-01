import Foundation
import XCTest
@testable import AITrace

/// Builds a record with sensible defaults; tests override what they assert on.
func makeRecord(
    id: String = UUID().uuidString,
    model: String = "claude-opus-5-5",
    prompt: String = "summarize-v7",
    outcome: TraceOutcome = .success,
    feedback: TraceFeedback = .unrated,
    total: Int = 1_000,
    content: TraceContent? = nil,
    feature: String = "summarize"
) -> TraceRecord {
    TraceRecord(
        id: id, feature: feature, modelID: model, promptVersion: prompt,
        outcome: outcome, ttftMilliseconds: 300, totalMilliseconds: total,
        inputTokens: 900, outputTokens: 200, feedback: feedback,
        recordedAt: Date(timeIntervalSince1970: 1_800_000_000), content: content
    )
}

/// A tail-kept record (always sampled) so pipeline tests do not depend on the hash.
func tailRecord(_ id: String, content: TraceContent? = nil) -> TraceRecord {
    makeRecord(id: id, outcome: .failure, content: content)
}

func makeUpload(_ id: String, reason: SamplingReason = .head, probability: Double = 0.1) -> UploadTrace {
    RedactionPolicy().makeUpload(
        makeRecord(id: id), reason: reason, inclusionProbability: probability, consent: .metadataOnly
    )
}

/// Records every batch and answers from a script; an exhausted script accepts everything.
actor ScriptedSink: TraceSink {
    enum Step: Sendable {
        case acceptAll
        case receipt(IngestReceipt)
        case fail(TraceSinkError)
        case failWith(CancellationError)
    }

    private var script: [Step]
    private(set) var batches: [[UploadTrace]] = []

    init(_ script: [Step] = []) { self.script = script }

    func send(_ batch: [UploadTrace]) async throws -> IngestReceipt {
        batches.append(batch)
        let step = script.isEmpty ? .acceptAll : script.removeFirst()
        switch step {
        case .acceptAll: return IngestReceipt(accepted: Set(batch.map(\.id)))
        case let .receipt(receipt): return receipt
        case let .fail(error): throw error
        case let .failWith(error): throw error
        }
    }
}

/// Holds the first `send` open until the test releases it, so a test can act
/// while a flush is genuinely suspended inside the actor.
actor GateSink: TraceSink {
    private(set) var batches: [[UploadTrace]] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var firstOutcome: Result<IngestReceipt?, TraceSinkError>

    /// `firstOutcome`: what the held call returns once released (`nil` receipt = accept all).
    init(firstOutcome: Result<IngestReceipt?, TraceSinkError> = .success(nil)) {
        self.firstOutcome = firstOutcome
    }

    var arrivals: Int { batches.count }

    func send(_ batch: [UploadTrace]) async throws -> IngestReceipt {
        batches.append(batch)
        if batches.count == 1 {
            await withCheckedContinuation { gate = $0 }
            switch firstOutcome {
            case let .success(receipt?): return receipt
            case .success(nil): return IngestReceipt(accepted: Set(batch.map(\.id)))
            case let .failure(error): throw error
            }
        }
        return IngestReceipt(accepted: Set(batch.map(\.id)))
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    var isHolding: Bool { gate != nil }
}

/// Counts sleeps; optionally waits forever (until cancelled) to test cancellation.
actor CountingSleeper: Sleeper {
    private(set) var sleeps: [Int] = []
    let blockForever: Bool

    init(blockForever: Bool = false) { self.blockForever = blockForever }

    func sleep(milliseconds: Int) async throws {
        sleeps.append(milliseconds)
        if blockForever {
            try await Task.sleep(for: .seconds(3_600))
        }
        try Task.checkCancellation()
    }
}

/// Polls `condition` (yielding) until it is true or ~2 s pass.
func waitUntil(_ condition: @Sendable () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<2_000 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("condition never became true", file: file, line: line)
}

/// Both conservation laws documented on `PipelineStats`.
func assertConservation(_ stats: PipelineStats, buffered: Int, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(
        stats.recorded,
        stats.sampledOut + stats.rejectedInvalidID + stats.admitted + stats.rejectedAtAdmissionTotal,
        "recorded traces unaccounted for", file: file, line: line
    )
    XCTAssertEqual(
        stats.admitted + stats.restored,
        stats.evicted + stats.delivered + stats.acknowledgedDuplicates
            + stats.rejectedByServer + stats.droppedUndeliverable + buffered,
        "admitted traces unaccounted for", file: file, line: line
    )
}
