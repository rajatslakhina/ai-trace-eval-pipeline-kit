import Foundation

/// How one AI interaction ended.
public enum TraceOutcome: String, Codable, Sendable, CaseIterable {
    case success
    case failure
    case cancelled
}

/// What the user did with the answer. Most interactions are never rated.
public enum TraceFeedback: String, Codable, Sendable, CaseIterable {
    case unrated
    case positive
    case negative
    /// The user kept the answer but rewrote part of it.
    case edited
}

/// The user's words and the model's words. Only ever leaves the device under
/// `ConsentState.contentSharing`, and then only after `PIIScrubber`.
public struct TraceContent: Codable, Sendable, Equatable {
    public var prompt: String
    public var response: String

    public init(prompt: String, response: String) {
        self.prompt = prompt
        self.response = response
    }
}

/// One AI interaction as a feature module records it, on device, before any
/// sampling or redaction. Feature code only ever builds this type; it never
/// builds the wire type (`UploadTrace`) directly.
public struct TraceRecord: Sendable, Equatable {
    /// Idempotency key. The same id is sent on every retry, and the ingest side
    /// deduplicates on it, so at-least-once delivery yields one stored trace.
    public let id: String
    public var feature: String
    public var modelID: String
    public var promptVersion: String
    public var outcome: TraceOutcome
    public var errorCode: String?
    public var ttftMilliseconds: Int
    public var totalMilliseconds: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var toolCallCount: Int
    public var feedback: TraceFeedback
    public var recordedAt: Date
    public var content: TraceContent?

    /// Negative durations and counts are clamped to zero rather than rejected
    /// (here, and again when `RedactionPolicy` builds the wire type, so a value
    /// assigned after init is clamped too): a clock-skew bug in a feature
    /// should not cost us the whole trace.
    public init(
        id: String = UUID().uuidString,
        feature: String,
        modelID: String,
        promptVersion: String,
        outcome: TraceOutcome,
        errorCode: String? = nil,
        ttftMilliseconds: Int,
        totalMilliseconds: Int,
        inputTokens: Int,
        outputTokens: Int,
        toolCallCount: Int = 0,
        feedback: TraceFeedback = .unrated,
        recordedAt: Date = Date(),
        content: TraceContent? = nil
    ) {
        self.id = id
        self.feature = feature
        self.modelID = modelID
        self.promptVersion = promptVersion
        self.outcome = outcome
        self.errorCode = errorCode
        self.ttftMilliseconds = max(0, ttftMilliseconds)
        self.totalMilliseconds = max(0, totalMilliseconds)
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.toolCallCount = max(0, toolCallCount)
        self.feedback = feedback
        self.recordedAt = recordedAt
        self.content = content
    }
}

/// Why a trace was kept. Also tells the ingest side how to weight it.
public enum SamplingReason: String, Codable, Sendable, CaseIterable {
    /// Kept by the uniform head sample; stands in for `1 / headRate` traces.
    case head
    case failure
    case negativeFeedback
    case edited
    case slow

    /// Tail reasons are deterministic functions of the trace, so their
    /// inclusion probability is exactly 1.
    public var isTail: Bool { self != .head }
}

/// The wire schema: the only shape that ever leaves the device.
///
/// Every string field except `content` has been through `Identifier.sanitize`
/// (and `feature` / `errorCode` through the stricter `Identifier.sanitizeLabel`),
/// so a feature cannot put prose, an email address or a long number into them.
/// A single word (a first name, say) still passes the whitelist: set these
/// fields from code constants, never from user input. `content` is `nil`
/// unless the user granted content sharing.
public struct UploadTrace: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: String
    public var feature: String
    public var modelID: String
    public var promptVersion: String
    public var outcome: TraceOutcome
    public var errorCode: String?
    public var ttftMilliseconds: Int
    public var totalMilliseconds: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var toolCallCount: Int
    public var feedback: TraceFeedback
    public var recordedAt: Date
    public var samplingReason: SamplingReason
    /// Probability that a trace like this one was kept, in `(0, 1]`. The
    /// estimator weights each trace by its inverse.
    public var inclusionProbability: Double
    public var content: TraceContent?

    public init(
        schemaVersion: Int = UploadTrace.currentSchemaVersion,
        id: String,
        feature: String,
        modelID: String,
        promptVersion: String,
        outcome: TraceOutcome,
        errorCode: String?,
        ttftMilliseconds: Int,
        totalMilliseconds: Int,
        inputTokens: Int,
        outputTokens: Int,
        toolCallCount: Int,
        feedback: TraceFeedback,
        recordedAt: Date,
        samplingReason: SamplingReason,
        inclusionProbability: Double,
        content: TraceContent?
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.feature = feature
        self.modelID = modelID
        self.promptVersion = promptVersion
        self.outcome = outcome
        self.errorCode = errorCode
        self.ttftMilliseconds = ttftMilliseconds
        self.totalMilliseconds = totalMilliseconds
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.toolCallCount = toolCallCount
        self.feedback = feedback
        self.recordedAt = recordedAt
        self.samplingReason = samplingReason
        self.inclusionProbability = inclusionProbability
        self.content = content
    }

    /// `1 / inclusionProbability`, or `nil` when the probability is not a
    /// usable value in `(0, 1]` (such a trace is excluded from estimates
    /// rather than allowed to dominate them with an infinite weight).
    public var estimatorWeight: Double? {
        guard inclusionProbability.isFinite, inclusionProbability > 0, inclusionProbability <= 1 else {
            return nil
        }
        return 1 / inclusionProbability
    }
}

/// Identifier hygiene for every non-content string on the wire.
public enum Identifier {
    public static let maxLength = 64
    public static let invalid = "invalid-identifier"

    /// Returns `value` if it is 1...64 ASCII characters from
    /// `[A-Za-z0-9._:-]`, otherwise `Identifier.invalid`. This is a whitelist,
    /// not a scrubber: anything with spaces, `@` or other punctuation is
    /// replaced wholesale. It cannot tell a code constant from a single word
    /// or a digit string, so model ids with dates (`claude-x-20250929`) and
    /// UUIDs pass; see `sanitizeLabel` for the fields that never need digits.
    public static func sanitize(_ value: String) -> String {
        let scalars = value.unicodeScalars
        guard !scalars.isEmpty, scalars.count <= maxLength else { return invalid }
        for scalar in scalars {
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", ":", "-":
                continue
            default:
                return invalid
            }
        }
        return value
    }

    /// `sanitize`, plus a refusal of anything that looks like a phone, card,
    /// account or date number (the scrubber's long-digit-run pattern). Used for
    /// `feature` and `errorCode`, which are labels chosen in code and have no
    /// reason to carry eight or more digits, so `07700-900123` or
    /// `4111-1111-1111-1111` in an error code is replaced too.
    public static func sanitizeLabel(_ value: String) -> String {
        let candidate = sanitize(value)
        guard candidate != invalid else { return invalid }
        guard let number = PIIScrubber.compiled?.number else { return invalid } // fail closed
        let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
        return number.firstMatch(in: candidate, options: [], range: range) == nil ? candidate : invalid
    }
}
