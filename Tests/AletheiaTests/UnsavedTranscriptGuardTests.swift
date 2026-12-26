import XCTest
@testable import Aletheia

@MainActor
final class UnsavedTranscriptGuardTests: XCTestCase {
    func testDefaultsToNothingUnsaved() {
        let guardian = UnsavedTranscriptGuard()
        XCTAssertFalse(guardian.hasUnsavedEdits)
        XCTAssertTrue(guardian.save())
    }

    func testReportsAndActsOnTheAttachedSession() {
        let guardian = UnsavedTranscriptGuard()
        var edits: UnsavedEdits = .transcript
        var discarded = false
        guardian.attach(
            owner: UUID(),
            edits: { edits },
            save: { edits = []; return true },
            discard: { edits = []; discarded = true }
        )
        XCTAssertTrue(guardian.hasUnsavedEdits)
        XCTAssertTrue(guardian.save())
        XCTAssertFalse(guardian.hasUnsavedEdits)

        edits = .note
        XCTAssertTrue(guardian.hasUnsavedEdits)
        XCTAssertEqual(guardian.unsavedEdits, .note)
        guardian.discard()
        XCTAssertTrue(discarded)
        XCTAssertFalse(guardian.hasUnsavedEdits)
    }

    func testFailedSaveReportsFailureAndStaysDirty() {
        let guardian = UnsavedTranscriptGuard()
        guardian.attach(owner: UUID(), edits: { .transcript }, save: { false }, discard: {})
        XCTAssertFalse(guardian.save())
        XCTAssertTrue(guardian.hasUnsavedEdits)
    }

    func testDetachForgetsTheSession() {
        let guardian = UnsavedTranscriptGuard()
        let owner = UUID()
        guardian.attach(owner: owner, edits: { .transcript }, save: { false }, discard: {})
        guardian.detach(owner: owner)
        XCTAssertFalse(guardian.hasUnsavedEdits)
        XCTAssertTrue(guardian.save())
    }

    /// The next session's view can appear before the previous one goes away.
    func testALateDetachLeavesTheNextSessionGuarded() {
        let guardian = UnsavedTranscriptGuard()
        let first = UUID(), second = UUID()
        guardian.attach(owner: first, edits: { [] }, save: { true }, discard: {})
        guardian.attach(owner: second, edits: { .transcript }, save: { false }, discard: {})
        guardian.detach(owner: first)
        XCTAssertTrue(guardian.hasUnsavedEdits)
        XCTAssertFalse(guardian.save())
        guardian.detach(owner: second)
        XCTAssertFalse(guardian.hasUnsavedEdits)
    }

    func testThePromptNamesWhatIsUnsaved() {
        XCTAssertEqual(UnsavedEdits.transcript.promptTitle, "Save your transcript edits?")
        XCTAssertEqual(UnsavedEdits.transcript.promptMessage, "This session's transcript has changes you haven't saved.")
        XCTAssertEqual(UnsavedEdits.note.promptTitle, "Save your note edits?")
        XCTAssertEqual(UnsavedEdits.note.promptMessage, "This session's progress note has changes you haven't saved.")
        XCTAssertEqual(UnsavedEdits.comment.promptTitle, "Save your comment?")
        let both: UnsavedEdits = [.transcript, .note]
        XCTAssertEqual(both.promptTitle, "Save your edits?")
        XCTAssertEqual(both.promptMessage, "This session has changes you haven't saved: the transcript and the progress note.")
    }

    /// Exports are made from what is saved, so they wait for the transcript and the
    /// note. A comment is in none of them.
    func testExportsWaitForUnsavedTranscriptAndNoteEdits() throws {
        for edits: UnsavedEdits in [.transcript, .note, [.transcript, .comment]] {
            let refusal = try XCTUnwrap(edits.exportRefusal)
            XCTAssertTrue(refusal.contains("nothing was exported"), refusal)
        }
        XCTAssertNil(UnsavedEdits.comment.exportRefusal)
        XCTAssertNil(UnsavedEdits().exportRefusal)
    }

    /// Settings exports from its own sheet and asks the open session through this.
    func testTheOpenSessionsGuardCanBeFoundUntilItCloses() {
        let guardian = UnsavedTranscriptGuard()
        let owner = UUID()
        guardian.attach(owner: owner, edits: { .transcript }, save: { false }, discard: {})
        XCTAssertTrue(UnsavedTranscriptGuard.ofOpenSession === guardian)
        XCTAssertNotNil(UnsavedTranscriptGuard.ofOpenSession?.unsavedEdits.exportRefusal)
        guardian.detach(owner: owner)
        XCTAssertNil(UnsavedTranscriptGuard.ofOpenSession)
    }

    /// Every export of the clinical record looks at the open session's edits first.
    func testEveryRecordExportChecksForUnsavedEdits() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (file, function) in [
            ("SessionDetailView", "private func exportSession("), ("PatientDetailView", "private func exportRecords("),
            ("SettingsView", "private func chooseExportAllFolder("),
        ] {
            let source = try String(contentsOf: root.appendingPathComponent("Sources/App/Views/\(file).swift"), encoding: .utf8)
            let start = try XCTUnwrap(source.range(of: function), file)
            let body = source[start.upperBound...].components(separatedBy: "\n    }\n")[0]
            XCTAssertTrue(body.contains("nsavedEdits.exportRefusal"), "\(file) exports without checking")
        }
    }

    func testStashedNoteDraftIsKeptPerSessionAndFormat() {
        let id = UUID()
        UnsavedNoteDrafts.stash("S: edited", saved: "S: calm", for: id, format: .soap)
        XCTAssertNil(UnsavedNoteDrafts.take(for: id, format: .dap))
        XCTAssertNil(UnsavedNoteDrafts.take(for: UUID(), format: .soap))
        XCTAssertEqual(UnsavedNoteDrafts.take(for: id, format: .soap),
                       UnsavedNoteDrafts.Draft(text: "S: edited", original: "S: calm"))
        XCTAssertNil(UnsavedNoteDrafts.take(for: id, format: .soap), "taken once")
    }

    func testAnEditKeptInAnotherFormatIsFound() {
        let id = UUID()
        UnsavedNoteDrafts.stash("S: edited", saved: "S: calm", for: id, format: .soap)
        XCTAssertEqual(UnsavedNoteDrafts.otherFormat(than: .dap, for: id), .soap)
        XCTAssertNil(UnsavedNoteDrafts.otherFormat(than: .soap, for: id), "the shown format has its own")
        XCTAssertNil(UnsavedNoteDrafts.otherFormat(than: .dap, for: UUID()))
        _ = UnsavedNoteDrafts.take(for: id, format: .soap)
    }

    func testATypedCommentComesBackOnlyOverTheTextItWasBegunOn() {
        let id = UUID()
        let typed = UnsavedCommentDrafts.Draft(quote: "slept", start: 7, body: "ask again")
        let text = "Client slept badly."
        UnsavedCommentDrafts.stash(typed, for: id, format: nil, on: text)
        XCTAssertNil(UnsavedCommentDrafts.take(for: id, format: .soap, on: text), "it was on the transcript")
        XCTAssertNil(UnsavedCommentDrafts.take(for: UUID(), format: nil, on: text))
        XCTAssertNil(UnsavedCommentDrafts.take(for: id, format: nil, on: "Something else."), "the passage may have moved")
        XCTAssertEqual(UnsavedCommentDrafts.take(for: id, format: nil, on: text), typed)
        XCTAssertNil(UnsavedCommentDrafts.take(for: id, format: nil, on: text), "taken once")
    }

    func testATypedNoteCommentInAnotherFormatIsFound() {
        let id = UUID()
        let typed = UnsavedCommentDrafts.Draft(quote: "calm", start: nil, body: "check")
        UnsavedCommentDrafts.stash(typed, for: id, format: .soap, on: "S: calm")
        let notes: (ProgressNoteFormat) -> String = { $0 == .soap ? "S: calm" : "" }
        XCTAssertEqual(UnsavedCommentDrafts.otherFormat(than: .dap, for: id, note: notes), .soap)
        XCTAssertNil(UnsavedCommentDrafts.otherFormat(than: .soap, for: id, note: notes))
        XCTAssertNil(UnsavedCommentDrafts.otherFormat(than: .dap, for: UUID(), note: notes))
        XCTAssertNil(
            UnsavedCommentDrafts.otherFormat(than: .dap, for: id, note: { _ in "S: written again" }),
            "it can't come back over that note, so the session opens on its usual format")
        XCTAssertEqual(UnsavedCommentDrafts.take(for: id, format: .soap, on: "S: calm"), typed)
    }

    func testAnUnsentQuestionIsKeptOnceAndABlankOneIsNot() {
        let id = UUID()
        UnsentQuestions.stash("What about sleep?", for: id)
        XCTAssertNil(UnsentQuestions.take(for: UUID()))
        XCTAssertEqual(UnsentQuestions.take(for: id), "What about sleep?")
        XCTAssertNil(UnsentQuestions.take(for: id), "taken once")
        UnsentQuestions.stash(" \n", for: id)
        XCTAssertNil(UnsentQuestions.take(for: id))
    }

    func testANoteDraftWithNothingToSaveIsForgotten() {
        let id = UUID()
        UnsavedNoteDrafts.stash("S: edited", saved: "S: calm", for: id, format: .soap)
        UnsavedNoteDrafts.stash("S: calm\n", saved: "S: calm", for: id, format: .soap)
        XCTAssertNil(UnsavedNoteDrafts.take(for: id, format: .soap))
    }

    /// Every way out of a session goes through the guard or keeps the edits.
    func testTheSessionViewGuardsAndKeepsNoteEdits() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(
            contentsOf: root.appendingPathComponent("Sources/App/Views/SessionDetailView.swift"), encoding: .utf8)
        let leaving = try XCTUnwrap(view.components(separatedBy: ".onDisappear {").dropFirst().first?.prefix(700))
        XCTAssertTrue(leaving.contains("UnsavedTranscriptDrafts.stash("))
        XCTAssertTrue(leaving.contains("note.keepUnsavedEdit()"))
        XCTAssertTrue(leaving.contains("keepTypedComments()"))
        let loading = try XCTUnwrap(view.components(separatedBy: "private func load() {").dropFirst().first)
        XCTAssertTrue(loading.contains("restoreTypedComment()"))
        XCTAssertTrue(loading.contains("restoreTypedNoteComment()"))
        // The format picker, "Open Note" and a changed comment all reload the note's comments.
        let reloading = try XCTUnwrap(
            view.components(separatedBy: "private func reloadNoteComments() {").dropFirst().first?
                .components(separatedBy: "\n    }\n").first)
        let kept = try XCTUnwrap(reloading.range(of: "keepTypedNoteComment()"))
        let closed = try XCTUnwrap(reloading.range(of: "showNoteComposer = false"))
        let restored = try XCTUnwrap(reloading.range(of: "restoreTypedNoteComment()"))
        XCTAssertTrue(kept.lowerBound < closed.lowerBound && closed.lowerBound < restored.lowerBound)
        XCTAssertTrue(
            view.contains("showNoteComposer = false\n        reloadNoteComments()"), "a saved comment isn't kept as a typed one")
        XCTAssertTrue(leaving.contains("detach(owner: guardOwner)"))
        XCTAssertTrue(view.contains("if note.hasUnsavedEdit { edits.insert(.note) }"))
        XCTAssertTrue(view.contains("help: \"Save your edits to the note\""), "Command-S saves the note")
    }

    func testStashedDraftComesBackOnceAndOnlyWhenItDiffers() {
        let id = UUID()
        UnsavedTranscriptDrafts.stash("edited", saved: "original", for: id)
        XCTAssertEqual(UnsavedTranscriptDrafts.take(for: id), "edited")
        XCTAssertNil(UnsavedTranscriptDrafts.take(for: id), "taken once")

        UnsavedTranscriptDrafts.stash("edited", saved: "original", for: id)
        UnsavedTranscriptDrafts.stash("original", saved: "original", for: id)
        XCTAssertNil(UnsavedTranscriptDrafts.take(for: id), "a draft that matches the saved text is dropped")
    }

    func testAnEmptiedDraftIsStillRemembered() {
        let id = UUID()
        UnsavedTranscriptDrafts.stash("", saved: "original", for: id)
        XCTAssertEqual(UnsavedTranscriptDrafts.take(for: id), "")
    }
}
