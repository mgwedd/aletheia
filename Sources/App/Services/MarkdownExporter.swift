import Foundation

/// Renders sessions to plain Markdown the therapist can save, print, or drop
/// into another document. Pure string building so it's easy to test and has
/// no dependency on the file layer.
enum MarkdownExporter {
    /// `consent` is the body of the "Recording consent" section, one fact per
    /// line; nil leaves the section out.
    static func session(date: Date, patientName: String, transcript: String?, summary: String?,
                        consent: [String]? = nil) -> String {
        var lines: [String] = [
            "# \(patientName)",
            "",
            "**Date:** \(ExportDate.session(date))",
            "",
        ]

        let summaryText = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transcriptText = transcript.map { TranscriptStyler.forReader($0, callAudioName: Prompts.clientFirstName(patientName)) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !summaryText.isEmpty {
            lines += ["## Summary", "", summaryText, ""]
        }
        if !transcriptText.isEmpty {
            lines += ["## Transcript", "", verbatim(transcriptText), ""]
        }
        if let consent, !consent.isEmpty {
            lines += ["## \(RecordingConsent.exportHeading)", ""] + consent.map { "- \($0)" } + [""]
        }
        if summaryText.isEmpty && transcriptText.isEmpty {
            lines += ["_No transcript or summary recorded for this session yet._", ""]
        }
        return lines.joined(separator: "\n")
    }

    /// `text` with a backslash before each character Markdown would act on, so a
    /// transcript reads word for word in every format made from the document
    /// ("f**k", "5*3*2"), instead of losing the character to bold or a list.
    static func verbatim(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line -> String in
            let escaped = line.replacingOccurrences(
                of: #"[\\`*_~<]|(?<=\])\(|&(?=#?\w+;)"#, with: #"\\$0"#, options: .regularExpression)
            let lead = escaped.prefix { $0 == " " || $0 == "\t" }
            let rest = escaped.dropFirst(lead.count)
            if let number = rest.range(of: "^[0-9]+(?=[.)] )", options: .regularExpression) {
                return "\(lead)\(rest[number])\\\(rest[number.upperBound...])"
            }
            // "Mother:" on its own would be made a heading, without its colon.
            let bare = rest.trimmingCharacters(in: .whitespaces)
            if NoteMarkdown.standaloneLabel(bare) != nil { return "\(lead)\(bare.dropLast())\\:" }
            guard let first = rest.first, "#>+-".contains(first) else { return escaped }
            return "\(lead)\\\(rest)"
        }.joined(separator: "\n")
    }
}
