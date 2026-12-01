/// The keep/drop decision for one completed trace.
public enum SamplingDecision: Equatable, Sendable {
    case keep(reason: SamplingReason, inclusionProbability: Double)
    case drop
}

/// Head-plus-tail sampling, decided once the interaction has finished.
///
/// * **Tail rules** keep every trace that is a failure, got negative feedback,
///   was edited, or ran slower than `slowTotalMilliseconds`. Those are the
///   traces a quality investigation needs, so they are never sampled away.
/// * **Head sampling** keeps a uniform `headRate` fraction of everything else,
///   chosen by a stable hash of the trace id (see `StableHash`), so a retry or
///   a server-side recomputation reaches the same decision.
///
/// Mixing the two makes the *kept* set unrepresentative on purpose: negative
/// traces are over-represented. Each kept trace therefore records its
/// inclusion probability, and `QualityEstimator` reweights by its inverse.
/// Reading a rate straight off the kept set is the bug this package exists
/// to prevent (the demo shows how far off it is).
public struct SamplingPolicy: Sendable, Equatable {
    /// Fraction of non-tail traces kept, clamped to `[0, 1]`; NaN becomes 0.
    public let headRate: Double
    /// Traces at or above this total latency are kept as `.slow`. `nil` disables the rule.
    public let slowTotalMilliseconds: Int?
    /// Mixed into the hash so two products sharing ids sample independently.
    public let salt: String

    public init(headRate: Double, slowTotalMilliseconds: Int? = nil, salt: String = "aitrace-v1") {
        self.headRate = headRate.clampedUnit
        self.slowTotalMilliseconds = slowTotalMilliseconds
        self.salt = salt
    }

    public func decide(_ record: TraceRecord) -> SamplingDecision {
        if let reason = tailReason(for: record) {
            return .keep(reason: reason, inclusionProbability: 1)
        }
        // headRate == 0 keeps nothing; headRate == 1 keeps everything, because
        // unitInterval is strictly below 1.
        guard headRate > 0, StableHash.unitInterval(salt + ":" + record.id) < headRate else {
            return .drop
        }
        return .keep(reason: .head, inclusionProbability: headRate)
    }

    /// The first matching tail rule, in a fixed priority order.
    public func tailReason(for record: TraceRecord) -> SamplingReason? {
        if record.outcome == .failure { return .failure }
        if record.feedback == .negative { return .negativeFeedback }
        if record.feedback == .edited { return .edited }
        if let slow = slowTotalMilliseconds, record.totalMilliseconds >= slow { return .slow }
        return nil
    }
}
