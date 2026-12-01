import XCTest
@testable import AITrace

final class StableHashTests: XCTestCase {
    /// Published FNV-1a 64 test vectors. A sampler built on `Hasher` (randomly
    /// seeded per process) cannot pass this, which is the point: calling the
    /// hash twice in one process would never catch that bug.
    func testFNV1aMatchesPublishedVectors() {
        XCTAssertEqual(StableHash.fnv1a64(""), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(StableHash.fnv1a64("a"), 0xaf63_dc4c_8601_ec8c)
        XCTAssertEqual(StableHash.fnv1a64("foobar"), 0x8594_4171_f739_67e8)
    }

    /// Pins the full sampling hash to a value computed outside Swift, so a
    /// change of algorithm (or a per-process seed) cannot slip in unnoticed.
    func testSamplingHashMatchesAPinnedCrossLanguageValue() {
        XCTAssertEqual(StableHash.hash64("aitrace-v1:trace-0"), 0x0ebd_c019_8a60_5407)
        XCTAssertEqual(StableHash.unitInterval("aitrace-v1:trace-0"), 0.057582861171227906, accuracy: 1e-15)
    }

    func testUnitIntervalStaysInHalfOpenRangeAndIsRoughlyUniform() {
        var sum = 0.0
        let n = 20_000
        for i in 0..<n {
            let u = StableHash.unitInterval("trace-\(i)")
            XCTAssertGreaterThanOrEqual(u, 0)
            XCTAssertLessThan(u, 1)
            sum += u
        }
        XCTAssertEqual(sum / Double(n), 0.5, accuracy: 0.01)
    }

    /// The uniformity check, pointed at the hash without its finalizer: it
    /// must fail there, or the check above is not strong enough to matter.
    func testUniformityCheckCatchesRawFNVWithoutTheFinalizer() {
        func keptFraction(_ hash: (String) -> UInt64) -> Double {
            let kept = (0..<20_000).filter { i in
                Double(hash("aitrace-v1:trace-\(i)") >> 11) / 9_007_199_254_740_992.0 < 0.1
            }.count
            return Double(kept) / 20_000
        }
        XCTAssertEqual(keptFraction(StableHash.hash64), 0.1, accuracy: 0.01)
        XCTAssertGreaterThan(abs(keptFraction(StableHash.fnv1a64) - 0.1), 0.02)
    }

    func testSplitMix64IsReproducibleForASeed() {
        var a = SplitMix64(seed: 42), b = SplitMix64(seed: 42), c = SplitMix64(seed: 43)
        let first = (0..<5).map { _ in a.next() }
        XCTAssertEqual(first, (0..<5).map { _ in b.next() })
        XCTAssertNotEqual(first, (0..<5).map { _ in c.next() })
    }
}

final class SaturatingArithmeticTests: XCTestCase {
    func testAddClampsInsteadOfTrapping() {
        XCTAssertEqual(Int.max.saturatingAdd(1), .max)
        XCTAssertEqual(Int.min.saturatingAdd(-1), .min)
        XCTAssertEqual(2.saturatingAdd(3), 5)
    }

    func testMultiplyClampsWithTheCorrectSign() {
        XCTAssertEqual(Int.max.saturatingMultiply(2), .max)
        XCTAssertEqual(Int.max.saturatingMultiply(-2), .min)
        XCTAssertEqual(Int.min.saturatingMultiply(-1), .max)
        XCTAssertEqual((-4).saturatingMultiply(5), -20)
    }

    func testClampedUnitMapsNaNToZeroAndInfinitiesToBounds() {
        XCTAssertEqual(Double.nan.clampedUnit, 0)
        XCTAssertEqual(Double.infinity.clampedUnit, 1)
        XCTAssertEqual((-Double.infinity).clampedUnit, 0)
        XCTAssertEqual(1.7.clampedUnit, 1)
        XCTAssertEqual((-0.2).clampedUnit, 0)
    }
}

final class IdentifierTests: XCTestCase {
    func testAcceptsModelAndVersionStyleIdentifiers() {
        for value in ["claude-opus-5-5", "summarize-v7", "a", "x.y:z_1", String(repeating: "a", count: 64)] {
            XCTAssertEqual(Identifier.sanitize(value), value)
        }
    }

    func testReplacesProseEmptyOverlongAndNonASCIIWholesale() {
        let rejects = ["", String(repeating: "a", count: 65), "my email is bob@example.com",
                       "naïve", "emoji🙂", "tab\tchar", "slash/path"]
        for value in rejects {
            XCTAssertEqual(Identifier.sanitize(value), Identifier.invalid, value)
        }
    }
}

final class SamplingPolicyTests: XCTestCase {
    func testTailRulesKeepWithProbabilityOneInPriorityOrder() {
        let policy = SamplingPolicy(headRate: 0, slowTotalMilliseconds: 5_000)
        XCTAssertEqual(policy.decide(makeRecord(outcome: .failure, feedback: .negative)),
                       .keep(reason: .failure, inclusionProbability: 1))
        XCTAssertEqual(policy.decide(makeRecord(feedback: .negative)), .keep(reason: .negativeFeedback, inclusionProbability: 1))
        XCTAssertEqual(policy.decide(makeRecord(feedback: .edited)), .keep(reason: .edited, inclusionProbability: 1))
        XCTAssertEqual(policy.decide(makeRecord(total: 5_000)), .keep(reason: .slow, inclusionProbability: 1))
        XCTAssertEqual(policy.decide(makeRecord(total: 4_999)), .drop)
    }

    func testHeadRateZeroDropsAndOneKeepsEveryNonTailTrace() {
        let none = SamplingPolicy(headRate: 0), all = SamplingPolicy(headRate: 1)
        for i in 0..<500 {
            let record = makeRecord(id: "id-\(i)", feedback: .positive)
            XCTAssertEqual(none.decide(record), .drop)
            XCTAssertEqual(all.decide(record), .keep(reason: .head, inclusionProbability: 1))
        }
    }

    func testInvalidHeadRatesAreClampedAndNaNFailsClosed() {
        XCTAssertEqual(SamplingPolicy(headRate: .nan).headRate, 0)
        XCTAssertEqual(SamplingPolicy(headRate: -1).headRate, 0)
        XCTAssertEqual(SamplingPolicy(headRate: 9).headRate, 1)
    }

    func testHeadRateKeepsTheConfiguredFractionAndRecordsItsProbability() {
        let policy = SamplingPolicy(headRate: 0.1)
        var kept = 0
        let n = 20_000
        for i in 0..<n {
            if case let .keep(reason, probability) = policy.decide(makeRecord(id: "trace-\(i)")) {
                XCTAssertEqual(reason, .head)
                XCTAssertEqual(probability, 0.1)
                kept += 1
            }
        }
        XCTAssertEqual(Double(kept) / Double(n), 0.1, accuracy: 0.01)
    }

    func testSaltChangesWhichTracesAreKeptButNotHowMany() {
        let a = SamplingPolicy(headRate: 0.5, salt: "product-a")
        let b = SamplingPolicy(headRate: 0.5, salt: "product-b")
        let records = (0..<2_000).map { makeRecord(id: "trace-\($0)") }
        let keptA = Set(records.filter { a.decide($0) != .drop }.map(\.id))
        let keptB = Set(records.filter { b.decide($0) != .drop }.map(\.id))
        XCTAssertNotEqual(keptA, keptB)
        XCTAssertEqual(Double(keptA.count), Double(keptB.count), accuracy: 150)
    }
}

final class RetryPolicyTests: XCTestCase {
    func testFullJitterScalesTheExponentialCeiling() {
        let policy = RetryPolicy(baseDelayMilliseconds: 100, maxDelayMilliseconds: 1_000)
        XCTAssertEqual(policy.delayMilliseconds(beforeRetry: 1, jitter: 1), 100)
        XCTAssertEqual(policy.delayMilliseconds(beforeRetry: 2, jitter: 1), 200)
        XCTAssertEqual(policy.delayMilliseconds(beforeRetry: 3, jitter: 0.5), 200)
        XCTAssertEqual(policy.delayMilliseconds(beforeRetry: 5, jitter: 1), 1_000) // 1_600 capped
        XCTAssertEqual(policy.delayMilliseconds(beforeRetry: 2, jitter: 0), 0)
    }

    func testExtremeInputsNeitherTrapNorExceedTheCeiling() {
        let policy = RetryPolicy(baseDelayMilliseconds: .max, maxDelayMilliseconds: .max)
        XCTAssertEqual(policy.baseDelayMilliseconds, RetryPolicy.delayCeilingMilliseconds)
        for retry in [Int.min, -1, 0, 1, 31, 64, Int.max] {
            for jitter in [Double.nan, -.infinity, -1, 0, 0.999, 1, 2, .infinity] {
                let delay = policy.delayMilliseconds(beforeRetry: retry, jitter: jitter)
                XCTAssertGreaterThanOrEqual(delay, 0)
                XCTAssertLessThanOrEqual(delay, RetryPolicy.delayCeilingMilliseconds)
            }
        }
    }

    func testAttemptCountsAreAtLeastOne() {
        let policy = RetryPolicy(maxAttemptsPerFlush: 0, maxDeliveryAttempts: -5)
        XCTAssertEqual(policy.maxAttemptsPerFlush, 1)
        XCTAssertEqual(policy.maxDeliveryAttempts, 1)
    }
}
