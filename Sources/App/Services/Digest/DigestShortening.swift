import Foundation

/// Shortens a session digest that doesn't fit its room. The digest prompts ask
/// for risk flags near the end, so cutting a digest at its end would lose them
/// first: the lines about risk stay in, and the rest is cut.
enum DigestShortening {
    static let marker = " [digest cut]"

    private static let riskWord = try? NSRegularExpression(
        pattern: #"\b(?i:risks?|suicid\w*|self[- ]?harm\w*|homicid\w*|abus\w*|violen\w*|overdos\w*|safety)\b|\b(?:SI|HI|SH)\b"#)

    /// The lines of a digest about risk: any that names it, and every line under
    /// a heading that does ("**Risk flags:**"), up to the next heading.
    static func riskLines(_ lines: [String]) -> Set<Int> {
        var found = Set<Int>()
        var underRisk = false
        for (index, line) in lines.enumerated() {
            let named = riskWord?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            if isHeading(line) { underRisk = named }
            if named || underRisk { found.insert(index) }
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
    /// is its start, then its lines about risk (in at most two thirds of the
    /// room), then `marker`. With `onOneLine` its lines are run together.
    static func fit(_ digest: String, to limit: Int, onOneLine: Bool = false) -> (text: String, cut: Bool) {
        let separator = onOneLine ? " " : "\n"
        let lines = digest.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let whole = onOneLine ? lines.joined(separator: separator) : digest
        guard whole.count > limit else { return (whole, false) }
        let room = limit - marker.count - 1
        guard room > 10 else { return (String(whole.prefix(max(0, limit))), true) }

        let flagged = riskLines(lines)
        let risk = shortened(
            lines.indices.filter { flagged.contains($0) }.map { lines[$0] }.joined(separator: separator), to: room * 2 / 3)
        let startRoom = room - (risk.isEmpty ? 0 : risk.count + separator.count)
        let start = shortened(
            lines.indices.filter { !flagged.contains($0) }.map { lines[$0] }.joined(separator: separator), to: startRoom + 1)
        return ([start, risk].filter { !$0.isEmpty }.joined(separator: separator) + marker, true)
    }

    /// `text`, or its start and "…" within `limit` characters.
    private static func shortened(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(max(0, limit - 1))) + "…"
    }
}
