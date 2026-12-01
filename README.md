# AITrace

**Telemetry for an iOS app's AI features that tells you when a model or prompt change made answers worse, without sending users' words off the phone and without lying to you about the numbers.**

[![CI](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6.0%2B-orange)
![Platforms](https://img.shields.io/badge/platforms-iOS%2017%20%7C%20macOS%2014-blue)
![License: MIT](https://img.shields.io/badge/license-MIT-green)

Demo app: (added after the companion repo is pushed — see below)

---

## The bug this package exists to prevent

Every sensible AI telemetry setup keeps **all** the interesting traces (failures, thumbs-down, edits) and only a **sample** of the boring ones. That is the right call for debugging. It is the wrong data for a dashboard, because thumbs-downs are now hugely over-represented.

Here is the bundled replay: 20,000 interactions per model, 10% head sampling, a 10% chance that the ingest endpoint is down and a 10% chance that it stores a batch but the acknowledgement is lost. The numbers below are the actual output of `ModelSwapReplay.run(ModelSwapScenario())`:

| Thumbs-down rate | `claude-opus-4-5` (baseline) | `claude-opus-5-5` (candidate) |
|---|---|---|
| **True rate** (whole population) | 4.18% | 6.86% |
| Read straight off the kept traces | 28.1% | 40.1% |
| **AITrace weighted estimate**, 95% interval | **4.07%** (3.32–4.99%) | **6.87%** (5.88–8.02%) |

Read naively, the dashboard says one user in four hates your baseline. The weighted estimate gets the true rate inside its interval for both models. It also flags the candidate as a regression, because the two intervals do not overlap. The failure rate (1.0% vs 1.2%) is reported as *no significant change*, so the gate does not cry wolf either.

Under all that, 40,000 interactions became 6,389 kept traces, sent in 491 batches through 44 outages and 47 lost acknowledgements. Every kept trace was stored exactly once: when an acknowledgement was lost the pipeline re-sent the batch, and the ledger answered "duplicate" instead of storing it twice (643 traces were settled that way).

## Why this matters

When the model under your feature changes, quality can move before anyone files a bug: a version bump, a provider-side serving problem, or a prompt edit can each do it. Anthropic publishes [deprecation and retirement dates](https://platform.claude.com/docs/en/about-claude/model-deprecations) for older models, so every Claude-backed app will swap models on a deadline whether or not it planned to. An engineering lead needs three things from telemetry before that day:

1. **A number you can act on.** Per model and prompt version, with error bars, and corrected for how the data was sampled.
2. **A privacy boundary that holds by construction**, not one that depends on every feature team remembering to scrub.
3. **Delivery that survives real networks.** Phones go offline and backends brown out. Retries must not double-count.

AITrace is the on-device half of that system, plus a reference ingest contract and the estimator, as one Swift 6 package with no dependencies.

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
| `TraceRecord` | What feature code builds after each interaction: model, prompt version, outcome, latencies, tokens, tool calls, feedback, optional text. |
| `SamplingPolicy` | Tail rules keep every failure, thumbs-down, edit and (optionally) slow trace with probability 1. A stable hash keeps a uniform `headRate` of the rest. Records each kept trace's inclusion probability. |
| `RedactionPolicy` / `PIIScrubber` | Builds the wire type. Text leaves only under `ConsentState.contentSharing`, scrubbed. Every other string is whitelisted as an identifier. |
| `TraceBuffer` | Bounded by count *and* bytes. Evicts head-sampled traces before tail traces, and never evicts in-flight traces. Admission is all-or-nothing. |
| `TracePipeline` | The actor that ties it together: `record` (never suspends), `flush` (batched, retried), `updateConsent`, snapshot/restore. |
| `TraceSink` | The port. `InMemoryIngestLedger` is the reference implementation. Production code wires an HTTP adapter. |
| `QualityReport` / `QualityEstimator` | Inverse-probability-weighted rates, Wilson intervals at the Kish effective sample size, and regression verdicts. |
| `ModelSwapReplay` | The end-to-end harness behind the table above. Deterministic for a seed. |
| `FileSnapshotStore` | Persists the pending buffer across launches (atomic write, file protection on iOS). |

## Design decisions, trade-offs and rejected alternatives

**Sampling is decided once the interaction is finished, so the tail rules can see the outcome.** Head-only sampling decides at request time and would throw away most of the failures you need to debug. The cost is that the kept set is biased on purpose. AITrace pays that cost explicitly: every `UploadTrace` carries `inclusionProbability`, and `QualityEstimator` weights by its inverse, a Horvitz–Thompson-style ratio estimator. *Rejected:* uploading unsampled aggregate counters alongside the samples. It works, but it doubles the schema, and the counters cannot be sliced by fields you did not think to count up front.

**The sampling hash is FNV-1a plus a MurmurHash3 finalizer, not `Hasher`.** `Hasher` is seeded per process, so a retry or a server-side recomputation would reach a different keep/drop decision. Plain FNV-1a was tried first and *failed this package's own uniformity test*: thresholding its high bits kept about 14% of sequential ids at a 10% rate. The finalizer fixed it, and a test now pins that raw FNV fails the same check.

**Privacy is structural first, regex second.** Without content consent, the wire type has no field that can carry free text: `content` is `nil`, and `feature`, `modelID`, `promptVersion` and `errorCode` must be 1–64 characters from `[A-Za-z0-9._:-]` or they are replaced with `invalid-identifier`. A feature cannot leak a prompt by putting it in an error code. With consent, the scrubber removes emails and long digit runs, then truncates. If its patterns ever failed to compile, the text is dropped (it fails closed). *Rejected:* on-device NER for names and addresses. It is heavy, it is probabilistic, and it would make the README claim more than the code can guarantee.

**Delivery is at least once, made effectively once by idempotent ingest.** Each trace's id is its idempotency key. A trace leaves the buffer only when a receipt names it, as accepted, duplicate or rejected. Ids the receipt does not mention wait for the next flush rather than being re-sent in a hot loop. *Rejected:* exactly-once via two-phase acknowledgement. A phone cannot hold a transaction open across a network partition, and the server can dedupe cheaply.

**Backoff is exponential with full jitter, and every delay is capped.** A fleet of phones that lost the same backend at the same moment should not retry in lockstep. Delays are computed in integer milliseconds under a one-hour ceiling, so no input (including `Int.min` retries or a NaN jitter) can trap. A test feeds those inputs and checks that none do.

**Regressions are called only when 95% Wilson intervals do not overlap.** That is stricter than a two-proportion z-test at the same level: it will miss some small real shifts. For a release gate that is the right side to err on, because a false "regressed" blocks a rollout and teaches people to ignore the dashboard. Intervals use the Kish effective sample size, so a cohort made mostly of heavily weighted head samples gets wider intervals than its raw count suggests.

**Eviction prefers to lose head samples.** Under pressure, the oldest head-sampled trace goes first. A head-sampled newcomer never evicts a tail trace, and a tail newcomer may evict the oldest tail trace once no head traces are left. In-flight traces are never evicted, so a late acknowledgement can never refer to a trace already counted as evicted.

## What the code guarantees (and the tests check)

* **Nothing disappears silently.** `PipelineStats` satisfies two conservation laws at every point between actor calls. Every recorded trace is sampled out, rejected, or admitted. Every admitted trace is evicted, delivered, acknowledged as a duplicate, rejected by the server, dropped as undeliverable, or still buffered. Most pipeline tests assert both laws.
* **One flush at a time, and reentrancy-safe.** A second `flush()` returns `.alreadyFlushing` immediately, and `record` keeps working while a flush is suspended. Flush holds trace ids, never indices, across `await`. It rebuilds the payload before every attempt, so **revoking consent mid-retry strips text from the very next attempt.** A test holds a send open, revokes consent, and checks the retry payload.
* **No trapping arithmetic.** Counters saturate, ceilings derive from `Int.max`, every `Double → Int` conversion is range-checked, and probabilities are clamped, with NaN treated as 0.
* **Bounded everywhere.** The buffer is capped by count and bytes, the ledger's dedup window and storage are capped, delivery attempts per trace are capped, and the replay's drain loop is capped.

## Honest limits

* **The server is out of scope.** `InMemoryIngestLedger` pins down the contract (idempotent on id within a window, schema-checked, bounded) so the client can be tested against it. It is not a production ingest service, and no Kafka code ships here.
* **Dedup is windowed.** A resend older than the last `dedupWindow` ids would be stored again. Size the window to outlast `RetryPolicy.maxDeliveryAttempts` flushes.
* **Eviction biases estimates.** If the buffer evicts head samples under pressure, their inclusion probability is no longer really `headRate`. Evictions are counted in `PipelineStats.evicted`, so watch that number. A zero count means the estimate is unaffected.
* **Late feedback is lost for dropped traces.** Sampling happens at `record` time. A thumbs-down that arrives after a trace was head-sampled out cannot bring it back, so record when the interaction settles (for example, when the answer view closes).
* **The scrubber is best-effort.** It catches emails and runs of eight or more digit/separator characters, and over-redacts dates. It does not detect names, street addresses, or anything a regex cannot see. That is why text needs explicit consent in the first place.
* **The statistics are approximations.** Wilson-at-Kish-n is a good approximation for a weighted ratio estimator, not an exact interval, and it assumes traces are independent. It does not adjust for checking a dashboard many times (sequential peeking).
* **The sampling hash is not cryptographic.** A client that chooses its own ids could pick ids that are always head-sampled. Ids are meant to be `UUID()`s minted on device.
* **Snapshots are not a WAL.** Traces recorded after the last `FileSnapshotStore.save` and before a crash are lost.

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

// On a timer, on background, or when the batch fills:
let result = await pipeline.flush()

// Server side (or in a test), the quality question:
let cohorts = QualityReport.cohorts(from: await sink.traces)
```

Add the package:

```swift
.package(url: "https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit.git", from: "1.0.0")
```

## Tests

68 XCTest cases in `Tests/AITraceTests`. The ones worth reading, because each would **fail against a plausible broken implementation**:

* `testFNV1aMatchesPublishedVectors` and `testSamplingHashMatchesAPinnedCrossLanguageValue`: a `Hasher`-based sampler cannot pass them. Calling it twice in one process would never catch that bug.
* `testUniformityCheckCatchesRawFNVWithoutTheFinalizer`: the uniformity check, pointed at the hash that actually failed it.
* `testUnweightedEstimateOfTheSameSampleMissesTheTrueRate`: the coverage check, pointed at the naive estimator, must fail.
* `testPrivacyCheckerCatchesAPolicyThatIgnoresConsentOrSkipsSanitising`: the privacy checker, pointed at a leaky policy, must report all three leaks.
* `testEvictionInvariantCatchesPlainFIFO`: the eviction checker, pointed at a ring buffer, must find a tail trace evicted while a head trace was evictable.
* `testNumberStraddlingTheTruncationPointIsNotPartiallyLeaked`: the obvious truncate-then-scrub order leaks the first digits of a card number. The test proves the contrast case leaks.
* `testConsentRevokedMidRetryStripsTextFromTheNextAttempt` and `testSecondFlushWhileOneIsSuspendedReturnsImmediatelyAndRecordingContinues`: real interleavings, with a send held open inside the actor.
* `testExtremeInputsNeitherTrapNorExceedTheCeiling`: it found a real `Int.min - 1` trap in the first draft of the backoff code.

## Verification

* `rm -rf .build && swift build -Xswiftc -warnings-as-errors`: clean build with zero warnings, on Xcode 27.2 / Swift 6.4.2 (macOS).
* `swift test -Xswiftc -warnings-as-errors`: 68 tests, 0 failures.
* CI ([Actions](https://github.com/rajatslakhina/ai-trace-eval-pipeline-kit/actions/workflows/ci.yml)) runs both on `macos-15` with warnings as errors, plus an `xcodebuild` of the library for the generic iOS Simulator destination.

## License

MIT
