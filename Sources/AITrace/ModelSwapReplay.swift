/// A synthetic model swap: the same feature served by a baseline and a
/// candidate model, with known true quality, pushed through the real
/// pipeline (sampling → redaction → buffer → retries → idempotent ingest →
/// weighted estimate). Used by the demo and by the end-to-end tests.
///
/// Every numeric field is clamped to a valid range both in `init` and on
/// assignment, so a scenario can never make `run` trap.
public struct ModelSwapScenario: Sendable, Equatable {
    /// Model and prompt ids must be valid, distinct `Identifier`s.
    /// * If either model id or the prompt version is not a valid identifier,
    ///   or the trace id `replay-<seed>-<model>-<index>` would be invalid at
    ///   any index (a model id long enough to push it past 64 characters),
    ///   `run` records nothing and returns `nil` verdicts, rather than storing
    ///   traces under `invalid-identifier` or letting one cohort silently lose
    ///   its later traces.
    /// * If the baseline and candidate cohorts are identical, comparing them
    ///   would be meaningless, so `run` likewise records nothing.
    public var baselineModel: String
    public var candidateModel: String
    public var promptVersion: String
    public var tracesPerCohort: Int { didSet { tracesPerCohort = max(0, tracesPerCohort) } }
    public var baselineNegativeRate: Double { didSet { baselineNegativeRate = baselineNegativeRate.clampedUnit } }
    public var candidateNegativeRate: Double { didSet { candidateNegativeRate = candidateNegativeRate.clampedUnit } }
    public var baselineFailureRate: Double { didSet { baselineFailureRate = baselineFailureRate.clampedUnit } }
    public var candidateFailureRate: Double { didSet { candidateFailureRate = candidateFailureRate.clampedUnit } }
    /// Probability that an interaction gets a thumbs-up (the rest of the
    /// non-negative traffic is unrated).
    public var positiveRate: Double { didSet { positiveRate = positiveRate.clampedUnit } }
    public var headRate: Double { didSet { headRate = headRate.clampedUnit } }
    /// Interactions per cohort between flushes. Large values with small
    /// `limits` put the buffer under pressure, which is how the demo shows
    /// eviction biasing the estimate.
    public var flushEvery: Int { didSet { flushEvery = max(1, flushEvery) } }
    public var faults: FaultPlan
    public var limits: BufferLimits
    public var seed: UInt64

    public init(
        baselineModel: String = "claude-opus-4-5",
        candidateModel: String = "claude-opus-5-5",
        promptVersion: String = "summarize-v7",
        tracesPerCohort: Int = 20_000,
        baselineNegativeRate: Double = 0.04,
        candidateNegativeRate: Double = 0.07,
        baselineFailureRate: Double = 0.010,
        candidateFailureRate: Double = 0.012,
        positiveRate: Double = 0.10,
        headRate: Double = 0.10,
        flushEvery: Int = 50,
        faults: FaultPlan = FaultPlan(unavailableProbability: 0.10, lostAckProbability: 0.10, seed: 7),
        limits: BufferLimits = BufferLimits(maxCount: 20_000, maxBytes: 50_000_000),
        seed: UInt64 = 2026
    ) {
        self.baselineModel = baselineModel
        self.candidateModel = candidateModel
        self.promptVersion = promptVersion
        self.tracesPerCohort = max(0, tracesPerCohort)
        self.baselineNegativeRate = baselineNegativeRate.clampedUnit
        self.candidateNegativeRate = candidateNegativeRate.clampedUnit
        self.baselineFailureRate = baselineFailureRate.clampedUnit
        self.candidateFailureRate = candidateFailureRate.clampedUnit
        self.positiveRate = positiveRate.clampedUnit
        self.headRate = headRate.clampedUnit
        self.flushEvery = max(1, flushEvery)
        self.faults = faults
        self.limits = limits
        self.seed = seed
    }

    public var baselineKey: CohortKey { CohortKey(modelID: baselineModel, promptVersion: promptVersion) }
    public var candidateKey: CohortKey { CohortKey(modelID: candidateModel, promptVersion: promptVersion) }
}

/// Everything a replay produced.
public struct ModelSwapResult: Sendable, Equatable {
    public let scenario: ModelSwapScenario
    /// The real rates in the generated population, before any sampling.
    public let trueNegativeRate: [CohortKey: Double]
    public let trueFailureRate: [CohortKey: Double]
    /// Rates read off the stored traces as if they were a uniform sample (wrong on purpose).
    public let naiveNegativeRate: [CohortKey: Double]
    public let cohorts: [CohortQuality]
    public let negativeFeedbackVerdict: RegressionVerdict?
    public let failureVerdict: RegressionVerdict?
    public let pipeline: PipelineStats
    public let ledger: LedgerStats
    public let storedTraces: Int
    public let stillBuffered: Int
    /// The calling task was cancelled before the replay finished; the other
    /// fields describe the partial run.
    public let cancelled: Bool
}

public enum ModelSwapReplay {
    /// Runs `scenario` to completion (or until the calling task is cancelled).
    /// Deterministic for a given scenario.
    public static func run(
        _ scenario: ModelSwapScenario, policy: RegressionPolicy = RegressionPolicy()
    ) async -> ModelSwapResult {
        let ledger = InMemoryIngestLedger(faults: scenario.faults)
        let pipeline = TracePipeline(
            sink: ledger,
            sampling: SamplingPolicy(headRate: scenario.headRate, salt: "replay-\(scenario.seed)"),
            limits: scenario.limits,
            retry: RetryPolicy(maxAttemptsPerFlush: 6, maxDeliveryAttempts: 25),
            batchSize: 50,
            sleeper: ImmediateSleeper(),
            jitter: { 0.5 }
        )

        var rng = SplitMix64(seed: scenario.seed)
        var population: [CohortKey: (total: Int, negative: Int, failed: Int)] = [:]
        let cohorts: [(key: CohortKey, negative: Double, failure: Double)] = [
            (scenario.baselineKey, scenario.baselineNegativeRate, scenario.baselineFailureRate),
            (scenario.candidateKey, scenario.candidateNegativeRate, scenario.candidateFailureRate),
        ]
        let flushEvery = max(1, scenario.flushEvery)
        var cancelled = false
        // Two names for one cohort would compare a cohort with itself, and an
        // id that only becomes invalid at high indexes would truncate one
        // cohort without warning: refuse both up front. The longest id is the
        // one with the highest index.
        let requested = max(0, scenario.tracesPerCohort)
        let namesValid = [scenario.baselineModel, scenario.candidateModel, scenario.promptVersion]
            .allSatisfy { Identifier.sanitize($0) == $0 }
        let idsValid = namesValid && cohorts.allSatisfy { cohort in
            let longest = "replay-\(scenario.seed)-\(cohort.key.modelID)-\(max(0, requested - 1))"
            return Identifier.sanitize(longest) == longest
        }
        let traces = (scenario.baselineKey == scenario.candidateKey || !idsValid) ? 0 : requested

        for index in 0..<traces {
            if Task.isCancelled { cancelled = true; break }
            for cohort in cohorts {
                let failed = rng.nextUnit() < cohort.failure
                let feedbackRoll = rng.nextUnit()
                let feedback: TraceFeedback
                if feedbackRoll < cohort.negative {
                    feedback = .negative
                } else if feedbackRoll < cohort.negative + scenario.positiveRate {
                    feedback = .positive
                } else {
                    feedback = .unrated
                }
                let ttft = 200 + Int(rng.next() % 900)
                var tally = population[cohort.key, default: (0, 0, 0)]
                tally.total = tally.total.saturatingAdd(1)
                if feedback == .negative { tally.negative = tally.negative.saturatingAdd(1) }
                if failed { tally.failed = tally.failed.saturatingAdd(1) }
                population[cohort.key] = tally

                await pipeline.record(TraceRecord(
                    id: "replay-\(scenario.seed)-\(cohort.key.modelID)-\(index)",
                    feature: "summarize",
                    modelID: cohort.key.modelID,
                    promptVersion: cohort.key.promptVersion,
                    outcome: failed ? .failure : .success,
                    errorCode: failed ? "upstream_overloaded" : nil,
                    ttftMilliseconds: ttft,
                    totalMilliseconds: ttft + Int(rng.next() % 4_000),
                    inputTokens: 800 + Int(rng.next() % 1_200),
                    outputTokens: 150 + Int(rng.next() % 600),
                    feedback: feedback
                ))
            }
            if index % flushEvery == flushEvery - 1 { _ = await pipeline.flush() }
        }

        // Drain. Bounded so a scenario with a permanently unavailable sink still returns.
        var rounds = 0
        while !cancelled, await pipeline.bufferedCount > 0, rounds < 1_000 {
            if Task.isCancelled { cancelled = true; break }
            _ = await pipeline.flush()
            rounds += 1
        }

        let stored = await ledger.traces
        let report = QualityReport.cohorts(from: stored)
        let base = report.first { $0.key == scenario.baselineKey }
        let cand = report.first { $0.key == scenario.candidateKey }

        var trueNegative: [CohortKey: Double] = [:]
        var trueFailure: [CohortKey: Double] = [:]
        for (key, tally) in population where tally.total > 0 {
            trueNegative[key] = Double(tally.negative) / Double(tally.total)
            trueFailure[key] = Double(tally.failed) / Double(tally.total)
        }
        var naive: [CohortKey: Double] = [:]
        for key in [scenario.baselineKey, scenario.candidateKey] {
            naive[key] = QualityEstimator.naiveRate(
                stored.filter { $0.modelID == key.modelID && $0.promptVersion == key.promptVersion },
                metric: .negativeFeedbackRate
            )
        }

        return ModelSwapResult(
            scenario: scenario,
            trueNegativeRate: trueNegative,
            trueFailureRate: trueFailure,
            naiveNegativeRate: naive,
            cohorts: report,
            negativeFeedbackVerdict: base.flatMap { b in
                cand.map { QualityReport.compare(baseline: b, candidate: $0, metric: .negativeFeedbackRate, policy: policy) }
            },
            failureVerdict: base.flatMap { b in
                cand.map { QualityReport.compare(baseline: b, candidate: $0, metric: .failureRate, policy: policy) }
            },
            pipeline: await pipeline.stats,
            ledger: await ledger.stats,
            storedTraces: await ledger.storedCount,
            stillBuffered: await pipeline.bufferedCount,
            cancelled: cancelled
        )
    }
}
