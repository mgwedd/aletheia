import Foundation

/// One session the cross-session chat can attribute an answer to. `tag` is the
/// short handle the model is asked to cite inline (e.g. "S1", newest first);
/// `date`/`folderName` let the UI render a trustworthy, traceable source.
struct CitationSource: Equatable, Identifiable {
    let tag: String
    let date: Date
    let folderName: String

    var id: String { folderName }
}

/// The relevance-selected context handed to the model, plus the table that maps
/// each session's citation tag back to its real date/folder. `sources` lists
/// only sessions that actually appear in `text`. `unreadableSessions` counts
/// sessions whose transcript exists but could not be read (locked, damaged), so
/// the UI can warn that an answer may be incomplete.
struct PatientContext {
    let text: String
    let sources: [CitationSource]
    let unreadableSessions: Int
    var coverage: TranscriptCoverage
    /// The background or question is over `TherapistInput.characterLimit`:
    /// the answer fails with this, and nothing was gathered.
    let inputError: TherapistInput.TooLong?
    /// The tag of every session that had one when this was gathered, by date,
    /// cited in `text` or not. Lookups made for the same answer keep them.
    let sessionTags: [Date: String]

    init(
        text: String,
        sources: [CitationSource],
        unreadableSessions: Int = 0,
        coverage: TranscriptCoverage = TranscriptCoverage(),
        inputError: TherapistInput.TooLong? = nil,
        sessionTags: [Date: String] = [:]
    ) {
        self.text = text
        self.sources = sources
        self.unreadableSessions = unreadableSessions
        self.coverage = coverage
        self.inputError = inputError
        self.sessionTags = sessionTags
    }
}

/// What one patient chat question was built from, counted from what was
/// actually put in the prompt, never from what was meant to be. Unreadable
/// sessions are not counted as read.
struct TranscriptCoverage: Equatable {
    /// Sessions (by date) with readable transcript text inside the question's date range.
    var transcriptSessions: Int = 0
    /// Of those, how many have transcript text in the context.
    var sessionsWithPassages: Int = 0
    /// Sessions whose notes, generated notes or comments are in the context.
    var notesSessions: Int = 0
    /// Sessions whose transcript exists but could not be read.
    var unreadableSessions: Int = 0
    /// Exact search mentions across every searched document (see `SessionSearch.Result`).
    var mentions: Int = 0
    /// Matches on a similar spelling, counted apart from `mentions`.
    var similarMentions: Int = 0
    /// The question had words to search for.
    var searched = false
    /// Every session's whole transcript was sent; nothing was left out.
    var wholeTranscripts = false
    /// What was sent are whole transcripts (the newest that fit), not search passages.
    var fullTexts = false
    /// Nothing whole fit, so only the newest transcript, cut short, was sent.
    var newestCutShort = false
    /// Sessions whose notes or comments were cut short or left out to fit.
    var notesCutSessions: Int = 0
    /// Sessions whose AI-built digest was included (individually or merged by month).
    var digestSessions: Int = 0
    /// Subset of `digestSessions` whose digests were merged into calendar-month blocks.
    var monthMergedSessions: Int = 0
    /// The effort level chosen for this answer, when reported by the caller.
    var effort: AnswerEffort? = nil
    /// The sessions (by citation tag) behind `sessionsWithPassages`: those whose
    /// transcript text is in the context.
    var passageTags: Set<String> = []
    /// The sessions (by citation tag) whose digest is in the context.
    var digestTags: Set<String> = []
    /// Sessions whose transcript only a follow-up lookup read: not already in
    /// `passageTags`. Kept apart from `sessionsWithPassages` because a lookup
    /// may reach a session outside the question's date range, so it is not one
    /// of the `transcriptSessions` that count is out of.
    var lookupTags: Set<String> = []
    /// The history didn't fit whole, so it was read by zoom level
    /// (`PatientZoom`): summaries and notes, then where search points.
    var layered = false
    /// Parts of sessions search pointed at, listed for a closer look.
    var areas: Int = 0
    /// Of those, the parts whose summary is in the context.
    var summarySections: Int = 0
    /// Sessions in the question's range with a transcript whose summary is not
    /// in the context (none yet, or past this Mac's cap): only search reached them.
    var searchOnlySessions: Int = 0
    /// Of `searchOnlySessions`, those with no summary yet.
    var noSummarySessions: Int = 0
    /// Sessions with no summary yet whose transcript opening is in the context
    /// (`PatientZoom.openings`). Not counted in `searchOnlySessions`.
    var openingSessions: Int = 0
    /// The words searched for, as search counted them.
    var searchTerms: [String] = []
    /// Sessions with any match (transcript, notes or comments).
    var sessionsWithMentions: Int = 0
    /// The session's date when every match is in one session.
    var mentionDate: Date?
    /// The therapist's fields that went in only as the parts matching the
    /// question (`TherapistInput.fit`).
    var excerptedFields: [TherapistInput.Field] = []
    /// The search itself failed, so nothing is known about what it would have found.
    var searchUnavailable = false
    /// The dates behind `searchOnlySessions`, `openingSessions` and
    /// `unreadableSessions`, so the line says which sessions those are.
    var searchOnlyDates: [Date] = []
    var openingDates: [Date] = []
    var unreadableDates: [Date] = []
    /// Sessions (by citation tag) whose summary was cut off or never finished
    /// (`SessionDigest.incomplete`), read or not.
    var unfinishedSummaries: [String: Date] = [:]
    /// The sessions (by citation tag) with a part's summary in the context.
    var summarySectionTags: Set<String> = []
    /// Of `digestSessions`, those whose summary was cut short to fit.
    var cutDigestSessions: Int = 0
    /// The dates the question named: only sessions in them were searched, and
    /// only their transcripts and summaries gathered. Nil when it named none.
    var dateRange: SessionSearch.DateRange?

    /// Records what search found, for the status line (`PatientAskSteps.finding`).
    mutating func noteSearch(_ search: SessionSearch.Result) {
        searchUnavailable = search.unavailable
        dateRange = search.dateRange
        searchTerms = search.terms.map(\.text)
        sessionsWithMentions = search.sessionsWithHits
        mentionDate = search.sessionsWithHits == 1 ? search.hits.first?.date : nil
    }

    /// Adds what follow-up lookups read. A session counts once however it was
    /// reached: a lookup of a session already in the context adds nothing.
    mutating func addLookups(transcriptTags: Set<String>, digestTags readDigests: Set<String>) {
        lookupTags.formUnion(transcriptTags.subtracting(passageTags))
        let newDigests = readDigests.subtracting(digestTags)
        digestTags.formUnion(newDigests)
        digestSessions += newDigests.count
    }

    /// The sessions behind a count, newest first, for the end of its part of
    /// the line: ": Mar 5, 2026; Mar 1, 2026". A long list keeps the newest three.
    private static func which(_ dates: [Date]) -> String {
        guard !dates.isEmpty else { return "" }
        let newest = Array(Set(dates)).sorted(by: >)
        let named = newest.prefix(3).map { Citations.shortDate($0) }.joined(separator: "; ")
        let more = newest.count > 3 ? " and \(newest.count - 3) more" : ""
        return ": " + named + more
    }

    /// The sessions whose unfinished summary this answer used.
    private var unfinishedSummaryDates: [Date] {
        let used = digestTags.union(summarySectionTags)
        return Array(unfinishedSummaries.filter { used.contains($0.key) }.values)
    }

    /// A plain-language line for the chat sheet, or nil when nothing was read.
    var label: String? {
        func sessions(_ n: Int) -> String { "\(n) session\(n == 1 ? "" : "s")" }
        var parts: [String] = []
        if notesSessions > 0 || notesCutSessions > 0 {
            let cut = notesCutSessions > 0 ? " (cut short or left out for \(sessions(notesCutSessions)))" : ""
            parts.append("notes and comments from \(sessions(notesSessions))" + cut)
        }
        if digestSessions > 0 {
            let how = [
                monthMergedSessions > 0 ? "\(monthMergedSessions) merged by month" : nil,
                cutDigestSessions > 0 ? "\(cutDigestSessions) cut short to fit" : nil,
            ].compactMap { $0 }.joined(separator: ", ")
            parts.append("summaries of \(sessions(digestSessions))" + (how.isEmpty ? "" : " (\(how))"))
        }
        if summarySections > 0 {
            parts.append("\(summarySections) summar\(summarySections == 1 ? "y" : "ies") of the parts search points at")
        }
        if openingSessions > 0 {
            parts.append("transcript opening\(openingSessions == 1 ? "" : "s") of \(sessions(openingSessions)) with no summary yet" + Self.which(openingDates))
        }
        let unfinished = unfinishedSummaryDates
        if !unfinished.isEmpty {
            let what = unfinished.count == 1 ? "summary of 1 session" : "summaries of \(unfinished.count) sessions"
            parts.append("the \(what) didn't finish, so something may be missing" + Self.which(unfinished))
        }
        if layered && transcriptSessions > 0 {
            var search = ""
            if searched {
                search = " (\(mentions) match\(mentions == 1 ? "" : "es") for your words"
                search += similarMentions > 0 ? ", \(similarMentions) more with similar spelling)" : ")"
            }
            if sessionsWithPassages > 0 {
                parts.append("matching transcript lines from \(sessionsWithPassages) of \(sessions(transcriptSessions))" + search)
            } else if searched {
                parts.append("no matching transcript lines" + search)
            }
            if searchOnlySessions > 0 {
                let which = Self.which(searchOnlyDates)
                let noSummary = noSummarySessions > 0 ? "\(noSummarySessions) with no summary yet" : nil
                if searched {
                    parts.append("only search reached \(sessions(searchOnlySessions))" + (noSummary.map { " (\($0))" } ?? "") + which)
                } else {
                    let reason = searchUnavailable ? "search could not run" : "no words to search for"
                    let why = [reason, noSummary].compactMap { $0 }.joined(separator: "; ")
                    parts.append("nothing from \(sessions(searchOnlySessions)) (\(why))" + which)
                }
            }
        } else if transcriptSessions > 0 {
            var search = ""
            if searched {
                search = " (\(mentions) match\(mentions == 1 ? "" : "es") for your words"
                search += similarMentions > 0 ? ", \(similarMentions) more with similar spelling)" : ")"
            }
            if wholeTranscripts {
                parts.append("full transcripts of \(sessions(sessionsWithPassages))" + search)
            } else if fullTexts {
                let read = newestCutShort
                    ? "the newest session's transcript, cut short (1 of \(sessions(transcriptSessions)))"
                    : sessionsWithPassages == 0
                    ? "no full transcripts (not enough room)"
                    : sessionsWithPassages == 1
                        ? "the full transcript of the newest session (1 of \(sessions(transcriptSessions)))"
                        : "full transcripts of the newest \(sessionsWithPassages) of \(sessions(transcriptSessions))"
                parts.append(read + search)
            } else {
                parts.append("transcript passages from \(sessionsWithPassages) of \(sessions(transcriptSessions))" + search)
            }
        }
        if let dateRange {
            parts.append("transcripts only from \(dateRange.text), the dates in your question")
        }
        if !lookupTags.isEmpty {
            parts.append("follow-up lookups in the transcripts of \(lookupTags.count) more session\(lookupTags.count == 1 ? "" : "s")")
        }
        if unreadableSessions > 0 {
            parts.append("\(sessions(unreadableSessions)) could not be read, so answers may be incomplete" + Self.which(unreadableDates))
        }
        let note = TherapistInput.coverageNote(excerptedFields)
        guard !parts.isEmpty else { return note }
        let suffix = effort.map { " · \($0.displayName)" } ?? ""
        return "Read: " + parts.joined(separator: " · ") + suffix + (note.map { ". " + $0 } ?? "")
    }
}

/// Turns the model's inline `[S1]`-style citations into something a therapist
/// can trust: the concrete sessions cited, and a display version of the answer
/// with the tags replaced by dates and a plain-language "Sources" footer.
///
/// Pure string logic, so it's unit-tested without a model or a store.
enum Citations {
    private static let inlineFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium   // e.g. "Mar 5, 2026"
        return f
    }()

    /// A session's date as answers and the what-was-read line write it.
    static func shortDate(_ date: Date) -> String { inlineFormatter.string(from: date) }

    private static let footerFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long      // e.g. "March 5, 2026"
        return f
    }()

    /// The sessions actually cited in `answer`, in the order the sources were
    /// provided (newest first). Tags the model invented that don't match a real
    /// session are ignored.
    static func citedSources(in answer: String, from sources: [CitationSource]) -> [CitationSource] {
        let answer = separated(answer, sources: sources)
        return sources.filter { answer.contains("[\($0.tag)]") }
    }

    /// A bracket naming several sessions ("[S1, S3]"), as the month headers in
    /// the context write them.
    private static let grouped = try? NSRegularExpression(pattern: #"\[\s*S\d+(?:\s*[,;]\s*S\d+)+\s*\]"#)

    /// `answer` with each bracket naming several sessions split into one per
    /// session: "[S1, S3]" reads "[S1] [S3]". A bracket with a tag that isn't a
    /// real session is left as written.
    private static func separated(_ answer: String, sources: [CitationSource]) -> String {
        guard let grouped else { return answer }
        let known = Set(sources.map(\.tag))
        var result = ""
        var copied = answer.startIndex
        for match in grouped.matches(in: answer, range: NSRange(answer.startIndex..., in: answer)) {
            guard let range = Range(match.range, in: answer) else { continue }
            let tags = answer[range].split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard tags.allSatisfy({ known.contains($0) }) else { continue }
            result.append(contentsOf: answer[copied..<range.lowerBound])
            result.append(tags.map { "[\($0)]" }.joined(separator: " "))
            copied = range.upperBound
        }
        result.append(contentsOf: answer[copied...])
        return result
    }

    /// `base` plus the sessions in `added` it doesn't already have (by tag),
    /// newest first: what an answer can cite once its follow-up lookups have
    /// read sessions the context didn't hold.
    static func merged(_ base: [CitationSource], adding added: [CitationSource]) -> [CitationSource] {
        var seen = Set<String>()
        var all: [CitationSource] = []
        for source in base + added where seen.insert(source.tag).inserted {
            all.append(source)
        }
        return all.sorted { $0.date > $1.date }
    }

    /// The answer rewritten for display: each known `[S#]` tag replaced by its
    /// session date in parentheses, and — when at least one real session was
    /// cited — a "Sources" line appended. Unknown tags are left untouched.
    static func decorate(answer: String, sources: [CitationSource]) -> String {
        var result = separated(answer, sources: sources)
        for source in sources {
            result = result.replacingOccurrences(
                of: "[\(source.tag)]",
                with: "(\(shortDate(source.date)))"
            )
        }

        let cited = citedSources(in: answer, from: sources)
        guard !cited.isEmpty else { return result }

        let list = cited.map { footerFormatter.string(from: $0.date) }.joined(separator: "; ")
        return result + "\n\nSources: " + list
    }

    /// What the chat shows for a finished answer: decorated when the citations
    /// module is in this build, the raw answer otherwise. Pulled out of the view
    /// so the gate is testable.
    static func display(answer: String, sources: [CitationSource], enabled: Bool) -> String {
        enabled ? decorate(answer: answer, sources: sources) : answer
    }
}
