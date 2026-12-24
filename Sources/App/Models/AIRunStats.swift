import Foundation

/// What a model run reported about itself, from the engine's final report
/// (prompt and reply token counts and durations; durations in nanoseconds). Any field can be missing, so each is optional.
struct AIRunStats: Equatable {
    /// Prompt tokens the engine read for this run (not counting `cachedPromptTokens`).
    var promptTokens: Int?
    var promptNanos: Int?
    var outputTokens: Int?
    var outputNanos: Int?
    /// Tokens the whole prompt should come to (the shared
    /// `ContextBudget.estimatedTokens`, by script), cached part included.
    /// 0 when unknown.
    var expectedPromptTokens: Int = 0
    /// What the run was for, and whether a prefix
    /// the engine probably still held (it counts the whole prompt
    /// but spends almost no time on the cached part).
    var task: AITask?
    var reusedPrefix = false
    /// Leading prompt tokens the engine kept from the previous request's cache
    /// instead of reading them again.
    var cachedPromptTokens = 0
    /// The window the run was given (the engine's context size); 0 when unknown.
    var contextTokens = 0
    /// Set only on the engine's mid-read reports (never on the final one):
    /// which batch of the prompt it is feeding the model.
    var prefill: PrefillProgress?
    /// The reply stopped because it reached the most it may have, not because
    /// the model finished it: what it wrote is cut off.
    var reachedReplyLimit = false

    /// Prompt tokens read per second. Needs enough tokens to be a real
    /// measurement; a short prompt's timing is mostly noise. Nil for a run that
    /// hit the engine's prompt cache (a shared prefix, read far less than we sent, or
    /// implausibly fast), which says nothing about how fast this Mac reads.
    var readTokensPerSecond: Double? {
        if reusedPrefix { return nil }
        if let promptTokens, expectedPromptTokens >= 500, promptTokens * 2 < expectedPromptTokens { return nil }
        guard let rate = Self.rate(tokens: promptTokens, nanos: promptNanos, minimumTokens: 200),
              rate <= Self.maxPlausibleReadRate else { return nil }
        return rate
    }

    /// Well above what any supported model reads on a Mac; faster means a cache hit.
    static let maxPlausibleReadRate = 30_000.0

    /// Reply tokens written per second.
    var writeTokensPerSecond: Double? {
        Self.rate(tokens: outputTokens, nanos: outputNanos, minimumTokens: 20)
    }

    /// The tripwire: the prompt may have been cut, because the engine read well
    /// under what we sent (`readLessThanSent`) or read up to the edge of its
    /// window (`nearContextLimit`).
    var possiblyTruncated: Bool { readLessThanSent || nearContextLimit }

    /// The engine read well under what we sent, so it may have cut
    /// the prompt. Only judged for prompts big enough that the estimate is
    /// reliable, and against `expectedPromptTokens` so a cached prefix (which
    /// the engine doesn't count in its prompt token count) isn't mistaken for a cut.
    ///
    /// Threshold: 60% of the estimate. The estimate is deliberately high (3
    /// characters a token; ordinary English tokenizes at about 4, so a complete
    /// read lands near 75% of it, and text heavy in long words nearer 65%). 60%
    /// sits under that spread, so only a real cut (a dropped chunk, not
    /// tokenizer noise) trips it.
    var readLessThanSent: Bool {
        guard let promptTokens, expectedPromptTokens >= 500 else { return false }
        return (promptTokens + cachedPromptTokens) * 10 < expectedPromptTokens * 6
    }

    /// The engine read as many tokens as the window holds less the reply room
    /// (`ContextBudget.replyHeadroomTokens`). The budget check only sends a
    /// prompt whose estimate is under that, so a real count at it means the
    /// estimate ran low (a script that tokenizes densely) and the engine has
    /// probably dropped the start to make it fit. Not judged when the window
    /// is unknown.
    var nearContextLimit: Bool {
        guard let promptTokens, contextTokens > ContextBudget.replyHeadroomTokens else { return false }
        return promptTokens + cachedPromptTokens >= contextTokens - ContextBudget.replyHeadroomTokens
    }

    /// Shown under an answer or note when `possiblyTruncated`.
    static let truncationNotice = "The model may not have read all of the material; try again or lower the length."
    /// Shown under an answer that ended before the model finished it.
    static let endedEarlyNotice = "The answer stopped before it was finished. Ask again, or choose a shorter Depth."

    private static func rate(tokens: Int?, nanos: Int?, minimumTokens: Int) -> Double? {
        guard let tokens, let nanos, tokens >= minimumTokens, nanos > 0 else { return nil }
        return Double(tokens) / (Double(nanos) / 1_000_000_000)
    }
}

/// How far the engine is through reading a prompt, which it feeds to the model
/// in batches: `part` of `total` is the batch being read, and `complete` is set
/// once the last one is in and the model is about to write.
struct PrefillProgress: Equatable {
    var part: Int
    var total: Int
    var complete = false
}

/// What a backend tells the UI while a run is going.
enum AIRunEvent {
    /// The engine moved through the prompt (see `PrefillProgress`).
    case prefill(PrefillProgress)
    /// The prompt is built and about to be read; `estimatedTokens` is `ContextBudget.estimatedTokens`.
    case reading(estimatedTokens: Int)
    case finished(AIRunStats)
}

/// Live state of one run, for `AIProgressView`.
struct AIRunProgress: Equatable {
    /// Earlier stages that have already finished in this multi-stage run, one
    /// summary line each. The status line shows only the current stage; these
    /// say what a run went through (`NoteProgress` reads them for its bar).
    var completedStages: [String] = []
    /// Stage names: "Reading the session", "Writing the note".
    var readTitle = "Reading"
    var writeTitle = "Writing"
    var startedAt: Date?
    /// Set when the first text arrives: reading ends, writing starts.
    var firstTokenAt: Date?
    var estimatedPromptTokens: Int?
    /// Streamed chunks (about one per token) until the engine reports the real count.
    var tokensWritten = 0
    var stats: AIRunStats?
    /// Overall position in a multi-call run (a digest), kept across stages.
    var steps: AIRunSteps?
    /// When the run's first stage began, kept across stages: the status line's
    /// elapsed counter runs from here.
    var runStartedAt: Date?
    /// What retrieval found, put before the stage while the model reads
    /// ("1 mention, in the Oct 13 session"). Kept across stages; built from
    /// search results, never by a model.
    var lead: String?
    /// Where the engine is in reading the current prompt; nil before it reports.
    var prefill: PrefillProgress?
    /// One or two words from the question that matched the material, shown while
    /// the last part is read. Chosen by search matching, never by a model.
    var analyzing: String?

    /// Advances to a new read/write stage, keeping a one-line summary of the
    /// stage that just finished in `completedStages`.
    mutating func beginStage(readTitle: String, writeTitle: String, startedAt: Date) {
        var history = completedStages
        if let prevStart = self.startedAt,
           self.firstTokenAt != nil || self.tokensWritten > 0 || self.stats != nil {
            let detail = self.estimatedPromptTokens.map(AIProgressFormat.estimatedTokens)
            let elapsed = AIProgressFormat.elapsed(startedAt.timeIntervalSince(prevStart))
            let summary = [self.readTitle, detail, elapsed].compactMap { $0 }.joined(separator: " · ")
            history.append(summary)
        }
        let runStart = runStartedAt ?? self.startedAt ?? startedAt
        let lead = lead
        self = AIRunProgress(
            completedStages: history,
            readTitle: readTitle,
            writeTitle: writeTitle,
            startedAt: startedAt,
            steps: steps
        )
        runStartedAt = runStart
        self.lead = lead
    }

    /// Appends a completed step (such as a deterministic search or a local tool call)
    /// to the stage list above the active model stage.
    mutating func recordCompletedStage(_ text: String) {
        guard !text.isEmpty else { return }
        completedStages.append(text)
    }
}

/// Measured speeds for one model on this Mac, as a moving average. Numbers
/// only, kept in UserDefaults (per Mac) as a flat `[String: Double]`:
/// "read", "write" and "output.<task>" (typical reply tokens for that task).
struct ModelSpeed: Equatable {
    var read: Double?
    var write: Double?
    var outputs: [String: Double] = [:]

    /// Weight of the newest run: recent enough to follow a thermal slowdown,
    /// steady enough that one odd run doesn't swing the estimate.
    private static let newest = 0.3
    private static let outputPrefix = "output."

    init(read: Double? = nil, write: Double? = nil, outputs: [String: Double] = [:]) {
        self.read = read
        self.write = write
        self.outputs = outputs
    }

    /// From the UserDefaults form (a property-list dictionary); unknown keys are ignored.
    init(stored: [String: Double]) {
        self.init(read: stored["read"], write: stored["write"])
        for (key, value) in stored where key.hasPrefix(Self.outputPrefix) {
            outputs[String(key.dropFirst(Self.outputPrefix.count))] = value
        }
    }

    var stored: [String: Double] {
        var out: [String: Double] = [:]
        if let read { out["read"] = read }
        if let write { out["write"] = write }
        for (task, value) in outputs { out[Self.outputPrefix + task] = value }
        return out
    }

    /// Typical reply length in tokens for `task`, once one has run.
    func expectedOutput(for task: AITask) -> Int? { outputs[task.rawValue].map { Int($0) } }

    func folding(_ stats: AIRunStats) -> ModelSpeed {
        var next = ModelSpeed(
            read: Self.blend(read, stats.readTokensPerSecond),
            write: Self.blend(write, stats.writeTokensPerSecond),
            outputs: outputs)
        if let task = stats.task, stats.writeTokensPerSecond != nil, let tokens = stats.outputTokens {
            next.outputs[task.rawValue] = Self.blend(outputs[task.rawValue], Double(tokens))
        }
        return next
    }

    private static func blend(_ old: Double?, _ sample: Double?) -> Double? {
        guard let sample else { return old }
        guard let old else { return sample }
        return old * (1 - newest) + sample * newest
    }
}
