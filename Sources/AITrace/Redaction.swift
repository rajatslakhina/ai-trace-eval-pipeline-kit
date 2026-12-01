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
/// without `ConsentState.contentSharing` no prompt or response text is on the
/// wire, and the identifier fields cannot hold spaces or `@`. When content *is*
/// shared, the scrubber replaces ASCII email addresses and runs of eight or
/// more digits joined by the separators listed on `numberPattern` (optionally
/// led by `+`), then truncates at a word boundary. Known misses, listed in the
/// README: names and street addresses; an address with a non-ASCII character
/// next to the `@` or in its domain (`josé@example.com`, `ann@exämple.com`)
/// passes whole, and one whose non-ASCII part is further from the `@` keeps
/// that part (`josé.garcia@…` keeps `josé`); numbers split by anything else
/// (`/`, `_`, `,`, line breaks).
public struct PIIScrubber: Sendable, Equatable {
    public static let emailPlaceholder = "[email]"
    public static let numberPlaceholder = "[number]"

    static let emailPattern = #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#
    /// Eight or more characters of digits and number separators (ASCII space,
    /// tab, no-break space U+00A0, narrow no-break space U+202F, `-`, en dash
    /// `–`, `(`, `)`, `.`) that start and end on a digit. Over-redacts dates
    /// like 2026-12-01 on purpose.
    static let numberPattern = #"\+?\d[\d \t\u00A0\u202F\-\u2013().]{6,}\d"#
    /// The same separator set, for trimming a number cut by the scan window.
    static let numberSeparators: Set<Character> = [" ", "\t", "\u{00A0}", "\u{202F}", "-", "\u{2013}", "(", ")", ".", "+"]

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

        // 1. Bound the regex work to a window a little longer than the output.
        //    If the text runs past the window, whatever straddles the window's
        //    edge cannot be matched whole (an address whose "@" lies beyond it,
        //    a card number cut to 7 digits), so drop that trailing fragment
        //    before scrubbing: the partial word, plus any trailing run of
        //    digits and number separators ("4111 11").
        let windowLength = maxCharacters.saturatingAdd(Self.boundaryMargin)
        var output: String
        if let windowEnd = text.index(text.startIndex, offsetBy: windowLength, limitedBy: text.endIndex),
           windowEnd != text.endIndex {
            output = Self.droppingPartialTrailingToken(String(text[..<windowEnd]))
        } else {
            output = text
        }

        // 2. Scrub the window. Everything left in it was seen whole by the patterns.
        for (regex, placeholder) in [(compiled.email, Self.emailPlaceholder), (compiled.number, Self.numberPlaceholder)] {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output, options: [], range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: placeholder)
            )
        }

        // 3. Truncate the *scrubbed* text at a word boundary. Cutting here can
        //    only shorten text the patterns already accepted.
        guard output.count > maxCharacters else { return output }
        var clipped = String(output.prefix(maxCharacters))
        let next = output[output.index(output.startIndex, offsetBy: maxCharacters)]
        if !next.isWhitespace {
            while let last = clipped.last, !last.isWhitespace { clipped.removeLast() }
        }
        return clipped
    }

    /// Removes a trailing partial word, then any trailing digits and number
    /// separators, so nothing that was cut mid-token reaches the patterns.
    static func droppingPartialTrailingToken(_ text: String) -> String {
        var result = text
        while let last = result.last, !last.isWhitespace { result.removeLast() }
        while let last = result.last, last.isNumber || numberSeparators.contains(last) || last.isWhitespace {
            result.removeLast()
        }
        return result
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
            feature: Identifier.sanitizeLabel(record.feature),
            modelID: Identifier.sanitize(record.modelID),
            promptVersion: Identifier.sanitize(record.promptVersion),
            outcome: record.outcome,
            errorCode: record.errorCode.map(Identifier.sanitizeLabel),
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
