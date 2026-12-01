/// A synthetic model swap: the same feature served by a baseline and a
/// candidate model, with known true quality, pushed through the real
/// pipeline (sampling → redaction → buffer → retries → idempotent ingest →
/// weighted estimate). Used by the demo and by the end-to-end tests.
public struct ModelSwapScenario: Sendable, Equatable {
    public var baselineModel: String
    public var candidateModel: String
    public var promptVersion: String
    public var tracesPerCohort: Int
    public var baselineNegativeRate: Double
    public var candidateNegativeRate: Double
    public var baselineFailureRate: Double
    public var candidateFailureRate: Double
    /// Probability that an interaction gets a thumbs-up (the rest of the
    /// non-negative traffic is unrated).
    public var positiveRate: Double
    public var headRate: Double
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
    /// Rates read off the stored traces as if they were a uniform sample (wrong on purpose).
    public let naiveNegativeRate: [CohortKey: Double]
    public let cohorts: [CohortQuality]
    public let negativeFeedbackVerdict: RegressionVerdict?
    public let failureVerdict: RegressionVerdict?
    public let pipeline: PipelineStats
    public let ledger: LedgerStats
    public let storedTraces: Int
    public let stillBuffered: Int
}

public enum ModelSwapReplay {
    /// Runs `scenario` to completion. Deterministic for a given scenario.
    public static func run(
        _ scenario: ModelSwapScenario, policy: RegressionPolicy = RegressionPolicy()
    ) async -> ModelSwapResult {
        let ledger = InMemoryIngestLedger(faults: scenario.faults)
        let batchSize = 50
        let pipeline = TracePipeline(
            sink: ledger,
            sampling: SamplingPolicy(headRate: scenario.headRate, salt: "replay-\(scenario.seed)"),
            limits: scenario.limits,
            retry: RetryPolicy(maxAttemptsPerFlush: 6, maxDeliveryAttempts: 25),
            batchSize: batchSize,
            sleeper: ImmediateSleeper(),
            jitter: { 0.5 }
        )

        var rng = SplitMix64(seed: scenario.seed)
        var population: [CohortKey: (total: Int, negative: Int)] = [:]
        let cohorts: [(key: CohortKey, negative: Double, failure: Double)] = [
            (scenario.baselineKey, scenario.baselineNegativeRate, scenario.baselineFailureRate),
            (scenario.candidateKey, scenario.candidateNegativeRate, scenario.candidateFailureRate),
        ]

        for index in 0..<scenario.tracesPerCohort {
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
                var tally = population[cohort.key, default: (0, 0)]
                tally.total += 1
                if feedback == .negative { tally.negative += 1 }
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
            if index % batchSize == batchSize - 1 { _ = await pipeline.flush() }
        }

        // Drain. Bounded so a scenario with a permanently unavailable sink still returns.
        var rounds = 0
        while await pipeline.bufferedCount > 0, rounds < 1_000 {
            _ = await pipeline.flush()
            rounds += 1
        }

        let stored = await ledger.traces
        let report = QualityReport.cohorts(from: stored)
        let base = report.first { $0.key == scenario.baselineKey }
        let cand = report.first { $0.key == scenario.candidateKey }

        var truth: [CohortKey: Double] = [:]
        for (key, tally) in population where tally.total > 0 {
            truth[key] = Double(tally.negative) / Double(tally.total)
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
            trueNegativeRate: truth,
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
            stillBuffered: await pipeline.bufferedCount
        )
    }
}
