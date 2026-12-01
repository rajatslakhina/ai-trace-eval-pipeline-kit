# AITrace

**Telemetry for an iOS app's AI features that tells you when a model or prompt change made answers worse. Users' words stay on the phone unless they opt in, and the numbers are corrected for how the data was sampled.**

[![CI](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6.0%2B-orange)
![Platforms](https://img.shields.io/badge/platforms-iOS%2017%20%7C%20macOS%2014-blue)
![License: MIT](https://img.shields.io/badge/license-MIT-green)

**Demo app:** [ai-trace-eval-pipeline-kit-demo-app](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit-demo-app) is an iOS app that runs the model-swap replay, the tight-buffer failure mode and the privacy boundary on a Simulator, with screenshots.

---

## The bug this package exists to prevent

Every sensible AI telemetry setup keeps **all** the interesting traces (failures, thumbs-down, edits) and only a **sample** of the boring ones. That is the right call for debugging. It is the wrong data for a dashboard, because thumbs-downs are now hugely over-represented.

Here is the bundled replay: 20,000 interactions per model, 10% head sampling, an ingest endpoint that is down 10% of the time and loses 10% of its acknowledgements after storing a batch. The numbers are the actual output of `ModelSwapReplay.run(ModelSwapScenario())`:

| Thumbs-down rate | `claude-opus-4-5` (baseline) | `claude-opus-5-5` (candidate) |
|---|---|---|
| **True rate** in the generated population | 4.18% | 6.86% |
| Read straight off the kept traces | 28.1% | 40.1% |
| **AITrace weighted estimate**, 95% interval | **4.07%** (3.77–4.40%) | **6.87%** (6.44–7.33%) |

Read naively, the dashboard says more than a quarter of your baseline's answers get a thumbs-down. The weighted estimate covers the true rate for both models, and the release gate flags the candidate as a regression because the two intervals do not overlap.

The failure rate was configured to rise too, from 1.0% to 1.2% (0.995% → 1.09% in this run's population). At this volume the gate cannot separate a 0.1-point change from noise. It reports *no significant change* instead of guessing, and in a separate replay with no real change, a test requires both verdicts to be exactly *no significant change* (no false alarm in either direction in that run).

Behind those numbers, 40,000 interactions became 6,389 kept traces. They were sent in 491 batches through 44 outages and 47 lost acknowledgements, and every kept trace was stored exactly once. When an acknowledgement was lost, the pipeline re-sent the batch and the ledger answered "duplicate" instead of storing it twice; 643 traces were settled that way. Nothing was lost after sampling (`PipelineStats.lostAfterSampling == 0`), which is the condition for trusting the estimate. See [the limits](#honest-limits) for what happens when it isn't zero.

## Why this matters

When the model under your feature changes, quality can move before anyone files a bug. A version bump, a provider-side serving problem or a prompt edit can each cause it. Anthropic publishes [deprecation and retirement dates](https://platform.claude.com/docs/en/about-claude/model-deprecations) for older models, so every Claude-backed app will swap models on a deadline, planned or not. Before that day, an engineering lead needs three things from telemetry:

1. **A number you can act on.** Per model and prompt version, with honest error bars, corrected for how the data was sampled.
2. **A privacy boundary built into the types**: no prompt or response text on the wire without consent, rather than relying on every feature team remembering to scrub.
3. **Delivery that survives real networks.** Phones go offline and backends brown out. Retries must not double-count.

AITrace is the on-device half of that system, plus a reference ingest contract and the estimator, in one Swift 6 package with no dependencies.

## Architecture

```mermaid
flowchart LR
    F["Feature module<br/>(builds TraceRecord)"] -->|record| P
    subgraph P["TracePipeline (actor)"]
        direction LR
        S["SamplingPolicy<br/>head + tail"] --> R["RedactionPolicy<br/>consent + PIIScrubber"] --> B["TraceBuffer<br/>bounded, priority eviction"]
    end
    B -->|"flush: lease batch, retry with full jitter"| K["TraceSink port"]
    K --> L["InMemoryIngestLedger<br/>(reference contract: idempotent,<br/>schema-checked, bounded)"]
    K -.-> H["Your HTTP adapter → durable log<br/>(e.g. a Kafka topic keyed by trace id)"]
    L --> Q["QualityReport<br/>weighted rates + Wilson intervals"] --> V["RegressionVerdict<br/>per cohort (model × prompt)"]
```

| Type | Role |
|---|---|
| `TraceRecord` | What feature code builds after each interaction: model, prompt version, outcome, latencies, tokens, tool calls, feedback, and optional text. |
| `SamplingPolicy` | Tail rules keep every failure, thumbs-down, edit and (optionally) slow trace with probability 1. A stable hash keeps a uniform `headRate` of the rest. Each kept trace records its inclusion probability. |
| `RedactionPolicy` / `PIIScrubber` | Build the wire type. Text leaves only under `ConsentState.contentSharing`, and only after scrubbing. Every other string is whitelisted as an identifier. |
| `TraceBuffer` | Bounded by count *and* bytes. Evicts head-sampled traces before tail traces, never evicts in-flight traces, and admits all-or-nothing. |
| `TracePipeline` | The actor that ties it together: `record` (sampling, redaction and admission, no network wait), `flush` (batched, retried), `updateConsent`, and snapshot/restore. |
| `TraceSink` | The port. `InMemoryIngestLedger` is the reference implementation; production code wires an HTTP adapter. |
| `QualityReport` / `QualityEstimator` | Weighted rates with variance-based Wilson intervals, and regression verdicts. |
| `ModelSwapReplay` | The deterministic end-to-end harness behind the table above. |
| `FileSnapshotStore` | Persists the pending buffer across launches, with an atomic write and file protection on iOS. |

## Design decisions, trade-offs and rejected alternatives

**Sampling is decided once the interaction has finished, so the tail rules can see the outcome.** Head-only sampling decides at request time and throws away most of the failures you need to debug. The cost is a kept set that is biased on purpose. AITrace pays that cost explicitly: every `UploadTrace` carries `inclusionProbability`, and `QualityEstimator` weights by its inverse. That is a Hájek estimator, the ratio form of Horvitz–Thompson. *Rejected:* uploading unsampled aggregate counters alongside the samples. That works, but it doubles the schema, and the counters cannot be sliced by fields you did not think to count up front.

**Interval width comes from the estimator's actual variance, not from a rule of thumb.** The variance has two parts. One is the binomial term (which interactions happened). The other is the sampling term `Σ w(w−1)(y−r)²/N̂²` (which of them were kept). A trace kept with probability 1 adds nothing to the sampling term, which is why tail sampling costs so little precision. The interval is Wilson at the equivalent sample size `r(1−r)/Var`. *Rejected:* Wilson at Kish's effective sample size `(Σw)²/Σw²`, the first draft. Kish assumes the weights are unrelated to the outcome, but here every thumbs-down has weight 1. Across 300 simulated samples the Kish intervals covered the true rate 100% of the time and were 2.6× wider than necessary. The variance-based intervals covered it 95.0% of the time. Tests require these intervals to cover 92–98% of the time, and require Kish to over-cover (above 99%) with intervals more than 1.8× wider.

**The sampling hash is FNV-1a plus a MurmurHash3 finalizer, not `Hasher`.** `Hasher` is seeded per process, so a retry or a server-side recomputation would reach a different keep/drop decision. Plain FNV-1a was tried first and *failed this package's own uniformity test*: thresholding its high bits kept about 14% of sequential ids at a 10% rate. The finalizer fixed it, and a test now checks that raw FNV fails the same uniformity test.

**Privacy is structural first, regex second.** Without content consent, no prompt or response text is on the wire: `content` is `nil`. The identifier fields cannot hold spaces or `@` either. `feature`, `modelID`, `promptVersion` and `errorCode` must each be 1–64 characters from `[A-Za-z0-9._:-]`, or they are replaced with `invalid-identifier`. That stops a prompt or an email address from riding out in an error code. `feature` and `errorCode` also refuse runs of eight or more digits, so a phone or card number stuffed into an error code is replaced. `modelID`, `promptVersion` and the trace id accept any digits (version dates, UUIDs), and any space-free string passes the whitelist (see the limits). Traces restored from a snapshot go back through the same checks, plus a consistency check on their sampling probability. With consent, the scrubber removes emails and long digit runs from a bounded window (first dropping any token cut by the window's edge, so nothing is scrubbed half-seen), then truncates at a word boundary. If its patterns ever failed to compile, the text is dropped (it fails closed). *Rejected:* on-device NER for names and addresses. It is heavy and probabilistic, and it would let this README claim more than the code can guarantee.

**Delivery is at least once, made effectively once by idempotent ingest.** A trace's id is its idempotency key. A trace leaves the buffer only when a receipt names it as accepted, duplicate or rejected. Ids the receipt does not mention wait for the next flush rather than being re-sent in a hot loop. *Rejected:* exactly-once via two-phase acknowledgement. A phone cannot hold a transaction open across a network partition, and deduplicating on the server is cheap.

**Backoff is exponential with full jitter, and every delay is capped.** A fleet of phones that lost the same backend at the same moment should not retry in lockstep. Delays are computed in integer milliseconds under a one-hour ceiling, so no input (including `Int.min` retries or a NaN jitter) can trap. A test feeds those inputs and checks.

**Regressions are called only when the 95% intervals do not overlap.** That is stricter than a two-proportion test at the same level: it misses some small real shifts, as with the failure rate above. For a release gate that is the right side to err on, because a false "regressed" blocks a rollout and teaches people to ignore the dashboard.

**Eviction prefers to lose head samples.** Under pressure, the oldest head-sampled trace goes first. A head-sampled newcomer never evicts a tail trace, and a tail newcomer may evict the oldest tail trace only once no head traces are left. In-flight traces are never evicted, so a late acknowledgement can never refer to a trace already counted as evicted.

## What the code guarantees (and the tests check)

* **Nothing disappears silently.** `PipelineStats` obeys two conservation laws at every point between actor calls. Every recorded trace is sampled out, rejected or admitted. Every admitted trace is evicted, delivered, acknowledged as a duplicate, rejected by the server, dropped as undeliverable, or still buffered. Most pipeline tests assert both laws.
* **One flush at a time, and reentrancy-safe.** A second `flush()` returns `.alreadyFlushing` immediately, and `record` keeps working while a flush is suspended. Flush holds trace ids, never indices, across `await`, and rebuilds the payload before every attempt. So revoking consent mid-retry takes effect on the next attempt: a test holds a send open, revokes consent, and checks that the retry payload has no text.
* **No trapping arithmetic through the public API.** Counters and byte totals saturate. Ceilings derive from `Int.max`. The one `Double → Int` conversion is bounded by construction (at most one hour in milliseconds). Probabilities are clamped, with NaN treated as 0. Scenario fields are clamped on assignment.
* **Bounded everywhere.** The buffer is capped by count and bytes, and a resize callback cannot grow it. The ledger's dedup window and storage are capped. Delivery attempts per trace are capped, and so is the replay's drain loop.

## Honest limits

* **Estimates are only as good as the delivery.** Every kept trace that never reaches storage changes the real inclusion probability of those that did. That covers evictions, admission refusals, undeliverable drops, server rejections, restore refusals and ingest-side storage evictions. Losing head samples pushes rates up; losing tail traces pushes them down. Trust a number only while `PipelineStats.lostAfterSampling` and the ledger's `storageEvictions` are zero. A test squeezes the buffer to 150 traces and shows the estimate drifting far above the truth while those counters say why. The demo app has a switch for a similar scenario (a 150-trace buffer and a flush every 2,000 interactions per model, with its outage slider still active).
* **Revoking consent cannot recall stored text.** `updateConsent(.metadataOnly)` stops future sends and strips text from the in-memory buffer. A batch already on the wire at that moment still carries its text, and if the server commits it, it stays. A snapshot already saved to disk keeps its text until the app saves again, so revoke with `revokeContentSharing(persistingTo:)`, which strips and re-saves in one step. Text the server already committed stays there until the backend deletes it by trace id. That includes a batch whose acknowledgement was lost: the server kept the first copy, and the stripped resend is answered "duplicate".
* **The server is out of scope.** `InMemoryIngestLedger` pins down the contract (idempotent on id within a window, schema-checked, bounded) so the client can be tested against it. It is not a production ingest service, and no Kafka code ships here.
* **Dedup is windowed.** A resend older than the last `dedupWindow` ids would be stored again. Size the window to outlast `RetryPolicy.maxDeliveryAttempts` flushes.
* **Verdicts are observational.** If the two cohorts saw different traffic (feature mix, user segment, time window), that difference is read as a model effect. Use a randomized split, or compare within a feature, for a causal answer.
* **The statistics are approximations.** The variance is a first-order (linearized) approximation. It assumes interactions are independent, and it does not adjust for checking a dashboard many times (sequential peeking).
* **Late feedback is lost for dropped traces.** Sampling happens at `record` time. A thumbs-down that arrives after a trace was head-sampled out cannot bring it back, so record when the interaction settles (for example, when the answer view closes).
* **The scrubber is best-effort.** It catches ASCII email addresses and runs of eight or more digits joined by spaces, tabs, no-break spaces, `-`, `–`, `(`, `)` or `.` (optionally led by `+`), and it over-redacts dates. Known misses:
  * names and street addresses;
  * an address with a non-ASCII character next to the `@` or in its domain (`josé@example.com`, `ann@exämple.com`) passes whole, and one whose non-ASCII part is further from the `@` keeps that part (`josé.garcia@…` keeps `josé`);
  * numbers split by any other character, such as `/`, `_`, `,` or line breaks. That is why text needs explicit consent in the first place.
* **Identifier fields stop spaces and `@`, not every personal datum.** Any space-free string of up to 64 characters passes the whitelist, including joined words such as `sam-rivera-london`. Model ids, prompt versions and trace ids may legitimately carry digits (version dates, UUIDs), so only `feature` and `errorCode` refuse long numbers. Set all of these from code constants, never from user input.
* **The sampling hash is not cryptographic.** A client that chooses its own ids could pick ids that are always head-sampled. Ids are meant to be `UUID()`s minted on device.
* **Snapshots are not a write-ahead log.** Traces recorded after the last `FileSnapshotStore.save` and before a crash are lost.

## Usage

```swift
import AITrace

// Your adapter conforms to TraceSink: POST the batch, map 2xx bodies to an
// IngestReceipt, 408/429/5xx/offline to .transient, other 4xx to .permanent.
let sink = InMemoryIngestLedger() // stand-in for the sketch

let pipeline = TracePipeline(
    sink: sink,
    sampling: SamplingPolicy(headRate: 0.10, slowTotalMilliseconds: 8_000),
    limits: BufferLimits(maxCount: 500, maxBytes: 1_000_000),
    consent: .metadataOnly
)

// After each interaction settles:
await pipeline.record(TraceRecord(
    feature: "summarize", modelID: "claude-opus-5-5", promptVersion: "summarize-v7",
    outcome: .success, ttftMilliseconds: 420, totalMilliseconds: 2_900,
    inputTokens: 1_250, outputTokens: 310, feedback: .negative
))

// If the user turns content sharing off (also rewrites any saved snapshot):
// try await pipeline.revokeContentSharing(persistingTo: FileSnapshotStore(url: snapshotURL))

// On a timer, on background, or when the batch fills:
switch await pipeline.flush() {
case .drained, .alreadyFlushing: break
case .gaveUp, .cancelled: break // still buffered; the next flush retries
}

// Server side (or in a test), the quality question:
for cohort in QualityReport.cohorts(from: await sink.traces) {
    print(cohort.key, cohort.negativeFeedback?.rate ?? .nan)
}
```

Add the package:

```swift
.package(url: "https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit.git", from: "1.0.7")
```

## Tests

89 XCTest cases in `Tests/AITraceTests`. The ones worth reading are those that would **fail against a plausible broken implementation**:

* `testIntervalsAreCalibratedNearTheirNominal95Percent` and `testCalibrationCheckRejectsKishIntervals`: 300 simulated head + tail samples. The real intervals must cover the true rate 92–98% of the time. The rejected Kish design must over-cover and be much wider.
* `testEffectiveSampleSizeFollowsTheTwoPartVariance`: unequal weights pin the variance formula. A raw count or Kish's formula fails it.
* `testFNV1aMatchesPublishedVectors` and `testSamplingHashMatchesAPinnedCrossLanguageValue`: values computed outside Swift, which a per-process-seeded hash cannot reproduce.
* `testUniformityCheckCatchesRawFNVWithoutTheFinalizer`: the uniformity check, pointed at the hash that actually failed it.
* `testUnweightedEstimateOfTheSameSampleMissesTheTrueRate`: the coverage check, pointed at the naive estimator, must fail.
* `testPrivacyCheckerCatchesAPolicyThatIgnoresConsentOrSkipsSanitising` and `testRestoreRevalidatesSnapshotTraces`: the privacy checks, pointed at a leaky policy and at a tampered snapshot.
* `testEvictionInvariantCatchesPlainFIFO`: the eviction checker, pointed at a ring buffer, must find a tail trace evicted while a head trace was evictable.
* `testNumberStraddlingTheTruncationPointIsNotPartiallyLeaked`, `testOverlongAddressStraddlingTheCutLeavesNoFragment` and the two `…CrossingTheScanWindow…` tests: the obvious truncate-then-scrub order leaks the first digits of a card number (the test proves the contrast case leaks). A number or address cut at the edge of the scan window leaked too, until 1.0.5 started dropping partial tokens at that edge before scrubbing. These tests pin both paths.
* `testConsentRevokedMidRetryStripsTextFromTheNextAttempt` and `testSecondFlushWhileOneIsSuspendedReturnsImmediatelyAndRecordingContinues`: real interleavings, with a send held open inside the actor.
* `testBufferPressureIsCountedAndBiasesTheEstimateUpward`: the failure mode the limits section warns about, made visible.
* `testExtremeInputsNeitherTrapNorExceedTheCeiling`: it found a real `Int.min - 1` trap in the first draft of the backoff code.

## Verification

* Locally on Xcode 27.2 / Swift 6.4.2 (macOS): `rm -rf .build && swift build -Xswiftc -warnings-as-errors` builds clean with zero warnings, and `swift test -Xswiftc -warnings-as-errors` runs 89 tests with 0 failures.
* CI ([Actions](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit/actions/workflows/ci.yml)) runs the same two commands on GitHub's `macos-15` runner with its default Xcode (the job prints the version), plus an `xcodebuild` of the library for the generic iOS Simulator destination, all with warnings as errors.
* The [demo app](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit-demo-app) resolves this package from GitHub and was run on an iOS Simulator. Its README has the details and screenshots.

## License

MIT
