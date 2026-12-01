import XCTest
@testable import AITrace

final class InMemoryIngestLedgerTests: XCTestCase {
    func testDeduplicatesWithinTheWindowAndForgetsBeyondIt() async throws {
        let ledger = InMemoryIngestLedger(dedupWindow: 2)
        _ = try await ledger.send([makeUpload("a")])
        let again = try await ledger.send([makeUpload("a")])
        XCTAssertEqual(again.duplicates, ["a"])
        _ = try await ledger.send([makeUpload("b"), makeUpload("c")]) // pushes "a" out of the window
        let late = try await ledger.send([makeUpload("a")])
        XCTAssertEqual(late.accepted, ["a"], "a resend older than the window is stored again (documented limit)")
        do { let actual = await ledger.stats.duplicatesAbsorbed; XCTAssertEqual(actual, 1) }
    }

    func testDuplicateInsideOneBatchIsStoredOnce() async throws {
        let ledger = InMemoryIngestLedger()
        let receipt = try await ledger.send([makeUpload("a"), makeUpload("a")])
        XCTAssertEqual(receipt.accepted, ["a"])
        XCTAssertEqual(receipt.duplicates, ["a"])
        do { let actual = await ledger.storedCount; XCTAssertEqual(actual, 1) }
    }

    func testUnknownSchemaVersionIsRejectedPerTrace() async throws {
        let ledger = InMemoryIngestLedger()
        var future = makeUpload("future")
        future.schemaVersion = 2
        let receipt = try await ledger.send([future, makeUpload("ok")])
        XCTAssertEqual(Set(receipt.rejected.keys), ["future"])
        XCTAssertEqual(receipt.accepted, ["ok"])
    }

    func testStorageIsBoundedOldestFirst() async throws {
        let ledger = InMemoryIngestLedger(maxStored: 3)
        for i in 0..<10 { _ = try await ledger.send([makeUpload("t\(i)")]) }
        do { let actual = await ledger.traces.map(\.id); XCTAssertEqual(actual, ["t7", "t8", "t9"]) }
        do { let actual = await ledger.stats.storageEvictions; XCTAssertEqual(actual, 7) }
    }

    func testUnavailableFailsBeforeCommitAndLostAckFailsAfter() async {
        let down = InMemoryIngestLedger(faults: FaultPlan(unavailableProbability: 1))
        do { _ = try await down.send([makeUpload("a")]); XCTFail("expected a transient error") } catch {}
        do { let actual = await down.storedCount; XCTAssertEqual(actual, 0) }

        let lossy = InMemoryIngestLedger(faults: FaultPlan(lostAckProbability: 1))
        do { _ = try await lossy.send([makeUpload("a")]); XCTFail("expected a transient error") } catch {}
        do { let actual = await lossy.storedCount; XCTAssertEqual(actual, 1, "committed even though the ack was lost") }
    }
}

final class QualityEstimatorTests: XCTestCase {
    func testWilsonMatchesTheTextbookValue() {
        let (lower, upper) = QualityEstimator.wilson(rate: 0.5, n: 100)
        XCTAssertEqual(lower, 0.4038, accuracy: 0.0005)
        XCTAssertEqual(upper, 0.5962, accuracy: 0.0005)
    }

    func testWilsonStaysInsideTheUnitIntervalAtTheEdges() {
        for (rate, n) in [(0.0, 1.0), (1.0, 1.0), (0.0, 1_000.0), (1.0, 0.5)] {
            let (lower, upper) = QualityEstimator.wilson(rate: rate, n: n)
            XCTAssertGreaterThanOrEqual(lower, 0)
            XCTAssertLessThanOrEqual(upper, 1)
            XCTAssertLessThanOrEqual(lower, upper)
        }
        for n in [0, -5, Double.nan] {
            let (lower, upper) = QualityEstimator.wilson(rate: 0.3, n: n)
            XCTAssertEqual(lower, 0, "n=\(n) has no information: the interval is everything")
            XCTAssertEqual(upper, 1)
        }
    }

    func testEqualWeightsReduceToThePlainProportion() throws {
        let samples = (0..<200).map { (weight: 3.0, hit: $0 < 50) }
        let estimate = try XCTUnwrap(QualityEstimator.estimate(samples))
        XCTAssertEqual(estimate.rate, 0.25, accuracy: 1e-12)
        XCTAssertEqual(estimate.effectiveSampleSize, 200, accuracy: 1e-9,
                       "uniform 1-in-3 sampling of 600 is exactly as precise as a 200-trace random sample")
        XCTAssertEqual(estimate.estimatedPopulation, 600, accuracy: 1e-9)
        XCTAssertEqual(estimate.sampleCount, 200)
    }

    /// Unequal weights pin the variance formula: an implementation returning
    /// the raw count (or Kish's (Σw)²/Σw² = 2.396) fails this.
    func testEffectiveSampleSizeFollowsTheTwoPartVariance() throws {
        let estimate = try XCTUnwrap(QualityEstimator.estimate([
            (weight: 1, hit: true), (weight: 1, hit: false), (weight: 10, hit: false), (weight: 10, hit: false),
        ]))
        XCTAssertEqual(estimate.rate, 1.0 / 22, accuracy: 1e-12)
        XCTAssertEqual(estimate.estimatedPopulation, 22)
        XCTAssertEqual(estimate.effectiveSampleSize, 15.831_775_700_934_58, accuracy: 1e-9)
    }

    func testOverflowingWeightsYieldNoEstimateRatherThanAZeroWidthInterval() {
        XCTAssertNil(QualityEstimator.estimate([(weight: 1e170, hit: true), (weight: 1e170, hit: false)]))
    }

    func testAllTailSampleHasNoSamplingVarianceAndRateZeroStillGetsAnInterval() throws {
        let tail = try XCTUnwrap(QualityEstimator.estimate((0..<100).map { (weight: 1.0, hit: $0 < 10) }))
        XCTAssertEqual(tail.effectiveSampleSize, 100, accuracy: 1e-9)
        let zero = try XCTUnwrap(QualityEstimator.estimate((0..<50).map { _ in (weight: 4.0, hit: false) }))
        XCTAssertEqual(zero.rate, 0)
        XCTAssertEqual(zero.lower, 0)
        XCTAssertGreaterThan(zero.upper, 0, "zero observed hits is not proof of a zero rate")
    }

    func testUnusableWeightsAreSkippedAndEmptyInputGivesNil() throws {
        XCTAssertNil(QualityEstimator.estimate([]))
        XCTAssertNil(QualityEstimator.estimate([
            (weight: 0, hit: true), (weight: -1, hit: true), (weight: .nan, hit: true), (weight: 0.5, hit: true),
        ]), "a weight below 1 is not an inverse probability")
        let estimate = try XCTUnwrap(QualityEstimator.estimate([
            (weight: 1, hit: true), (weight: .infinity, hit: false), (weight: 1, hit: false),
        ]))
        XCTAssertEqual(estimate.sampleCount, 2)
        XCTAssertEqual(estimate.rate, 0.5)
    }

    func testEstimatorWeightRejectsOutOfRangeProbabilities() {
        var trace = makeUpload("a", probability: 0.25)
        XCTAssertEqual(trace.estimatorWeight, 4)
        for bad in [0, -0.1, 1.5, .nan, .infinity] {
            trace.inclusionProbability = bad
            XCTAssertNil(trace.estimatorWeight, "\(bad)")
        }
    }

    // MARK: The bias the package exists to correct

    /// Head+tail samples a known population, then checks that an estimator's
    /// 95% interval contains the true negative rate. Returns whether it did.
    static func coversTruth(using rateOf: ([UploadTrace]) -> ProportionEstimate?) -> Bool {
        let policy = SamplingPolicy(headRate: 0.1, salt: "bias-test")
        var rng = SplitMix64(seed: 99)
        var kept: [UploadTrace] = []
        var negatives = 0
        let n = 50_000
        for i in 0..<n {
            let negative = rng.nextUnit() < 0.05
            if negative { negatives += 1 }
            let record = makeRecord(id: "pop-\(i)", feedback: negative ? .negative : .unrated)
            if case let .keep(reason, p) = policy.decide(record) {
                kept.append(RedactionPolicy().makeUpload(record, reason: reason, inclusionProbability: p, consent: .metadataOnly))
            }
        }
        let truth = Double(negatives) / Double(n)
        guard let estimate = rateOf(kept) else { return false }
        return estimate.lower <= truth && truth <= estimate.upper
    }

    func testWeightedEstimateCoversTheTrueRate() {
        XCTAssertTrue(Self.coversTruth { kept in
            QualityReport.cohorts(from: kept).first?.negativeFeedback
        })
    }

    // MARK: Interval calibration

    /// Repeats the head + tail design across many seeds and returns how often
    /// the interval covered the generating rate, and its mean half-width.
    static func calibration(
        reps: Int = 300, n: Int = 4_000, p: Double = 0.05, headRate: Double = 0.1,
        interval: ([(weight: Double, hit: Bool)]) -> (lower: Double, upper: Double)?
    ) -> (coverage: Double, meanHalfWidth: Double) {
        var covered = 0, widthSum = 0.0, counted = 0
        for rep in 0..<reps {
            var rng = SplitMix64(seed: UInt64(10_000 + rep))
            var samples: [(weight: Double, hit: Bool)] = []
            for i in 0..<n {
                let hit = rng.nextUnit() < p
                if hit {
                    samples.append((1, true)) // tail rule: always kept
                } else if StableHash.unitInterval("cal-\(rep)-\(i)") < headRate {
                    samples.append((1 / headRate, false))
                }
            }
            guard let bounds = interval(samples) else { continue }
            counted += 1
            if bounds.lower <= p && p <= bounds.upper { covered += 1 }
            widthSum += (bounds.upper - bounds.lower) / 2
        }
        guard counted > 0 else { return (0, .infinity) }
        return (Double(covered) / Double(counted), widthSum / Double(counted))
    }

    func testIntervalsAreCalibratedNearTheirNominal95Percent() {
        let result = Self.calibration { samples in
            QualityEstimator.estimate(samples).map { ($0.lower, $0.upper) }
        }
        XCTAssertGreaterThan(result.coverage, 0.92)
        XCTAssertLessThan(result.coverage, 0.98)
    }

    /// The same check, pointed at the rejected design (Wilson at Kish's
    /// effective n): it over-covers because its intervals are far too wide.
    func testCalibrationCheckRejectsKishIntervals() {
        let kish = Self.calibration { samples in
            let sumW = samples.reduce(0) { $0 + $1.weight }
            let sumW2 = samples.reduce(0) { $0 + $1.weight * $1.weight }
            let rate = samples.reduce(0) { $0 + ($1.hit ? $1.weight : 0) } / sumW
            return QualityEstimator.wilson(rate: rate, n: sumW * sumW / sumW2)
        }
        let ours = Self.calibration { samples in
            QualityEstimator.estimate(samples).map { ($0.lower, $0.upper) }
        }
        XCTAssertGreaterThan(kish.coverage, 0.99)
        XCTAssertGreaterThan(kish.meanHalfWidth, 1.8 * ours.meanHalfWidth)
    }

    func testUnweightedEstimateOfTheSameSampleMissesTheTrueRate() {
        // Same data, weights ignored: the over-represented negatives inflate the rate several-fold.
        XCTAssertFalse(Self.coversTruth { kept in
            QualityEstimator.estimate(kept.map { (weight: 1.0, hit: $0.feedback == .negative) })
        })
    }
}

final class RegressionVerdictTests: XCTestCase {
    private func cohort(_ model: String, negatives: Int, of total: Int) -> CohortQuality {
        let traces = (0..<total).map { i -> UploadTrace in
            var t = makeUpload("\(model)-\(i)", reason: .head, probability: 1)
            t.modelID = model
            t.feedback = i < negatives ? .negative : .unrated
            return t
        }
        guard let first = QualityReport.cohorts(from: traces).first else {
            XCTFail("no cohort built")
            return CohortQuality(key: CohortKey(modelID: model, promptVersion: ""), traceCount: 0,
                                 negativeFeedback: nil, failure: nil)
        }
        return first
    }

    func testFlagsARegressionOnlyWhenIntervalsSeparate() {
        let base = cohort("base", negatives: 40, of: 1_000)
        guard case .regressed = QualityReport.compare(baseline: base, candidate: cohort("cand", negatives: 90, of: 1_000),
                                                       metric: .negativeFeedbackRate) else {
            return XCTFail("4% → 9% at n=1000 should be a regression")
        }
        guard case .noSignificantChange = QualityReport.compare(baseline: base, candidate: cohort("cand", negatives: 48, of: 1_000),
                                                                 metric: .negativeFeedbackRate) else {
            return XCTFail("4% → 4.8% at n=1000 is within noise")
        }
        guard case .improved = QualityReport.compare(baseline: base, candidate: cohort("cand", negatives: 5, of: 1_000),
                                                      metric: .negativeFeedbackRate) else {
            return XCTFail("4% → 0.5% should be an improvement")
        }
    }

    func testSmallCohortsReportInsufficientDataInsteadOfAVerdict() {
        let verdict = QualityReport.compare(
            baseline: cohort("base", negatives: 1, of: 50), candidate: cohort("cand", negatives: 30, of: 50),
            metric: .negativeFeedbackRate, policy: RegressionPolicy(minEffectiveSamples: 100)
        )
        XCTAssertEqual(verdict, .insufficientData(baselineEffectiveSamples: 50, candidateEffectiveSamples: 50, needed: 100))
    }

    func testCohortsAreGroupedByModelAndPromptVersionAndSorted() {
        var a = makeUpload("1"); a.modelID = "m-b"
        var b = makeUpload("2"); b.modelID = "m-a"; b.promptVersion = "v2"
        var c = makeUpload("3"); c.modelID = "m-a"; c.promptVersion = "v1"
        XCTAssertEqual(QualityReport.cohorts(from: [a, b, c]).map(\.key.description), ["m-a @ v1", "m-a @ v2", "m-b @ summarize-v7"])
    }
}

final class ModelSwapReplayTests: XCTestCase {
    func testDefaultReplayDetectsTheNegativeFeedbackRegressionDespiteFaults() async throws {
        let result = await ModelSwapReplay.run(ModelSwapScenario())
        let scenario = result.scenario

        guard case .regressed = try XCTUnwrap(result.negativeFeedbackVerdict) else {
            return XCTFail("4% → 7% at 20k per cohort should be flagged, got \(String(describing: result.negativeFeedbackVerdict))")
        }
        // The failure rate really did rise (1.0% → 1.2%), but at this volume the
        // gate cannot separate that from noise, and it says so instead of guessing.
        guard case .noSignificantChange = try XCTUnwrap(result.failureVerdict) else {
            return XCTFail("a 0.2-point failure-rate rise is below this sample's resolution; got \(String(describing: result.failureVerdict))")
        }
        XCTAssertFalse(result.cancelled)
        // Faults fired, and idempotency absorbed them.
        XCTAssertGreaterThan(result.ledger.lostAcks, 0)
        XCTAssertGreaterThan(result.ledger.unavailableFailures, 0)
        XCTAssertGreaterThan(result.pipeline.acknowledgedDuplicates, 0)
        XCTAssertEqual(result.stillBuffered, 0)
        XCTAssertEqual(result.pipeline.lostAfterSampling, 0, "no losses, so the estimate below can be trusted")
        // Each stored trace was settled exactly once on the client: either its
        // first ack arrived (delivered) or a resend was told "duplicate".
        XCTAssertEqual(result.pipeline.droppedUndeliverable, 0)
        XCTAssertEqual(result.storedTraces, result.pipeline.delivered + result.pipeline.acknowledgedDuplicates)
        XCTAssertEqual(result.ledger.stored, result.storedTraces, "nothing stored twice, nothing evicted")
        assertConservation(result.pipeline, buffered: result.stillBuffered)

        // The weighted estimate covers the truth; the naive one is far off.
        for key in [scenario.baselineKey, scenario.candidateKey] {
            let truth = try XCTUnwrap(result.trueNegativeRate[key])
            let estimate = try XCTUnwrap(result.cohorts.first { $0.key == key }?.negativeFeedback)
            XCTAssertLessThanOrEqual(estimate.lower, truth, "\(key)")
            XCTAssertGreaterThanOrEqual(estimate.upper, truth, "\(key)")
            XCTAssertGreaterThan(try XCTUnwrap(result.naiveNegativeRate[key]), 3 * truth, "\(key)")
        }
    }

    func testReplayWithNoRealChangeDoesNotCryWolf() async throws {
        var scenario = ModelSwapScenario()
        scenario.candidateNegativeRate = scenario.baselineNegativeRate
        scenario.candidateFailureRate = scenario.baselineFailureRate
        let result = await ModelSwapReplay.run(scenario)
        // Exactly "no significant change": a spurious .improved is a false alarm
        // too, and .insufficientData would mean the gate never looked.
        guard case .noSignificantChange = try XCTUnwrap(result.negativeFeedbackVerdict) else {
            return XCTFail("false alarm on negative feedback: \(String(describing: result.negativeFeedbackVerdict))")
        }
        guard case .noSignificantChange = try XCTUnwrap(result.failureVerdict) else {
            return XCTFail("false alarm on failures: \(String(describing: result.failureVerdict))")
        }
    }

    func testCancellationStopsTheReplayAndIsReported() async {
        let task = Task { await ModelSwapReplay.run(ModelSwapScenario()) }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertLessThan(result.pipeline.recorded, 40_000)
    }

    func testScenarioFieldsAreClampedOnAssignmentSoRunCannotTrap() async {
        var scenario = ModelSwapScenario()
        scenario.tracesPerCohort = -1
        scenario.headRate = .nan
        scenario.candidateNegativeRate = 7
        scenario.flushEvery = 0
        XCTAssertEqual(scenario.tracesPerCohort, 0)
        XCTAssertEqual(scenario.headRate, 0)
        XCTAssertEqual(scenario.candidateNegativeRate, 1)
        XCTAssertEqual(scenario.flushEvery, 1)
        let result = await ModelSwapReplay.run(scenario)
        XCTAssertEqual(result.pipeline.recorded, 0)
        XCTAssertNil(result.negativeFeedbackVerdict)
    }

    /// Tight buffer, rare flushes: head samples are evicted, the counter says
    /// so, and the estimate drifts upward, which is why the README tells you
    /// to watch the loss counters before trusting a number.
    func testBufferPressureIsCountedAndBiasesTheEstimateUpward() async throws {
        var scenario = ModelSwapScenario()
        scenario.faults = .reliable
        scenario.limits = BufferLimits(maxCount: 150, maxBytes: 50_000_000)
        scenario.flushEvery = 2_000
        let result = await ModelSwapReplay.run(scenario)
        XCTAssertGreaterThan(result.pipeline.evicted, 0)
        XCTAssertGreaterThan(result.pipeline.rejectedAtAdmissionTotal, 0)
        XCTAssertEqual(result.pipeline.lostAfterSampling,
                       result.pipeline.evicted + result.pipeline.rejectedAtAdmissionTotal)
        let key = scenario.baselineKey
        let truth = try XCTUnwrap(result.trueNegativeRate[key])
        let estimate = try XCTUnwrap(result.cohorts.first { $0.key == key }?.negativeFeedback)
        XCTAssertGreaterThan(estimate.lower, truth, "losing head samples inflates the rate")
        assertConservation(result.pipeline, buffered: result.stillBuffered)
    }

    func testIdenticalCohortsAreNotComparedWithThemselves() async {
        var scenario = ModelSwapScenario()
        scenario.candidateModel = scenario.baselineModel
        let result = await ModelSwapReplay.run(scenario)
        XCTAssertEqual(result.pipeline.recorded, 0)
        XCTAssertNil(result.negativeFeedbackVerdict)
        XCTAssertNil(result.failureVerdict)
    }

    /// A 47-character model id fits the 64-character trace id only up to
    /// index 9,999; refusing up front beats silently truncating one cohort.
    func testModelIdThatWouldOverflowTheTraceIdIsRefusedUpFront() async {
        var scenario = ModelSwapScenario()
        scenario.candidateModel = String(repeating: "m", count: 47)
        scenario.tracesPerCohort = 20_000
        let result = await ModelSwapReplay.run(scenario)
        XCTAssertEqual(result.pipeline.recorded, 0)
        XCTAssertEqual(result.pipeline.rejectedInvalidID, 0)
        XCTAssertNil(result.negativeFeedbackVerdict)

        scenario.tracesPerCohort = 2_000 // highest index 1,999 fits
        let small = await ModelSwapReplay.run(scenario)
        XCTAssertEqual(small.pipeline.recorded, 4_000)
        XCTAssertEqual(small.pipeline.rejectedInvalidID, 0)
    }

    func testInvalidModelOrPromptIdsAreRefusedUpFront() async {
        for mutate in [{ (s: inout ModelSwapScenario) in s.promptVersion = "summarize v7" },
                       { (s: inout ModelSwapScenario) in s.baselineModel = "" }] {
            var scenario = ModelSwapScenario()
            scenario.tracesPerCohort = 500
            mutate(&scenario)
            let result = await ModelSwapReplay.run(scenario)
            XCTAssertEqual(result.pipeline.recorded, 0)
            XCTAssertEqual(result.storedTraces, 0)
            XCTAssertNil(result.negativeFeedbackVerdict)
        }
    }

    func testFaultProbabilitiesAreClampedOnAssignment() {
        var faults = FaultPlan()
        faults.lostAckProbability = 7
        faults.unavailableProbability = .nan
        XCTAssertEqual(faults.lostAckProbability, 1)
        XCTAssertEqual(faults.unavailableProbability, 0)
    }

    func testReplayIsDeterministicForASeed() async {
        var small = ModelSwapScenario()
        small.tracesPerCohort = 2_000
        let a = await ModelSwapReplay.run(small)
        let b = await ModelSwapReplay.run(small)
        XCTAssertEqual(a.pipeline, b.pipeline)
        XCTAssertEqual(a.ledger, b.ledger)
        XCTAssertEqual(a.cohorts, b.cohorts)
    }
}
