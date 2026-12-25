import Foundation

/// Text-level guard against the call audio bleeding into the therapist's mic.
///
/// Speaker labels are the audio track a line came from, not voice analysis:
/// `mic.caf` is "You", `call.caf` is "Call audio".
///
/// ```
///  therapist ─► mic ───────────────────────────────► mic.caf   "You"
///                 ▲ bleed (speakers): the call re-enters the mic
///  patient ─► call app ─► speakers ─► system audio ─► call.caf  "Call audio"
/// ```
///
/// With speakers (not headphones) the same words are transcribed twice: once on
/// the call track (correct) and once on the mic track (wrongly labelled
/// "You"). This drops a mic line when its words are, in order, nearly all
/// contained in what the call was saying during that line, and cuts echoed
/// runs of words out of mic lines that also hold the therapist's own words.
///
/// ```
///  echo         call  |-- I can't sleep at all --|
///               mic    |-- I can't sleep at all --|            removed
///  reflection   call  |-- I can't sleep at all --|
///               mic                                |-- You can't sleep at all? --|   kept
///  question     mic   |-- Do you feel safe? --|
///               call                            |-- Do I feel safe? No. --|          mic kept
/// ```
///
/// What it does not fix: in-person or shared-mic sessions (every line is
/// "You"), a call track that carries non-patient system audio, and track
/// clocks that drift apart.
///
/// Pure and independent of Whisper and AVFoundation so it is unit tested
/// directly. `WhisperTranscriber.assemble` runs it on the raw mic
/// segments before the tracks are cleaned and merged. A false positive deletes
/// something the therapist actually said from the transcript (the recording
/// keeps it), so it is biased to keep: short lines and partial overlaps are
/// never dropped, and a line is never dropped only because it overlaps the
/// other track in time. An interruption is real simultaneous speech; only
/// matching words count.
enum SpeakerLeakageFilter {
    /// An echo reaches the mic while the call is saying it, so a call word
    /// counts only when it was spoken during the mic line, give or take this
    /// many seconds for the imprecision of Whisper's segment times. Two people
    /// taking turns with the same words therefore never match.
    static let spanSlack: TimeInterval = 0.5

    /// How far the estimated time of a mic word may be ahead of and behind the
    /// call word it echoes. Segments carry no word times, so each word's time
    /// is interpolated across its segment. Tighter ahead: an echo can't come
    /// before its source.
    static let maxLead: TimeInterval = 1.0
    static let maxLag: TimeInterval = 3.0

    /// Mic lines with fewer words than this are always kept: "yes", "mm-hm",
    /// "okay" are as likely to be the therapist as an echo.
    static let defaultMinWords = 5

    /// Fraction of the mic line's words that must appear, in order, in what
    /// the call was saying for the line to be treated as leakage.
    static let defaultContainment = 0.8

    /// Returns `mic` without the lines that look like leakage of `call`,
    /// preserving order. `call` is never modified.
    static func dropLeakedLines(
        mic: [TranscribedLine],
        call: [TranscribedLine],
        minWords: Int = SpeakerLeakageFilter.defaultMinWords,
        containment: Double = SpeakerLeakageFilter.defaultContainment
    ) -> [TranscribedLine] {
        guard !call.isEmpty else { return mic }
        let sortedCall = call.sorted { $0.startTime < $1.startTime }
        return mic.filter { line in
            !isLeak(line, call: sortedCall, minWords: minWords, containment: containment)
        }
    }

    /// Whether one mic line is an echo of `call` (which must be sorted by start time).
    static func isLeak(
        _ line: TranscribedLine,
        call: [TranscribedLine],
        minWords: Int = SpeakerLeakageFilter.defaultMinWords,
        containment: Double = SpeakerLeakageFilter.defaultContainment
    ) -> Bool {
        let micWords = timedWords(in: line)
        guard micWords.count >= max(1, minWords) else { return false }

        let matched = longestCommonSubsequence(micWords, wordsSpoken(during: line, in: call))
        return Double(matched) / Double(micWords.count) >= containment
    }

    /// Lowercased alphanumeric words with apostrophes removed, so "Don't" and
    /// "dont" compare equal and punctuation never matters.
    static func words(in text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    // MARK: - Echoes inside mixed lines

    /// Shortest run of matching words removed from inside a mic line. Shorter
    /// runs are too often everyday phrases both people say.
    static let defaultMinRun = 4

    /// Whole-line echoes dropped, then echoed runs cut out of the lines that
    /// mix the therapist's own words with the call's: Whisper often puts both
    /// in one mic segment. `call` is never modified.
    static func removeLeakage(
        mic: [TranscribedLine],
        call: [TranscribedLine]
    ) -> [TranscribedLine] {
        let sortedCall = call.sorted { $0.startTime < $1.startTime }
        return dropLeakedLines(mic: mic, call: sortedCall).compactMap { stripEchoedRuns(from: $0, call: sortedCall) }
    }

    /// `line` without the runs of at least `minRun` words that repeat, in
    /// order, what the call was saying during it (see `spanSlack`); nil when
    /// nothing is left. One differing word inside a run (a number written two
    /// ways) doesn't break it.
    static func stripEchoedRuns(
        from line: TranscribedLine,
        call: [TranscribedLine],
        minRun: Int = SpeakerLeakageFilter.defaultMinRun
    ) -> TranscribedLine? {
        let pieces = splitPieces(of: line.text)
        let micWords = timedWords(in: line)
        let callWords = wordsSpoken(during: line, in: call)
        guard micWords.count >= minRun, callWords.count >= minRun else { return line }

        var removed = IndexSet()
        var i = 0
        // What the call says once is echoed once: words already matched to an
        // echo don't also match the therapist repeating them right after it.
        var nextCall = 0
        while i < micWords.count {
            var best = 0
            var bestCall = nextCall
            for j in nextCall..<callWords.count where couldEcho(micWords[i], callWords[j]) {
                let length = runLength(micWords, from: i, callWords, from: j, minRun: minRun)
                if length > best {
                    best = length
                    bestCall = j
                }
            }
            if best > 0 {
                removed.insert(integersIn: micWords[i].piece...micWords[i + best - 1].piece)
                i += best
                nextCall = bestCall + best
            } else {
                i += 1
            }
        }
        guard !removed.isEmpty else { return line }

        let kept = pieces.indices.filter { !removed.contains($0) }.map { pieces[$0] }
        // A line under `defaultMinWords` words is never removed whole.
        guard kept.contains(where: { !words(in: $0).isEmpty }) else {
            return micWords.count < defaultMinWords ? line : nil
        }
        var text = Substring(kept.joined(separator: " "))
        text = text.drop { ",;:-–—.?!… ".contains($0) }
        while let last = text.last, ",;:-–— ".contains(last) { text = text.dropLast() }
        // A cut at the start leaves the rest's first word in lowercase.
        var out = String(text)
        if removed.contains(0), let first = out.first, first.isLowercase {
            out = first.uppercased() + out.dropFirst()
        }
        return TranscribedLine(source: line.source, startTime: line.startTime, endTime: line.endTime, text: out)
    }

    private struct TimedWord {
        let key: String
        /// Index of the whitespace-separated piece the word came from.
        let piece: Int
        let time: TimeInterval
    }

    private static func splitPieces(of text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// The call words the mic could have picked up during `line`.
    private static func wordsSpoken(during line: TranscribedLine, in call: [TranscribedLine]) -> [TimedWord] {
        let from = line.startTime - spanSlack
        let to = line.endTime + spanSlack
        return call
            .filter { $0.startTime <= to && $0.endTime >= from }
            .flatMap { timedWords(in: $0) }
            .filter { $0.time >= from && $0.time <= to }
    }

    /// Whether a mic word is the same word as a call word, at a time an echo
    /// of it could have.
    private static func couldEcho(_ mic: TimedWord, _ call: TimedWord) -> Bool {
        let lag = mic.time - call.time
        return mic.key == call.key && lag >= -maxLead && lag <= maxLag
    }

    /// One entry per word (as `words(in:)` splits them, so "well-known" is two),
    /// timed by its place in the segment.
    private static func timedWords(in line: TranscribedLine) -> [TimedWord] {
        let keyed = splitPieces(of: line.text).enumerated().flatMap { index, piece in
            words(in: piece).map { (index, $0) }
        }
        let span = max(0, line.endTime - line.startTime)
        return keyed.enumerated().map { position, entry in
            TimedWord(key: entry.1, piece: entry.0,
                      time: line.startTime + span * (Double(position) + 0.5) / Double(keyed.count))
        }
    }

    /// Length (in mic words) of the matching run starting at `i`/`j`, ending on
    /// a match, or 0 when it has fewer than `minRun` matched words. One word
    /// inside the run may differ, if the words either side of it match.
    private static func runLength(_ mic: [TimedWord], from i: Int, _ call: [TimedWord], from j: Int, minRun: Int) -> Int {
        var k = 0, matched = 0, length = 0, substituted = false
        while i + k < mic.count, j + k < call.count {
            if mic[i + k].key == call[j + k].key {
                matched += 1
                length = k + 1
            } else if !substituted, k > 0, i + k + 1 < mic.count, j + k + 1 < call.count,
                      mic[i + k + 1].key == call[j + k + 1].key {
                substituted = true
            } else {
                break
            }
            k += 1
        }
        return matched >= minRun ? length : 0
    }

    /// Most `mic` words that match `call` words in order (see `couldEcho`).
    private static func longestCommonSubsequence(_ mic: [TimedWord], _ call: [TimedWord]) -> Int {
        guard !mic.isEmpty, !call.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: call.count + 1)
        var current = previous
        for word in mic {
            for j in 1...call.count {
                current[j] = couldEcho(word, call[j - 1]) ? previous[j - 1] + 1 : max(previous[j], current[j - 1])
            }
            swap(&previous, &current)
        }
        return previous[call.count]
    }
}
