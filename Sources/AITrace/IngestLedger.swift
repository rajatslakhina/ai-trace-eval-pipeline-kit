/// Deterministic fault injection for `InMemoryIngestLedger`.
public struct FaultPlan: Sendable, Equatable {
    /// Probability that a batch fails *before* anything is stored (server
    /// unavailable). Clamped to `[0, 1]` on assignment; NaN becomes 0.
    public var unavailableProbability: Double { didSet { unavailableProbability = unavailableProbability.clampedUnit } }
    /// Probability that a batch is stored but the acknowledgement is lost, so
    /// the client sees a transient error and resends traces the server already has.
    /// Clamped to `[0, 1]` on assignment; NaN becomes 0.
    public var lostAckProbability: Double { didSet { lostAckProbability = lostAckProbability.clampedUnit } }
    public var seed: UInt64

    public init(unavailableProbability: Double = 0, lostAckProbability: Double = 0, seed: UInt64 = 1) {
        self.unavailableProbability = unavailableProbability.clampedUnit
        self.lostAckProbability = lostAckProbability.clampedUnit
        self.seed = seed
    }

    public static let reliable = FaultPlan()
}

/// What the reference ledger did.
public struct LedgerStats: Sendable, Equatable {
    public var batchesReceived = 0
    public var stored = 0
    public var duplicatesAbsorbed = 0
    public var rejectedSchema = 0
    public var unavailableFailures = 0
    public var lostAcks = 0
    /// Stored traces dropped because `maxStored` was reached (oldest first).
    public var storageEvictions = 0
    public init() {}
}

/// A reference ingest endpoint, in memory: the server-side contract the
/// client relies on, small enough to read in one sitting.
///
/// * **Idempotent on `UploadTrace.id`** within a sliding window of the last
///   `dedupWindow` ids. A resend inside the window is reported as a duplicate
///   and not stored twice. A resend *older* than the window would be stored
///   again; production systems size the window to outlast the client's retry
///   horizon (`RetryPolicy.maxDeliveryAttempts` flushes).
/// * **Schema-checked:** an unknown `schemaVersion` is rejected per trace,
///   permanently, rather than failing the batch.
/// * **Bounded:** at most `maxStored` traces are kept (oldest dropped and
///   counted), standing in for a log topic with a retention limit.
///
/// In production this role is an HTTP endpoint in front of a durable log (for
/// example a Kafka topic keyed by trace id). That server is out of scope for
/// this package; this type pins down its contract so the client can be tested
/// against it.
public actor InMemoryIngestLedger: TraceSink {
    public let dedupWindow: Int
    public let maxStored: Int
    public let faults: FaultPlan

    private var rng: SplitMix64
    private var seen: Set<String> = []
    private var seenOrder: [String] = []
    private var seenHead = 0
    private var storedTraces: [UploadTrace] = []
    private var storedHead = 0
    public private(set) var stats = LedgerStats()

    public init(dedupWindow: Int = 100_000, maxStored: Int = 100_000, faults: FaultPlan = .reliable) {
        self.dedupWindow = max(1, dedupWindow)
        self.maxStored = max(1, maxStored)
        self.faults = faults
        self.rng = SplitMix64(seed: faults.seed)
    }

    public func send(_ batch: [UploadTrace]) async throws -> IngestReceipt {
        stats.batchesReceived = stats.batchesReceived.saturatingAdd(1)
        if rng.nextUnit() < faults.unavailableProbability {
            stats.unavailableFailures = stats.unavailableFailures.saturatingAdd(1)
            throw TraceSinkError.transient("ingest unavailable")
        }

        var receipt = IngestReceipt()
        for trace in batch {
            guard trace.schemaVersion == UploadTrace.currentSchemaVersion else {
                receipt.rejected[trace.id] = "unsupported schemaVersion \(trace.schemaVersion)"
                stats.rejectedSchema = stats.rejectedSchema.saturatingAdd(1)
                continue
            }
            if seen.contains(trace.id) || receipt.accepted.contains(trace.id) {
                receipt.duplicates.insert(trace.id)
                stats.duplicatesAbsorbed = stats.duplicatesAbsorbed.saturatingAdd(1)
                continue
            }
            remember(trace.id)
            store(trace)
            receipt.accepted.insert(trace.id)
        }

        if rng.nextUnit() < faults.lostAckProbability {
            stats.lostAcks = stats.lostAcks.saturatingAdd(1)
            throw TraceSinkError.transient("acknowledgement lost after commit")
        }
        return receipt
    }

    /// Every trace currently retained, oldest first.
    public var traces: [UploadTrace] { Array(storedTraces[storedHead...]) }

    public var storedCount: Int { storedTraces.count - storedHead }

    // MARK: Bounded FIFO bookkeeping (amortised O(1), no unbounded growth)

    private func remember(_ id: String) {
        seen.insert(id)
        seenOrder.append(id)
        while seenOrder.count - seenHead > dedupWindow, seenHead < seenOrder.count {
            seen.remove(seenOrder[seenHead])
            seenHead += 1
        }
        if seenHead > dedupWindow { // compact once the dead prefix is as large as the window
            seenOrder.removeFirst(seenHead)
            seenHead = 0
        }
    }

    private func store(_ trace: UploadTrace) {
        storedTraces.append(trace)
        stats.stored = stats.stored.saturatingAdd(1)
        while storedTraces.count - storedHead > maxStored, storedHead < storedTraces.count {
            storedHead += 1
            stats.storageEvictions = stats.storageEvictions.saturatingAdd(1)
        }
        if storedHead > maxStored {
            storedTraces.removeFirst(storedHead)
            storedHead = 0
        }
    }
}
