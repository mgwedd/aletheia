import XCTest
@testable import Aletheia

private final class ToolLoopStubAssistant: Assistant, @unchecked Sendable {
    var prompts: [String] = []
    var systems: [String] = []
    var recordedCalls: [(task: AITask, grammar: LocalLLMGrammar?)] = []
    var planReplies: [String] = []
    var answerReply = "FINAL ANSWER"
    private var planIndex = 0

    func isReachable() async -> Bool { true }
    func listModels() async throws -> [String] { [] }
    func hasModel(_ name: String) async -> Bool { true }
    func generate(model: String, system: String, prompt: String) async throws -> String {
        prompts.append(prompt)
        systems.append(system)
        if prompt.contains("Transcript section") {
            return "section digest"
        }
        if prompt.contains("Below are digest notes") {
            return "merged digest [0:00–9:00]"
        }
        if prompt.contains("Available read-only tools:") {
            let reply = planIndex < planReplies.count ? planReplies[planIndex] : #"{"calls":[]}"#
            planIndex += 1
            return reply
        }
        return answerReply
    }
    func stream(
        model: String,
        system: String,
        prompt: String,
        task: AITask,
        grammar: LocalLLMGrammar?,
        onStats: (@Sendable (AIRunStats) -> Void)?
    ) -> AsyncThrowingStream<String, Error> {
        recordedCalls.append((task, grammar))
        return stream(model: model, system: system, prompt: prompt, task: task, onStats: onStats)
    }
    func pullModel(_ name: String, onProgress: @escaping (Double, String) -> Void) async throws {}
}

@MainActor
final class LocalToolLoopTests: XCTestCase {
    override func setUp() async throws {
        SessionSearch.index = SearchIndex()
    }

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: m, day: d))!
    }

    private func sampleSessions() -> [LocalToolSession] {
        let digest1 = SessionDigest(
            model: "m",
            promptVersion: Prompts.digestVersion,
            transcriptFingerprint: "fp1",
            sections: [
                .init(start: 0, end: 599, digest: "Opening check-in on sleep."),
                .init(start: 600, end: 1200, digest: "Discussed sister Dana and work boundary."),
            ],
            sessionDigest: "[00:00–10:00] Sleep check-in.\n[10:00–20:00] Sister Dana visit.",
            createdAt: Date()
        )
        let s1Transcript = """
        [00:10] You: How did sleep go this week?
        [00:35] Client: Better after the magnesium.
        [12:15] Client: My sister Dana called on Tuesday night and asked to borrow money.
        [12:45] You: How did you respond to Dana?
        [13:10] Client: I told her I needed to think about it first.
        """
        let s2Transcript = """
        [01:00] Client: Work deadlines were intense all week.
        [05:20] Client: I practiced the breathing exercise before the meeting.
        """
        return [
            LocalToolSession(
                id: UUID(),
                tag: "S1",
                date: date(2026, 3, 15),
                folderName: "2026-03-15_10-00",
                transcript: s1Transcript,
                digest: digest1,
                notes: "Therapist note for S1.",
                comments: ["- On “Dana”: boundary progress"]
            ),
            LocalToolSession(
                id: UUID(),
                tag: "S2",
                date: date(2026, 1, 10),
                folderName: "2026-01-10_10-00",
                transcript: s2Transcript,
                digest: nil,
                notes: "January session note on breathing.",
                comments: []
            ),
        ]
    }

    // MARK: - PatientDigestMerger

    func testPatientDigestMergerSplitsRecentAndMonthMergedWithinBudget() {
        let items: [PatientDigestMerger.DatedDigest] = [
            .init(tag: "S1", date: date(2026, 3, 20), folderName: "f1", digest: "Digest 1"),
            .init(tag: "S2", date: date(2026, 3, 10), folderName: "f2", digest: "Digest 2"),
            .init(tag: "S3", date: date(2026, 2, 20), folderName: "f3", digest: "Digest 3"),
            .init(tag: "S4", date: date(2026, 1, 25), folderName: "f4", digest: "Digest 4"),
            .init(tag: "S5", date: date(2026, 1, 5), folderName: "f5", digest: "Digest 5"),
        ]
        let plan = PatientDigestMerger.plan(digests: items, recentIndividualLimit: 2, characterBudget: 4_000)

        XCTAssertEqual(plan.individualByDate.count, 2)
        XCTAssertEqual(plan.digestSessionCount, 5)
        XCTAssertEqual(plan.monthMergedSessionCount, 3)
        XCTAssertEqual(plan.monthBlocks.map(\.monthTitle), ["February 2026", "January 2026"])
        XCTAssertEqual(plan.monthBlocks[0].tags, ["S3"])
        XCTAssertEqual(plan.monthBlocks[1].tags, ["S4", "S5"])
        XCTAssertTrue(plan.monthBlocks[1].text.contains("===== Earlier Sessions: January 2026 [S4, S5] ====="))
    }

    /// The digest prompts put risk flags near the end: a summary cut to fit keeps them.
    func testACutDigestKeepsItsRiskLines() {
        let topics = (1...30).map { "- Talked about topic \($0) and the garden [0:00–9:30]" }
        let digest = (topics + ["**Risk flags:**", "- Told You she had thought of not waking up [40:00–49:00]", "**Follow-ups:**", "- Sleep diary"])
            .joined(separator: "\n")
        for oneLine in [false, true] {
            let (text, cut) = DigestShortening.fit(digest, to: 300, onOneLine: oneLine)
            XCTAssertTrue(cut)
            XCTAssertLessThanOrEqual(text.count, 300)
            XCTAssertTrue(text.hasPrefix("- Talked about topic 1 "), text)
            XCTAssertTrue(text.contains("thought of not waking up"), text)
            XCTAssertTrue(text.hasSuffix("[digest cut]"), text)
            XCTAssertFalse(text.contains("Sleep diary"), text)
        }
        let whole = DigestShortening.fit(digest, to: digest.count)
        XCTAssertEqual(whole.text, digest)
        XCTAssertFalse(whole.cut)
        // More risk than room: both the start and the risk lines keep a part.
        let heavy = (topics + (1...30).map { "- Risk: said she thought about suicide on day \($0)" }).joined(separator: "\n")
        let short = DigestShortening.fit(heavy, to: 200)
        XCTAssertLessThanOrEqual(short.text.count, 200)
        XCTAssertTrue(short.text.contains("topic 1 ") && short.text.contains("on day 1"), short.text)
        XCTAssertLessThanOrEqual(DigestShortening.fit(digest, to: 20).text.count, 20)

        // Risk that isn't named as such, and the word that denies it, in the digest's own order.
        let denied = (["- She denied:", "- wanting to die", "**Themes:**"] + topics).joined(separator: "\n")
        XCTAssertTrue(DigestShortening.fit(denied, to: 100).text.hasPrefix("- She denied:\n- wanting to die\n**Themes:**\n"))
        let late = (topics + ["- Said she wanted to kill herself in May [40:00–49:00]", "- Sleep diary"]).joined(separator: "\n")
        XCTAssertTrue(DigestShortening.fit(late, to: 200).text.contains("…\n- Said she wanted to kill herself in May"))
        // Written as one paragraph: the part around the risk is kept, and marked at both ends.
        let paragraph = String(repeating: "They spoke about work. ", count: 20) + "She denied SI. " + String(repeating: "Then the garden. ", count: 20)
        let part = DigestShortening.fit(paragraph, to: 150)
        XCTAssertLessThanOrEqual(part.text.count, 150)
        XCTAssertTrue(part.text.hasPrefix("…") && part.text.contains("She denied SI."), part.text)

        // A long-session note or answer shortens the same way.
        let shortened = LongSessionNote.fit(digest, to: 300)
        XCTAssertTrue(shortened.shortened)
        XCTAssertLessThanOrEqual(shortened.text.count, 300)
        XCTAssertTrue(shortened.text.contains("thought of not waking up"), shortened.text)
    }

    func testCutDigestsKeepRiskInThePatientHistoryAndAreCounted() throws {
        let topics = (1...30).map { "- Talked about topic \($0) and the garden [0:00–9:30]" }.joined(separator: "\n")
        let days = [date(2026, 4, 10), date(2026, 1, 25), date(2026, 1, 15), date(2026, 1, 5)]
        let items = days.enumerated().map { index, day in
            PatientDigestMerger.DatedDigest(
                tag: "S\(index + 1)", date: day, folderName: "f\(index + 1)",
                digest: topics + "\n- Risk: denied any plan in session \(index + 1) [40:00–49:00]")
        }
        let plan = PatientDigestMerger.plan(digests: items, recentIndividualLimit: 1, characterBudget: 2_400)
        XCTAssertEqual(plan.digestSessionCount, 4)
        XCTAssertEqual(plan.cutSessionCount, 4)
        let text = (Array(plan.individualByDate.values) + plan.monthBlocks.map(\.text)).joined(separator: "\n")
        for number in 1...4 { XCTAssertTrue(text.contains("denied any plan in session \(number)"), text) }

        var coverage = TranscriptCoverage(transcriptSessions: 4, digestSessions: 4, monthMergedSessions: 3)
        coverage.layered = true
        coverage.cutDigestSessions = plan.cutSessionCount
        XCTAssertEqual(coverage.label, "Read: summaries of 4 sessions (3 merged by month, 4 cut short to fit)")

        let session = LocalToolSession(
            id: UUID(), tag: "S1", date: date(2026, 4, 10), folderName: "f4", transcript: "[00:01] You: Hi.",
            digest: SessionDigest(
                model: "m", promptVersion: Prompts.digestVersion, transcriptFingerprint: "fp",
                sections: [], sessionDigest: items[0].digest, createdAt: Date()),
            notes: "", comments: [])
        let looked = LocalToolScope(sessions: [session]).execute(LocalToolCall(tool: "get_digest", session: "S1"), maxCharacters: 400)
        XCTAssertLessThanOrEqual(looked.output.count, 400)
        XCTAssertTrue(looked.output.contains("denied any plan in session 1"), looked.output)
    }

    // MARK: - LocalToolScope execution & validation

    func testSearchToolFindsMatchesAndHonorsDateBounds() {
        let scope = LocalToolScope(sessions: sampleSessions())

        let hit = scope.execute(LocalToolCall(tool: "search", query: "Dana"))
        XCTAssertFalse(hit.isError)
        XCTAssertEqual(hit.readTranscriptTags, ["S1"])
        XCTAssertTrue(hit.output.contains("[S1]"))
        XCTAssertTrue(hit.output.contains("sister Dana"))
        XCTAssertNotNil(hit.stageTitle)

        let filteredOut = scope.execute(LocalToolCall(tool: "search", query: "Dana", from: "2026-01-01", to: "2026-02-01"))
        XCTAssertFalse(filteredOut.isError)
        XCTAssertTrue(filteredOut.output.contains("0 matches"))
        XCTAssertTrue(filteredOut.readTranscriptTags.isEmpty)
    }

    /// A date in the query leaves sessions out: the count says how many were searched, and when.
    func testASearchSaysHowManySessionsADateInItsQueryLeft() {
        let scope = LocalToolScope(sessions: sampleSessions())
        let range = "\(Citations.shortDate(date(2026, 1, 1))) to \(Citations.shortDate(date(2026, 1, 31)))"
        XCTAssertEqual(scope.execute(LocalToolCall(tool: "search", query: "Dana in January 2026")).output,
                       "Search for \"Dana in January 2026\": 0 matches across 1 session from \(range).")
        XCTAssertTrue(scope.execute(LocalToolCall(tool: "search", query: "Dana")).output.contains("in 1 of 2 sessions."))
    }

    /// With one session, a date in the question or the call is a topic, not a choice of sessions.
    func testASearchOfOneSessionIsNotFilteredByDate() {
        let march = sampleSessions()[0]
        let scope = LocalToolScope(sessions: [march])
        for call in [
            LocalToolCall(tool: "search", query: "Dana last week"),
            LocalToolCall(tool: "search", query: "Dana in January 2020"),
            LocalToolCall(tool: "search", query: "Dana", from: "2020-01-01", to: "2020-02-01"),
        ] {
            let outcome = scope.execute(call)
            XCTAssertFalse(outcome.isError)
            XCTAssertEqual(outcome.readTranscriptTags, ["S1"], outcome.output)
        }
        let several = LocalToolScope(sessions: sampleSessions())
        XCTAssertTrue(several.execute(LocalToolCall(tool: "search", query: "Dana in January 2020")).output.contains("0 matches"),
                      "across sessions a date still picks them")
    }

    func testReadSectionExtractsRequestedTimeWindow() {
        let scope = LocalToolScope(sessions: sampleSessions())

        let section = scope.execute(LocalToolCall(tool: "read_section", session: "S1", start: "10:00", end: "15:00"))
        XCTAssertFalse(section.isError)
        XCTAssertEqual(section.readTranscriptTags, ["S1"])
        XCTAssertEqual(section.stageTitle, "Read S1 [10:00–15:00]")
        XCTAssertTrue(section.output.contains("sister Dana"))
        XCTAssertFalse(section.output.contains("magnesium"))
    }

    func testGetDigestReturnsStoredDigestOrNotesFallback() {
        let scope = LocalToolScope(sessions: sampleSessions())

        let d1 = scope.execute(LocalToolCall(tool: "get_digest", session: "[S1]"))
        XCTAssertFalse(d1.isError)
        XCTAssertEqual(d1.readDigestTags, ["S1"])
        XCTAssertTrue(d1.output.contains("Sister Dana visit"))
        XCTAssertTrue(d1.output.contains("Section details:"))

        let d2 = scope.execute(LocalToolCall(tool: "get_digest", session: "2"))
        XCTAssertFalse(d2.isError)
        XCTAssertTrue(d2.readDigestTags.isEmpty)
        XCTAssertTrue(d2.output.contains("January session note on breathing."))
    }

    func testListSessionsListsMetadataAndFiltersByDate() {
        let scope = LocalToolScope(sessions: sampleSessions())

        let all = scope.execute(LocalToolCall(tool: "list_sessions"))
        XCTAssertFalse(all.isError)
        XCTAssertEqual(all.stageTitle, "Listed 2 sessions")
        XCTAssertTrue(all.output.contains("[S1]"))
        XCTAssertTrue(all.output.contains("[S2]"))

        let janOnly = scope.execute(LocalToolCall(tool: "list_sessions", from: "2026-01-01", to: "2026-01-31"))
        XCTAssertFalse(janOnly.isError)
        XCTAssertEqual(janOnly.stageTitle, "Listed 1 session")
        XCTAssertTrue(janOnly.output.contains("[S2]"))
        XCTAssertFalse(janOnly.output.contains("[S1]"))
    }

    func testInvalidToolCallsAndBadArgumentsReturnErrorsWithoutCrashing() {
        let scope = LocalToolScope(sessions: sampleSessions())

        let unknown = scope.execute(LocalToolCall(tool: "delete_session", session: "S1"))
        XCTAssertTrue(unknown.isError)
        XCTAssertNil(unknown.stageTitle)
        XCTAssertTrue(unknown.output.contains("unknown tool"))

        let emptyQuery = scope.execute(LocalToolCall(tool: "search", query: "   "))
        XCTAssertTrue(emptyQuery.isError)
        XCTAssertTrue(emptyQuery.output.contains("non-empty \"query\""))

        let badSession = scope.execute(LocalToolCall(tool: "read_section", session: "S99"))
        XCTAssertTrue(badSession.isError)
        XCTAssertTrue(badSession.output.contains("valid \"session\""))

        let badTime = scope.execute(LocalToolCall(tool: "read_section", session: "S1", start: "15:00", end: "10:00"))
        XCTAssertTrue(badTime.isError)
        XCTAssertTrue(badTime.output.contains("must be >= start"))

        let badDate = scope.execute(LocalToolCall(tool: "search", query: "Dana", from: "not-a-date"))
        XCTAssertTrue(badDate.isError)
        XCTAssertTrue(badDate.output.contains("invalid \"from\" date"))

        let invertedDates = scope.execute(LocalToolCall(tool: "list_sessions", from: "2026-03-01", to: "2026-01-01"))
        XCTAssertTrue(invertedDates.isError)
        XCTAssertTrue(invertedDates.output.contains("must not be after"))
    }

    // MARK: - Parsing & Refinement Loop

    func testParseCallsHandlesValidJSONFencesAndMalformedReplies() {
        XCTAssertEqual(LocalToolLoop.parseCalls(""), [])
        XCTAssertEqual(LocalToolLoop.parseCalls("none"), [])
        XCTAssertEqual(LocalToolLoop.parseCalls(#"{"calls":[]}"#), [])

        let fenced = """
        ```json
        {"calls":[{"tool":"search","query":"Dana"},{"tool":"read_section","session":"S1","start":"10:00","end":"20:00"}]}
        ```
        """
        let parsed = LocalToolLoop.parseCalls(fenced)
        XCTAssertEqual(parsed, [
            LocalToolCall(tool: "search", query: "Dana"),
            LocalToolCall(tool: "read_section", session: "S1", start: "10:00", end: "20:00"),
        ])

        let broken = LocalToolLoop.parseCalls("{not valid json")
        XCTAssertEqual(broken, [LocalToolCall(tool: "invalid_json")])
    }

    func testParseCallsAcceptsPlainNumbersWhereTheGrammarWantsStrings() {
        // A model not held to the grammar, so a model may write seconds as a number.
        let numeric = LocalToolLoop.parseCalls(
            #"{"calls":[{"tool":"read_section","session":"S1","start":600,"end":900}]}"#
        )
        XCTAssertEqual(numeric, [LocalToolCall(tool: "read_section", session: "S1", start: "600", end: "900")])

        let whole = LocalToolLoop.parseCalls(#"{"tool":"read_section","session":1,"start":600.0,"end":"15:00"}"#)
        XCTAssertEqual(whole, [LocalToolCall(tool: "read_section", session: "1", start: "600", end: "15:00")])

        let fractional = LocalToolLoop.parseCalls(#"[{"tool":"read_section","session":"S1","start":600.9,"end":null}]"#)
        XCTAssertEqual(fractional, [LocalToolCall(tool: "read_section", session: "S1", start: "600", end: nil)])

        // Strings still decode as written, and a wrong kind of value is still not a plan.
        let strings = LocalToolLoop.parseCalls(#"{"calls":[{"tool":"read_section","session":"S1","start":"10:00"}]}"#)
        XCTAssertEqual(strings, [LocalToolCall(tool: "read_section", session: "S1", start: "10:00")])
        let boolean = LocalToolLoop.parseCalls(#"{"tool":"read_section","start":true}"#)
        XCTAssertEqual(boolean, [LocalToolCall(tool: "invalid_json")])
    }

    func testNumericStartAndEndReadTheSameSectionAsTheirTextForm() throws {
        let scope = LocalToolScope(sessions: sampleSessions())
        let calls = LocalToolLoop.parseCalls(
            #"{"calls":[{"tool":"read_section","session":"S1","start":720,"end":780}]}"#
        )
        XCTAssertEqual(calls.count, 1)
        let outcome = scope.execute(try XCTUnwrap(calls.first))
        XCTAssertFalse(outcome.isError, outcome.output)
        XCTAssertTrue(outcome.output.contains("sister Dana"))
        XCTAssertEqual(outcome.readTranscriptTags, ["S1"])

        let text = scope.execute(LocalToolCall(tool: "read_section", session: "S1", start: "12:00", end: "13:00"))
        XCTAssertEqual(outcome.output, text.output)
    }

    func testLocalToolCallStillRoundTripsThroughCodable() throws {
        let call = LocalToolCall(tool: "search", query: "Dana", from: "2026-01-01")
        let data = try JSONEncoder().encode(call)
        XCTAssertEqual(try JSONDecoder().decode(LocalToolCall.self, from: data), call)
    }

    func testRefineRespectsEffortCallLimitsAndPassesGrammar() async throws {
        let scope = LocalToolScope(sessions: sampleSessions())
        let stub = ToolLoopStubAssistant()
        // Request 6 calls in round 1; Normal must cap at 4 calls in 1 round.
        stub.planReplies = [
            #"{"calls":[{"tool":"search","query":"Dana"},{"tool":"read_section","session":"S1","start":"00:00","end":"05:00"},{"tool":"read_section","session":"S1","start":"10:00","end":"15:00"},{"tool":"get_digest","session":"S1"},{"tool":"list_sessions"},{"tool":"search","query":"breathing"}]}"#,
            #"{"calls":[{"tool":"search","query":"breathing"}]}"#,
        ]
        let service = AssistantService(assistant: stub, model: "m")
        let builder = DigestBuilder(queue: InferenceQueue())
        var progress = AIRunProgress()

        let fastResult = try await LocalToolLoop.refine(
            question: "What happened with Dana?",
            initialContext: "Initial",
            scope: scope,
            effort: .fast,
            characterBudget: 6_000,
            service: service,
            builder: builder,
            live: { _, change in change(&progress) }
        )
        XCTAssertTrue(fastResult.outcomes.isEmpty)
        XCTAssertTrue(stub.recordedCalls.isEmpty)

        let normalResult = try await LocalToolLoop.refine(
            question: "What happened with Dana?",
            initialContext: "Initial",
            scope: scope,
            effort: .normal,
            characterBudget: 6_000,
            service: service,
            builder: builder,
            live: { _, change in change(&progress) }
        )
        XCTAssertEqual(normalResult.outcomes.count, 4, "Normal caps at 4 tool calls")
        XCTAssertEqual(stub.recordedCalls.count, 1, "Normal runs at most 1 planning round")
        XCTAssertEqual(stub.recordedCalls.first?.grammar, LocalToolLoop.grammar)
        XCTAssertTrue(normalResult.additionalContext.contains("sister Dana"))
        XCTAssertTrue(progress.completedStages.contains("Read S1 [10:00–15:00]"))
    }

    func testFocusRefineAllowsTwoRoundsUpToTenCalls() async throws {
        let scope = LocalToolScope(sessions: sampleSessions())
        let stub = ToolLoopStubAssistant()
        stub.planReplies = [
            #"{"calls":[{"tool":"list_sessions"},{"tool":"get_digest","session":"S1"}]}"#,
            #"{"calls":[{"tool":"read_section","session":"S1","start":"10:00","end":"15:00"}]}"#,
        ]
        let service = AssistantService(assistant: stub, model: "m")
        let builder = DigestBuilder(queue: InferenceQueue())
        var progress = AIRunProgress()

        let focusResult = try await LocalToolLoop.refine(
            question: "What did Dana ask for?",
            initialContext: "Initial",
            scope: scope,
            effort: .focus,
            characterBudget: 6_000,
            service: service,
            builder: builder,
            live: { _, change in change(&progress) }
        )
        XCTAssertEqual(stub.recordedCalls.count, 2, "Focus runs a second round when calls remain")
        XCTAssertEqual(focusResult.outcomes.count, 3)
        XCTAssertEqual(focusResult.readTranscriptTags, ["S1"])
        XCTAssertEqual(focusResult.readDigestTags, ["S1"])
    }

    /// The planning step sees the conversation like the answer does: the
    /// turns since the last summary as chat turns (`refine`), and before that
    /// the therapist's own messages and the summary.
    func testPlanningPromptCarriesTheEarlierConversation() {
        let history = [
            ChatMessage(role: .user, text: "Keep answers short."),
            ChatMessage(role: .summary, text: "Asked about Dana's loan [S1]."),
            ChatMessage(role: .user, text: "What did Dana ask for?"),
            ChatMessage(role: .assistant, text: "She asked to borrow money [S1]."),
            ChatMessage(role: .user, text: "And what did the client say back?"),
        ]
        let prompt = LocalToolLoop.planningPrompt(
            question: "And what did the client say back?",
            initialContext: "Initial",
            priorToolOutputs: [],
            remainingCalls: 2,
            history: history
        )
        XCTAssertTrue(prompt.contains("- Keep answers short."))
        XCTAssertTrue(prompt.contains("<summary>\nAsked about Dana's loan [S1].\n</summary>"))
        XCTAssertFalse(prompt.contains("She asked to borrow money"), "recent turns go in as chat turns")
        XCTAssertEqual(
            prompt.components(separatedBy: "And what did the client say back?").count - 1, 1,
            "the question appears once, on its own line"
        )
        XCTAssertEqual(PromptTurn.recent(history, question: "And what did the client say back?").count, 2)

        let first = LocalToolLoop.planningPrompt(
            question: "What did Dana ask for?",
            initialContext: "Initial",
            priorToolOutputs: [],
            remainingCalls: 2
        )
        XCTAssertFalse(first.contains("Summary of the earlier conversation"))
    }

    func testRefineShowsThePlanningCallTheEarlierTurns() async throws {
        let scope = LocalToolScope(sessions: sampleSessions())
        let stub = ToolLoopStubAssistant()
        stub.planReplies = [#"{"calls":[]}"#]
        let service = AssistantService(assistant: stub, model: "m")
        let builder = DigestBuilder(queue: InferenceQueue())
        var progress = AIRunProgress()
        let history = [
            ChatMessage(role: .user, text: "What did Dana ask for?"),
            ChatMessage(role: .assistant, text: "She asked to borrow money [S1]."),
            ChatMessage(role: .user, text: "And what did the client say back?"),
        ]

        _ = try await LocalToolLoop.refine(
            question: "And what did the client say back?",
            initialContext: "Initial",
            scope: scope,
            effort: .normal,
            characterBudget: 6_000,
            history: history,
            service: service,
            builder: builder,
            live: { _, change in change(&progress) }
        )

        let planning = stub.prompts.filter { $0.contains("Available read-only tools:") }
        XCTAssertEqual(planning.count, 1)
        XCTAssertTrue(planning[0].contains("She asked to borrow money [S1]."))
    }

    // MARK: - LongSessionChat & PatientChatAnswer

    func testLongSessionChatUsesDigestSearchAndToolsWhenOverBudget() async throws {
        let lines = (0..<360).map { i -> String in
            let stamp = String(format: "[%02d:%02d]", (i * 20) / 60, (i * 20) % 60)
            if i == 240 {
                return "\(stamp) Client: My sister Dana asked to borrow five hundred dollars."
            }
            return "\(stamp) You: Tell me more about topic \(i) and how the week went with work and family."
        }.joined(separator: "\n")

        let stub = ToolLoopStubAssistant()
        stub.planReplies = [
            #"{"calls":[{"tool":"read_section","session":"S1","start":"79:00","end":"81:00"}]}"#
        ]
        var service = AssistantService(assistant: stub, model: "m")
        service.budget = ContextBudget(tokens: 8_192)
        let stored = SessionDigest(
            model: "m",
            promptVersion: Prompts.digestVersion,
            transcriptFingerprint: NoteFreshness.fingerprint(of: lines),
            sections: [.init(start: 0, end: 7200, digest: "part 1")],
            sessionDigest: "[00:00–120:00] Mentioned sister Dana around minute 80.",
            createdAt: Date()
        )

        var reportedCoverage: String?
        var progress = AIRunProgress()
        let stream = LongSessionChat.stream(
            transcript: lines,
            history: [],
            question: "How much money did Dana ask to borrow?",
            effort: .normal,
            sessionID: UUID(),
            service: service,
            builder: DigestBuilder(queue: InferenceQueue()),
            loadDigest: { stored },
            saveDigest: { _ in },
            live: { _, change in change(&progress) },
            coverage: { reportedCoverage = $0 }
        )
        var snapshots: [String] = []
        for try await snap in stream { snapshots.append(snap) }

        XCTAssertEqual(snapshots.last, "FINAL ANSWER")
        let coverage = try XCTUnwrap(reportedCoverage)
        XCTAssertTrue(coverage.contains("1 follow-up lookup"))
        XCTAssertTrue(coverage.contains("· Normal."))
        XCTAssertTrue(progress.completedStages.contains(where: { $0.hasPrefix("Searched session") }))
        XCTAssertTrue(progress.completedStages.contains("Read S1 [1:19:00–1:21:00]"))
    }

    /// "Last week" and "in March" are what was talked about in the open session,
    /// so an older session is still searched for them.
    func testLongSessionChatSearchesWhateverDateTheQuestionNames() async throws {
        let lines = (0..<360).map { i -> String in
            let stamp = String(format: "[%02d:%02d]", (i * 20) / 60, (i * 20) % 60)
            if i == 240 { return "\(stamp) Client: My sister Dana is moving in March." }
            return "\(stamp) You: Tell me more about topic \(i) and how the week went with work and family."
        }.joined(separator: "\n")
        let stored = SessionDigest(
            model: "m", promptVersion: Prompts.digestVersion, transcriptFingerprint: NoteFreshness.fingerprint(of: lines),
            sections: [.init(start: 0, end: 7200, digest: "part 1")],
            sessionDigest: "[00:00–120:00] Family.", createdAt: Date())
        var service = AssistantService(assistant: ToolLoopStubAssistant(), model: "m")
        service.budget = ContextBudget(tokens: 8_192)

        for question in ["What did she say about Dana last week?", "What happened in March?"] {
            var progress = AIRunProgress()
            let stream = LongSessionChat.stream(
                transcript: lines,
                history: [],
                question: question,
                effort: .fast,
                sessionID: UUID(),
                sessionDate: date(2020, 6, 10),
                service: service,
                builder: DigestBuilder(queue: InferenceQueue()),
                loadDigest: { stored },
                saveDigest: { _ in },
                live: { _, change in change(&progress) },
                coverage: { _ in }
            )
            for try await _ in stream {}
            XCTAssertTrue(progress.completedStages.contains("Searched session · 1 matching passage"),
                          "\(question): \(progress.completedStages)")
        }
    }

    /// A long session's answer gets the lines with risk wording whatever is asked,
    /// in the session's order, and the prompt says what the passages are.
    func testLongSessionChatReadsTheRiskLinesInOrder() async throws {
        let lines = (0..<360).map { i -> String in
            let stamp = String(format: "[%02d:%02d]", (i * 20) / 60, (i * 20) % 60)
            switch i {
            case 100: return "\(stamp) Call audio: Nothing about risk or safety here."
            case 240: return "\(stamp) You: Any thoughts of hurting yourself?"
            case 241: return "\(stamp) Call audio: No, not since the spring."
            case 300: return "\(stamp) Call audio: The risk at work is the deadline, a safety audit."
            default: return "\(stamp) You: Tell me more about topic \(i) and how the week went with work and family."
            }
        }.joined(separator: "\n")
        let stored = SessionDigest(
            model: "m", promptVersion: Prompts.digestVersion, transcriptFingerprint: NoteFreshness.fingerprint(of: lines),
            sections: [.init(start: 0, end: 7200, digest: "part 1")],
            sessionDigest: "[00:00–120:00] Family.", createdAt: Date())

        func system(_ question: String, phrases: [String]) async throws -> String {
            let stub = ToolLoopStubAssistant()
            var service = AssistantService(assistant: stub, model: "m")
            service.budget = ContextBudget(tokens: 8_192)
            let stream = LongSessionChat.stream(
                transcript: lines, history: [], question: question, effort: .fast, riskPhrases: phrases, sessionID: UUID(),
                service: service, builder: DigestBuilder(queue: InferenceQueue()),
                loadDigest: { stored }, saveDigest: { _ in }, live: { _, _ in }, coverage: { _ in })
            for try await _ in stream {}
            return try XCTUnwrap(stub.systems.last)
        }

        let asked = try await system("Were there any risk or safety concerns?", phrases: LongSessionNote.defaultRiskPhrases)
        let first = try XCTUnwrap(asked.range(of: "Nothing about risk or safety here."))
        let question = try XCTUnwrap(asked.range(of: "Any thoughts of hurting yourself?"))
        let denial = try XCTUnwrap(asked.range(of: "No, not since the spring."))
        let last = try XCTUnwrap(asked.range(of: "a safety audit."))
        XCTAssertLessThan(first.lowerBound, question.lowerBound)
        XCTAssertLessThan(question.lowerBound, denial.lowerBound)
        XCTAssertLessThan(denial.lowerBound, last.lowerBound)
        XCTAssertTrue(asked.contains(Prompts.longSessionChatPreface))
        XCTAssertFalse(asked.contains(Prompts.longSessionPreface))
        XCTAssertTrue(asked.contains("say you don't see it in the parts of this session you were given"))

        // Nothing matches: the start of the session, and the risk lines still.
        let unmatched = try await system("Zeppelin?", phrases: LongSessionNote.defaultRiskPhrases)
        XCTAssertTrue(unmatched.contains("Tell me more about topic 0 and"))
        XCTAssertTrue(unmatched.contains("Any thoughts of hurting yourself?"))
        let cleared = try await system("Zeppelin?", phrases: [])
        XCTAssertFalse(cleared.contains("Any thoughts of hurting yourself?"), "the therapist's own list decides")
    }

    /// A long-session chat that builds the digest inline keeps each section
    /// summary in the session's section cache; the next one reads them back.
    func testLongSessionChatInlineDigestUsesTheSectionCache() async throws {
        let lines = (0..<360).map { i -> String in
            let stamp = String(format: "[%02d:%02d]", (i * 20) / 60, (i * 20) % 60)
            return "\(stamp) You: Tell me more about topic \(i) and how the week went with work and family."
        }.joined(separator: "\n")
        var saved: [String: String] = [:]
        let access = SectionCacheAccess(load: { saved }, save: { saved = $0 })

        func ask() async throws -> [String] {
            let stub = ToolLoopStubAssistant()
            var service = AssistantService(assistant: stub, model: "m")
            service.budget = ContextBudget(tokens: 8_192)
            let stream = LongSessionChat.stream(
                transcript: lines,
                history: [],
                question: "What came up about work?",
                effort: .normal,
                sessionID: UUID(),
                service: service,
                builder: DigestBuilder(queue: InferenceQueue()),
                loadDigest: { nil },
                saveDigest: { _ in },
                sectionCache: access,
                live: { _, _ in },
                coverage: { _ in }
            )
            for try await _ in stream {}
            return stub.prompts
        }

        let first = try await ask()
        let sectionCalls = first.filter { $0.contains("Transcript section") }.count
        XCTAssertGreaterThan(sectionCalls, 1)
        XCTAssertEqual(saved.count, sectionCalls)

        let second = try await ask()
        XCTAssertFalse(second.contains { $0.contains("Transcript section") }, "every section comes from the cache")
        XCTAssertTrue(second.contains { $0.contains("Below are digest notes") }, "only the merge runs again")
    }

    func testPatientChatAnswerRefinesPartialContextAndUpdatesCoverage() async throws {
        let stub = ToolLoopStubAssistant()
        stub.planReplies = [
            #"{"calls":[{"tool":"read_section","session":"S1","start":"10:00","end":"15:00"},{"tool":"get_digest","session":"S1"}]}"#
        ]
        var service = AssistantService(assistant: stub, model: "m")
        service.budget = ContextBudget(tokens: 16_384)

        let initialCoverage = TranscriptCoverage(
            transcriptSessions: 2,
            sessionsWithPassages: 0,
            notesSessions: 1,
            searched: true,
            wholeTranscripts: false
        )
        let context = PatientContext(
            text: "===== Session [S1] March 15, 2026 =====\nTherapist note for S1.",
            sources: [CitationSource(tag: "S1", date: date(2026, 3, 15), folderName: "f1")],
            coverage: initialCoverage
        )

        var reportedCoverages: [TranscriptCoverage] = []
        var progress = AIRunProgress()
        let stream = PatientChatAnswer.stream(
            context: context,
            history: [],
            question: "What happened when Dana called?",
            effort: .normal,
            totalBudget: 12_000,
            scope: { self.LocalToolScopeForSample() },
            service: service,
            builder: DigestBuilder(queue: InferenceQueue()),
            live: { _, change in change(&progress) },
            onCoverage: { reportedCoverages.append($0) }
        )
        var snapshots: [String] = []
        for try await snap in stream { snapshots.append(snap) }

        XCTAssertEqual(snapshots.last, "FINAL ANSWER")
        let finalCoverage = try XCTUnwrap(reportedCoverages.last)
        XCTAssertEqual(finalCoverage.effort, .normal)
        // The context held no transcript of S1; the lookup read it.
        XCTAssertEqual(finalCoverage.sessionsWithPassages, 0)
        XCTAssertEqual(finalCoverage.lookupTags, ["S1"])
        XCTAssertEqual(finalCoverage.digestSessions, 1)
        XCTAssertTrue(try XCTUnwrap(finalCoverage.label).hasSuffix("· Normal"))
        XCTAssertTrue(progress.completedStages.contains("Searched 2 sessions · 0 matches"))
        XCTAssertEqual(progress.steps, PatientAskSteps(effort: .normal, layered: true).writing, "the bar ends on writing the answer")
        XCTAssertTrue(progress.completedStages.contains("Read S1 [10:00–15:00]"))
        XCTAssertTrue(progress.completedStages.contains("Read digest for S1"))
    }

    /// Whole transcripts skip the lookups but still show the run's stages:
    /// what was gathered, then reading (with its token estimate) and writing.
    func testPatientChatAnswerWithWholeTranscriptsShowsItsStages() async throws {
        let stub = ToolLoopStubAssistant()
        var service = AssistantService(assistant: stub, model: "m")
        service.budget = ContextBudget(tokens: 16_384)
        var coverage = TranscriptCoverage(
            transcriptSessions: 2, sessionsWithPassages: 2, mentions: 2, searched: true, wholeTranscripts: true, fullTexts: true)
        coverage.searchTerms = ["michaels", "dream"]
        coverage.sessionsWithMentions = 2
        let context = PatientContext(
            text: "===== Session [S1] March 15, 2026 =====\n[0:10] C: Michaels dream is to sail.",
            sources: [CitationSource(tag: "S1", date: date(2026, 3, 15), folderName: "f1")],
            coverage: coverage
        )
        var progress = AIRunProgress()
        let stream = PatientChatAnswer.stream(
            context: context, history: [], question: "whats michaels dream", effort: .normal, totalBudget: 12_000,
            scope: { self.LocalToolScopeForSample() },
            service: service,
            builder: DigestBuilder(queue: InferenceQueue()),
            live: { _, change in change(&progress) },
            onCoverage: { _ in }
        )
        var last = ""
        for try await snap in stream { last = snap }
        // Let the stage's queued progress updates land.
        for _ in 0..<5 { await Task.yield() }

        XCTAssertEqual(last, "FINAL ANSWER")
        XCTAssertFalse(stub.prompts.contains { $0.contains("Available read-only tools:") }, "no lookup round")
        XCTAssertTrue(progress.completedStages.contains("Gathered the full transcripts of 2 sessions"), "\(progress.completedStages)")
        XCTAssertEqual(progress.steps, PatientAskSteps(effort: .normal, layered: false).writing)
        XCTAssertEqual(progress.readTitle, "Reading what was gathered")
        XCTAssertEqual(progress.lead, "2 mentions, across 2 sessions", "what search found leads the status line")
        XCTAssertNotNil(progress.startedAt, "the elapsed time runs from the stage's start")
        XCTAssertNotNil(progress.firstTokenAt)
    }

    func testStoreLocalToolScopeIncludesPatientSessionsAndDigests() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ToolScope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root)
        let patient = try store.createPatient(name: "Dana Cole")
        let s = try store.createSession(for: patient, on: date(2026, 3, 15))
        let transcript = "[00:10] Client: We talked about the boundary with my sister."
        try store.saveTranscript(transcript, for: patient, session: s)
        let digest = SessionDigest(
            model: "m",
            promptVersion: Prompts.digestVersion,
            transcriptFingerprint: NoteFreshness.fingerprint(of: transcript),
            sections: [.init(start: 0, end: 60, digest: "Sister boundary")],
            sessionDigest: "Discussed sister boundary.",
            createdAt: Date()
        )
        try store.saveDigest(digest, for: patient, session: s)

        let scope = store.localToolScope(for: patient)
        XCTAssertEqual(scope.sessions.count, 1)
        XCTAssertEqual(scope.sessions.first?.tag, "S1")
        XCTAssertEqual(scope.sessions.first?.digest?.sessionDigest, "Discussed sister boundary.")
    }

    /// The tools read one patient's sessions and nothing else: another
    /// patient's sessions are not in the scope, and no tool name reaches them.
    func testToolScopeIsThisPatientsOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ToolScope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root)
        let dana = try store.createPatient(name: "Dana Cole")
        let other = try store.createPatient(name: "Robin Hale")
        let mine = try store.createSession(for: dana, on: date(2026, 3, 15))
        try store.saveTranscript("[00:10] Client: My sister called.", for: dana, session: mine)
        let theirs = try store.createSession(for: other, on: date(2026, 3, 16))
        try store.saveTranscript("[00:10] Client: OTHER-PATIENT-SECRET about my sister.", for: other, session: theirs)

        let scope = store.localToolScope(for: dana)
        XCTAssertEqual(scope.sessions.map(\.tag), ["S1"])
        for call in [
            LocalToolCall(tool: "search", query: "sister"),
            LocalToolCall(tool: "list_sessions"),
            LocalToolCall(tool: "read_section", session: "S2", start: "0:00"),
            LocalToolCall(tool: "get_digest", session: "S2"),
        ] {
            XCTAssertFalse(scope.execute(call).output.contains("OTHER-PATIENT-SECRET"), call.tool)
        }
    }

    /// The model's tools only read: the tool loop and everything that builds
    /// prompts hold no store, delete nothing and make no network call, so a
    /// model can't change a record or send anything. (The one write nearby is
    /// the app caching a digest it built, through a closure the caller passes.)
    func testModelPathsCannotWriteOrReachTheNetwork() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "Sources/App/Services/Digest/LocalToolLoop.swift",
            "Sources/App/Services/Digest/LongSessionNote.swift",
            "Sources/App/Services/Digest/PatientZoom.swift",
            "Sources/App/Services/Integrations/AssistantService.swift",
            "Sources/App/Services/Prompts.swift",
            "Sources/App/Services/Prompts+Digest.swift",
            "Sources/App/Services/Prompts+Search.swift",
            "Sources/App/Services/PromptTurn.swift",
            "Sources/App/Services/TherapistInput.swift",
            "Sources/App/Services/UntrustedText.swift",
            "Sources/App/Services/Llama/LlamaAssistant.swift",
            "Sources/App/Services/Llama/LlamaEngine.swift",
            "Sources/App/Services/Llama/LlamaPrompt.swift",
        ]
        for path in files {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            for banned in ["URLSession", "URLRequest", "NWConnection", "Store(", ": Store", "removeItem(", ".write(to:",
                           "delete("] {
                XCTAssertFalse(source.contains(banned), "\(banned) in \(path)")
            }
        }
    }

    // MARK: - Pressure tests

    func testModelWrittenTimesThatOverflowAreRejectedNotTrapped() {
        XCTAssertNil(LocalToolScope.parseSeconds("153722867280912931:00"))
        XCTAssertNil(LocalToolScope.parseSeconds("2562047788015216:00:00"))
        XCTAssertEqual(LocalToolScope.parseSeconds("1:02:03"), 3723)

        let scope = LocalToolScope(sessions: sampleSessions())
        let overflowing = scope.execute(LocalToolCall(tool: "read_section", session: "S1", start: "153722867280912931:00"))
        XCTAssertTrue(overflowing.isError)
        XCTAssertTrue(overflowing.output.contains("invalid \"start\""))

        // A start near Int.max with no end used to trap computing the default end.
        let huge = scope.execute(LocalToolCall(tool: "read_section", session: "S1", start: "9223372036854775807"))
        XCTAssertFalse(huge.isError)
        XCTAssertTrue(huge.output.contains("No transcript lines in S1"))
    }

    func testSearchToolShowsTheMatchingNoteParagraph() {
        let session = LocalToolSession(
            id: UUID(), tag: "S1", date: date(2026, 3, 15), folderName: "f", transcript: "", digest: nil,
            notes: "Opening thoughts.\n\nTalked through the move to Denver.\nPacking starts next week.\n\nUnrelated closing line.",
            comments: []
        )
        let outcome = LocalToolScope(sessions: [session]).execute(LocalToolCall(tool: "search", query: "Denver"))
        XCTAssertFalse(outcome.isError)
        XCTAssertTrue(outcome.output.contains("Talked through the move to Denver."), outcome.output)
        XCTAssertTrue(outcome.output.contains("Packing starts next week."), outcome.output)
        XCTAssertFalse(outcome.output.contains("Unrelated closing line."))
        XCTAssertTrue(outcome.readTranscriptTags.isEmpty, "a note is not a transcript passage")
    }

    func testParagraphFollowsTheIndexSplit() {
        XCTAssertEqual(LocalToolScope.paragraph(in: "a\nb\n \nc", from: 0), "a\nb")
        XCTAssertEqual(LocalToolScope.paragraph(in: "a\nb\n \nc", from: 3), "c")
        XCTAssertEqual(LocalToolScope.paragraph(in: "a", from: 5), "")
    }

    func testRefineLeavesOutALookupThatDidNotFitTheBudget() async throws {
        let transcript = (0..<40)
            .map { "[00:\(String(format: "%02d", $0))] Client: Sentence \($0) about the garden, the weather and work." }
            .joined(separator: "\n")
        let scope = LocalToolScope(sessions: [LocalToolSession(
            id: UUID(), tag: "S1", date: date(2026, 3, 15), folderName: "f",
            transcript: transcript, digest: nil, notes: "", comments: []
        )])
        let stub = ToolLoopStubAssistant()
        stub.planReplies = [#"{"calls":[{"tool":"read_section","session":"S1","start":"00:00","end":"10:00"}]}"#]
        let service = AssistantService(assistant: stub, model: "m")

        // 210 characters left: each lookup is given at least 240, so this one comes back too big.
        let result = try await LocalToolLoop.refine(
            question: "What about the garden?",
            initialContext: "Initial",
            scope: scope,
            effort: .normal,
            characterBudget: 210,
            service: service,
            builder: DigestBuilder(queue: InferenceQueue()),
            live: { _, _ in }
        )
        let outcome = try XCTUnwrap(result.outcomes.first)
        XCTAssertGreaterThan(outcome.output.count + 2, 210)
        XCTAssertEqual(result.additionalContext, "", "an output over the budget must not reach the answer")
        XCTAssertTrue(result.readTranscriptTags.isEmpty, "nor be counted as read")
    }

    /// A tool search reads every session of the patient; the loop is main-actor
    /// code, so the lookup itself has to run detached.
    func testToolLookupsRunOffTheMainActor() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/Services/Digest/LocalToolLoop.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(source.contains("let outcome = scope.execute("))
        XCTAssertTrue(source.contains("let outcome = await Task.detached(priority: .userInitiated) {\n                    scope.execute(call, maxCharacters: perCallBudget)"))
    }

    /// Focus asks for up to ten lookups and keeps room for all of them: each
    /// gets an even share of the reserve. (Each used to take up to 2,400, so the
    /// last ones found the room gone and were dropped.)
    func testFocusFitsEveryLookupItsReserveWasKeptFor() async throws {
        let lines = (0..<3_600).map { i in
            "[\(TranscriptTimeline.format(i * 2))] Client: Line \(i) of a long session about work, sleep and family."
        }
        let scope = LocalToolScope(sessions: [LocalToolSession(
            id: UUID(), tag: "S1", date: date(2026, 3, 15), folderName: "f",
            transcript: lines.joined(separator: "\n"), digest: nil, notes: "", comments: []
        )])
        let calls = (0..<10).map { k in
            #"{"tool":"read_section","session":"S1","start":"\#(k * 10):00","end":"\#(k * 10 + 9):59"}"#
        }
        let stub = ToolLoopStubAssistant()
        stub.planReplies = ["{\"calls\":[" + calls.joined(separator: ",") + "]}"]
        let reserve = AnswerEffort.focus.lookupReserve(total: 80_000)

        let result = try await LocalToolLoop.refine(
            question: "How was sleep?",
            initialContext: "Initial",
            scope: scope,
            effort: .focus,
            characterBudget: reserve,
            service: AssistantService(assistant: stub, model: "m"),
            builder: DigestBuilder(queue: InferenceQueue()),
            live: { _, _ in }
        )
        XCTAssertEqual(result.outcomes.count, 10)
        XCTAssertEqual(result.additionalContext.components(separatedBy: "Transcript S1 (").count - 1, 10, "every lookup reached the answer")
    }

    // MARK: - Citations from lookups

    func testRefineReturnsTheSessionsItReadAsCitationSources() async throws {
        let scope = LocalToolScope(sessions: sampleSessions())
        let stub = ToolLoopStubAssistant()
        // list_sessions names every tag but shows no session's material, so it is no source.
        stub.planReplies = [#"{"calls":[{"tool":"read_section","session":"S2","start":"00:00","end":"10:00"},{"tool":"list_sessions"}]}"#]
        let service = AssistantService(assistant: stub, model: "m")

        let result = try await LocalToolLoop.refine(
            question: "How was work?",
            initialContext: "Initial",
            scope: scope,
            effort: .normal,
            characterBudget: 6_000,
            service: service,
            builder: DigestBuilder(queue: InferenceQueue()),
            live: { _, _ in }
        )
        XCTAssertEqual(result.outcomes.count, 2)
        XCTAssertEqual(result.sources, [CitationSource(tag: "S2", date: date(2026, 1, 10), folderName: "2026-01-10_10-00")])
    }

    func testACommentFoundBySearchIsASourceButNotATranscriptRead() {
        // Only S1's margin comment says "boundary".
        let outcome = LocalToolScope(sessions: sampleSessions()).execute(LocalToolCall(tool: "search", query: "boundary"))
        XCTAssertFalse(outcome.isError)
        XCTAssertTrue(outcome.output.contains("boundary progress"), outcome.output)
        XCTAssertEqual(outcome.sourceTags, ["S1"])
        XCTAssertTrue(outcome.readTranscriptTags.isEmpty)
    }

    /// A session read only through a lookup ([S2] here) used to stay a raw tag in
    /// the answer and be missing from the Sources footer, and the coverage line
    /// counted lookups by number rather than by session.
    func testALookupOnlySessionIsCitableAndEachSessionIsCountedOnce() async throws {
        let stub = ToolLoopStubAssistant()
        stub.planReplies = [
            #"{"calls":[{"tool":"read_section","session":"S1","start":"10:00","end":"15:00"},{"tool":"read_section","session":"S2","start":"00:00","end":"10:00"},{"tool":"get_digest","session":"S1"}]}"#
        ]
        stub.answerReply = "Dana called [S1]; work was intense [S2]."
        var service = AssistantService(assistant: stub, model: "m")
        service.budget = ContextBudget(tokens: 16_384)

        let initialCoverage = TranscriptCoverage(
            transcriptSessions: 2,
            sessionsWithPassages: 1,
            searched: true,
            passageTags: ["S1"]
        )
        let context = PatientContext(
            text: "===== Session [S1] March 15, 2026 =====\n[12:15] Client: My sister Dana called on Tuesday night.",
            sources: [CitationSource(tag: "S1", date: date(2026, 3, 15), folderName: "2026-03-15_10-00")],
            coverage: initialCoverage
        )

        var reportedCoverages: [TranscriptCoverage] = []
        var reportedSources: [CitationSource] = []
        let stream = PatientChatAnswer.stream(
            context: context,
            history: [],
            question: "What happened when Dana called, and how was work?",
            effort: .normal,
            totalBudget: 12_000,
            scope: { self.LocalToolScopeForSample() },
            service: service,
            builder: DigestBuilder(queue: InferenceQueue()),
            live: { _, _ in },
            onCoverage: { reportedCoverages.append($0) },
            onSources: { reportedSources = $0 }
        )
        var answer = ""
        for try await snap in stream { answer = snap }

        XCTAssertEqual(reportedSources.map(\.tag), ["S1", "S2"])
        let shown = Citations.decorate(answer: answer, sources: reportedSources)
        XCTAssertFalse(shown.contains("[S2]"), shown)
        XCTAssertTrue(shown.hasSuffix("Sources: March 15, 2026; January 10, 2026"), shown)

        let coverage = try XCTUnwrap(reportedCoverages.last)
        XCTAssertEqual(coverage.sessionsWithPassages, 1, "S1's transcript was already in the context")
        XCTAssertEqual(coverage.lookupTags, ["S2"])
        XCTAssertEqual(coverage.digestSessions, 1)
        XCTAssertTrue(try XCTUnwrap(coverage.label).contains("follow-up lookups in the transcripts of 1 more session ·"))
    }

    // MARK: - Zoom levels

    /// What a question costs in model calls depends on the effort, not on how
    /// many sessions the patient has: gathering is search and stored summaries.
    func testModelCallsPerQuestionDoNotGrowWithTheHistory() async throws {
        for sessionCount in [25, 100] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ZoomCalls-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = Store(root: root)
            let patient = try store.createPatient(name: "Dana Cole")
            let calendar = Calendar(identifier: .gregorian)
            for s in 0..<sessionCount {
                let day = calendar.date(byAdding: .day, value: 7 * s, to: date(2024, 1, 1))!
                let session = try store.createSession(for: patient, on: day)
                var lines = (0..<60).map { "[\(String(format: "%02d", $0)):00] Client: Session \(s) line \($0) about work and sleep." }
                if s % 10 == 3 { lines[30] = "[30:00] Client: The kayaking trip came up again." }
                try store.saveTranscript(lines.joined(separator: "\n"), for: patient, session: session)
            }
            let cases: [(AnswerEffort, Int)] = [(.fast, 1), (.normal, 2), (.focus, 3)]
            for (effort, expected) in cases {
                let stub = ToolLoopStubAssistant()
                stub.planReplies = [#"{"calls":[{"tool":"read_section","session":"S1","start":"00:00","end":"10:00"}]}"#]
                var service = AssistantService(assistant: stub, model: "m")
                service.budget = ContextBudget(tokens: 8_192)
                let question = "When did kayaking come up?"
                let total = service.patientContextCharacters(history: [], question: question)
                let context = store.gatherCitedPatientContext(
                    for: patient, relevantTo: question,
                    characterBudget: PatientChatAnswer.initialContextBudget(for: effort, totalBudget: total)
                )
                XCTAssertTrue(context.coverage.layered)
                let stream = PatientChatAnswer.stream(
                    context: context,
                    history: [],
                    question: question,
                    effort: effort,
                    totalBudget: total,
                    scope: { store.localToolScope(for: patient) },
                    service: service,
                    builder: DigestBuilder(queue: InferenceQueue()),
                    live: { _, _ in },
                    onCoverage: { _ in }
                )
                for try await _ in stream {}
                XCTAssertEqual(stub.prompts.count, expected, "\(effort) at \(sessionCount) sessions")
            }
        }
    }

    func testThePlannerIsToldToOpenThePartsSearchPointsAt() {
        let prompt = LocalToolLoop.planningPrompt(question: "Q", initialContext: "CTX", priorToolOutputs: [], remainingCalls: 2)
        XCTAssertTrue(prompt.contains("If the material lists \"Where search points\""))
        XCTAssertTrue(prompt.contains("use read_section with the session and times given there"))
    }

    private func LocalToolScopeForSample() -> LocalToolScope {
        LocalToolScope(sessions: sampleSessions())
    }
}
