import XCTest
@testable import Aletheia

final class SummaryLengthTests: XCTestCase {
    private let phrases = LongSessionNote.defaultRiskPhrases

    private func sentences(_ count: Int) -> String {
        (1...count).map { "Point \($0) was talked about." }.joined(separator: " ")
    }

    func testTextWithinTheCeilingIsUnchanged() {
        let text = sentences(3) + "\n\n" + sentences(2)
        XCTAssertEqual(SummaryLength.trimmed(text, ceiling: 25, phrases: phrases), text)
    }

    func testKeepsWholeSentencesWithinTheCeiling() {
        let trimmed = SummaryLength.trimmed(sentences(10), ceiling: 12, phrases: phrases)
        XCTAssertEqual(trimmed, "Point 1 was talked about. Point 2 was talked about.")
    }

    func testAKeptParagraphBreakStays() {
        let text = "Point 1 was talked about.\n\nPoint 2 was talked about. Point 3 was talked about."
        XCTAssertEqual(SummaryLength.trimmed(text, ceiling: 10, phrases: phrases),
                       "Point 1 was talked about.\n\nPoint 2 was talked about.")
    }

    func testARiskSentencePastTheCeilingStays() {
        let text = sentences(6) + " She said she had thought about suicide last month. " + sentences(2)
        XCTAssertEqual(SummaryLength.trimmed(text, ceiling: 10, phrases: phrases),
                       "Point 1 was talked about. Point 2 was talked about. She said she had thought about suicide last month.")
    }

    func testARiskSentenceAboutTheClientPastTheCeilingStays() {
        for risk in ["He denied wanting to hurt himself.", "She said she had wanted to end her life.", "They took all their pills in May."] {
            XCTAssertEqual(SummaryLength.trimmed(sentences(6) + " " + risk, ceiling: 10, phrases: phrases),
                           "Point 1 was talked about. Point 2 was talked about. " + risk)
        }
    }

    func testTheFirstSentenceStaysEvenOverTheCeiling() {
        let long = "One two three four five six seven eight. Nine ten."
        XCTAssertEqual(SummaryLength.trimmed(long, ceiling: 4, phrases: phrases), "One two three four five six seven eight.")
    }

    func testDecimalsAndClosingQuotesDoNotSplitWrongly() {
        let text = "She said \"I am tired.\" Sleep was 5.5 hours. Mood was low today."
        XCTAssertEqual(SummaryLength.trimmed(text, ceiling: 9, phrases: phrases),
                       "She said \"I am tired.\" Sleep was 5.5 hours.")
    }

    func testCeilingsFollowTheSummaryTargets() {
        XCTAssertEqual(AnswerDepth.allCases.map(\.summaryWordCeiling), [150, 300, 600])
        for depth in AnswerDepth.allCases {
            XCTAssertTrue(depth.target(for: .summary).contains("\(depth.summaryWordCeiling) words"))
        }
    }

    private final class Flag: @unchecked Sendable {
        var isSet = false
    }

    /// Whether `held` reports sentences left out of `text` at `ceiling` words.
    private func reportsLeftOut(_ text: String, ceiling: Int) async throws -> Bool {
        let flag = Flag()
        let stream = AsyncThrowingStream<String, Error> { continuation in
            continuation.yield(text)
            continuation.finish()
        }
        for try await _ in SummaryLength.held(stream, ceiling: ceiling, phrases: phrases, onLeftOut: { flag.isSet = true }) {}
        return flag.isSet
    }

    func testSaysWhenSentencesWereLeftOutAndOnlyThen() async throws {
        let short = try await reportsLeftOut(sentences(2), ceiling: 10)
        XCTAssertFalse(short)
        let long = try await reportsLeftOut(sentences(5), ceiling: 10)
        XCTAssertTrue(long)
        // Everything past the ceiling is about risk, so it all stays.
        let onlyRisk = try await reportsLeftOut(sentences(2) + " She denied thoughts of suicide.", ceiling: 10)
        XCTAssertFalse(onlyRisk)
    }

    func testTheStreamTrimsEverySnapshot() async throws {
        let stream = AsyncThrowingStream<String, Error> { continuation in
            continuation.yield("Point 1 was talked about.")
            continuation.yield(self.sentences(5))
            continuation.finish()
        }
        var seen: [String] = []
        for try await text in SummaryLength.held(stream, ceiling: 10, phrases: phrases) { seen.append(text) }
        XCTAssertEqual(seen, ["Point 1 was talked about.", "Point 1 was talked about. Point 2 was talked about."])
    }
}
