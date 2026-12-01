import Foundation

/// Counters for everything the pipeline did. Nothing is dropped silently;
/// two conservation laws hold at every point between actor calls (and the
/// tests check both):
///
///     recorded == sampledOut + rejectedInvalidID + admitted + rejectedAtAdmissionTotal
///     admitted + restored == evicted + delivered + acknowledgedDuplicates
///                            + rejectedByServer + droppedUndeliverable + buffered
public struct PipelineStats: Sendable, Equatable {
    public var recorded = 0
    /// Traces loaded from a snapshot at init.
    public var restored = 0
    /// Snapshot traces refused on restore: invalid (bad id, schema version or
    /// inclusion probability), or no longer fitting (for example, the limits shrank).
    /// `restored + rejectedOnRestore` equals the snapshot's length.
    public var rejectedOnRestore = 0
    public var sampledOut = 0
    public var rejectedInvalidID = 0
    public var admitted = 0
    public var evicted = 0
    public var rejectedAtAdmission: [AdmissionRejection: Int] = [:]
    /// Acknowledged as newly stored.
    public var delivered = 0
    /// Acknowledged as already stored (an earlier attempt's ack was lost).
    public var acknowledgedDuplicates = 0
    /// Refused by the server per trace, or dropped with a permanently failed batch.
    public var rejectedByServer = 0
    public var droppedUndeliverable = 0
    public var transientFailures = 0
    public var contentStripped = 0

    public init() {}

    public var rejectedAtAdmissionTotal: Int {
        rejectedAtAdmission.values.reduce(0) { $0.saturatingAdd($1) }
    }

    /// Traces the sampler chose to keep that will never reach storage:
    /// evicted, refused at admission, refused on restore, dropped as
    /// undeliverable, or rejected by the server. Each one silently changes
    /// the real inclusion probability of the traces that did arrive, so
    /// weighted estimates are only trustworthy while this is zero (and the
    /// ingest side reports no storage evictions either).
    public var lostAfterSampling: Int {
        [evicted, rejectedAtAdmissionTotal, rejectedOnRestore, droppedUndeliverable, rejectedByServer]
            .reduce(0) { $0.saturatingAdd($1) }
    }

    mutating func bump(_ keyPath: WritableKeyPath<PipelineStats, Int>, by amount: Int = 1) {
        self[keyPath: keyPath] = self[keyPath: keyPath].saturatingAdd(amount)
    }
}

/// What happened to one `record` call.
public enum RecordOutcome: Sendable, Equatable {
    case buffered(reason: SamplingReason, evicted: Int)
    case sampledOut
    case rejected(AdmissionRejection)
    case invalidID
}

/// How a `flush` ended.
public enum FlushResult: Sendable, Equatable {
    /// Every idle trace was offered once. Traces the server did not mention
    /// stay buffered for the next flush. `sent` counts traces settled by a
    /// receipt (accepted, duplicate, or rejected per id); traces dropped with a
    /// permanently failed batch or as undeliverable are counted only in
    /// `PipelineStats`.
    case drained(sent: Int)
    /// A batch kept failing transiently; its traces are back in the buffer.
    case gaveUp(sent: Int)
    /// Another flush was already running; this call did nothing.
    case alreadyFlushing
    /// The calling task was cancelled; leased traces were released.
    case cancelled(sent: Int)
}

/// The on-device half of the trace pipeline.
///
/// `record` is synchronous on the actor and never waits for the network:
/// sampling, redaction, sizing and admission happen inline, so a feature can
/// call it on every interaction. `flush` uploads in batches.
///
/// **Concurrency guarantees.** Only one flush runs at a time (a second caller
/// gets `.alreadyFlushing` immediately). `record` and `updateConsent` keep
/// working while a flush is suspended on the network or in backoff. Because
/// the actor can be re-entered at every `await`, flush never holds indices or
/// copies across a suspension point: it holds trace *ids*, rebuilds the
/// payload from the buffer before every attempt, and in-flight traces are
/// leased so they cannot be evicted underneath it.
///
/// **Delivery semantics.** At least once, made effectively once by the sink's
/// idempotency on `UploadTrace.id`. A trace is removed from the buffer only
/// when the receipt names it (accepted, duplicate or rejected).
public actor TracePipeline {
    public let sampling: SamplingPolicy
    public let redaction: RedactionPolicy
    public let retry: RetryPolicy
    public let batchSize: Int

    private let sink: any TraceSink
    private let sleeper: any Sleeper
    private let jitter: @Sendable () -> Double
    private let encoder: JSONEncoder

    private var buffer: TraceBuffer
    private var consent: ConsentState
    private var isFlushing = false
    public private(set) var stats = PipelineStats()

    public init(
        sink: any TraceSink,
        sampling: SamplingPolicy,
        redaction: RedactionPolicy = RedactionPolicy(),
        limits: BufferLimits = BufferLimits(),
        retry: RetryPolicy = RetryPolicy(),
        batchSize: Int = 50,
        consent: ConsentState = .metadataOnly,
        sleeper: any Sleeper = TaskSleeper(),
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
        restoring snapshot: [UploadTrace] = []
    ) {
        self.sink = sink
        self.sampling = sampling
        self.redaction = redaction
        self.retry = retry
        self.batchSize = max(1, batchSize)
        self.consent = consent
        self.sleeper = sleeper
        self.jitter = jitter
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = encoder

        var buffer = TraceBuffer(limits: limits)
        var restoreRejections = 0
        for trace in snapshot {
            // A snapshot is input like any other: it may come from an older
            // build or a tampered file, so it goes back through the same
            // boundary as a fresh record before it can be uploaded.
            guard let trace = Self.revalidate(trace, consent: consent, redaction: redaction) else {
                restoreRejections += 1
                continue
            }
            let bytes = Self.encodedSize(trace, encoder: encoder)
            switch buffer.admit(trace, bytes: bytes, priority: trace.samplingReason.isTail ? .tail : .head) {
            case let .success(evicted):
                restoreRejections += evicted.count // an earlier snapshot entry made room
            case .failure:
                restoreRejections += 1 // e.g. the limits shrank between launches
            }
        }
        self.buffer = buffer
        stats.restored = buffer.count
        stats.rejectedOnRestore = restoreRejections
    }

    // MARK: Recording

    /// Samples, redacts and buffers one finished interaction. Never suspends.
    @discardableResult
    public func record(_ record: TraceRecord) -> RecordOutcome {
        stats.bump(\.recorded)
        guard Identifier.sanitize(record.id) == record.id else {
            stats.bump(\.rejectedInvalidID)
            return .invalidID
        }
        guard case let .keep(reason, probability) = sampling.decide(record) else {
            stats.bump(\.sampledOut)
            return .sampledOut
        }
        let upload = redaction.makeUpload(record, reason: reason, inclusionProbability: probability, consent: consent)
        let bytes = Self.encodedSize(upload, encoder: encoder)
        switch buffer.admit(upload, bytes: bytes, priority: reason.isTail ? .tail : .head) {
        case let .success(evicted):
            stats.bump(\.admitted)
            stats.bump(\.evicted, by: evicted.count)
            return .buffered(reason: reason, evicted: evicted.count)
        case let .failure(rejection):
            stats.rejectedAtAdmission[rejection, default: 0] =
                stats.rejectedAtAdmission[rejection, default: 0].saturatingAdd(1)
            return .rejected(rejection)
        }
    }

    /// Changes consent for future traces. Revoking content sharing also strips
    /// text from every trace in the in-memory buffer, including any batch that
    /// is mid-retry (its payload is rebuilt from the buffer before each
    /// attempt, so the next attempt goes out without text).
    ///
    /// A batch already on the wire when consent is revoked still carries its
    /// text; if the server commits it, it stays until the backend deletes it.
    ///
    /// It does not touch a snapshot already saved to disk: until the app saves
    /// again, the last `FileSnapshotStore` file keeps the text. Use
    /// `revokeContentSharing(persistingTo:)` to revoke and re-save in one step.
    ///
    /// It cannot recall text the server already committed. That includes a
    /// batch whose acknowledgement was lost: the server kept the first copy,
    /// and the stripped resend is answered "duplicate". Deleting committed
    /// text by trace id is the backend's job.
    public func updateConsent(_ newConsent: ConsentState) {
        consent = newConsent
        guard newConsent != .contentSharing else { return }
        let encoder = self.encoder
        let stripped = buffer.stripContent { Self.encodedSize($0, encoder: encoder) }
        stats.bump(\.contentStripped, by: stripped)
    }

    /// Revokes content sharing and immediately overwrites the saved snapshot
    /// with the stripped buffer, so no consented text stays on disk either.
    /// If the save throws, consent is still revoked in memory; delete the file.
    public func revokeContentSharing(persistingTo store: any SnapshotStore) throws {
        updateConsent(.metadataOnly)
        try store.save(buffer.snapshot)
    }

    // MARK: Uploading

    /// Uploads buffered traces in batches until none are idle, a batch gives
    /// up after `RetryPolicy.maxAttemptsPerFlush`, or the task is cancelled.
    public func flush() async -> FlushResult {
        guard !isFlushing else { return .alreadyFlushing }
        isFlushing = true
        defer { isFlushing = false }

        var sent = 0
        // A trace the server did not mention waits for the *next* flush rather
        // than being re-sent in a hot loop within this one.
        var sentThisFlush: Set<String> = []
        while true {
            // Forget ids that have left the buffer, so this set stays bounded
            // by BufferLimits.maxCount however long the flush runs.
            sentThisFlush.formIntersection(buffer.ids)
            let exhausted = buffer.removeExhausted(maxAttempts: retry.maxDeliveryAttempts)
            stats.bump(\.droppedUndeliverable, by: exhausted.count)

            let ids = buffer.lease(maxCount: batchSize, excluding: sentThisFlush)
            guard !ids.isEmpty else { return .drained(sent: sent) }
            let leased = Set(ids)
            sentThisFlush.formUnion(leased)

            var attempt = 0
            var receipt: IngestReceipt?
            while receipt == nil {
                if Task.isCancelled {
                    buffer.release(leased)
                    return .cancelled(sent: sent)
                }
                // Rebuilt every attempt: consent may have changed during the last await.
                let payload = buffer.uploads(for: ids)
                if payload.isEmpty { break } // defensive: leased entries cannot be evicted
                attempt += 1
                do {
                    receipt = try await sink.send(payload)
                } catch TraceSinkError.permanent {
                    let dropped = buffer.remove(leased)
                    stats.bump(\.rejectedByServer, by: dropped)
                    break
                } catch is CancellationError {
                    buffer.release(leased)
                    return .cancelled(sent: sent)
                } catch {
                    stats.bump(\.transientFailures)
                    guard attempt < retry.maxAttemptsPerFlush else {
                        buffer.release(leased)
                        return .gaveUp(sent: sent)
                    }
                    let delay = retry.delayMilliseconds(beforeRetry: attempt, jitter: jitter())
                    do {
                        try await sleeper.sleep(milliseconds: delay)
                    } catch {
                        buffer.release(leased)
                        return .cancelled(sent: sent)
                    }
                }
            }

            guard let receipt else { continue } // batch was dropped permanently
            sent = sent.saturatingAdd(apply(receipt, to: leased))
        }
    }

    /// Applies one receipt to the leased batch. Returns how many traces left the buffer.
    private func apply(_ receipt: IngestReceipt, to leased: Set<String>) -> Int {
        let accepted = receipt.accepted.intersection(leased)
        let duplicates = receipt.duplicates.intersection(leased).subtracting(accepted)
        let rejected = Set(receipt.rejected.keys).intersection(leased).subtracting(accepted).subtracting(duplicates)
        let settled = accepted.union(duplicates).union(rejected)

        buffer.remove(settled)
        buffer.release(leased.subtracting(settled)) // unmentioned: try again next flush
        stats.bump(\.delivered, by: accepted.count)
        stats.bump(\.acknowledgedDuplicates, by: duplicates.count)
        stats.bump(\.rejectedByServer, by: rejected.count)
        return settled.count
    }

    // MARK: Inspection

    public var bufferedCount: Int { buffer.count }
    public var bufferedBytes: Int { buffer.totalBytes }
    public var currentConsent: ConsentState { consent }

    /// Everything still on the device, for `SnapshotStore` to persist.
    public func pendingSnapshot() -> [UploadTrace] { buffer.snapshot }

    /// Re-applies the rules a fresh record goes through to a restored trace:
    /// a valid id and schema version; an inclusion probability the sampler
    /// could have produced (in `(0, 1]`, and exactly 1 for a tail reason);
    /// non-negative counts and durations; whitelisted identifier fields; and
    /// content only under content-sharing consent, re-scrubbed. Returns `nil`
    /// for a trace that must not be uploaded.
    static func revalidate(_ trace: UploadTrace, consent: ConsentState, redaction: RedactionPolicy) -> UploadTrace? {
        guard trace.schemaVersion == UploadTrace.currentSchemaVersion,
              Identifier.sanitize(trace.id) == trace.id,
              trace.estimatorWeight != nil,
              !trace.samplingReason.isTail || trace.inclusionProbability == 1 else { return nil }
        var trace = trace
        trace.ttftMilliseconds = max(0, trace.ttftMilliseconds)
        trace.totalMilliseconds = max(0, trace.totalMilliseconds)
        trace.inputTokens = max(0, trace.inputTokens)
        trace.outputTokens = max(0, trace.outputTokens)
        trace.toolCallCount = max(0, trace.toolCallCount)
        trace.feature = Identifier.sanitizeLabel(trace.feature)
        trace.modelID = Identifier.sanitize(trace.modelID)
        trace.promptVersion = Identifier.sanitize(trace.promptVersion)
        trace.errorCode = trace.errorCode.map(Identifier.sanitizeLabel)
        trace.content = redaction.content(trace.content, consent: consent)
        return trace
    }

    static func encodedSize(_ trace: UploadTrace, encoder: JSONEncoder) -> Int {
        // Encoding a value type with only Codable stdlib members cannot fail in
        // practice; if it ever did, count it as maximal so it is refused as
        // oversized rather than slipping past the byte cap.
        (try? encoder.encode(trace).count) ?? .max
    }
}
