import Foundation

/// Maps the therapist's margin comments onto positions in the transcript so the
/// text view can highlight the passage each comment is about — the in-place,
/// Google-Docs-style anchoring. A comment stores the `quotedText` it was made
/// on plus (since position anchoring) the UTF-16 offset where that quote
/// started. The offset is only a *hint*: the quote is always re-verified
/// against the transcript, so an edit that shifts text can't leave a dangling
/// character offset behind.
///
/// Pure `NSString`-range logic, no UI, so it's unit-tested in isolation and the
/// AppKit text view stays a thin shell over it.
/// What a transcript focus request scrolls to and flashes: a comment's
/// passage (a card or highlight was clicked), or a range of text (a search
/// match opened from global search).
enum TranscriptFocus: Equatable {
    case comment(String)
    case range(NSRange)
}

enum TranscriptHighlighter {
    /// What the highlighter needs to know about one comment: its id, the quoted
    /// passage, and the offset the quote started at when it was made (nil for
    /// comments written before positions were stored).
    typealias Anchor = (id: String, quote: String, start: Int?)

    struct Span: Equatable {
        let range: NSRange
        let commentID: String
    }

    /// Where a comment's quote sits in the transcript, as an `NSString` (UTF-16)
    /// range, or nil if it can't be placed confidently.
    ///
    ///  1. The hinted position still holds the quote verbatim → use it.
    ///  2. Otherwise (the transcript was edited and text shifted) → the
    ///     occurrence of the quote nearest the hint. `seconds`, the time stamp
    ///     the comment was made at, comes first: when some occurrence is on a
    ///     line with that time, only those count, at the hint too. Times move
    ///     when a session is transcribed again, so without one the hint decides.
    ///  3. No hint (a legacy comment) → the quote's only occurrence, and only if
    ///     it is unique. A quote that repeats (e.g. a speaker label) with no
    ///     position to disambiguate it is left unanchored rather than
    ///     mis-anchored to the first match.
    static func resolve(quote: String, hintStart: Int?, seconds: Int? = nil, in transcript: String) -> NSRange? {
        let needle = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let text = transcript as NSString
        let length = (needle as NSString).length

        var atHint: NSRange?
        if let hint = hintStart, hint >= 0, hint <= text.length - length {
            let candidate = NSRange(location: hint, length: length)
            if text.substring(with: candidate) == needle {
                guard let seconds, stamps(of: [candidate], in: text) != [seconds] else { return candidate }
                atHint = candidate
            }
        }

        var matches = allOccurrences(of: needle, in: text)
        guard !matches.isEmpty else { return nil }

        if let hint = hintStart {
            if let seconds {
                let timed = zip(matches, stamps(of: matches, in: text)).filter { $0.1 == seconds }.map { $0.0 }
                if !timed.isEmpty { matches = timed } else if let atHint { return atHint }
            }
            // Strict `<` keeps the earlier of two equally-near candidates.
            var nearest = matches[0]
            for match in matches where abs(match.location - hint) < abs(nearest.location - hint) {
                nearest = match
            }
            return nearest
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The time stamp each comment was made at, by comment id, for `spans`.
    static func times(of comments: [SessionComment]) -> [String: Int] {
        var times: [String: Int] = [:]
        for comment in comments {
            if let seconds = comment.anchorSeconds { times[comment.id] = Int(exactly: seconds.rounded()) }
        }
        return times
    }

    /// One highlight span per comment whose quoted passage can be placed in the
    /// transcript (see `resolve`). Comments with an empty quote, or a quote that
    /// no longer appears (e.g. the transcript was edited), or an ambiguous
    /// legacy quote, are simply left without a highlight rather than
    /// mis-anchored.
    ///
    /// Ranges are `NSString` ranges (UTF-16), matching what `NSTextView` uses,
    /// and are always within the transcript's bounds. `times` tells passages
    /// whose words repeat apart (see `times(of:)`).
    static func spans(in transcript: String, comments: [Anchor], times: [String: Int] = [:]) -> [Span] {
        var spans: [Span] = []
        for comment in comments {
            guard let range = resolve(
                quote: comment.quote, hintStart: comment.start, seconds: times[comment.id], in: transcript) else { continue }
            spans.append(Span(range: range, commentID: comment.id))
        }
        return spans
    }

    /// Ids of the comments that carry a quote but couldn't be placed in the
    /// transcript, so the rail can say so instead of silently not scrolling.
    /// Comments with no quote at all (general notes) aren't "unplaced" — they
    /// never had a passage.
    static func unplacedIDs(in transcript: String, comments: [Anchor]) -> Set<String> {
        var ids = Set<String>()
        for comment in comments {
            let quote = comment.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !quote.isEmpty else { continue }
            if resolve(quote: quote, hintStart: comment.start, in: transcript) == nil {
                ids.insert(comment.id)
            }
        }
        return ids
    }

    /// The comment a click at `index` lands on: among the spans containing that
    /// character, the shortest (most specific) one, earliest on a tie. Resolving
    /// by the placed ranges — never by re-searching the quote text — is what
    /// keeps two comments on the same repeated word distinct.
    static func commentID(at index: Int, in spans: [Span]) -> String? {
        var best: Span?
        for span in spans where NSLocationInRange(index, span.range) {
            if let current = best, current.range.length <= span.range.length { continue }
            best = span
        }
        return best?.commentID
    }

    /// Whether the view should scroll-and-flash for the current focus: there is
    /// something to focus and its token differs from the one last acted on.
    /// Focus is an event, not a state — the owner bumps the token on every
    /// click, so re-clicking the *same* comment after scrolling away still
    /// counts, while unrelated re-renders (same token) don't re-trigger the flash.
    static func isNewFocusRequest(_ focus: TranscriptFocus?, token: Int, lastHandledToken: Int?) -> Bool {
        focus != nil && token != lastHandledToken
    }

    /// The text to scroll to and flash for `focus` (UTF-16): a comment's
    /// resolved passage, or a range (a search match) still inside the text.
    static func range(for focus: TranscriptFocus, spans: [Span], length: Int) -> NSRange? {
        let range: NSRange?
        switch focus {
        case .comment(let id): range = spans.first(where: { $0.commentID == id })?.range
        case .range(let given): range = given
        }
        guard let range, range.location >= 0, range.length > 0, NSMaxRange(range) <= length else { return nil }
        return range
    }

    /// `range` with leading/trailing whitespace and newlines dropped, or nil if
    /// that leaves nothing. A selection can include stray whitespace the saved
    /// quote is trimmed of, and the stored start offset must match the *trimmed*
    /// quote.
    static func trimmed(_ range: NSRange, in transcript: String) -> NSRange? {
        let text = transcript as NSString
        guard range.location >= 0, range.length > 0, NSMaxRange(range) <= text.length else { return nil }
        var start = range.location
        var end = NSMaxRange(range)
        while start < end, isWhitespace(text.character(at: start)) { start += 1 }
        while end > start, isWhitespace(text.character(at: end - 1)) { end -= 1 }
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private static func isWhitespace(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// The time stamp of the line each of `matches` (in order) starts on, or of
    /// the nearest stamped line above it. Walks up from each match, never past
    /// the line the match before it started on, so a text without stamps is
    /// still read only once.
    private static func stamps(of matches: [NSRange], in text: NSString) -> [Int?] {
        var stamps: [Int?] = []
        var floor = 0
        var above: Int?
        for match in matches {
            var line = text.lineRange(for: NSRange(location: match.location, length: 0))
            let own = line.location
            var time = TranscriptTimeline.leadingSeconds(of: text.substring(with: line))
            while time == nil, line.location > floor {
                line = text.lineRange(for: NSRange(location: line.location - 1, length: 0))
                time = TranscriptTimeline.leadingSeconds(of: text.substring(with: line))
            }
            above = time ?? above
            floor = own
            stamps.append(above)
        }
        return stamps
    }

    /// Every non-overlapping, verbatim occurrence of `needle`, in order.
    private static func allOccurrences(of needle: String, in text: NSString) -> [NSRange] {
        var found: [NSRange] = []
        var searchFrom = 0
        while searchFrom < text.length {
            let remaining = NSRange(location: searchFrom, length: text.length - searchFrom)
            let match = text.range(of: needle, options: [.literal], range: remaining)
            guard match.location != NSNotFound, match.length > 0 else { break }
            found.append(match)
            searchFrom = NSMaxRange(match)
        }
        return found
    }
}
