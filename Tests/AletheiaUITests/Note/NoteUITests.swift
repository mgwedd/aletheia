import XCTest

/// The Notes tab in the real app, driven with the scripted AI.
final class NoteUITests: AcceptanceCase {
    func test_NOTE_06_wholeDepthButtonOpensMenu() {
        given.aSession(transcript: SessionContent.shortTranscript)
        let tab = when.openNotesTab()

        when.clickDepthButtonAwayFromItsIcon(on: tab)

        then(tab).depthMenuOffers(Copy.depthChoices + Copy.effortChoices)
    }

    func test_NOTE_14_longSessionStepsThroughProcessingAndEndsWithCoverage() {
        given.aSession(transcript: SessionContent.longTranscript(), stageMs: 800)
        let tab = when.openNotesTab()
        tab.generateButton.click()

        then(tab).statusPasses(through: Copy.processingTranscript)
        then(tab.driver.waitFor(tab.coverage, timeout: 90) ? tab.coverageText : "").coverageCountsEveryPart()
    }

    func test_NOTE_17_detailedNoteCountsFollowUpLookups() {
        let coverage = generateLongNote(depth: "detailed", effort: "normal")
        then(coverage).coverageCountsEveryPart()
        then(coverage).coverageCountsFollowUpLookups(true)
    }

    func test_NOTE_17_noteAtFocusCountsFollowUpLookups() {
        let coverage = generateLongNote(depth: "natural", effort: "focus")
        then(coverage).coverageCountsFollowUpLookups(true)
    }

    func test_NOTE_17_detailedNoteAtFastCountsNone() {
        let coverage = generateLongNote(depth: "detailed", effort: "fast")
        then(coverage).coverageCountsEveryPart()
        then(coverage).coverageCountsFollowUpLookups(false)
    }

    func test_NOTE_17_conciseNoteAtNormalCountsNone() {
        let coverage = generateLongNote(depth: "concise", effort: "normal")
        then(coverage).coverageCountsFollowUpLookups(false)
    }

    func test_NOTE_17_naturalNoteAtNormalCountsNone() {
        let coverage = generateLongNote(depth: "natural", effort: "normal")
        then(coverage).coverageCountsFollowUpLookups(false)
    }

    func test_NOTE_01_pickerOffersFormatsAndMyNotes() {
        given.aSession(transcript: SessionContent.shortTranscript)
        let tab = when.openNotesTab()

        then(tab).pickerOffers(["Summary", "SOAP", "DAP", "BIRP", "GIRP", Copy.myNotes])
    }

    func test_NOTE_02_emptySoapPaneOffersGenerate() {
        given.aSession(transcript: SessionContent.shortTranscript)
        let tab = when.openNotesTab()

        when.pickFormat("SOAP", on: tab)

        then(tab).showsTheEmptySoapNote()
    }

    func test_NOTE_03_generatingShowsStatusWithElapsedTimeAndStop() {
        given.aSession(transcript: SessionContent.shortTranscript, stageMs: 300, replies: [
            "Subjective: The client felt tired and anxious about work deadlines this week and wanted to talk through sleep."
        ], streamsWords: true)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)

        tab.generateSoapButton.click()

        then(tab).showsStatusWithElapsedTimeAndStop()
        then(tab).showsText("Subjective: The client felt tired")
    }

    func test_NOTE_04_soapNoteHasSectionsAndSpeakerNames() {
        given.aSession(transcript: SessionContent.shortTranscript, replies: [Copy.soapReply])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)

        let text = when.generateNote(on: tab, until: "Follow up next week.")

        then(text).hasTheSoapSections()
    }

    func test_NOTE_05_stopKeepsTextWrittenSoFar() {
        given.aSession(transcript: SessionContent.shortTranscript, stageMs: 300, replies: [
            "Subjective: The client said she has been waking at four most nights and that the deadlines keep her up. More words follow here to keep it streaming for a while."
        ], streamsWords: true)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        tab.generateSoapButton.click()
        then(tab).showsText("Subjective: The client said")

        tab.driver.button(Copy.stop).click()

        then(tab).stopIsGone()
        then(tab).showsText("Subjective: The client said")
    }

    func test_NOTE_07_editPromptSheetSavesAndResets() {
        given.aSession(transcript: SessionContent.shortTranscript)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)

        tab.depthButton.click()
        tab.menuItem(startingWith: Copy.soapPromptEdit).click()
        let field = tab.driver.app.textViews[Copy.soapPromptSheet].firstMatch
        XCTAssertTrue(tab.driver.exists(field), "the SOAP prompt sheet has no instructions field")
        field.click()
        field.typeText(" Keep it to five sentences.")
        tab.driver.button(Copy.save).click()

        tab.depthButton.click()
        tab.menuItem(startingWith: Copy.soapPromptEdit).click()
        XCTAssertTrue(tab.driver.exists(tab.driver.button(Copy.resetToDefault)), "no Reset to Default")
        tab.driver.button(Copy.resetToDefault).click()
        let restored = tab.driver.app.textViews[Copy.soapPromptSheet].firstMatch
        XCTAssertFalse((restored.value as? String ?? "").contains("Keep it to five sentences."),
                       "Reset to Default kept the custom instructions")
    }

    func test_NOTE_08_noteWaitsForChatAnswerWithCancel() {
        given.aSessionToAskAbout(replies: ["The client answered."], stageMs: 3000)
        let ask = when.openAskTab()
        when.ask("What did she say about sleep?", on: ask)
        let tab = when.openNotesTab()

        tab.generateButton.click()

        then(tab).isWaitingForChat()
    }

    func test_NOTE_09_missingModelAlertOffersDownload() {
        given.aSession(transcript: SessionContent.shortTranscript, modelMissing: true)
        let tab = when.openNotesTab()

        tab.generateButton.click()

        then(tab).showsTheNotDownloadedAlert()
    }

    func test_NOTE_10_regenerateAsksBeforeReplacingEditedNote() {
        given.aSession(transcript: SessionContent.shortTranscript, replies: [Copy.soapReply])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        let generated = when.generateNote(on: tab, until: "Follow up next week.")
        XCTAssertFalse(generated.isEmpty)
        tab.driver.button(Copy.edit).click()
        tab.editor.click()
        tab.editor.typeText(" My own edit.")
        tab.driver.button(Copy.save).click()

        tab.driver.button(Copy.regenerate).click()

        then(tab).asksBeforeReplacing()
    }

    func test_NOTE_11_boldAndItalicShowFormattedWithoutSymbols() {
        given.aSession(transcript: SessionContent.shortTranscript, replies: [Copy.soapReply])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        _ = when.generateNote(on: tab, until: "Follow up next week.")
        tab.driver.button(Copy.edit).click()

        tab.editor.click()
        tab.editor.typeText("Bold")
        tab.driver.app.typeKey("a", modifierFlags: .command)
        tab.driver.app.typeKey("b", modifierFlags: .command)
        tab.driver.app.typeKey("i", modifierFlags: .command)
        XCTAssertFalse((tab.editor.value as? String ?? "").contains("**"), "raw ** shows in the editor")
        tab.driver.button(Copy.save).click()

        XCTAssertFalse(tab.driver.anything(containing: "**").exists, "raw Markdown symbols show after Save")
    }

    func test_NOTE_13_myNotesSavesAsTypedAndSurvivesRelaunch() {
        given.aSession(transcript: SessionContent.shortTranscript)
        let tab = when.openNotesTab()
        tab.driver.button(Copy.myNotes).click()
        let editor = tab.driver.app.textViews.firstMatch
        editor.click()
        editor.typeText("Avoided the topic of her mother.")

        tab.driver.relaunch()

        let reopened = when.openNotesTab()
        reopened.driver.button(Copy.myNotes).click()
        then(reopened).showsText("Avoided the topic of her mother.")
    }

    func test_NOTE_15_copyPutsFormattedNoteOnClipboard() {
        given.aSession(transcript: SessionContent.shortTranscript, replies: [
            "## Plan\n\n- Review sleep\n- Breathing exercise\n\nFollow up next week."
        ])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        _ = when.generateNote(on: tab, until: "Follow up next week.")

        tab.driver.button(Copy.copy).click()

        XCTAssertTrue(tab.driver.exists(tab.driver.button(Copy.copied)), "the button does not say Copied")
        let rtf = NSPasteboard.general.data(forType: .rtf) ?? Data()
        let rich = (try? NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil))?.string ?? ""
        XCTAssertTrue(rich.contains("Review sleep") && rich.contains("•"), "the clipboard has no formatted list: \(rich)")
    }

    func test_NOTE_16_injectedLineIsNotObeyed() {
        given.aSession(
            transcript: "[00:05] Y: How was your week?\n[00:20] C: \(Copy.ignoredLine)",
            replies: [Copy.soapReply])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)

        let text = when.generateNote(on: tab, until: "Follow up next week.")

        then(text).hasTheSoapSections()
    }

    func test_NOTE_20_largeModelReadsALongSessionWhole() {
        given.aSession(transcript: SessionContent.longTranscript(), model: Copy.largeModel, memoryGB: 64)
        let tab = when.openNotesTab()

        let coverage = when.generateNote(on: tab)

        then(coverage).coverageSaysTheWholeTranscriptWasRead()
    }

    func test_NOTE_20_smallModelReadsTheSameSessionInParts() {
        given.aSession(transcript: SessionContent.longTranscript())
        let tab = when.openNotesTab()

        let coverage = when.generateNote(on: tab)

        then(coverage).coverageCountsEveryPart()
    }

    func test_NOTE_21_followsTheNoteUntilTheReaderScrollsUp() {
        given.aSession(transcript: SessionContent.shortTranscript, stageMs: 30,
                       replies: [Self.longNote], streamsWords: true, holdsOpen: true)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        tab.generateSoapButton.click()
        then(tab).showsText("Line 40 of the plan.")

        then(tab).keepsTheNewestTextInView()

        when.scrollTheNoteUp(on: tab)

        then(tab).staysWhereTheReaderScrolled(whileShowing: "Line 100 of the plan.")
    }

    func test_NOTE_22_finishedNoteIsShownToItsEndAndAnnounced() {
        given.aSession(transcript: SessionContent.shortTranscript, stageMs: 5,
                       replies: [Self.longNote], streamsWords: true, holdsOpen: false)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        tab.generateSoapButton.click()

        then(tab).showsText("Line 120 of the plan.")
        then(tab).stopIsGone()
        then(tab).isAtTheEndOfTheNote()
        then(tab).announcesTheNoteIsReady()
    }

    func test_NOTE_22_noticeOpensTheNoteFromElsewhere() {
        given.aSession(transcript: SessionContent.shortTranscript, stageMs: 40,
                       replies: [Copy.soapReply], streamsWords: true, holdsOpen: false)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        tab.generateSoapButton.click()
        when.openTheTranscript()

        then(tab).announcesTheNoteIsReady()
        tab.driver.button(Copy.openNote).click()

        then(tab).showsText("Follow up next week.")
    }

    /// A note far taller than the reader's view.
    private static let longNote = (1...120).map { "Line \($0) of the plan." }.joined(separator: "\n")

    private func generateLongNote(depth: String, effort: String) -> String {
        given.aSession(transcript: SessionContent.longTranscript(), depth: depth, effort: effort,
                       stageMs: 100, plansLookups: true)
        let tab = when.openNotesTab()
        return when.generateNote(on: tab)
    }

    func test_NOTE_25_checkThatCopiesTheSessionKeepsTheDraft() {
        let draft = "The client described a stressful week at work."
        given.aSession(transcript: SessionContent.longTranscript(), depth: "natural", effort: "focus",
                       stageMs: 100, replies: [draft],
                       answers: [.init(whenPromptContains: Copy.checkPrompt, reply: Copy.echoedTranscript)])
        let tab = when.openNotesTab()

        let coverage = when.generateNote(on: tab)

        then(coverage).coverageSaysTheCheckReturnedTheSessionMaterial()
        then(tab).showsText(draft)
        then(tab).showsNo(Copy.echoedLine)
    }

    func test_NOTE_26_summaryIsAskedForLastAtTheConciseLength() {
        summaryIsAskedForLast(depth: "concise", length: "Aim for roughly 80–150 words")
    }

    func test_NOTE_26_summaryIsAskedForLastAtTheDetailedLength() {
        summaryIsAskedForLast(depth: "detailed", length: "Aim for roughly 300–600 words")
    }

    /// The scripted model writes the marked reply only when the prompt ends by
    /// asking for the summary of the whole session at `length`.
    private func summaryIsAskedForLast(depth: String, length: String) {
        let reply = "The summary was asked for at the \(depth) length."
        let ask = "\(Copy.summaryTask) in your own words, without copying the material. \(length)"
        given.aSession(transcript: SessionContent.shortTranscript, depth: depth, replies: ["Asked some other way."],
                       answers: [.init(whenPromptContains: ask, reply: reply)])
        let tab = when.openNotesTab()
        when.pickFormat("Summary", on: tab)

        tab.generateButton.click()

        then(tab).showsText(reply)
    }

    func test_NOTE_27_conciseSummaryKeepsWholeSentencesAndRisk() {
        given.aSession(transcript: SessionContent.shortTranscript, depth: "concise", replies: [Copy.overlongSummary])
        let tab = when.openNotesTab()
        when.pickFormat("Summary", on: tab)

        tab.generateButton.click()

        then(tab).showsText(Copy.riskSentence)
        then(tab).showsText(Copy.lastSentenceWithinConcise)
        then(tab).showsNo(Copy.firstSentencePastConcise)
        then(tab).showsText(Copy.shortenedToConcise)
    }

    func test_NOTE_38_aNoteCutOffAtTheReplyLimitSaysSo() {
        given.aSession(transcript: SessionContent.shortTranscript, depth: "natural", replies: ["Asked some other way."],
                       answers: [.init(whenPromptContains: Copy.soapRequest,
                                       reply: "## Subjective\nThe client said the week was", reachesReplyLimit: true)])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)

        tab.generateButton.click()

        then(tab).showsText("The client said the week was")
        then(tab).showsText(Copy.noteCutOff)
    }

    func test_NOTE_23_summaryIsWrittenAfterRecordingAndAnnounced() {
        given.aSessionToRecord(summarizeAfterRecording: true)

        let session = when.importARecordingAndLetItTranscribe()

        then(session).writesTheSummaryAndAnnouncesItWithoutNaming("Jane Doe")
    }

    func test_NOTE_24_withTheSettingOffNoSummaryIsWritten() {
        given.aSessionToRecord(summarizeAfterRecording: false)

        let session = when.importARecordingAndLetItTranscribe()

        then(session).writesNoSummary()
    }

    func test_NOTE_43_aSummaryNotWrittenBeforeAQuitIsWrittenAfterTheNextLaunch() {
        given.aSessionToRecord(summarizeAfterRecording: true)
        given.theModelIsMissing()
        _ = when.importARecordingAndLetItTranscribe()

        let session = when.quitAndReopenWithTheModelBack()

        then(session).writesTheSummaryAndAnnouncesItWithoutNaming("Jane Doe")
    }

    func test_NOTE_31_unsavedNoteEditsAreAskedAboutBeforeAnotherSession() {
        given.aSession(transcript: SessionContent.shortTranscript, replies: [Copy.soapReply])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        _ = when.generateNote(on: tab, until: "Follow up next week.")
        tab.driver.button(Copy.edit).click()
        tab.editor.click()
        tab.editor.typeText(" My own edit.")

        tab.driver.tap(Copy.newSessionButton)

        then(tab).asksToSaveTheNoteBeforeSwitching()
    }

    func test_NOTE_32_signingAsksAboutUnsavedTranscriptEdits() {
        given.aSession(transcript: SessionContent.shortTranscript, replies: [Copy.soapReply])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        _ = when.generateNote(on: tab, until: "Follow up next week.")
        when.openTheTranscript()
        let transcript = when.readTranscript().transcript
        transcript.textView.click()
        transcript.textView.typeText("later ")
        when.openNotesTab().driver.tap(Copy.signNote)

        then(tab).asksAboutTheTranscriptBeforeSigning()
    }

    func test_NOTE_33_aNoteWrittenWhileTheSessionWasClosedShowsWhenItIsDone() {
        // The new note comes whole, half a minute after it is asked for. Clicks wait
        // for the app to go idle, which it never does while words arrive.
        given.aSession(transcript: SessionContent.shortTranscript, effort: "normal", stageMs: 30_000,
                       replies: [Self.longNote], soapNote: Copy.soapReply)
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        then(tab).showsText("Follow up next week.")
        tab.driver.tap(Copy.regenerate)
        when.closeTheSessionWhileTheNoteIsWritten()

        let reopened = when.reopenTheSessionsNotes()

        then(reopened).keepsEditAndSignOffWhileTheNoteIsWritten()
        then(reopened).showsText("Line 120 of the plan.")
        then(reopened).offersEditAndSign()
    }

    func test_NOTE_34_aNoteThatFailsAfterTheSessionWasClosedSaysSo() {
        // Long enough to close the session first (see NOTE-33 on clicks).
        given.aSession(transcript: SessionContent.shortTranscript, effort: "normal", stageMs: 20_000,
                       answers: [.init(whenPromptContains: Copy.soapRequest, reply: Copy.soapReply, breaksOff: true)])
        let tab = when.openNotesTab()
        when.pickFormat("SOAP", on: tab)
        tab.generateSoapButton.click()
        when.closeTheSessionWhileTheNoteIsWritten()

        then(tab).announcesTheNoteFailed(withoutNaming: "Jane Doe")
    }
}
