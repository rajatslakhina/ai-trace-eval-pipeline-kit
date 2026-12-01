import XCTest
@testable import AITrace

final class PIIScrubberTests: XCTestCase {
    func testReplacesEmailsAndLongDigitRuns() throws {
        let scrubbed = try XCTUnwrap(PIIScrubber().scrub(
            "Mail Bob.Smith+x@Example.co.uk or call +1 (415) 555-0100; card 4111 1111 1111 1111."
        ))
        XCTAssertFalse(scrubbed.contains("Example.co.uk"))
        XCTAssertFalse(scrubbed.contains("555-0100"))
        XCTAssertFalse(scrubbed.contains("4111"))
        XCTAssertTrue(scrubbed.contains(PIIScrubber.emailPlaceholder))
        XCTAssertTrue(scrubbed.contains(PIIScrubber.numberPlaceholder))
    }

    func testNumbersSplitByTabsNoBreakSpacesOrEnDashesAreScrubbed() throws {
        for card in ["4111\t1111\t1111\t1111", "4111\u{00A0}1111\u{00A0}1111\u{00A0}1111",
                     "+44\u{202F}7700\u{202F}900123", "4111\u{2013}1111\u{2013}1111\u{2013}1111"] {
            let scrubbed = try XCTUnwrap(PIIScrubber().scrub("pay " + card + " now"))
            XCTAssertEqual(scrubbed, "pay [number] now", card.debugDescription)
        }
    }

    func testLeavesShortNumbersAndOrdinaryProseAlone() throws {
        let text = "Summarize the 3 points from chapter 12 in 200 words."
        XCTAssertEqual(PIIScrubber().scrub(text), text)
    }

    func testTruncatesToMaxCharactersAtAWordBoundary() throws {
        XCTAssertEqual(PIIScrubber(maxCharacters: 10).scrub("aaaa bbbb cccc dddd"), "aaaa bbbb ")
        XCTAssertEqual(PIIScrubber(maxCharacters: 7).scrub("aaaa bbbb cccc"), "aaaa ", "a cut inside a word drops the fragment")
        XCTAssertEqual(PIIScrubber(maxCharacters: 50).scrub("short"), "short")
        XCTAssertEqual(PIIScrubber(maxCharacters: -3).scrub("abc"), "")
    }

    /// An address whose "@" lies beyond the scanned margin is never matched
    /// by the email pattern, so only the word-boundary cut keeps its opening
    /// characters off the wire.
    func testOverlongAddressStraddlingTheCutLeavesNoFragment() throws {
        let local = String(repeating: "q", count: 300)
        let scrubbed = try XCTUnwrap(PIIScrubber(maxCharacters: 10).scrub("hi " + local + "@example.com"))
        XCTAssertEqual(scrubbed, "hi")
    }

    /// Builds text in which an earlier long run (`head`) shrinks to a
    /// placeholder, so a token straddling the *scan window's* edge would land
    /// inside the output limit after scrubbing (the path the first fix missed).
    static func textCrossingTheScanWindow(
        head: String = "ref " + String(repeating: "7", count: 600),
        token: String, maxCharacters: Int, offsetBeforeEdge: Int
    ) -> String {
        let tokenStart = maxCharacters + PIIScrubber.boundaryMargin - offsetBeforeEdge
        var text = head
        while text.count < tokenStart - 1 { text += " w" }
        return String(text.prefix(tokenStart - 1)) + " " + token + " and then some more words after it"
    }

    func testCardCrossingTheScanWindowAfterAnEarlierLongNumberLeavesNoDigits() throws {
        for card in ["4111111111111111", "4111 1111 1111 1111", "4111-1111-1111-1111"] {
            let text = Self.textCrossingTheScanWindow(token: card, maxCharacters: 2_000, offsetBeforeEdge: 7)
            let scrubbed = try XCTUnwrap(PIIScrubber(maxCharacters: 2_000).scrub(text))
            XCTAssertFalse(scrubbed.contains("4111"), "leaked part of \(card)")
            XCTAssertLessThanOrEqual(scrubbed.count, 2_000)
        }
    }

    func testAddressCrossingTheScanWindowAfterAnEarlierLongAddressLeavesNoFragment() throws {
        let text = Self.textCrossingTheScanWindow(
            head: String(repeating: "e", count: 700) + "@example.com",
            token: String(repeating: "q", count: 40) + "@example.com",
            maxCharacters: 2_000, offsetBeforeEdge: 10
        )
        let scrubbed = try XCTUnwrap(PIIScrubber(maxCharacters: 2_000).scrub(text))
        XCTAssertFalse(scrubbed.contains("qqqq"))
        XCTAssertFalse(scrubbed.contains("eeee"))
    }

    /// A number straddling the cut must not leave its leading digits behind.
    /// Truncating before scrubbing (the obvious implementation) fails this.
    func testNumberStraddlingTheTruncationPointIsNotPartiallyLeaked() throws {
        let text = String(repeating: "a", count: 16) + "4111111111111111"
        let scrubbed = try XCTUnwrap(PIIScrubber(maxCharacters: 20).scrub(text))
        XCTAssertFalse(scrubbed.contains("4111"), scrubbed)

        // The naive order, for contrast: truncate, then scrub.
        let naive = try XCTUnwrap(PIIScrubber(maxCharacters: 1_000).scrub(String(text.prefix(20))))
        XCTAssertTrue(naive.contains("4111"), "the contrast case should leak, or this test proves nothing")
    }
}

final class RedactionPolicyTests: XCTestCase {
    let secret = TraceContent(prompt: "My SSN-like id is 123-45-6789, email ann@example.com", response: "Noted, Ann.")

    func testMetadataOnlyConsentNeverPutsTextOnTheWire() {
        let upload = RedactionPolicy().makeUpload(
            makeRecord(content: secret), reason: .head, inclusionProbability: 0.1, consent: .metadataOnly
        )
        XCTAssertNil(upload.content)
    }

    func testContentSharingSendsScrubbedText() throws {
        let upload = RedactionPolicy().makeUpload(
            makeRecord(content: secret), reason: .negativeFeedback, inclusionProbability: 1, consent: .contentSharing
        )
        let content = try XCTUnwrap(upload.content)
        XCTAssertFalse(content.prompt.contains("123-45-6789"))
        XCTAssertFalse(content.prompt.contains("ann@example.com"))
        XCTAssertEqual(content.response, "Noted, Ann.") // names are not detected: a documented limit
    }

    /// Fields mutated after init skip TraceRecord's clamps; the wire type
    /// clamps them again, and a free-text id is replaced too.
    func testValuesAssignedAfterInitAreStillClampedAndSanitisedOnTheWire() {
        var record = makeRecord(id: "free text id")
        record.totalMilliseconds = -5
        record.inputTokens = -1
        record.toolCallCount = .min
        let upload = RedactionPolicy().makeUpload(record, reason: .head, inclusionProbability: 0.1, consent: .metadataOnly)
        XCTAssertEqual(upload.totalMilliseconds, 0)
        XCTAssertEqual(upload.inputTokens, 0)
        XCTAssertEqual(upload.toolCallCount, 0)
        XCTAssertEqual(upload.id, Identifier.invalid)
    }

    /// A bare number passes the character whitelist, so labels get the
    /// stricter check; model ids (which carry version dates) and UUID ids do not.
    func testLabelsRefuseLongNumbersWhileModelIdsAndUUIDsKeepTheirDigits() {
        var record = makeRecord(id: "4F1C2E0A-7B7D-4C55-9C1E-2B9D2D0F6A11", model: "claude-sonnet-4-5-20250929",
                                feature: "07700-900123")
        record.errorCode = "4111-1111-1111-1111"
        let upload = RedactionPolicy().makeUpload(record, reason: .head, inclusionProbability: 0.1, consent: .metadataOnly)
        XCTAssertEqual(upload.feature, Identifier.invalid)
        XCTAssertEqual(upload.errorCode, Identifier.invalid)
        XCTAssertEqual(upload.modelID, "claude-sonnet-4-5-20250929")
        XCTAssertEqual(upload.id, "4F1C2E0A-7B7D-4C55-9C1E-2B9D2D0F6A11")
        XCTAssertEqual(Identifier.sanitizeLabel("http_503"), "http_503")
        XCTAssertEqual(Identifier.sanitizeLabel("4111_1111_1111_1111"), Identifier.invalid)
        XCTAssertEqual(Identifier.sanitizeLabel("4111:1111:1111:1111"), Identifier.invalid)
        XCTAssertEqual(Identifier.sanitizeLabel("41111111111111111"), Identifier.invalid)
        XCTAssertEqual(Identifier.sanitizeLabel("Sam.Rivera"), "Sam.Rivera", "a single word still passes: a documented limit")
    }

    func testFreeTextInIdentifierFieldsIsReplacedWholesale() {
        var record = makeRecord(feature: "user typed: call me at 555 0100 0000")
        record.errorCode = "timeout while sending bob@example.com"
        let upload = RedactionPolicy().makeUpload(record, reason: .head, inclusionProbability: 0.1, consent: .metadataOnly)
        XCTAssertEqual(upload.feature, Identifier.invalid)
        XCTAssertEqual(upload.errorCode, Identifier.invalid)
        XCTAssertEqual(upload.modelID, "claude-opus-5-5")
    }

    /// The privacy property, written as a checker that can be pointed at any
    /// implementation: without content consent there is no content on the
    /// wire, and prose put into identifier fields does not survive.
    static func violations(_ make: (TraceRecord, ConsentState) -> UploadTrace) -> [String] {
        var record = makeRecord(content: TraceContent(prompt: "free text", response: "free text"), feature: "free text")
        record.errorCode = "free text"
        let upload = make(record, .metadataOnly)
        var found: [String] = []
        if upload.content != nil { found.append("content") }
        if upload.feature.contains(" ") { found.append("feature") }
        if upload.errorCode?.contains(" ") == true { found.append("errorCode") }
        return found
    }

    func testPrivacyCheckerPassesTheRealPolicy() {
        let policy = RedactionPolicy()
        XCTAssertEqual(Self.violations {
            policy.makeUpload($0, reason: .head, inclusionProbability: 0.1, consent: $1)
        }, [])
    }

    func testPrivacyCheckerCatchesAPolicyThatIgnoresConsentOrSkipsSanitising() {
        let leaky: (TraceRecord, ConsentState) -> UploadTrace = { record, _ in
            UploadTrace(
                id: record.id, feature: record.feature, modelID: record.modelID,
                promptVersion: record.promptVersion, outcome: record.outcome, errorCode: record.errorCode,
                ttftMilliseconds: 0, totalMilliseconds: 0, inputTokens: 0, outputTokens: 0, toolCallCount: 0,
                feedback: record.feedback, recordedAt: record.recordedAt, samplingReason: .head,
                inclusionProbability: 0.1, content: record.content
            )
        }
        XCTAssertEqual(Set(Self.violations(leaky)), ["content", "feature", "errorCode"])
    }
}
