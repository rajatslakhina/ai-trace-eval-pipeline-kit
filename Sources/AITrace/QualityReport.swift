/// A rate with a confidence interval, estimated from a weighted sample.
public struct ProportionEstimate: Sendable, Equatable {
    /// Point estimate in `[0, 1]`.
    public let rate: Double
    /// Wilson score interval bounds, in `[0, 1]`.
    public let lower: Double
    public let upper: Double
    /// The sample size a simple random sample would need to be this precise:
    /// `rate(1 − rate) / variance`, where `variance` is the estimator's
    /// approximate variance (see `QualityEstimator.estimate`). The Wilson
    /// interval is computed at this `n`. It equals the raw count when every
    /// trace was kept, and is never larger than the estimated population size.
    public let effectiveSampleSize: Double
    /// Estimated number of interactions the sample stands for, `Σw`.
    public let estimatedPopulation: Double
    /// Traces that contributed (after dropping unusable weights).
    public let sampleCount: Int
}

/// The two quality signals the pipeline tracks per cohort.
public enum QualityMetric: String, Sendable, CaseIterable {
    /// Share of all interactions that got a thumbs-down (unrated counts as not negative).
    case negativeFeedbackRate
    /// Share of all interactions whose outcome was `.failure`.
    case failureRate

    func isHit(_ trace: UploadTrace) -> Bool {
        switch self {
        case .negativeFeedbackRate: return trace.feedback == .negative
        case .failureRate: return trace.outcome == .failure
        }
    }
}

/// Inverse-probability-weighted rate estimation.
public enum QualityEstimator {
    /// The z for a two-sided 95% interval.
    public static let z95 = 1.959_963_984_540_054

    /// Weighted proportion of hits, with a Wilson score interval whose width
    /// comes from the estimator's actual variance.
    ///
    /// **Point estimate.** Each sample is weighted by `w = 1 / inclusionProbability`
    /// and the rate is `Σ w·y / Σ w`: a Hájek estimator (the ratio form of
    /// Horvitz–Thompson). This undoes the tail sampler's deliberate
    /// over-representation of failures and complaints.
    ///
    /// **Variance.** The question a release gate asks is about the model, not
    /// about this particular batch of users, so the variance has two parts:
    ///
    ///     Var ≈ r(1 − r) / N̂                         (which interactions happened: binomial)
    ///         + Σ w(w − 1)(y − r)² / N̂²             (which of them were kept: Poisson sampling)
    ///
    /// with `N̂ = Σ w`. A trace kept with probability 1 (`w = 1`) adds nothing
    /// to the second term, which is why tail sampling costs so little precision.
    ///
    /// *Rejected:* a Wilson interval at Kish's effective sample size
    /// `(Σw)²/Σw²`. Kish assumes the weights are unrelated to the outcome;
    /// here they are perfectly related (every thumbs-down has `w = 1`). Over
    /// 300 simulated head + tail samples its intervals were about 2.6× wider
    /// and covered the true rate 100% of the time, against 95% for this one.
    /// A test pins that the Kish version fails the calibration check this one passes.
    ///
    /// Samples whose weight is not a finite number ≥ 1 (an inverse
    /// probability) are skipped. Returns `nil` when nothing usable remains.
    public static func estimate(_ samples: [(weight: Double, hit: Bool)], z: Double = z95) -> ProportionEstimate? {
        var sumW = 0.0, hitW = 0.0
        var used = 0
        for sample in samples where sample.weight.isFinite && sample.weight >= 1 {
            sumW += sample.weight
            if sample.hit { hitW += sample.weight }
            used = used.saturatingAdd(1)
        }
        guard used > 0, sumW.isFinite, sumW >= 1 else { return nil }
        let rate = (hitW / sumW).clampedUnit

        var samplingTerm = 0.0
        for sample in samples where sample.weight.isFinite && sample.weight >= 1 {
            let residual = (sample.hit ? 1.0 : 0.0) - rate
            samplingTerm += sample.weight * (sample.weight - 1) * residual * residual
        }
        let binomial = rate * (1 - rate)
        let variance = binomial / sumW + samplingTerm / (sumW * sumW)
        // Astronomically large weights (≈1e154 and up) overflow the sums; an
        // interval built from that would be meaningless, so refuse it.
        guard variance.isFinite, samplingTerm.isFinite else { return nil }
        // At rate 0 or 1 every residual is 0 and the variance is 0: fall back
        // to N̂ so Wilson still returns a sensible one-sided interval.
        let nEff: Double = (binomial > 0 && variance > 0) ? min(sumW, binomial / variance) : sumW
        guard nEff.isFinite, nEff > 0 else { return nil }
        let (lower, upper) = wilson(rate: rate, n: nEff, z: z)
        return ProportionEstimate(
            rate: rate, lower: lower, upper: upper,
            effectiveSampleSize: nEff, estimatedPopulation: sumW, sampleCount: used
        )
    }

    /// Wilson score interval for proportion `rate` at (possibly fractional) sample size `n > 0`.
    public static func wilson(rate: Double, n: Double, z: Double = z95) -> (lower: Double, upper: Double) {
        guard n.isFinite, n > 0, z.isFinite, z >= 0 else { return (0, 1) }
        let p = rate.clampedUnit
        let z2 = z * z
        let denominator = 1 + z2 / n
        let center = (p + z2 / (2 * n)) / denominator
        let half = z * ((p * (1 - p) / n + z2 / (4 * n * n)).squareRoot()) / denominator
        // At p = 0 (or 1) the bound is exactly 0 (or 1); pin it so floating
        // point does not leave a spurious 1e-18.
        let lower = p == 0 ? 0 : (center - half).clampedUnit
        let upper = p == 1 ? 1 : (center + half).clampedUnit
        return (lower, upper)
    }

    /// The same rate with every weight forced to 1: what you get if you read
    /// the kept traces as if they were a uniform sample. Exposed so the demo
    /// and the tests can show how wrong that is.
    public static func naiveRate(_ traces: [UploadTrace], metric: QualityMetric) -> Double? {
        guard !traces.isEmpty else { return nil }
        let hits = traces.reduce(0) { metric.isHit($1) ? $0.saturatingAdd(1) : $0 }
        return Double(hits) / Double(traces.count)
    }
}

/// Model + prompt version: the unit a release changes.
public struct CohortKey: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let modelID: String
    public let promptVersion: String

    public init(modelID: String, promptVersion: String) {
        self.modelID = modelID
        self.promptVersion = promptVersion
    }

    public static func < (lhs: CohortKey, rhs: CohortKey) -> Bool {
        (lhs.modelID, lhs.promptVersion) < (rhs.modelID, rhs.promptVersion)
    }

    public var description: String { "\(modelID) @ \(promptVersion)" }
}

/// Quality of one cohort.
public struct CohortQuality: Sendable, Equatable {
    public let key: CohortKey
    public let traceCount: Int
    public let negativeFeedback: ProportionEstimate?
    public let failure: ProportionEstimate?

    public func estimate(_ metric: QualityMetric) -> ProportionEstimate? {
        switch metric {
        case .negativeFeedbackRate: return negativeFeedback
        case .failureRate: return failure
        }
    }
}

/// When to call a difference real.
public struct RegressionPolicy: Sendable, Equatable {
    /// Both cohorts need at least this effective sample size (see `ProportionEstimate.effectiveSampleSize`).
    /// The interval width itself comes from the `z` the cohorts were built with.
    public let minEffectiveSamples: Double

    public init(minEffectiveSamples: Double = 100) {
        self.minEffectiveSamples = minEffectiveSamples.isFinite ? max(1, minEffectiveSamples) : 100
    }
}

/// The answer to "did this model or prompt change make things worse?"
public enum RegressionVerdict: Sendable, Equatable {
    case insufficientData(baselineEffectiveSamples: Double, candidateEffectiveSamples: Double, needed: Double)
    /// The candidate's interval sits entirely above the baseline's.
    case regressed(baseline: ProportionEstimate, candidate: ProportionEstimate)
    /// The candidate's interval sits entirely below the baseline's.
    case improved(baseline: ProportionEstimate, candidate: ProportionEstimate)
    case noSignificantChange(baseline: ProportionEstimate, candidate: ProportionEstimate)
}

public enum QualityReport {
    /// Groups traces by cohort and estimates both metrics for each, sorted by key.
    public static func cohorts(from traces: [UploadTrace], z: Double = QualityEstimator.z95) -> [CohortQuality] {
        let grouped = Dictionary(grouping: traces) { CohortKey(modelID: $0.modelID, promptVersion: $0.promptVersion) }
        return grouped.keys.sorted().map { key in
            let members = grouped[key] ?? []
            func estimate(_ metric: QualityMetric) -> ProportionEstimate? {
                QualityEstimator.estimate(members.compactMap { trace in
                    trace.estimatorWeight.map { (weight: $0, hit: metric.isHit(trace)) }
                }, z: z)
            }
            return CohortQuality(
                key: key, traceCount: members.count,
                negativeFeedback: estimate(.negativeFeedbackRate), failure: estimate(.failureRate)
            )
        }
    }

    /// Compares a candidate cohort against a baseline on one metric.
    ///
    /// Calls a regression only when the two 95% Wilson intervals do not
    /// overlap. That is stricter than a two-proportion test at the same z (it
    /// misses some real but small shifts, and reports them as
    /// `.noSignificantChange` rather than guessing), which is the trade a
    /// release gate wants: a false "regressed" blocks a rollout and erodes
    /// trust in the dashboard.
    ///
    /// The comparison is observational: if the two cohorts saw different
    /// traffic (feature mix, user segment, time window), that difference is
    /// read as a model effect. Use a randomized split for a causal answer.
    public static func compare(
        baseline: CohortQuality, candidate: CohortQuality,
        metric: QualityMetric, policy: RegressionPolicy = RegressionPolicy()
    ) -> RegressionVerdict {
        let base = baseline.estimate(metric)
        let cand = candidate.estimate(metric)
        let baseN = base?.effectiveSampleSize ?? 0
        let candN = cand?.effectiveSampleSize ?? 0
        guard let base, let cand, baseN >= policy.minEffectiveSamples, candN >= policy.minEffectiveSamples else {
            return .insufficientData(
                baselineEffectiveSamples: baseN, candidateEffectiveSamples: candN, needed: policy.minEffectiveSamples
            )
        }
        if cand.lower > base.upper { return .regressed(baseline: base, candidate: cand) }
        if cand.upper < base.lower { return .improved(baseline: base, candidate: cand) }
        return .noSignificantChange(baseline: base, candidate: cand)
    }
}
