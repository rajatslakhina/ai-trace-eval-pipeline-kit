/// The ingest side's answer to one batch.
///
/// Ids are matched against the batch that was sent; ids the client did not
/// send are ignored, and sent ids the receipt does not mention stay buffered
/// for a later flush (the client never assumes success it was not told about).
public struct IngestReceipt: Sendable, Equatable {
    /// Newly stored.
    public var accepted: Set<String>
    /// Already stored by an earlier attempt (for example, a lost acknowledgement).
    public var duplicates: Set<String>
    /// Refused permanently (for example, an unknown schema version), with a reason.
    public var rejected: [String: String]

    public init(accepted: Set<String> = [], duplicates: Set<String> = [], rejected: [String: String] = [:]) {
        self.accepted = accepted
        self.duplicates = duplicates
        self.rejected = rejected
    }
}

/// Errors a sink reports for a whole batch.
public enum TraceSinkError: Error, Sendable, Equatable {
    /// Worth retrying: timeouts, 5xx, 429, lost connection, lost acknowledgement.
    case transient(String)
    /// Not worth retrying: the batch itself is unacceptable (for example a 4xx
    /// that is not 408/429). The pipeline drops the batch and counts it.
    case permanent(String)
}

/// Where traces go. The port feature code never sees; the app wires an HTTP
/// adapter to its ingest endpoint, tests and the demo wire `InMemoryIngestLedger`.
///
/// Implementations must be idempotent on `UploadTrace.id`: the pipeline
/// delivers at least once and relies on the sink to make that effectively once.
/// Errors other than `TraceSinkError` are treated as transient.
public protocol TraceSink: Sendable {
    func send(_ batch: [UploadTrace]) async throws -> IngestReceipt
}

/// Exponential backoff with full jitter.
public struct RetryPolicy: Sendable, Equatable {
    /// Upper bound accepted for any delay, so millisecond arithmetic stays far
    /// from `Int`'s range and a misconfiguration cannot park a flush for years.
    public static let delayCeilingMilliseconds = 3_600_000 // one hour

    /// Send attempts per batch within one flush (at least 1).
    public let maxAttemptsPerFlush: Int
    /// Flushes that may lease a trace before it is dropped as undeliverable (at least 1).
    public let maxDeliveryAttempts: Int
    public let baseDelayMilliseconds: Int
    public let maxDelayMilliseconds: Int

    public init(
        maxAttemptsPerFlush: Int = 4,
        maxDeliveryAttempts: Int = 10,
        baseDelayMilliseconds: Int = 500,
        maxDelayMilliseconds: Int = 30_000
    ) {
        let ceiling = Self.delayCeilingMilliseconds
        self.maxAttemptsPerFlush = max(1, maxAttemptsPerFlush)
        self.maxDeliveryAttempts = max(1, maxDeliveryAttempts)
        self.baseDelayMilliseconds = min(ceiling, max(0, baseDelayMilliseconds))
        self.maxDelayMilliseconds = min(ceiling, max(0, maxDelayMilliseconds))
    }

    /// Delay before retry number `retry` (1 = first retry):
    /// `jitter * min(maxDelay, baseDelay * 2^(retry-1))`, with `jitter` in `[0, 1]`.
    ///
    /// Full jitter (rather than a fixed exponential schedule) spreads the
    /// retries of a fleet of phones that all lost the same backend at once.
    public func delayMilliseconds(beforeRetry retry: Int, jitter: Double) -> Int {
        let exponent = retry <= 1 ? 0 : min(retry - 1, 30) // no `retry - 1` for Int.min; 2^30 already exceeds the ceiling
        let ceiling = min(maxDelayMilliseconds, baseDelayMilliseconds.saturatingMultiply(1 << exponent))
        // ceiling <= 3_600_000, exactly representable as Double, so the
        // conversion back to Int cannot trap.
        return Int((Double(ceiling) * jitter.clampedUnit).rounded(.down))
    }
}

/// Suspends between retries. Injected so tests and replays run instantly.
public protocol Sleeper: Sendable {
    func sleep(milliseconds: Int) async throws
}

/// The production sleeper: `Task.sleep`, which throws on cancellation.
public struct TaskSleeper: Sleeper {
    public init() {}
    public func sleep(milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(max(0, milliseconds)))
    }
}

/// Returns immediately (still honours cancellation). For tests and replays.
public struct ImmediateSleeper: Sleeper {
    public init() {}
    public func sleep(milliseconds: Int) async throws {
        try Task.checkCancellation()
    }
}
