import XCTest
@testable import Aletheia

final class MarkdownExporterTests: XCTestCase {
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testSessionIncludesSummaryAndTranscriptHeadings() {
        let md = MarkdownExporter.session(
            date: date(2026, 9, 16),
            patientName: "Jane Doe",
            transcript: "[00:00] Therapist: Hello.",
            summary: "Brief check-in."
        )
        XCTAssertTrue(md.hasPrefix("# Jane Doe\n"))
        XCTAssertFalse(md.contains("Aletheia"))
        XCTAssertFalse(md.contains("AI-generated"))
        XCTAssertTrue(md.contains("## Summary"))
        XCTAssertTrue(md.contains("Brief check-in."))
        XCTAssertTrue(md.contains("## Transcript"))
        XCTAssertTrue(md.contains("[00:00] Therapist: Hello."))
    }

    /// A transcript is a record of what was said: no character in it is taken for
    /// Markdown, whatever format the document is made into.
    func testATranscriptReadsWordForWordInTheStyledFormats() {
        let transcript = """
        [00:00] You: It was f**k this and f**k that.
        [00:04] Sam: 5*3*2, a_b_c, `x`, ~~no~~ and C:\\*.txt
        [00:08] Sam: <b>loud</b> &amp; [door](slams)
        - I left.
        > She stayed.
        # nothing
        Mother:
        1. First
        1. First again
        """
        let md = MarkdownExporter.session(
            date: date(2026, 9, 16), patientName: "Jane Doe", transcript: transcript, summary: nil)
        let printed = NotePDF.attributedText(markdown: md, title: "", subtitle: "").string
        for line in transcript.components(separatedBy: "\n") {
            XCTAssertTrue(printed.contains(line), "missing \(line) in \(printed)")
        }
    }

    func testPlainTranscriptLinesAreLeftAlone() {
        let line = "[00:16] You: - No problem, 3 & 4 (maybe) at 5:00."
        XCTAssertEqual(MarkdownExporter.verbatim(line), line)
    }

    func testSessionOmitsMissingSections() {
        let md = MarkdownExporter.session(date: date(2026, 9, 16), patientName: "Jane Doe", transcript: nil, summary: nil)
        XCTAssertFalse(md.contains("## Summary"))
        XCTAssertFalse(md.contains("## Transcript"))
        XCTAssertTrue(md.contains("No transcript or summary recorded"))
    }

    func testExportedFilesCarryNoAppNameOrAIDisclaimer() throws {
        let md = MarkdownExporter.session(date: date(2026, 9, 16), patientName: "Jane Doe", transcript: nil, summary: "Note.")
        XCTAssertFalse(md.contains("Aletheia"))
        XCTAssertFalse(md.contains("AI-generated"))
        XCTAssertFalse(md.contains("Read alongside"))

        let doc = ExportDocument(title: "Jane Doe", subtitle: "SOAP · Tuesday", markdown: "## Plan\n\nRest.")
        for format in ExportFormat.allCases {
            let data = try XCTUnwrap(MainActor.assumeIsolated { ExportRenderer.data(for: format, document: doc) })
            XCTAssertNil(data.range(of: Data("Aletheia".utf8)), "\(format) export names the app")
            XCTAssertNil(data.range(of: Data("AI-generated".utf8)), "\(format) export has the AI disclaimer")
        }
    }

    func testFileNameStripsPathSeparators() {
        let name = FileSaver.fileName("Jane/Doe", "2026-09-16")
        XCTAssertFalse(name.contains("/"))
        XCTAssertTrue(name.contains("Jane-Doe"))
        XCTAssertTrue(name.contains("2026-09-16"))
    }
}
