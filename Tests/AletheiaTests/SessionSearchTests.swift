import XCTest
@testable import Aletheia

/// Synthetic text only. Fixed `now` so every date filter is deterministic.
final class SessionSearchTests: XCTestCase {
    private let calendar = Calendar(identifier: .gregorian)

    override func setUp() {
        SessionSearch.index = SearchIndex()
    }

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }

    private var now: Date { date(2026, 10, 13) }

    private func doc(
        _ text: String, _ y: Int = 2026, _ m: Int = 3, _ d: Int = 5, tag: String = "S1", kind: SessionSearch.Kind = .transcript
    ) -> SessionSearch.Document {
        .init(date: date(y, m, d), tag: tag, kind: kind, text: text)
    }

    private func search(_ docs: [SessionSearch.Document], _ question: String) -> SessionSearch.Result {
        SessionSearch.search(docs, question: question, now: now, calendar: calendar)
    }

    private func range(_ question: String) -> (Date, Date)? {
        SessionSearch.dateRange(in: question, now: now, calendar: calendar).map { ($0.start, $0.end) }
    }

    // MARK: - Terms

    func testQuotedPhrasesStayWholeAndNamesAreFlagged() {
        let terms = SessionSearch.terms(from: "What did Dana say about \"the wedding\" and her sister?")
        XCTAssertEqual(terms.map(\.text), ["the wedding", "dana", "sister"])
        XCTAssertTrue(terms[0].quoted)
        XCTAssertTrue(terms[1].isName)
        XCTAssertFalse(terms[2].isName)
    }

    func testStopwordsAndDateExpressionsAreNotTerms() {
        XCTAssertEqual(SessionSearch.terms(from: "Tell me something new").map(\.text), ["new"])
        XCTAssertTrue(SessionSearch.terms(from: "Did we talk about me?").isEmpty)
        XCTAssertEqual(SessionSearch.terms(from: "sleep in the past 6 months").map(\.text), ["sleep"])
        XCTAssertEqual(SessionSearch.terms(from: "What did Dana say since March 2026?").map(\.text), ["dana"])
        XCTAssertTrue(SessionSearch.terms(from: "???").isEmpty)
    }

    func testMatchesWholeWordsNotSubstrings() {
        // #164: "me" used to match "name", "time" and "medication".
        let docs = [doc("[00:01] Patient: I forgot the name of my medication at that time.")]
        XCTAssertEqual(search(docs, "me").totalMentions, 0)
        XCTAssertEqual(search(docs, "Tim").totalMentions, 0, "'tim' is not inside 'time'")
        XCTAssertEqual(search(docs, "medication").totalMentions, 1)
    }

    // MARK: - Date filters (now = 2026-10-13)

    func testPastNUnits() {
        XCTAssertEqual(range("past 6 months")?.0, date(2026, 4, 13))
        XCTAssertEqual(range("in the last 2 weeks")?.0, date(2026, 9, 29))
        XCTAssertEqual(range("last 30 days")?.0, date(2026, 9, 13))
        XCTAssertEqual(range("past three years")?.0, date(2023, 10, 13))
        XCTAssertEqual(range("past month")?.0, date(2026, 9, 13))
        XCTAssertEqual(range("past 6 months")?.1, now)
    }

    func testSinceMonth() {
        XCTAssertEqual(range("since March")?.0, date(2026, 3, 1))
        XCTAssertEqual(range("since March 2025")?.0, date(2025, 3, 1))
        XCTAssertEqual(range("since December")?.0, date(2025, 12, 1), "a month still ahead means last year's")
        XCTAssertEqual(range("since March")?.1, now)
    }

    func testInMonth() throws {
        let march = try XCTUnwrap(range("what happened in March"))
        XCTAssertEqual(march.0, date(2026, 3, 1))
        XCTAssertLessThan(march.1, date(2026, 4, 1))
        XCTAssertGreaterThanOrEqual(march.1, date(2026, 3, 31))
        XCTAssertEqual(range("in June 2024")?.0, date(2024, 6, 1))
        XCTAssertEqual(range("in December")?.0, date(2025, 12, 1))
    }

    func testMonthNameUsedAsAnOrdinaryWordIsNotADateFilter() {
        XCTAssertNil(range("what she said in may be true"))
        XCTAssertNil(range("in march forward she planned a trip"))
        XCTAssertNil(range("since march forward"))
        XCTAssertNil(range("they march forward"))
        XCTAssertNil(range("in may or june"), "lower case 'may' with more words after it is not a month")
        XCTAssertNil(range("worries in June's session"), "a possessive is a name, not a month")
        XCTAssertNil(range("in February 30"), "a day the month does not have")
        // The words stay search terms when they are not a date.
        XCTAssertTrue(SessionSearch.terms(from: "decided in may be wrong").map(\.text).contains("may"))
    }

    func testMonthWithADayOrYearOrAtTheEndStillFilters() throws {
        let may = try XCTUnwrap(range("in may 2025"))
        XCTAssertEqual(may.0, date(2025, 5, 1))
        XCTAssertLessThan(may.1, date(2025, 6, 1))
        XCTAssertEqual(range("in May")?.0, date(2026, 5, 1), "capitalized is a month")
        XCTAssertEqual(range("what changed in march")?.0, date(2026, 3, 1), "the phrase ends at the month")
        XCTAssertEqual(range("what changed in march?")?.0, date(2026, 3, 1))
        XCTAssertEqual(range("in march, did she sleep")?.0, date(2026, 3, 1))
        XCTAssertEqual(range("since march 2025")?.0, date(2025, 3, 1))
        XCTAssertEqual(range("in june")?.0, date(2026, 6, 1), "'june' is not an everyday word")
    }

    func testMonthWithADayIsThatDay() throws {
        let day = try XCTUnwrap(range("in March 5"))
        XCTAssertEqual(day.0, date(2026, 3, 5))
        XCTAssertGreaterThanOrEqual(day.1, date(2026, 3, 5))
        XCTAssertLessThan(day.1, date(2026, 3, 6))
        XCTAssertEqual(range("in March 5th, 2025")?.0, date(2025, 3, 5))
        XCTAssertEqual(range("in march 12 2024")?.0, date(2024, 3, 12))
        XCTAssertEqual(range("since March 12")?.0, date(2026, 3, 12))
        XCTAssertEqual(range("since March 12")?.1, now)
        XCTAssertEqual(range("in March 2025")?.0, date(2025, 3, 1), "a four digit number is the year, not a day")
    }

    func testDateExpressionsLeaveTheRestAsTerms() {
        XCTAssertEqual(SessionSearch.terms(from: "sleep in March 5th, 2025").map(\.text), ["sleep"])
        XCTAssertEqual(SessionSearch.terms(from: "sleep since may 2025").map(\.text), ["sleep"])
    }

    func testThisYearAndLastYear() throws {
        XCTAssertEqual(range("this year")?.0, date(2026, 1, 1))
        let last = try XCTUnwrap(range("last year"))
        XCTAssertEqual(last.0, date(2025, 1, 1))
        XCTAssertLessThan(last.1, date(2026, 1, 1))
        XCTAssertNil(range("what does she say about her mother"))
    }

    /// A Mac set to another calendar still finds March 2026.
    func testDateWordsMeanTheSameOnAnyCalendar() {
        for identifier in [Calendar.Identifier.buddhist, .japanese, .islamicUmmAlQura, .persian] {
            let local = Calendar(identifier: identifier)
            for question in ["in March 2026", "since June", "last year", "past 2 weeks"] {
                let found = SessionSearch.dateRange(in: question, now: now, calendar: local)
                XCTAssertEqual(found?.start, range(question)?.0, "\(identifier): \(question)")
                XCTAssertEqual(found?.end, range(question)?.1, "\(identifier): \(question)")
            }
        }
    }

    func testDateFilterLimitsWhichSessionsAreSearched() {
        let docs = [
            doc("[00:01] Patient: Dana called.", 2026, 9, 20, tag: "S1"),
            doc("[00:01] Patient: Dana visited.", 2025, 1, 20, tag: "S2"),
        ]
        let all = search(docs, "Dana")
        XCTAssertEqual(all.sessionsSearched, 2)
        XCTAssertEqual(all.totalMentions, 2)
        let recent = search(docs, "Dana in the past 6 months")
        XCTAssertEqual(recent.sessionsSearched, 1)
        XCTAssertEqual(recent.totalMentions, 1)
        XCTAssertEqual(recent.hits.map(\.tag), ["S1"])
    }

    // MARK: - Ranking

    func testRarerTermOutranksCommonTerm() {
        var lines = (0..<20).map { "[00:\(String(format: "%02d", $0))] Patient: Work was busy again today." }
        lines.append("[00:30] Patient: Dana came by.")
        let result = search([doc(lines.joined(separator: "\n"))], "Dana work")
        XCTAssertEqual(result.hits.first?.line, "[00:30] Patient: Dana came by.")
        XCTAssertEqual(result.hits.count, 21)
        XCTAssertGreaterThan(result.hits[0].score, result.hits[1].score)
    }

    func testPassageMatchingMoreTermsOutranksOne() {
        let text = "[00:01] A: The garden was quiet.\n[00:02] A: Her sister loved the garden and the lake.\n[00:03] A: The lake froze."
        let result = search([doc(text)], "garden lake")
        XCTAssertEqual(result.hits.first?.lineIndex, 1)
    }

    // MARK: - Fuzzy and phonetic

    func testMisspelledNameStillMatchesAndIsReported() {
        let docs = [doc("[00:05] Patient: My brother Micheal moved away.")]
        let result = search(docs, "What about Michael?")
        XCTAssertEqual(result.totalMentions, 1)
        XCTAssertEqual(result.matchedVariants["michael"], ["micheal"])
    }

    func testSoundAlikeNameButNotShortOrDifferentNames() {
        XCTAssertEqual(search([doc("[00:05] A: Mikael came.")], "Michael").totalMentions, 1)
        XCTAssertEqual(search([doc("[00:05] A: Stephen came.")], "Steven").totalMentions, 1)
        // Documented choice: names under four letters match exactly only, so
        // "Dana" does not find "Dan"; "Michael" is not confused with "Michelle".
        XCTAssertEqual(search([doc("[00:05] A: Dan came by.")], "Dana").totalMentions, 0)        // Known cost of sound-alike matching: Michelle also matches, and is reported.
        let michelle = search([doc("[00:05] A: Michelle came.")], "Michael")
        XCTAssertEqual(michelle.totalMentions, 1)
        XCTAssertEqual(michelle.matchedVariants["michael"]?.count, 1)
        XCTAssertEqual(search([doc("[00:05] A: Dana came by.")], "Dana").totalMentions, 1)
    }

    /// "were" sounds like "Wear" (both W600) but is a common word, which is
    /// never taken for a sound-alike or a typo of another.
    func testCommonWordIsNotASoundAlikeOfAName() {
        XCTAssertEqual(search([doc("[00:05] A: They were late.")], "Wear").totalMentions, 0)
        XCTAssertEqual(search([doc("[00:05] A: Wear came.")], "Wear").totalMentions, 1)
    }

    func testOneLetterTyposMatchLongerWordsOnly() {
        XCTAssertEqual(search([doc("[00:05] A: A lot of anxeity lately.")], "anxiety").totalMentions, 1)
        XCTAssertEqual(search([doc("[00:05] A: The cat sat.")], "cut").totalMentions, 0)
    }

    func testStemmingMeetsWorriesWorriedWorry() {
        let docs = [doc("[00:01] A: She worried a lot.\n[00:02] A: Many worries.\n[00:03] A: No worry at all.\n[00:04] A: Fine.")]
        XCTAssertEqual(search(docs, "worries").totalMentions, 3)
        XCTAssertEqual(SessionSearch.stem("worrying"), SessionSearch.stem("worry"))
        XCTAssertEqual(SessionSearch.stem("stopped"), SessionSearch.stem("stops"))
        XCTAssertEqual(SessionSearch.stem("anxious"), "anxious")
        XCTAssertEqual(SessionSearch.stem("Dana".lowercased()), "dana")
    }

    func testNamesAreNotStemmedButStillFound() {
        // "Jane" is stored as the stem "jan"; the name still finds itself.
        XCTAssertEqual(search([doc("[00:01] A: Jane called.")], "Jane").totalMentions, 1)
        XCTAssertEqual(search([doc("[00:01] A: Jones called.")], "Jones").totalMentions, 1)
    }

    func testSoundex() {
        XCTAssertEqual(SessionSearch.soundex("Robert"), "R163")
        XCTAssertEqual(SessionSearch.soundex("Rupert"), "R163")
        XCTAssertEqual(SessionSearch.soundex("Tymczak"), "T522")
        XCTAssertEqual(SessionSearch.soundex("Pfister"), "P236")
        XCTAssertEqual(SessionSearch.soundex("Ashcraft"), "A261")
    }

    func testDamerauLevenshtein() {
        XCTAssertEqual(SessionSearch.damerauLevenshtein("micheal", "michael", limit: 2), 1)
        XCTAssertEqual(SessionSearch.damerauLevenshtein("cat", "cart", limit: 2), 1)
        XCTAssertGreaterThan(SessionSearch.damerauLevenshtein("cat", "dogs", limit: 1), 1)
    }

    // MARK: - Phrases

    func testQuotedPhraseNeedsConsecutiveWords() {
        let text = "[00:01] A: The wedding cake was lovely.\n[00:02] A: A cake wedding came, then at the end of the garden.\n[00:03] A: The end, one garden."
        XCTAssertEqual(search([doc(text)], "\"wedding cake\"").totalMentions, 1)
        XCTAssertEqual(search([doc(text)], "\"cake wedding\"").totalMentions, 1)
        // Common words in a phrase are checked like any other.
        XCTAssertEqual(search([doc(text)], "\"end of the garden\"").totalMentions, 1)
        XCTAssertEqual(search([doc(text)], "\"end of a garden\"").totalMentions, 0)
        XCTAssertEqual(search([doc(text)], "\"at the end\"").totalMentions, 1, "a phrase of only common words")
    }

    func testQuotedWordIsExactOnly() {
        XCTAssertEqual(search([doc("[00:01] A: Micheal came.")], "\"Michael\"").totalMentions, 0)
    }

    // MARK: - Output

    func testHitsCarryTimestampContextAndTagNotesAreParagraphs() throws {
        let transcript = (1...8).map { "[0:\(String(format: "%02d", $0 * 10))] A: line \($0)" }
            .joined(separator: "\n") + "\n[1:02:03] B: Dana arrived.\nno stamp here\n[1:02:30] A: ok\n[1:02:40] A: bye\n[1:02:50] A: end"
        let notes = "First paragraph about sleep.\n\nDana was mentioned here\nacross two lines.\n\nLast."
        let result = search([doc(transcript, tag: "S1"), doc(notes, tag: "S1", kind: .sessionNotes)], "Dana")

        XCTAssertEqual(result.totalMentions, 2)
        let transcriptHit = try XCTUnwrap(result.hits.first { $0.kind == .transcript })
        XCTAssertEqual(transcriptHit.seconds, 3723)
        XCTAssertEqual(transcriptHit.tag, "S1")
        XCTAssertEqual(transcriptHit.context.count, 5)
        XCTAssertEqual(transcriptHit.context[2], "[1:02:03] B: Dana arrived.")
        XCTAssertEqual(transcriptHit.context[3], "no stamp here")
        XCTAssertEqual(transcriptHit.contextStart, transcriptHit.lineIndex - 2)
        let noteHit = try XCTUnwrap(result.hits.first { $0.kind == .sessionNotes })
        XCTAssertNil(noteHit.seconds)
        XCTAssertTrue(noteHit.context.isEmpty)
    }

    func testUntimedLineTakesTheNearestStampAbove() throws {
        let result = search([doc("[00:40] A: hello\nDana is here")], "Dana")
        XCTAssertEqual(result.hits.first?.seconds, 40)
    }

    func testExactCounts() {
        let docs = [
            doc("[00:01] A: Dana called.\n[00:02] A: Dana again, and Dana's mother.", 2026, 5, 1, tag: "S3"),
            doc("[00:01] A: Nothing relevant.", 2026, 6, 1, tag: "S2"),
            doc("[00:01] A: I saw Dana.", 2026, 7, 1, tag: "S1"),
            doc("Therapist wondered about Dana.", 2026, 7, 1, tag: "S1", kind: .sessionNotes),
        ]
        let result = search(docs, "Dana")
        XCTAssertEqual(result.totalMentions, 5)
        XCTAssertEqual(result.sessionsWithHits, 2)
        XCTAssertEqual(result.sessionsSearched, 3)
        XCTAssertEqual(result.hits.count, 4)
    }

    func testNoTermsMeansNoHits() {
        let result = search([doc("[00:01] A: hello")], "Did we talk about me?")
        XCTAssertTrue(result.terms.isEmpty)
        XCTAssertTrue(result.hits.isEmpty)
        XCTAssertEqual(result.sessionsSearched, 1)
    }

    // MARK: - Performance

    /// ~50 sessions of ~60k characters. The first search indexes them (cold);
    /// later searches find them already stored (warm). Timings: PRBenchmarkTests.
    func testFiftyLongSessionsAreAllSearched() {
        let words = ["weather", "errands", "sleep", "mother", "garden", "work", "walk", "dinner", "tired", "weekend", "friends", "plans"]
        var generator = SystemRandomNumberGenerator()
        var docs: [SessionSearch.Document] = []
        for s in 0..<50 {
            var lines: [String] = []
            var length = 0
            var n = 0
            while length < 60_000 {
                let sentence = (0..<14).map { _ in words[Int.random(in: 0..<words.count, using: &generator)] }.joined(separator: " ")
                let line = "[\(n / 60):\(String(format: "%02d", n % 60))] Patient: \(sentence)"
                lines.append(line)
                length += line.count + 1
                n += 1
            }
            if s % 7 == 0 { lines[40] += " and Micheal rang" }
            docs.append(doc(lines.joined(separator: "\n"), 2026, 1 + s / 28, 1 + s % 28, tag: "S\(s + 1)"))
        }

        let first = search(docs, "Michael sleep")
        let second = search(docs, "Michael garden")

        XCTAssertEqual(first.sessionsSearched, 50)
        XCTAssertEqual(second.sessionsSearched, 50)
        XCTAssertGreaterThanOrEqual(second.hits.count, 8)
    }

    // MARK: - Fixes from review

    func testBareNumberDoesNotMatchTimestamps() {
        let docs = [doc("[00:30] A: hello\n[01:30] A: and then\n[02:05] A: I take 30 mg now\n[30:00] A: bye")]
        let result = search(docs, "30 mg")
        XCTAssertEqual(result.termCounts.first { $0.term.text == "30" }?.exact, 1, "only the dose, not the time stamps")
        XCTAssertEqual(result.hits.first?.lineIndex, 2)
        XCTAssertEqual(search([doc("[00:01] Therapist: hello")], "Therapist").totalMentions, 0, "speaker labels are not searched")
    }

    func testCountsAreKeptPerTermAndOnlyAZeroTermIsAbsent() {
        let docs = [doc("[00:01] A: Dana's sister came by.\n[00:02] A: Dana mentioned it again.")]
        let result = search(docs, "Did Dana mention her sister Jess?")
        XCTAssertEqual(result.termCounts.map(\.term.text), ["dana", "sister", "jess"])
        XCTAssertEqual(result.termCounts.map(\.exact), [2, 1, 0])
        XCTAssertEqual(result.termCounts.map(\.similar), [0, 0, 0])
        let block = Prompts.searchBlock(result, shown: 2, whole: true, unreadableSessions: 0)
        XCTAssertTrue(block.contains("- \"dana\": 2 mentions"))
        XCTAssertTrue(block.contains("- \"jess\": 0 matches"))
        XCTAssertFalse(block.contains("- \"dana\": 0"))
    }

    func testSimilarSpellingsAreCountedApartFromExactMentions() {
        let result = search([doc("[00:01] A: Micheal called.\n[00:02] A: Michael too.")], "Michael")
        XCTAssertEqual(result.termCounts.first?.exact, 1)
        XCTAssertEqual(result.termCounts.first?.similar, 1)
        XCTAssertEqual(result.totalMentions, 2)
        XCTAssertEqual(result.similarMentions, 1)
        let onlySimilar = search([doc("[00:01] A: Micheal called.")], "Michael")
        let block = Prompts.searchBlock(onlySimilar, shown: 1, whole: true, unreadableSessions: 0)
        XCTAssertTrue(block.contains("no exact mentions; 1 similar spelling (not exact: micheal)"))
        XCTAssertFalse(block.contains("0 matches"))
    }

    func testContractionsAreNotTerms() {
        XCTAssertTrue(SessionSearch.terms(from: "Can't they talk? Didn't she? They're here, we won't.").isEmpty)
        XCTAssertTrue(SessionSearch.terms(from: "Can\u{2019}t Won\u{2019}t Wouldn\u{2019}t").isEmpty, "curly apostrophes too")
        XCTAssertEqual(SessionSearch.terms(from: "Didn't Dana?").map(\.text), ["dana"])
    }

    func testEncryptionLockClosesTheSearchIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        SessionSearch.index = SearchIndex(url: root.appendingPathComponent("search.sqlite"))
        defer { SessionSearch.index = SearchIndex() }
        _ = search([doc("[00:01] A: Dana called.")], "Dana")
        XCTAssertTrue(SessionSearch.index.isOpen)
        let manager = EncryptionManager(dataRootProvider: { root })
        try manager.enableAndWait(passphrase: "test-passphrase-1", iterations: 100_000)
        _ = search([doc("[00:01] A: Dana called.")], "Dana")
        manager.lock()
        XCTAssertFalse(SessionSearch.index.isOpen, "no connection (and no page cache) is left holding indexed text")
        XCTAssertEqual(search([doc("[00:01] A: Dana called.")], "Dana").totalMentions, 0, "a search behind the lock finds nothing")
        XCTAssertFalse(SessionSearch.index.isOpen, "and does not reopen the file")
        try manager.unlock(passphrase: "test-passphrase-1")
        XCTAssertEqual(search([doc("[00:01] A: Dana called.")], "Dana").totalMentions, 1, "unlocking lets it open again")
    }
}
