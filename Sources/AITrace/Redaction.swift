import Foundation

/// What the user agreed to share.
public enum ConsentState: String, Codable, Sendable, CaseIterable {
    /// Typed metadata only (model, latency, tokens, outcome, feedback). The default.
    case metadataOnly
    /// Metadata plus scrubbed prompt and response text.
    case contentSharing
}

/// Best-effort removal of obvious personal data from free text.
///
/// This is deliberately a *second* line of defence. The first is structural:
/// without `ConsentState.contentSharing` there is no free text on the wire at
/// all. When content *is* shared, the scrubber replaces email addresses and
/// long digit runs (phone, card, account and ID numbers) and truncates at a
/// word boundary. It does not find names, street addresses or anything a
/// regex cannot see, and the README says so.
public struct PIIScrubber: Sendable, Equatable {
    public static let emailPlaceholder = "[email]"
    public static let numberPlaceholder = "[number]"

    static let emailPattern = #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#
    /// Eight or more characters of digits and common separators that start and
    /// end on a digit. Over-redacts dates like 2026-12-01 on purpose.
    static let numberPattern = #"\+?\d[\d \-().]{6,}\d"#

    public let maxCharacters: Int

    public init(maxCharacters: Int = 2_000) {
        self.maxCharacters = max(0, maxCharacters)
    }

    /// Compiled once. `NSRegularExpression` is immutable and documented as
    /// safe to share across threads. `nil` only if a pattern failed to compile.
    static let compiled: (email: NSRegularExpression, number: NSRegularExpression)? = {
        guard
            let email = try? NSRegularExpression(pattern: emailPattern, options: [.caseInsensitive]),
            let number = try? NSRegularExpression(pattern: numberPattern)
        else { return nil }
        return (email, number)
    }()

    /// Returns scrubbed text, or `nil` if the patterns could not be compiled.
    /// `nil` means "drop the content": the scrubber fails closed.
    public func scrub(_ text: String) -> String? {
        guard let compiled = Self.compiled else { return nil }

        // Bound the regex work, but scrub a margin past the cut so a number or
        // address straddling it is replaced whole before the final truncation
        // (otherwise its first few digits would survive the cut unscrubbed).
        var output = String(text.prefix(maxCharacters.saturatingAdd(Self.boundaryMargin)))
        for (regex, placeholder) in [(compiled.email, Self.emailPlaceholder), (compiled.number, Self.numberPlaceholder)] {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output, options: [], range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: placeholder)
            )
        }
        guard output.count > maxCharacters else { return output }
        // The cut falls inside the text. If it falls inside a word, drop that
        // word's fragment too: an address or number longer than the margin
        // could otherwise leave its first characters behind unscrubbed.
        var clipped = String(output.prefix(maxCharacters))
        let next = output[output.index(output.startIndex, offsetBy: maxCharacters)]
        if !next.isWhitespace {
            while let last = clipped.last, !last.isWhitespace { clipped.removeLast() }
        }
        return clipped
    }

    static let boundaryMargin = 128
}

/// Turns an on-device `TraceRecord` into the wire `UploadTrace`.
public struct RedactionPolicy: Sendable, Equatable {
    public let scrubber: PIIScrubber

    public init(scrubber: PIIScrubber = PIIScrubber()) {
        self.scrubber = scrubber
    }

    public func makeUpload(
        _ record: TraceRecord,
        reason: SamplingReason,
        inclusionProbability: Double,
        consent: ConsentState
    ) -> UploadTrace {
        UploadTrace(
            id: Identifier.sanitize(record.id), // TracePipeline rejects ids this would change
            feature: Identifier.sanitize(record.feature),
            modelID: Identifier.sanitize(record.modelID),
            promptVersion: Identifier.sanitize(record.promptVersion),
            outcome: record.outcome,
            errorCode: record.errorCode.map(Identifier.sanitize),
            // Clamped again here: TraceRecord's fields are public vars, so a
            // value set after init has not been through its clamps.
            ttftMilliseconds: max(0, record.ttftMilliseconds),
            totalMilliseconds: max(0, record.totalMilliseconds),
            inputTokens: max(0, record.inputTokens),
            outputTokens: max(0, record.outputTokens),
            toolCallCount: max(0, record.toolCallCount),
            feedback: record.feedback,
            recordedAt: record.recordedAt,
            samplingReason: reason,
            inclusionProbability: inclusionProbability,
            content: content(record.content, consent: consent)
        )
    }

    func content(_ content: TraceContent?, consent: ConsentState) -> TraceContent? {
        guard consent == .contentSharing, let content else { return nil }
        guard let prompt = scrubber.scrub(content.prompt),
              let response = scrubber.scrub(content.response) else { return nil }
        return TraceContent(prompt: prompt, response: response)
    }
}
