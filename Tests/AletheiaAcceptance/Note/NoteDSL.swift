@testable import Aletheia
import AppKit
import Foundation

/// How much the note says (its depth).
enum Depth {
    case concise, natural, detailed

    var setting: AnswerDepth {
        switch self {
        case .concise: .concise
        case .natural: .natural
        case .detailed: .detailed
        }
    }
}

/// The AI effort choice.
enum Effort {
    case fast, normal, focus

    var setting: AnswerEffort {
        switch self {
        case .fast: .fast
        case .normal: .normal
        case .focus: .focus
        }
    }
}

/// The note formats a test names.
enum NoteFormat {
    case summary, soap, dap, birp, girp

    var progress: ProgressNoteFormat {
        switch self {
        case .summary: .narrative
        case .soap: .soap
        case .dap: .dap
        case .birp: .birp
        case .girp: .girp
        }
    }
}

extension Then where Subject == DepthMenu {
    func offersTheDepths() {
        expect(Copy.depthChoices.allSatisfy(subject.depths.contains),
               "expected the menu to offer \(Copy.depthChoices), found \(subject.depths)")
    }
    func offersAnAIEffortChoice() {
        expect(Copy.effortChoices.allSatisfy(subject.efforts.contains),
               "expected the menu to offer the AI effort levels \(Copy.effortChoices), found \(subject.efforts)")
    }
}

extension Then where Subject == NotePane {
    func endsWithACoverageLine() {
        guard let coverage = subject.coverage else { return fail("the note has no coverage line") }
        expect(coverage.hasPrefix(Copy.coverageLead) && coverage.contains(Copy.wholeSessionSummary)
                   && coverage.contains(Copy.quotedLines),
               "expected a coverage line saying every part was summarized and how many lines were quoted, found \"\(coverage)\"")
    }

    func saysTheWholeTranscriptWasRead() {
        guard let coverage = subject.coverage else { return fail("the note has no coverage line") }
        expect(coverage.hasPrefix(Copy.coverageLead) && coverage.contains(Copy.wholeTranscript),
               "expected the coverage line to say the whole transcript was read, found \"\(coverage)\"")
    }

    func countsFollowUpLookups() {
        guard let coverage = subject.coverage else { return fail("the note has no coverage line") }
        expect(coverage.contains(Copy.wholeSessionSummary), "the coverage line leaves out the summary: \"\(coverage)\"")
        expect(coverage.contains(Copy.followUpLookup), "the coverage line counts no follow-up lookups: \"\(coverage)\"")
    }

    func countsNoFollowUpLookups() {
        guard let coverage = subject.coverage else { return fail("the note has no coverage line") }
        expect(coverage.contains(Copy.wholeSessionSummary), "the coverage line leaves out the summary: \"\(coverage)\"")
        expect(!coverage.contains(Copy.followUpLookup), "the coverage line counts follow-up lookups: \"\(coverage)\"")
    }
}

@MainActor extension Then where Subject == NotesTab {
    func offersTheFormatsAndMyNotes() {
        let choices = subject.pickerChoices
        expect(Copy.formatNames.allSatisfy(choices.contains) && choices.contains(Copy.myNotes),
               "expected the picker to offer \(Copy.formatNames) and \(Copy.myNotes), found \(choices)")
    }

    func usesOwnInstructions(for format: NoteFormat, _ text: String) {
        expect(subject.hasOwnInstructions(for: format), "no instructions of its own were kept")
        expectEqual(subject.instructionsInEffect(for: format), text, "the instructions in effect")
    }

    func usesTheDefaultInstructions(for format: NoteFormat) {
        expect(!subject.hasOwnInstructions(for: format), "the customized instructions were not cleared")
        expectEqual(subject.instructionsInEffect(for: format), Prompts.defaultInstructions(for: format.progress),
                    "the instructions in effect")
    }

    func asksBeforeSwitching(_ question: String) {
        expectEqual(subject.questionBeforeSwitching, question, "the question before another session opens")
    }

    func switchesWithoutAsking() {
        expectEqual(subject.questionBeforeSwitching, nil, "the question before another session opens")
    }

    func hasInTheEditor(_ text: String) {
        expectEqual(subject.textInEditor, text, "the unsaved text in the editor")
    }

    func isNotBeingEdited() {
        expectEqual(subject.textInEditor, nil, "the unsaved text in the editor")
    }

    func hasSaved(_ text: String, as format: NoteFormat) {
        expectEqual(subject.savedNote(format.progress), text, "the saved note")
    }

    func asksAboutTheTranscriptBeforeSigning() {
        expect(subject.asksAboutTheTranscriptBeforeSigning, "Sign note did not ask about the unsaved transcript edits")
        expect(!subject.asksToConfirmSigning, "Sign note went on to sign with unsaved transcript edits")
    }

    func asksToConfirmSigning() {
        expect(subject.asksToConfirmSigning, "Sign note did not ask to confirm signing")
        expect(!subject.asksAboutTheTranscriptBeforeSigning, "Sign note asked about a transcript with nothing unsaved")
    }

    func showsTheNoteButNoEditOrSign(_ text: String) {
        expect(subject.pane.shown.contains(text), "the note reads \"\(subject.pane.shown)\"")
        expect(!subject.offersEditAndSign, "Edit and Sign note are offered on a note about to be replaced")
    }

    func isSigned() {
        expect(subject.isSigned, "the note is not signed")
    }

    func refusedToSignAndShows(_ text: String) {
        expect(!subject.isSigned, "a note that wasn't on screen was signed")
        expect(subject.pane.shown.contains(text), "the note reads \"\(subject.pane.shown)\"")
        expect(subject.alerts.last?.message.hasPrefix(Copy.noteChanged) == true,
               "nothing says the note changed: \(subject.alerts.map(\.message))")
    }

    func keepsMyNotesAs(_ text: String) {
        expectEqual(subject.myNotesOnDisk, text, "My Notes on disk")
    }
}

extension Then where Subject == NotePane {
    func showsTheEmptyState(for format: NoteFormat) {
        expectEqual(subject.emptyTitle, NoteWords.emptyTitle(format: format.progress), "the empty title")
        expectEqual(subject.generateButton, NoteWords.generateButton(format: format.progress), "the generate button")
    }

    func isWritingWithStop() {
        expect(subject.isWriting && subject.offersStop, "the note is not being written with a Stop button")
        expect(subject.statusLine?.range(of: #"\d+:\d{2}$"#, options: .regularExpression) != nil,
               "the status line has no elapsed time: \(String(describing: subject.statusLine))")
    }

    func keepsTheTextWrittenSoFar(_ text: String) {
        expect(!subject.isWriting, "the note is still being written")
        expect(subject.shown.contains(text), "the note lost the text written so far; it shows \"\(subject.shown)\"")
    }

    func hasTheSoapSections(speakersAre name: String) {
        var position = subject.text.startIndex
        for section in Copy.soapSections {
            guard let found = subject.text.range(of: section, range: position..<subject.text.endIndex) else {
                return fail("the note has no \(section) section after the one before it: \"\(subject.text)\"")
            }
            position = found.upperBound
        }
        expect(subject.text.contains("You") && subject.text.contains(name),
               "speakers should read as You and \(name): \"\(subject.text)\"")
        expect(!subject.text.contains("Y:") && !subject.text.contains("C:"),
               "speaker codes were left in the note: \"\(subject.text)\"")
    }

    func isWaiting(for status: String) {
        expect(subject.isWaiting && subject.waitingStatus == status,
               "expected waiting with \"\(status)\", found \(String(describing: subject.waitingStatus)), waiting: \(subject.isWaiting)")
        expect(subject.offersCancel, "the waiting note has no Cancel button")
    }

    func asksBeforeReplacing(editedText: String) {
        expect(subject.asksBeforeReplacing, "Regenerate replaced the edited note without asking")
        expectEqual(subject.text, editedText, "the edited note")
    }

    func showsOutdatedMessage() {
        expectEqual(subject.outdatedMessage, NoteWords.outdatedMessage, "the outdated message")
    }

    func showsNoOutdatedMessage() {
        expectEqual(subject.outdatedMessage, nil, "the outdated message")
    }

    func showsText(_ text: String) {
        expectEqual(subject.shown, text, "the note")
    }

    func keepsTheDraftWithNoTranscriptLines(_ draft: String) {
        expect(subject.shown.contains(draft), "the draft is gone: the note reads \"\(subject.shown)\"")
        expect(!subject.shown.contains(Copy.echoedLine) && !subject.shown.contains("<transcript"),
               "transcript lines reached the note: \"\(subject.shown)\"")
    }

    /// The Summary keeps its whole sentences up to `words`, drops the rest, and
    /// still holds `risk`, which came after the limit.
    func keepsWholeSentences(upTo words: Int, andTheRiskSentence risk: String) {
        let shown = subject.shown
        expect(shown.contains(Copy.lastSentenceWithinConcise), "the note lost a sentence within the limit: \"\(shown)\"")
        expect(!shown.contains(Copy.firstSentencePastConcise), "the note runs past \(words) words: \"\(shown)\"")
        expect(shown.contains(risk), "the note dropped the risk statement: \"\(shown)\"")
        let rest = shown.replacingOccurrences(of: risk, with: "")
        expect(rest.split(whereSeparator: \.isWhitespace).count <= words, "the note runs past \(words) words: \"\(shown)\"")
        expect(shown.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("."), "the note ends mid-sentence: \"\(shown)\"")
    }

    func saysTheCheckReturnedTheSessionMaterial() {
        guard let coverage = subject.coverage else { return fail("the note has no coverage line") }
        expect(coverage.contains(Copy.checkCopiedSource), "the coverage line doesn't say the check copied the session: \"\(coverage)\"")
    }

    func saysItWasShortened() {
        expect(subject.coverage?.contains(Copy.shortenedToConcise) == true,
               "nothing says the note was shortened: \(String(describing: subject.coverage))")
    }

    func saysItIsCutOff() {
        expect(subject.coverage?.contains(Copy.noteCutOff) == true,
               "nothing says the note is cut off: \(String(describing: subject.coverage))")
    }

    func keepsTheMarkdown(_ markdown: String) {
        expect(subject.text.contains(markdown), "the saved note lost \"\(markdown)\": it reads \"\(subject.text)\"")
    }
}

extension Then where Subject == ShownAlert {
    func isTheModelNotDownloadedAlert() {
        expectEqual(subject.title, Copy.notDownloadedTitle, "the alert title")
        expect(subject.offers.contains(Copy.downloadModel), "the alert offers \(subject.offers), not \(Copy.downloadModel)")
    }
}

extension Then where Subject == CopiedNote {
    func isFormattedForAPasteWithAFormattedHeading(_ heading: String, bullet item: String) {
        expectEqual(subject.buttonTitle, Copy.copied, "the button title")
        guard let rich = subject.rich else { return fail("nothing rich went on the pasteboard") }
        let text = rich.string as NSString
        let headingRange = text.range(of: heading)
        guard headingRange.location != NSNotFound else { return fail("the heading \(heading) is missing: \(rich.string)") }
        let font = rich.attribute(.font, at: headingRange.location, effectiveRange: nil) as? NSFont
        expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true, "the heading \(heading) is not bold")
        expect(rich.string.contains("\(Copy.bullet)\t\(item)") || rich.string.contains("\(Copy.bullet) \(item)"),
               "the list item \(item) has no bullet: \(rich.string)")
        expect(!subject.plain.contains("##") && !subject.plain.contains("**"),
               "raw Markdown symbols reached the clipboard: \(subject.plain)")
    }
}

extension Then where Subject == SteeredModel {
    func askedWith(_ text: String) {
        expect(subject.requestTexts.last?.contains(text) == true, "the last request does not contain \"\(text)\"")
    }

    /// The last request ends, after the session, by asking for the summary at `depth`'s length.
    func endsByAskingForTheSummary(at depth: Depth) {
        guard let last = subject.requestTexts.last,
              let task = last.range(of: Copy.summaryTask, options: .backwards),
              let material = last.range(of: "</transcript>", options: .backwards) else {
            return fail("the request doesn't ask for a summary of the whole session")
        }
        expect(material.upperBound <= task.lowerBound, "the summary is asked for before the session, not after it")
        let tail = last[task.lowerBound...]
        expect(tail.contains(Copy.summaryLengths[depth] ?? "?"),
               "the closing request doesn't give the \(depth) length: \"\(tail)\"")
    }

    func sentTheTranscriptAsMaterial(containing line: String) {
        guard let last = subject.requestTexts.last,
              let open = last.range(of: "<transcript>"),
              let close = last.range(of: "</transcript>", range: open.upperBound..<last.endIndex) else {
            return fail("the transcript was not sent inside its tags")
        }
        expect(last[open.upperBound..<close.lowerBound].contains(line),
               "the line \"\(line)\" is not inside the transcript tags")
    }
}

/// Someone reading the Notes pane while a note is written. Their view of the
/// note applies the app's follow rule to what the pane shows at each look.
final class NoteReader {
    private var follow = NoteFollow()
    private var lastText = ""
    /// Whether the view went to the end of the note at the last look.
    private(set) var wentToTheEnd = false

    func looks(at pane: NotePane) {
        wentToTheEnd = follow.update(writing: pane.isWriting, textGrew: pane.text != lastText)
        lastText = pane.text
    }

    /// Scrolls well up from the end of the note.
    func scrollsUp() { follow.scrolled(distanceFromEnd: 400) }
}

extension Then where Subject == NoteReader {
    func keepsTheNewestTextInView() {
        expect(subject.wentToTheEnd, "the view did not keep up with the note as it was written")
    }

    func isTakenToTheEnd() {
        expect(subject.wentToTheEnd, "the view was not taken to the end of the finished note")
    }
}

extension Then where Subject == NoteReadyCenter.Notice {
    func names(_ format: String, for patient: String) {
        expectEqual(subject.title, format, "the notice's title")
        expect(subject.detail.hasPrefix(patient), "the notice does not name \(patient): \"\(subject.detail)\"")
    }
}

/// A notification as "title: body".
extension Then where Subject == String {
    func namesNoOne(called name: String) {
        let initials = name.split(separator: " ").compactMap(\.first).map(String.init)
        var parts = name.split(separator: " ").map(String.init)
        parts.append(initials.joined())
        parts.append(initials.joined(separator: ".") + ".")
        for part in parts {
            expect(!subject.contains(part), "the notification names the patient: \(subject)")
        }
    }
}

extension Then where Subject == AppNavigator.PendingSession? {
    func isTheNotesTab(of stored: StoredSession, in format: NoteFormat) {
        expectEqual(subject, AppNavigator.PendingSession(
            patientID: stored.patient.id, sessionID: stored.session.id, initialTab: .notes, initialNoteFormat: format.progress),
            "the session Open Note goes to")
    }
}
