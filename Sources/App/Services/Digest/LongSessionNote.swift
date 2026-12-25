import Foundation
import os

/// Writes a progress note for a session too long to send whole (#286). When the
/// transcript and prompt fit the budget, the note is written exactly as before.
/// When they don't, the model gets the session digest (the whole session,
/// summarized, built here if missing or stale) plus passages of the original
/// transcript: lines about risk first, then lines found for each part of the
/// note, so quotes, risk statements and denials come from the words spoken and
/// not only from a summary. What was actually sent is reported through
/// `coverage`; nothing is left out silently. Focus adds a last call that checks
/// the draft against those passages.
///
/// Runs inside the note's queue job, so the digest is built inline (not as
/// another queued job, which would wait on this one).
@MainActor
enum LongSessionNote {
    /// Characters kept free for the draft when a Focus check will follow it
    /// (at most a third of the material room).
    static let draftReserve = 8_000
    /// Room for the headings around the digest and passages, and the check's wrapper.
    static let headerReserve = 1_500
    /// Characters of passages set aside for risk lines before anything else.
    static let riskReserve = 3_000
    /// The least room for material, in characters: with less, the note is refused.
    static let materialFloor = 1_000
    /// Below this many characters of passages, Focus skips its check instead.
    static let passageFloor = 4_000
    /// The most of the material room the digest may take.
    static let digestShare = 2_500
    /// The most digest sections (about ten minutes each) any model reads whole:
    /// a small local model given a long transcript in one piece writes about
    /// only part of it, so past this it reads every section's digest and passages.
    static let wholeReadFloor = 3
    /// A model that keeps track of long transcripts reads whole up to about an
    /// hour at Normal; longer reads cost minutes of prefill a clinician waits on.
    static let wholeReadLarge = 6
    /// The most material a small model is given on the digest path, in
    /// characters, so a large window doesn't bury the section digests under passages.
    static let readRoom = 36_000
    /// The most material a large model is given on the digest path: about 32K
    /// tokens, half the largest window the app gives it, so its read stays in minutes.
    static let largeReadRoom = 96_000

    /// How a note reads the session.
    enum ReadPlan: Equatable {
        /// The whole transcript, word for word.
        case whole
        /// Every section's digest plus passages, in at most `room` characters.
        case digest(room: Int)
    }

    /// How a note reads a transcript of `sections` digest sections, given
    /// whether the whole transcript `fitsWhole` the budget, the `room` the budget
    /// leaves for material, whether the model `readsLongTranscripts`, and the effort.
    /// Small models, and Fast, keep the floor; a large model reads about an hour
    /// whole at Normal, and at Focus any length that fits.
    nonisolated static func readPlan(
        sections: Int, fitsWhole: Bool, room: Int, readsLongTranscripts: Bool, effort: AnswerEffort
    ) -> ReadPlan {
        let large = readsLongTranscripts && effort != .fast
        let wholeLimit = !large ? wholeReadFloor : effort == .focus ? Int.max : wholeReadLarge
        if fitsWhole && sections <= wholeLimit { return .whole }
        return .digest(room: min(room, large ? largeReadRoom : readRoom))
    }

    /// How the Focus check ended.
    enum CheckOutcome: Equatable {
        case ran, noRoom, tooLong, failed, incomplete, alteredRisk, copiedSource, stopped

        var text: String {
            switch self {
            case .ran: return "Checked against the passages."
            case .noRoom: return "Not checked: not enough room for the check."
            case .tooLong: return "Not checked: the draft was too long to check."
            case .failed: return "The check didn't run (it failed), so this is the unchecked draft."
            case .incomplete: return "The check's result looked incomplete, so this is the unchecked draft."
            case .alteredRisk: return "The check's correction changed a risk statement, so it was skipped and this is the unchecked draft."
            case .copiedSource: return "The check returned the session material instead of a note, so this is the unchecked draft."
            case .stopped: return "Stopped before the check finished; this is the unchecked draft."
            }
        }
    }

    /// Added to the coverage line when the user stopped while the note was being written.
    static let stoppedEarlyText = "Stopped early: this note is only what was written before you stopped."

    /// Added to the coverage line when the note reached the most a reply may have.
    nonisolated static let cutOffText = "The note reached its length limit and is cut off at the end. "
        + "Regenerate it at a shorter Depth, or finish it by hand."

    /// Added to the coverage line when sentences past the depth's word ceiling were left out.
    nonisolated static func shortenedText(_ depth: AnswerDepth) -> String {
        "Shortened to about \(depth.summaryWordCeiling) words; what came after, often follow-ups, was left out."
    }

    /// The check stage's reading title; `NoteProgress` places the bar by it.
    static let checkTitle = "Checking"

    // MARK: - Run

    static func stream(
        format: ProgressNoteFormat,
        transcript: String,
        notes: String = "",
        comments: [SessionComment] = [],
        patientBackground: String = "",
        depth: AnswerDepth = .default,
        instructions: String? = nil,
        effort: AnswerEffort = .default,
        riskPhrases: [String],
        service: AssistantService,
        builder: DigestBuilder,
        sessionID: UUID,
        sessionDate: Date = Date(),
        folderName: String = "",
        loadDigest: @escaping () async -> SessionDigest?,
        saveDigest: @escaping (SessionDigest) throws -> Void,
        sectionCache: SectionCacheAccess? = nil,
        live: @escaping DigestBuilder.Live,
        coverage: @escaping (String) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        let notes = AIContextPolicy.notes(notes, for: .noteGeneration)
        let ending = NoteEnding()
        func say(_ line: String) {
            ending.coverage = line
            coverage(line)
        }
        // A Summary keeps to its depth's word range, unless the therapist's own
        // instructions say what to write. Either way the coverage line ends with
        // what the finished note leaves out.
        func held(_ written: AsyncThrowingStream<String, Error>) -> AsyncThrowingStream<String, Error> {
            guard format.sections.isEmpty, instructions == nil else {
                return disclosing(written, ending: ending, depth: depth, coverage: coverage)
            }
            let trimmed = SummaryLength.held(
                written, ceiling: depth.summaryWordCeiling, phrases: riskPhrases,
                onLeftOut: { ending.markShortened() })
            return disclosing(trimmed, ending: ending, depth: depth, coverage: coverage)
        }
        let fields: TherapistFields
        do {
            fields = try TherapistFields(
                notes: notes, comments: AssistantService.formatComments(comments), background: patientBackground,
                query: topics(for: format).joined(separator: " "), budget: service.budget)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        func prompt(_ material: SessionMaterial) -> String {
            Prompts.progressNote(
                format: format, material: material, notes: fields.notes, comments: fields.comments,
                patientBackground: fields.background,
                depth: depth, instructions: instructions, clientName: service.clientName)
        }
        let sectionLimit = TranscriptSections.maxCharacters(
            for: service.budget, systemPrompt: service.systemPrompt, clientName: service.clientName)
        // Room for material, after the instructions, the note's own wrapper and headings,
        // then in characters of this transcript's script.
        let available = service.budget.availableCharacters(
            reserving: ContextBudget.weightedLength(of: service.systemPrompt)
                + ContextBudget.weightedLength(of: prompt(.transcript(""))) + headerReserve)
        let total = ContextBudget.characters(fitting: available, like: transcript)
        let plan = readPlan(
            sections: TranscriptSections.split(transcript, maxCharacters: sectionLimit).count,
            fitsWhole: service.fits(prompt: prompt(.transcript(transcript))), room: total,
            readsLongTranscripts: service.readsLongTranscripts, effort: effort)
        guard case .digest(let planRoom) = plan else {
            say(([wholeCoverageLabel(totalLines: nonBlankLines(transcript).count, effort: effort)]
                + [fields.coverageNote].compactMap { $0 }).joined(separator: " "))
            return held(service.watched(by: ending.draft).streamDigest(
                prompt: prompt(.transcript(transcript)), task: .note, grammar: format.grammar))
        }
        // The instructions, background and comments have used the budget: a note
        // written now would rest on them and not on the session.
        guard available >= materialFloor else {
            let error = ContextBudgetError(minutes: service.budget.approximateMinutes)
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }

        return held(AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    let digest = try await currentDigest(
                        transcript: transcript, service: service, builder: builder, sessionID: sessionID,
                        load: loadDigest, save: saveDigest, sections: sectionCache, live: live)

                    let transcriptCopy = transcript
                    let flaggedCost = await offMain { strongCost(in: transcriptCopy, phrases: riskPhrases) }
                    try Task.checkCancellation()
                    // Never short of the risk lines.
                    var room = min(total, max(planRoom, flaggedCost + digestShare))
                    var checkReserve = 0
                    var plannedCheck: CheckOutcome?
                    if let cap = effort.materialCap(for: .note) {
                        // Fast: a compact prompt.
                        room = min(room, max(cap, flaggedCost + digestShare))
                    } else if effort.checksDraft(for: .note) {
                        let reserve = min(draftReserve, room / 3)
                        let digestSize = min(digest.sessionDigest.count, digestShare)
                        if room - reserve - digestSize < passageFloor {
                            plannedCheck = .noRoom
                        } else {
                            room = room - reserve
                            checkReserve = reserve
                        }
                    }
                    // Risk lines get their room first (every flagged line, then neighbours from
                    // `riskLimit`); the digest shrinks, or goes, to fit what is left.
                    let riskLimit = min(riskReserve, room / 3)
                    let strongBudget = min(flaggedCost, room * 2 / 3)
                    let (digestText, cut) = digestMaterial(
                        digest, room: room - strongBudget - riskLimit - Prompts.longSessionDigestOverhead)
                    let omitted = cut && digestText.isEmpty
                    let shortened = cut && !omitted
                    let limit = room - (digestText.isEmpty ? 0 : digestText.count + Prompts.longSessionDigestOverhead)
                    let found = await offMain {
                        passages(
                            in: transcriptCopy, format: format, limit: limit, riskLimit: riskLimit,
                            phrases: riskPhrases, strongBudget: strongBudget)
                    }
                    try Task.checkCancellation()
                    let totalLines = nonBlankLines(transcript).count
                    var lookups = 0
                    @MainActor func label(_ check: CheckOutcome?) -> String {
                        coverageLabel(
                            digestParts: digest.sections.count, digestShortened: shortened, digestOmitted: omitted,
                            passageLines: found.lineCount, totalLines: totalLines, effort: effort,
                            lookups: lookups, droppedRisk: found.droppedRisk,
                            digestIncomplete: digest.incomplete == true, check: check)
                            + (fields.coverageNote.map { " " + $0 } ?? "")
                    }
                    say(label(plannedCheck))

                    // Detailed or Focus: with every part's summary and the risk lines in, the
                    // model reads parts in full, in the room left over. The risk scan stays fixed.
                    var followUps = ""
                    if looksCloser(effort: effort, depth: depth) {
                        let base = Prompts.sessionMaterial(.excerpts(digest: digestText, passages: found.text))
                        let scope = LocalToolScope(sessions: [
                            LocalToolSession(
                                id: sessionID, tag: "S1", date: sessionDate, folderName: folderName,
                                transcript: transcript, digest: digest, notes: notes,
                                comments: AssistantService.formatComments(comments))
                        ])
                        let refinement = try await LocalToolLoop.refine(
                            question: lookupTask(format),
                            initialContext: base,
                            scope: scope,
                            effort: effort,
                            characterBudget: max(0, total - checkReserve - base.count - 80),
                            service: service,
                            builder: builder,
                            live: live)
                        if !refinement.additionalContext.isEmpty {
                            followUps = refinement.additionalContext
                            lookups = refinement.outcomes.filter { !$0.isError }.count
                            say(label(plannedCheck))
                        }
                    }
                    let material = SessionMaterial.excerpts(digest: digestText, passages: found.text, followUps: followUps)

                    // The draft, streamed into the pane as it is written.
                    let draftStats = StatsBox()
                    var drafter = service.watched(by: ending.draft)
                    let outer = drafter.report
                    drafter.report = { event in
                        if case .finished(let stats) = event { draftStats.value = stats }
                        outer?(event)
                    }
                    let draft = try await builder.runStage(
                        prompt(material), read: "Reading passages", write: "Writing the note", task: .note,
                        grammar: format.grammar,
                        service: drafter, live: live, onSnapshot: { continuation.yield($0) })
                    try Task.checkCancellation()

                    if effort.checksDraft(for: .note), plannedCheck == nil, !draft.isEmpty {
                        let outcome = await check(
                            draft: draft, material: material, format: format, phrases: riskPhrases, service: service,
                            builder: builder, live: live, accept: { continuation.yield($0) })
                        // The truncation notice judges the note's own read, not the check's. A new
                        // start time makes any late event from the check stage drop.
                        live(nil) { $0.stats = draftStats.value; $0.startedAt = Date() }
                        say(label(outcome))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        })
    }

    /// What is known of a note once it is written that its coverage line, said
    /// before the writing, can't say yet.
    private final class NoteEnding: @unchecked Sendable {
        /// How the draft's own call ended.
        let draft = ReplyLimitWatch()
        private let shortened = OSAllocatedUnfairLock(initialState: false)
        /// The coverage line as last reported. Only touched on the main actor.
        var coverage = ""

        /// Sentences past the depth's word ceiling were left out.
        func markShortened() { shortened.withLock { $0 = true } }

        /// The sentence to end the coverage line with, if the note leaves anything out.
        func disclosure(depth: AnswerDepth) -> String? {
            if shortened.withLock({ $0 }) { return LongSessionNote.shortenedText(depth) }
            return draft.reachedLimit ? LongSessionNote.cutOffText : nil
        }
    }

    /// Passes `written` on; once it has all arrived, reports the coverage line
    /// again with what the note leaves out, if anything.
    private static func disclosing(
        _ written: AsyncThrowingStream<String, Error>, ending: NoteEnding, depth: AnswerDepth,
        coverage: @escaping (String) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    for try await text in written { continuation.yield(text) }
                    if !Task.isCancelled, let left = ending.disclosure(depth: depth) {
                        coverage([ending.coverage, left].filter { !$0.isEmpty }.joined(separator: " "))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One call that corrects `draft` against `material`. The corrected note is
    /// handed to `accept` only if it looks complete; anything else keeps the draft.
    private static func check(
        draft: String, material: SessionMaterial, format: ProgressNoteFormat, phrases: [String],
        service: AssistantService, builder: DigestBuilder, live: @escaping DigestBuilder.Live, accept: (String) -> Void
    ) async -> CheckOutcome {
        let prompt = Prompts.noteCheck(draft: draft, material: material, clientName: service.clientName)
        guard service.fits(prompt: prompt) else { return .tooLong }
        let watch = ReplyLimitWatch()
        do {
            let corrected = try await builder.runStage(
                prompt, read: checkTitle, write: "Writing corrections", task: .note,
                grammar: format.grammar, service: service.watched(by: watch), live: live)
            // Still writing at the reply limit: the end of the correction is missing.
            if watch.reachedLimit { return .incomplete }
            if let why = rejection(corrected, draft: draft, format: format, phrases: phrases) { return why }
            accept(corrected)
            return .ran
        } catch is CancellationError {
            return .stopped
        } catch let error as URLError where error.code == .cancelled {
            return .stopped
        } catch {
            return .failed
        }
    }

    /// A corrected note is taken only if it is at least 60% as long as the draft,
    /// holds no transcript lines or material tags the draft didn't (so the source is
    /// never taken for a note), keeps every section heading line, and leaves
    /// risk statements alone: every
    /// draft sentence with a risk phrase must be in the correction word
    /// for word, in the same section, and the correction may add no such
    /// sentence of its own (so no flipped, dropped, moved or invented denial).
    nonisolated static func plausiblyComplete(
        _ corrected: String, draft: String, format: ProgressNoteFormat, phrases: [String]
    ) -> Bool {
        rejection(corrected, draft: draft, format: format, phrases: phrases) == nil
    }

    /// Why a corrected note is not taken, or nil if it is.
    nonisolated static func rejection(
        _ corrected: String, draft: String, format: ProgressNoteFormat, phrases: [String]
    ) -> CheckOutcome? {
        guard corrected.count * 10 >= draft.count * 6 else { return .incomplete }
        if copiesSource(corrected, draft: draft) { return .copiedSource }
        guard headingLines(draft, format).isSubset(of: headingLines(corrected, format)) else { return .incomplete }
        let matcher = RiskPhraseMatcher(phrases, in: .note)
        let before = Set(sentences(draft, format, matcher: nil))
        let after = Set(sentences(corrected, format, matcher: nil))
        if sentences(draft, format, matcher: matcher).contains(where: { !after.contains($0) }) { return .alteredRisk }
        if sentences(corrected, format, matcher: matcher).contains(where: { !before.contains($0) }) { return .alteredRisk }
        return nil
    }

    /// Whether `corrected` holds material the draft didn't: a material tag, or
    /// a time-stamped transcript line.
    private nonisolated static func copiesSource(_ corrected: String, draft: String) -> Bool {
        func marks(_ text: String) -> Int {
            let tags = UntrustedText.Kind.allCases.reduce(0) {
                $0 + text.lowercased().components(separatedBy: "<\($1.rawValue)>").count - 1
            }
            let lines = text.split(separator: "\n").filter {
                $0.trimmingCharacters(in: .whitespaces).range(of: #"^\[\d{1,3}:\d{2}(:\d{2})?\]"#, options: .regularExpression) != nil
            }.count
            return tags + lines
        }
        return marks(corrected) > marks(draft)
    }

    /// Which of the format's headings stand on a line of their own in `text`.
    private nonisolated static func headingLines(_ text: String, _ format: ProgressNoteFormat) -> Set<String> {
        let wanted = Set(format.sections.map { $0.heading.lowercased() })
        let marks = CharacterSet(charactersIn: "#*_: \t")
        return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: marks).lowercased() }.filter(wanted.contains))
    }

    /// The sentences of `text`, each tagged with the section it is in and
    /// whitespace-normalised; only those with a risk phrase if a `matcher` is given.
    private nonisolated static func sentences(_ text: String, _ format: ProgressNoteFormat, matcher: RiskPhraseMatcher?) -> [String] {
        let wanted = Set(format.sections.map { $0.heading.lowercased() })
        let marks = CharacterSet(charactersIn: "#*_: \t")
        var section = ""
        var out: [String] = []
        func add(_ piece: String) {
            var straight = piece
            for mark in ["\u{2018}", "\u{2019}", "\u{02BC}"] { straight = straight.replacingOccurrences(of: mark, with: "'") }
            let squashed = straight
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: "-*\u{2022} .!?"))
            guard !squashed.isEmpty else { return }
            if let matcher, matcher.firstMatch(in: squashed) == nil { return }
            out.append(section + "\u{1}" + squashed)
        }
        for line in text.split(separator: "\n") {
            if wanted.contains(line.trimmingCharacters(in: marks).lowercased()) {
                section = line.trimmingCharacters(in: marks).lowercased()
                continue
            }
            let chars = Array(line)
            var start = 0
            for (index, char) in chars.enumerated() where ".!?".contains(char) && (index + 1 == chars.count || chars[index + 1].isWhitespace) {
                add(String(chars[start...index]))
                start = index + 1
            }
            if start < chars.count { add(String(chars[start...])) }
        }
        return out
    }

    /// The stored digest if current, else one built now. A background build for
    /// the same session is cancelled first so the two don't both run.
    private static func currentDigest(
        transcript: String, service: AssistantService, builder: DigestBuilder, sessionID: UUID,
        load: () async -> SessionDigest?, save: (SessionDigest) throws -> Void,
        sections: SectionCacheAccess?, live: @escaping DigestBuilder.Live
    ) async throws -> SessionDigest {
        if let stored = await load() { return stored }
        let built = try await builder.buildInline(
            sessionID: sessionID, transcript: transcript, service: service, sections: sections,
            live: { started, change in
                live(started) {
                    change(&$0)
                    if !$0.readTitle.hasPrefix(DigestBuilder.activityTitle) { $0.readTitle = "\(DigestBuilder.activityTitle) · \($0.readTitle)" }
                }
            })
        // Failing to keep the digest must not fail the note.
        try? save(built)
        return built
    }

    /// Runs `work` off the main actor; cancelling the caller cancels it too.
    static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let task = Task.detached(operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private final class StatsBox: @unchecked Sendable {
        var value: AIRunStats?
    }

    /// Whether a long-session note reads parts in full after the summaries: at
    /// Depth Detailed or at Focus, never at Fast.
    nonisolated static func looksCloser(effort: AnswerEffort, depth: AnswerDepth) -> Bool {
        effort.maxToolCalls > 0 && (depth == .detailed || effort == .focus)
    }

    /// What the lookup planner is preparing for. A note covers the whole session, so
    /// close reads are spread over it, not drawn to one stretch.
    nonisolated static func lookupTask(_ format: ProgressNoteFormat) -> String {
        "Write a \(format.displayName) covering the whole session, start to end. The material has a "
            + "summary of every part. Read in full the parts whose summary is too thin to write from, "
            + "spread across the session so no part is left out."
    }

    /// Whether `transcript` is short enough for any model to read whole (if it
    /// also fits). The digest scheduler builds digests ahead for the rest.
    nonisolated static func readsWhole(_ transcript: String, maxCharacters: Int = TranscriptSections.maxCharacters) -> Bool {
        TranscriptSections.split(transcript, maxCharacters: maxCharacters).count <= wholeReadFloor
    }

    /// Every section's digest in order, each on a line led by its times.
    static func sectionDigests(_ digest: SessionDigest) -> String {
        func clock(_ seconds: Int) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
        return digest.sections.enumerated().map { index, section in
            let span = section.start.map { start in "[\(clock(start))–\(clock(section.end ?? start))]" }
                ?? "[part \(index + 1) of \(digest.sections.count)]"
            return span + " " + section.digest
        }.joined(separator: "\n")
    }

    /// The digest the note reads: every section's digest when they fit `room`
    /// (task, then section A, B … N, then the note); else the merged session
    /// digest, shortened evenly across the session if need be.
    static func digestMaterial(_ digest: SessionDigest, room: Int) -> (text: String, shortened: Bool) {
        let sections = sectionDigests(digest)
        if digest.sections.count > 1, sections.count <= room { return (sections, false) }
        return fit(digest.sessionDigest, to: room)
    }

    /// `text` fitted to `limit` characters, and whether it was cut. A text too
    /// long keeps whole lines, those about risk first (`DigestShortening.riskLines`),
    /// then the rest spread over all of it (both ends first, then midpoints), in
    /// order, so no stretch of the session is dropped as a block.
    static func fit(_ text: String, to limit: Int) -> (text: String, shortened: Bool) {
        guard text.count > limit else { return (text, false) }
        guard limit > 40 else { return ("", true) }
        let marker = "[digest shortened]"
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var room = limit - marker.count - 1
        var kept = Set<Int>()
        let risk = DigestShortening.riskLines(lines)
        let first = spread(lines.indices.filter { risk.contains($0) })
        let others = spread(lines.indices.filter { !risk.contains($0) })
        for index in first + others where lines[index].count + 1 <= room {
            kept.insert(index)
            room -= lines[index].count + 1
        }
        if kept.isEmpty {
            // One line longer than the room: its start.
            return (String(text.prefix(limit - marker.count - 1)) + "\n" + marker, true)
        }
        return (kept.sorted().map { lines[$0] }.joined(separator: "\n") + "\n" + marker, true)
    }

    nonisolated static func nonBlankLines(_ text: String) -> [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    // MARK: - Passages

    /// The phrases a new install starts with: suicide, self-harm and violence,
    /// worded so they don't turn up in ordinary talk. The user can edit the list
    /// in Settings (add, remove, clear, reset to this). Matching is case-insensitive
    /// and whole-word; ' and ’ are the same character. A phrase in the first person
    /// also finds the same said to the client, or written about them (`RiskPhraseMatcher`).
    nonisolated static let defaultRiskPhrases: [String] = [
        // Suicide: statements
        "suicide", "suicidal", "kill myself", "killing myself", "end my life", "end my own life",
        "ending my life", "take my life", "take my own life", "end it all", "ending it all",
        "want to die", "wanna die", "wish I was dead", "wish I were dead", "better off dead",
        "better off without me", "rather be dead",
        // Suicide: passive
        "don't want to be here anymore", "don't want to live", "don't want to wake up",
        "hope I don't wake up", "never wake up", "nothing to live for", "no reason to live",
        "thoughts of dying", "can't go on",
        // Suicide: plans and means
        "plan to kill", "overdose", "overdosed", "took all my pills", "took a whole bottle",
        "hang myself", "walk into traffic", "jump off",
        // Suicide: clinical shorthand
        "denies SI", "endorses SI", "history of SI", "SI/HI", "denies HI", "endorses HI",
        // Self-harm
        "cut myself", "cutting myself", "I've been cutting myself", "burn myself", "burning myself",
        "hurt myself", "hurting myself", "harm myself", "harming myself", "self-harm",
        "self harm", "hit myself", "starving myself", "denies SH", "endorses SH",
        // Violence to others and by others
        "kill him", "kill her", "kill them", "kill you", "kill someone", "kill people",
        "gonna kill", "going to kill", "threatened to kill", "killed himself", "killed herself",
        "killing himself", "killing herself", "murder him", "murder her", "murder them",
        "homicidal", "homicide", "want to hurt him", "want to hurt her", "want to hurt someone",
        "want to hurt myself", "hurt someone", "harm others", "shoot up the", "shoot him",
        "shoot her", "stab him", "stab her", "stab myself", "he hit me", "she hit me",
        "hits me when", "beat me up", "choked me",
    ]

    /// Each line that holds a risk phrase, with where the first one sits.
    private nonisolated static func flaggedLines(
        _ lines: [String], matcher: RiskPhraseMatcher
    ) -> [(line: Int, match: NSRange)] {
        var flagged: [(line: Int, match: NSRange)] = []
        for (index, text) in lines.enumerated() {
            if Task.isCancelled { return [] }
            if let match = matcher.firstMatch(in: text) { flagged.append((index, match)) }
        }
        return flagged
    }

    /// Characters the risk-phrase lines take on their own.
    nonisolated static func strongCost(in transcript: String, phrases: [String]) -> Int {
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return flaggedLines(lines, matcher: RiskPhraseMatcher(phrases)).reduce(0) { $0 + lines[$1.line].count + 1 }
    }

    /// `text` cut to about `width` characters around `match`, with a marker at each cut end.
    nonisolated static func window(_ text: String, around match: NSRange, width: Int) -> String {
        let marker = "[…truncated]"
        guard let found = Range(match, in: text) else { return String(text.prefix(width)) + " " + marker }
        let start = text.distance(from: text.startIndex, to: found.lowerBound)
        let length = text.distance(from: found.lowerBound, to: found.upperBound)
        let total = text.count
        var low = start
        var high = min(total, start + width)
        if length < width {
            low = max(0, start - (width - length) / 2)
            high = min(total, low + width)
            low = max(0, high - width)
        }
        let body = String(text.dropFirst(low).prefix(high - low))
        return (low > 0 ? marker + " " : "") + body + (high < total ? " " + marker : "")
    }

    /// `items` reordered so any prefix is spread over the whole list: both ends
    /// first, then midpoints. Keeps early chatter from starving later lines.
    nonisolated static func spread<T>(_ items: [T]) -> [T] {
        guard items.count > 2 else { return items }
        var out = [items[0], items[items.count - 1]]
        var queue = [(lo: 1, hi: items.count - 1)]
        var next = 0
        while next < queue.count {
            let (lo, hi) = queue[next]
            next += 1
            guard lo < hi else { continue }
            let mid = (lo + hi) / 2
            out.append(items[mid])
            queue.append((lo, mid))
            queue.append((mid + 1, hi))
        }
        return out
    }

    /// Search queries, one set of words per kind of content a note section needs
    /// (risk is handled separately, and first).
    private nonisolated static let feelingWords = "feel feeling felt mood anxious anxiety sad angry worried sleep stress tired"
    private nonisolated static let interventionWords = "try exercise breathe practice technique skill notice reframe thought"
    private nonisolated static let planWords = "homework plan next appointment follow schedule medication"

    /// The queries for `format`'s sections (all of them for the template-free summary).
    nonisolated static func topics(for format: ProgressNoteFormat) -> [String] {
        var out: [String] = []
        func add(_ words: String) { if !out.contains(words) { out.append(words) } }
        let headings = format.sections.map(\.heading)
        if headings.isEmpty { [feelingWords, interventionWords, planWords].forEach(add) }
        for heading in headings {
            switch heading {
            case "Intervention": add(interventionWords)
            case "Plan": add(planWords)
            default: add(feelingWords)
            }
        }
        return out
    }

    /// Lines of a transcript that go in together: a search hit and its neighbours.
    struct LineBlock {
        let start: Int
        let lines: [String]

        init(start: Int, lines: [String]) {
            self.start = start
            self.lines = lines
        }

        init(_ hit: SessionSearch.Hit) { self.init(start: hit.contextStart, lines: hit.context) }
    }

    /// Passages of `transcript` for a note, up to `limit` characters: the risk
    /// lines (up to two thirds of the room or `strongBudget`, whichever is more),
    /// then each note topic's best matches, the topics taking turns. Topic search
    /// is the app's own `SessionSearch`.
    nonisolated static func passages(
        in transcript: String, format: ProgressNoteFormat, limit: Int, riskLimit: Int,
        phrases: [String], strongBudget: Int = 0
    ) -> (text: String, lineCount: Int, droppedRisk: Int) {
        let document = SessionSearch.Document(date: Date(), tag: "S1", kind: .transcript, text: transcript)
        var topicBlocks: [[LineBlock]] = []
        for topic in topics(for: format) where limit > 0 {
            if Task.isCancelled { return ("", 0, 0) }
            topicBlocks.append(SessionSearch.search([document], question: topic).hits.map { LineBlock($0) })
        }
        return passages(
            in: transcript, blocks: topicBlocks, limit: limit, strongCap: max(limit * 2 / 3, strongBudget),
            riskLimit: riskLimit, phrases: phrases)
    }

    /// Passages of `transcript` up to `limit` characters. Risk lines come first:
    /// every line with one of `phrases`, up to `strongCap` (spread over the
    /// session if they don't all fit; one too long for the room is cut around its
    /// phrase, with a marker), then the neighbours of those that fit, from
    /// `riskLimit` only. Then `blocks`, best first, its groups taking turns. The
    /// result is in transcript order with `[…]` between gaps; `lineCount` counts
    /// the non-blank lines it holds and `droppedRisk` the risk lines that did not
    /// fit or were cut short. Stops early (returning nothing) if its task is cancelled.
    nonisolated static func passages(
        in transcript: String, blocks: [[LineBlock]], limit: Int, strongCap: Int, riskLimit: Int, phrases: [String]
    ) -> (text: String, lineCount: Int, droppedRisk: Int) {
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var chosen: [Int: String] = [:]
        var used = 0
        /// Adds `candidates` (line index, text) not yet chosen, if they fit under `cap`.
        @discardableResult
        func take(_ candidates: [(line: Int, text: String)], cap: Int) -> Bool {
            let fresh = candidates.filter {
                chosen[$0.line] == nil && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
            }
            let cost = fresh.reduce(0) { $0 + $1.text.count + 1 }
            guard used + cost <= cap else { return false }
            for item in fresh { chosen[item.line] = item.text }
            used += cost
            return true
        }

        let flagged = flaggedLines(lines, matcher: RiskPhraseMatcher(phrases))
        let matches = Dictionary(flagged.map { ($0.line, $0.match) }, uniquingKeysWith: { first, _ in first })
        let strong = spread(flagged.map(\.line))
        guard limit > 0 else { return ("", 0, strong.count) }
        // Each risk line on its own, before anything else, and never past the room itself.
        let strongCap = min(limit, strongCap)
        var shortened = 0
        for line in strong where chosen[line] == nil {
            let room = strongCap - used
            if lines[line].count + 1 <= room {
                take([(line, lines[line])], cap: strongCap)
            } else if room >= 60, let match = matches[line] {
                // Keep the part that holds the phrase.
                let cut = window(lines[line], around: match, width: room - 30)
                chosen[line] = cut
                used += cut.count + 1
                shortened += 1
            }
        }
        // Neighbours of the lines that made it in, from their own allowance.
        var extras = 0
        func extra(_ line: Int) {
            let before = used
            take([(line, lines[line])], cap: min(limit, before + riskLimit - extras))
            extras += used - before
        }
        for line in strong where chosen[line] != nil {
            if Task.isCancelled { return ("", 0, 0) }
            if line > 0 { extra(line - 1) }
            if line + 1 < lines.count { extra(line + 1) }
        }

        // Then the blocks, their groups taking turns, until the room is used.
        var next = Array(repeating: 0, count: blocks.count)
        while used < limit, !Task.isCancelled, blocks.indices.contains(where: { next[$0] < blocks[$0].count }) {
            for group in blocks.indices where next[group] < blocks[group].count {
                let block = blocks[group][next[group]]
                next[group] += 1
                take(block.lines.enumerated().map { (block.start + $0.offset, $0.element) }, cap: limit)
            }
        }
        if Task.isCancelled { return ("", 0, 0) }

        var out: [String] = []
        var previous: Int?
        for index in chosen.keys.sorted() {
            if let previous, index != previous + 1 { out.append("[…]") }
            out.append(chosen[index] ?? "")
            previous = index
        }
        return (out.joined(separator: "\n"), chosen.count, strong.filter { chosen[$0] == nil }.count + shortened)
    }

    // MARK: - Coverage

    /// What the note was written from, as sent. `check` is nil when no check
    /// applies (not Focus).
    static func coverageLabel(
        digestParts: Int, digestShortened: Bool = false, digestOmitted: Bool = false, passageLines: Int,
        totalLines: Int, effort: AnswerEffort, lookups: Int = 0, droppedRisk: Int = 0,
        digestIncomplete: Bool = false, check: CheckOutcome?
    ) -> String {
        let summary = digestOmitted
            ? "no session summary (it didn't fit)"
            : "every part of the session, summarized (\(digestParts) part\(digestParts == 1 ? "" : "s")"
                + (digestShortened ? ", shortened to fit" : "") + ")"
        let followUps = lookups > 0 ? ", and \(lookups) follow-up lookup\(lookups == 1 ? "" : "s")" : ""
        var text = "Read: \(summary), plus \(passageLines) of \(totalLines) transcript lines quoted word for word"
            + "\(followUps) · \(effort.displayName)."
        if droppedRisk > 0 {
            text += " \(droppedRisk) risk-flagged line\(droppedRisk == 1 ? "" : "s") didn't fit or were shortened; check the transcript for risk."
        }
        if digestIncomplete {
            text += " Part of that summary didn't finish, so something may be missing; check the transcript."
        }
        if let check { text += " " + check.text }
        return text
    }

    /// The coverage line when the note read the whole transcript.
    static func wholeCoverageLabel(totalLines: Int, effort: AnswerEffort) -> String {
        "Read: the whole transcript, word for word (\(totalLines) line\(totalLines == 1 ? "" : "s")) · \(effort.displayName)."
    }
}

extension Prompts {
    /// Asks the model to correct a draft note against its source material.
    static func noteCheck(draft: String, material: SessionMaterial, clientName: String = "") -> String {
        """
        Below are a draft clinical note and the material it was written from: a digest \
        of the whole session and passages from the original transcript. Check every \
        statement in the draft against that material.
        - Keep each statement the material supports, word for word.
        - Correct a statement the material contradicts. Remove one nothing in it supports.
        - A quote must appear in the passages exactly; otherwise remove the quote marks \
        and paraphrase it, or remove it.
        - Add nothing new. Keep the draft's headings and order.
        Return only the full corrected note, with no commentary. If nothing needs \
        changing, return the draft unchanged.

        \(materialRule)

        \(legend(clientName: clientName))

        Source material:
        \(sessionMaterial(material))

        Draft note:
        \(UntrustedText(.draft, draft).rendered)

        Now return the draft note above with your corrections, and nothing \
        else: no transcript lines, digest or tags.
        """
    }
}


/// Finds lines holding any of a list of plain phrases: case-insensitive, whole
/// word, any run of spaces for a space, and ' ‘ ’ ʼ all the same character.
/// Phrases are escaped, so no pattern syntax reaches the regex engine.
///
/// The phrases are in the client's own words ("hurt myself"). `source` says who
/// else may be putting them: in a transcript the therapist asks about them
/// ("hurting yourself"), and a note reports them ("wanted to hurt himself").
struct RiskPhraseMatcher {
    /// Where the text to be matched comes from.
    enum Source {
        /// Speech: a phrase as typed, or said to the client ("myself" as "yourself").
        case transcript
        /// The model's own writing: a phrase about anyone, in any tense.
        case note
    }

    private static let apostrophes: [Character] = ["'", "\u{2018}", "\u{2019}", "\u{02BC}"]

    /// First-person words as the therapist says them to the client.
    private static let asked: [String: [String]] = [
        "i": ["you"], "i've": ["you've"], "me": ["you"], "my": ["your"], "myself": ["yourself"],
    ]

    /// Words of a phrase as a note writes them about someone.
    private static let reported: [String: [String]] = [
        "i": ["you", "he", "she", "they"], "i've": ["you've", "he's", "she's", "they've", "he has", "she has", "they have"],
        "me": ["you", "him", "her", "them"], "my": ["your", "his", "her", "their"],
        "myself": ["yourself", "himself", "herself", "themself", "themselves"],
        "don't": ["doesn't", "didn't", "do not", "does not", "did not", "not", "wouldn't", "would not"],
        "can't": ["couldn't", "cannot", "could not"],
        "want": ["wants", "wanted", "wanting"], "wish": ["wishes", "wished", "wishing"], "hope": ["hopes", "hoped", "hoping"],
        "kill": ["kills", "killed", "killing"], "hurt": ["hurts", "hurting"], "harm": ["harms", "harmed", "harming"],
        "cut": ["cuts", "cutting"], "burn": ["burns", "burned", "burning"], "hit": ["hits", "hitting"], "hits": ["hit", "hitting"],
        "hang": ["hangs", "hanged", "hung", "hanging"], "stab": ["stabs", "stabbed", "stabbing"],
        "shoot": ["shoots", "shot", "shooting"], "murder": ["murders", "murdered", "murdering"],
        "end": ["ends", "ended", "ending"], "take": ["takes", "took", "taken", "taking"],
        "took": ["take", "takes", "taken", "taking"], "plan": ["plans", "planned", "planning"],
        "threatened": ["threatens", "threatening"], "overdose": ["overdoses", "overdosing"],
        "starving": ["starve", "starves", "starved"], "beat": ["beats", "beaten", "beating"],
        "choked": ["chokes", "choking"],
        "jump": ["jumps", "jumped", "jumping"], "walk": ["walks", "walked", "walking"],
    ]

    private let regex: NSRegularExpression?
    /// Used only if the pattern ever fails to compile: case-insensitive
    /// substring matching on the phrases themselves, so a failure never means no matches.
    private let literals: [String]

    init(_ phrases: [String], in source: Source = .transcript, forceLiteralFallback: Bool = false) {
        let otherForms = source == .note ? Self.reported : Self.asked
        let parts = phrases.compactMap { raw -> String? in
            let words = raw.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { return nil }
            return words.map { word -> String in
                let others = otherForms[Self.straight(word).lowercased()] ?? []
                let forms = ([word] + others).map { Self.pattern(for: $0) }
                return forms.count == 1 ? forms[0] : "(?:" + forms.joined(separator: "|") + ")"
            }.joined(separator: #"\s+"#)
        }
        literals = phrases.map { Self.straight($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.filter { !$0.isEmpty }
        guard !parts.isEmpty, !forceLiteralFallback else {
            regex = nil
            return
        }
        let compiled = try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}])(?:"# + parts.joined(separator: "|") + #")(?![\p{L}\p{N}])"#,
            options: [.caseInsensitive])
        if compiled == nil { assertionFailure("risk phrase pattern failed to compile") }
        regex = compiled
    }

    /// `words` escaped, any run of spaces for a space, any apostrophe for an apostrophe.
    private static func pattern(for words: String) -> String {
        words.split(whereSeparator: \.isWhitespace).map { word in
            word.map { apostrophes.contains($0) ? #"['‘’ʼ]"# : NSRegularExpression.escapedPattern(for: String($0)) }
                .joined()
        }.joined(separator: #"\s+"#)
    }

    /// Where the first phrase sits in `text`, if any does.
    func firstMatch(in text: String) -> NSRange? {
        if let regex { return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.range }
        // Every apostrophe form is one UTF-16 unit, so ranges in `plain` hold for `text`.
        let plain = Self.straight(text)
        for literal in literals {
            if let found = plain.range(of: literal, options: .caseInsensitive) { return NSRange(found, in: plain) }
        }
        return nil
    }

    /// `text` with every apostrophe form as a straight one.
    private static func straight(_ text: String) -> String {
        String(text.map { apostrophes.contains($0) ? "'" : $0 })
    }

    /// A phrase as the matcher sees it: apostrophes alike, spaces collapsed, no case.
    static func normalized(_ phrase: String) -> String {
        straight(phrase).split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}
