import Foundation

/// Shortens a session digest that doesn't fit its room. The digest prompts ask
/// for risk flags near the end, so cutting a digest at its end would lose them
/// first: the lines about risk stay in, and the rest is cut.
enum DigestShortening {
    static let marker = " [digest cut]"

    /// The words for what the digest prompts call a risk flag.
    private static let riskWord = try? NSRegularExpression(
        pattern: #"\b(?i:risks?|suicid\w*|harm(?:s|ed|ing|ful)?|homicid\w*|abus\w*|violen\w*|overdos\w*|safety|alcohol\w*|drugs?)\b|\b(?:SI|HI|SH)\b"#)
    /// A digest doesn't always name the flag: "- Told You she wanted to die".
    private static let riskPhrases = RiskPhraseMatcher(LongSessionNote.defaultRiskPhrases, in: .note)

    /// Where the first wording about risk sits in `line`, if any does.
    private static func risk(in line: String) -> Range<String.Index>? {
        let named = riskWord?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))?.range
        return (named ?? riskPhrases.firstMatch(in: line)).flatMap { Range($0, in: line) }
    }

    /// The lines of a digest about risk: any that names it, with the heading it
    /// is under (it may be "She denied:"), and every line under a heading that
    /// names it ("**Risk flags:**"), up to the next heading.
    static func riskLines(_ lines: [String]) -> Set<Int> {
        var found = Set<Int>()
        var heading: Int?
        var underRisk = false
        for (index, line) in lines.enumerated() {
            let named = risk(in: line) != nil
            if isHeading(line) {
                heading = index
                underRisk = named
            }
            guard named || underRisk else { continue }
            found.insert(index)
            if let heading { found.insert(heading) }
        }
        return found
    }

    /// A line that only names what follows: "## Risk", "**Risk flags**", "- Risk flags:".
    private static func isHeading(_ line: String) -> Bool {
        let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: "-•+ \t"))
        return bare.hasPrefix("#") || (bare.hasPrefix("**") && bare.hasSuffix("**"))
            || bare.trimmingCharacters(in: CharacterSet(charactersIn: "*_ ")).hasSuffix(":")
    }

    /// `digest` within `limit` characters, and whether it was cut. A cut digest
    /// is its lines about risk (in two thirds of the room, or more when the rest
    /// is short) and its start, in the digest's own order, with "…" wherever
    /// something is left out, then `marker`. With `onOneLine` its lines are run together.
    static func fit(_ digest: String, to limit: Int, onOneLine: Bool = false) -> (text: String, cut: Bool) {
        if !onOneLine, digest.count <= limit { return (digest, false) }
        let separator = onOneLine ? " " : "\n"
        let lines = digest.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let whole = lines.joined(separator: separator)
        guard whole.count > limit else { return (whole, false) }
        let room = limit - marker.count
        guard room > 10 else { return (String(whole.prefix(max(0, limit))), true) }

        var kept: [Int: String] = [:]
        var used = 0
        /// Whole lines while they fit under `cap`, then a part of the next one.
        /// Each costs two characters more: its separator, and a "…" after it.
        func take(_ indices: [Int], cap: Int) {
            for index in indices {
                let line = shortened(lines[index], to: cap - used - 2)
                guard !line.isEmpty else { return }
                kept[index] = line
                used += line.count + 2
                if line != lines[index] { return }
            }
        }
        let flagged = riskLines(lines)
        let others = lines.indices.filter { !flagged.contains($0) }
        let othersCost = others.reduce(0) { $0 + lines[$1].count + 2 }
        take(flagged.sorted(), cap: max(room * 2 / 3, room - othersCost))
        take(others, cap: room)

        var out = ""
        var next = 0
        for index in kept.keys.sorted() {
            if index > 0, index != next, !out.hasSuffix("…") { out += "…" }
            if !out.isEmpty, next > 0 { out += separator }
            out += kept[index] ?? ""
            next = index + 1
        }
        return (out + marker, true)
    }

    /// `line`, or as much of it as fits `limit` with "…" at each cut end: its
    /// start, or the part around its wording about risk when that comes later.
    private static func shortened(_ line: String, to limit: Int) -> String {
        guard line.count > limit else { return line }
        let width = limit - 2
        guard width > 3 else { return "" }
        var start = 0
        if let found = risk(in: line) {
            let position = line.distance(from: line.startIndex, to: found.lowerBound)
            if position > width / 2 { start = min(position - width / 3, line.count - width) }
        }
        let part = String(line.dropFirst(start).prefix(width))
        return (start > 0 ? "…" : "") + part + (start + part.count < line.count ? "…" : "")
    }
}
