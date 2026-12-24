import AppKit
import Combine
import Foundation

/// One session's progress-note pane: the saved note for the chosen format, the
/// generation that writes it, and the edit, restore and regenerate rules around
/// it. The session screen shows this state; it holds no note logic of its own.
@MainActor
final class SessionNoteModel: ObservableObject {
    let runner = ChatStreamRunner()
    /// The Copy button's "Copied" feedback.
    let copyFeedback = CopyFeedback()

    /// The format a search hit or a note-ready notice opened this session at.
    /// It is for this session only: the app-wide choice changes when the
    /// therapist picks a format, which also ends this.
    @Published var openedFormat: ProgressNoteFormat?
    /// The format the pane shows.
    var shownFormat: ProgressNoteFormat { openedFormat ?? settings.progressNoteFormat }

    /// The note shown for the chosen format.
    @Published var summaryText = ""
    /// Fingerprint of the transcript the shown note was written from.
    @Published var noteFingerprint: String?
    @Published var noteCoverage: String?
    @Published var generatingFormat: ProgressNoteFormat = .default
    @Published var noteHighWater = ProgressHighWater()
    @Published var isEditingNote = false
    @Published var noteDraft = ""
    /// Asks what to do with unsaved transcript edits before signing.
    @Published var confirmingTranscriptBeforeSigning = false
    @Published var confirmRegenerate = false
    @Published var hasPreviousNote = false
    /// Where the displayed format's note stands: draft, signed or altered.
    @Published var noteStatus: NoteLifecycle.Status = .draft
    /// Whether the displayed note started as AI output.
    @Published var noteIsAI = false
    /// Whether any format's note in this session is signed (the transcript is then read-only).
    @Published var sessionHasSigned = false
    @Published var confirmingSign = false
    @Published var confirmingReopen = false
    /// Why a note was not exported or copied; shown until dismissed.
    @Published var reviewBlock: String?

    /// Set when the person pressed Stop or Cancel; read when the run ends.
    var noteStopping = false
    /// A stopped run saves nothing and posts nothing (a background draft that
    /// gave way to a recording). Otherwise a stopped note keeps what was written.
    var discardsStoppedNote = false

    /// Where alerts go (the screen shows them).
    var alert: (AIAlert) -> Void = { _ in }
    /// Called after the note on disk changed, so lists can refresh.
    var sessionUpdated: () -> Void = {}
    /// Set when the session's screen goes away. A run outlives it, and then a
    /// failure is announced in the main window, as nobody would see an alert.
    var hasLeftScreen = false

    private var noteWaiter: Task<Void, Never>?
    /// The queue's id for the last note started here.
    private var ownJobID: UUID?
    private var watchers = Set<AnyCancellable>()
    /// The note text on screen when Sign note… was pressed.
    private var reviewedText: String?
    /// The saved note the open editor started from.
    private var editingOriginal = ""
    /// The format of the note being edited; the chosen format can change under the editor.
    private var editingFormat: ProgressNoteFormat?
    private var bag = Set<AnyCancellable>()

    private var appModel: AppModel!
    private var integrations: Integrations!
    private var settings: AppSettings!
    private(set) var patient: Patient!
    private(set) var session: SessionRecord!
    private(set) var material = SessionInputs()

    init() {
        runner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        copyFeedback.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
    }

    func configure(
        appModel: AppModel, integrations: Integrations, settings: AppSettings,
        patient: Patient, session: SessionRecord, material: SessionInputs
    ) {
        self.appModel = appModel
        self.integrations = integrations
        self.settings = settings
        self.patient = patient
        self.session = session
        self.material = material
        hasLeftScreen = false
        watchers = []
        // Whether another run is writing this session's note shows on the buttons.
        integrations.inferenceQueue.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watchers)
        // A note written by a run this screen didn't start (it was left and
        // opened again, or the note is written after recording) shows when it lands.
        integrations.noteReady.$notice.dropFirst().compactMap { $0 }
            .sink { [weak self] notice in self?.noteLanded(notice) }.store(in: &watchers)
    }

    var isConfigured: Bool { appModel != nil }

    private func noteLanded(_ notice: NoteReadyCenter.Notice) {
        // A closed screen must not take the edits kept for the next one (`showSaved`).
        guard !hasLeftScreen, notice.isReady, notice.sessionID == session.id, notice.format == shownFormat,
              !isEditingNote, !runner.isStreaming, !runner.isQueued else { return }
        showSaved(for: shownFormat)
    }

    /// This session's note is waiting or being written by a run this screen
    /// didn't start, so the note shown is about to be replaced.
    var isWrittenElsewhere: Bool {
        guard isConfigured else { return false }
        let job = integrations.inferenceQueue.id(ofJobLabelled: AutoNoteDrafter.label(for: session.id))
        return job != nil && job != ownJobID
    }

    // MARK: - Showing the saved note

    /// Shows what is saved for `format`. Unsaved edits to the note that was on
    /// screen are kept aside, and any kept for `format` come back in the editor.
    func showSaved(for format: ProgressNoteFormat) {
        keepUnsavedEdit()
        isEditingNote = false
        summaryText = savedNote(for: format)
        noteFingerprint = savedFingerprint(for: format)
        noteCoverage = savedCoverage(for: format)
        refreshHasPreviousNote()
        resumeUnsavedEdit(for: format)
    }

    func savedNote(for format: ProgressNoteFormat) -> String {
        appModel.store?.note(for: patient, session: session, format: format) ?? ""
    }

    func savedFingerprint(for format: ProgressNoteFormat) -> String? {
        appModel.store?.noteTranscriptFingerprint(for: patient, session: session, format: format)
    }

    func savedCoverage(for format: ProgressNoteFormat) -> String? {
        appModel.store?.noteCoverage(for: patient, session: session, format: format)
    }

    func refreshHasPreviousNote() {
        guard let store = appModel.store else { hasPreviousNote = false; return }
        hasPreviousNote = store.previousNote(for: patient, session: session, format: shownFormat) != nil
        refreshNoteStatus()
    }

    // MARK: - Signing

    /// A signed (or altered-after-signing) note is read-only until reopened.
    var noteLocked: Bool { !noteStatus.isDraft }

    func refreshNoteStatus() {
        guard let store = appModel.store else { return }
        let format = shownFormat
        sessionHasSigned = store.hasSignedNote(for: patient, session: session)
        do {
            noteStatus = try store.noteLifecycle(for: patient, session: session, format: format)
        } catch {
            // A signature that can't be read keeps the note locked.
            noteStatus = .altered(SignedNote(signedAt: .distantPast, signer: "unknown", sha256: "", aiGenerated: true))
        }
        noteIsAI = NoteLifecycle.isAIGenerated(store.noteEditState(for: patient, session: session, format: format))
    }

    /// Whether the displayed note may be exported or copied; if not, says why.
    func mayLeave(message: String) -> Bool {
        if NoteLifecycle.allowsLeaving(noteStatus, aiGenerated: noteIsAI) { return true }
        reviewBlock = message
        return false
    }

    /// Signs the text that was on screen when Sign note… was pressed. If the
    /// saved note is any other, nothing is signed and the saved one is shown.
    func sign() {
        guard let store = appModel.store else { return }
        let reviewed = reviewedText ?? summaryText
        reviewedText = nil
        do {
            try store.signNote(for: patient, session: session, format: shownFormat, reviewed: reviewed)
            refreshNoteStatus()
            sessionUpdated()
        } catch StoreError.noteChanged {
            showSaved(for: shownFormat)
            alert(.message(NoteWords.changedBeforeSigning))
        } catch {
            alert(.message(error.localizedDescription))
        }
    }

    func reopen() {
        guard let store = appModel.store else { return }
        do {
            try store.reopenSignedNote(for: patient, session: session, format: shownFormat)
            refreshNoteStatus()
            refreshHasPreviousNote()
            sessionUpdated()
        } catch {
            alert(.message(error.localizedDescription))
        }
    }

    /// The shown note was generated from an earlier version of the saved
    /// transcript. Hidden while a (re)generation is running.
    var noteIsOutdated: Bool {
        !summaryText.isEmpty && !runner.isStreaming && !runner.isQueued && !isWrittenElsewhere
            && NoteFreshness.isOutdated(recorded: noteFingerprint, transcript: material.transcriptText)
    }

    /// Copy: the shown note with its formatting, to paste into an EHR or a document.
    /// An unsigned note carries the draft stamp; one altered after signing is held back.
    func copyNote(to pasteboard: NSPasteboard = PHIPasteboard.general) {
        if case .altered = noteStatus { reviewBlock = NoteLifecycle.reviewToCopy; return }
        let text = NoteLifecycle.stamped(summaryText, status: noteStatus)
        RichClipboard.write(RichClipboard.payload(markdown: text), to: pasteboard)
        copyFeedback.flash()
    }

    // MARK: - Editing

    func beginEditing() {
        noteDraft = summaryText
        editingOriginal = summaryText
        editingFormat = shownFormat
        isEditingNote = true
    }

    /// Closes the editor on the note as saved now, which can be newer than the
    /// one the edit started from.
    func cancelEditing() {
        guard isEditingNote else { return }
        isEditingNote = false
        if let saved = appModel.store?.note(for: patient, session: session, format: shownFormat), saved != summaryText {
            showSaved(for: shownFormat)
        }
    }

    var canSaveEdit: Bool { NoteEditing.canSave(draft: noteDraft, original: summaryText) }

    /// The editor is open with changes that would be lost if it just closed.
    var hasUnsavedEdit: Bool { isEditingNote && canSaveEdit }

    /// Keeps the open editor's unsaved text in memory (`UnsavedNoteDrafts`), for
    /// when the note goes off screen by a route that can't ask first.
    func keepUnsavedEdit() {
        guard isEditingNote, let editingFormat else { return }
        UnsavedNoteDrafts.stash(noteDraft, saved: editingOriginal, for: session.id, format: editingFormat)
    }

    /// Reopens the editor on text kept by `keepUnsavedEdit`. A note that can't
    /// be edited right now (signed, or not readable) leaves it kept.
    private func resumeUnsavedEdit(for format: ProgressNoteFormat) {
        guard !noteLocked, !summaryText.isEmpty,
              let draft = UnsavedNoteDrafts.take(for: session.id, format: format),
              NoteEditing.canSave(draft: draft.text, original: summaryText) else { return }
        noteDraft = draft.text
        editingOriginal = draft.original
        editingFormat = format
        isEditingNote = true
    }

    /// Sign note… asks first when the transcript has unsaved edits: signing
    /// makes the transcript read-only, and the note is signed against it.
    func requestSign(transcriptHasUnsavedEdits: Bool) {
        if transcriptHasUnsavedEdits {
            confirmingTranscriptBeforeSigning = true
        } else {
            reviewedText = summaryText
            confirmingSign = true
        }
    }

    /// Saves the edited note. False if it wasn't saved; the edits are then kept.
    @discardableResult
    func saveEdited() -> Bool {
        guard let store = appModel.store else {
            alert(.message("Couldn't save the note because the data folder isn't available. Your edits are still here."))
            return false
        }
        guard canSaveEdit else { return false }
        do {
            try store.saveEditedNote(
                noteDraft, for: patient, session: session, format: shownFormat, original: editingOriginal)
            summaryText = noteDraft
            isEditingNote = false
            sessionUpdated()
            return true
        } catch StoreError.noteChanged {
            alert(.message(NoteWords.changedWhileEditing))
            return false
        } catch {
            alert(.message(error.localizedDescription))
            return false
        }
    }

    func restorePrevious() {
        guard let store = appModel.store else { return }
        do {
            if try store.restorePreviousNote(for: patient, session: session, format: shownFormat) != nil {
                sessionUpdated()
            }
        } catch {
            alert(.message(error.localizedDescription))
        }
        // Also after a failure, which can come once the text is swapped.
        showSaved(for: shownFormat)
    }

    // MARK: - Generating

    /// Regenerate asks first when it would replace the user's edits; an
    /// untouched generated note is replaced straight away. (The Store keeps the
    /// edited text as the previous version either way.) Does nothing while the
    /// note is being edited.
    func requestGenerate() {
        guard let store = appModel.store, !noteLocked, !isEditingNote else { return }
        let state = store.noteEditState(for: patient, session: session, format: shownFormat)
        if state == .unreadable {
            alert(.message(StoreError.noteUnreadable.localizedDescription))
        } else if NoteEditing.shouldArchiveBeforeReplacing(state) {
            confirmRegenerate = true
        } else {
            generate()
        }
    }

    /// Stop while writing; Cancel while waiting.
    func stop() {
        noteStopping = true
        runner.stop()
    }

    /// A note must not start after the person has left.
    func cancelWaiter() {
        noteWaiter?.cancel()
        noteWaiter = nil
    }

    /// The "note ready" notice in the main window, and the notification.
    private static func announceReady(
        _ patient: Patient, _ session: SessionRecord, _ format: ProgressNoteFormat,
        integrations: Integrations, settings: AppSettings
    ) {
        integrations.noteReady.announce(patient: patient, session: session, format: format)
        let notifier = integrations.makeNotifier()
        let policy = PatientLabel.Policy.current(showFullName: settings.notificationsShowPatientNames)
        Task {
            await notifier.post(
                SessionNotifications.summaryReady(patientName: patient.name, date: session.date, policy: policy))
        }
    }

    func generate() {
        // A signed note is never regenerated, whichever button asked.
        guard let store = appModel.store, !noteLocked else { return }
        // One note per session at a time, even across leaving and reopening the session.
        let jobLabel = "progress note \(session.id.uuidString)"
        guard !integrations.inferenceQueue.hasJob(labelled: jobLabel) else {
            if noteStopping {
                // Just stopped: start again once the old job has unwound, with no alert.
                // Only the first waiter goes on; a second click finds the flag already cleared.
                guard noteWaiter == nil else { return }
                noteWaiter = Task { @MainActor in
                    let deadline = Date().addingTimeInterval(10)
                    while integrations.inferenceQueue.hasJob(labelled: jobLabel), !Task.isCancelled, Date() < deadline {
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    // A cancelled waiter may already have been replaced; leave the new one alone.
                    if !Task.isCancelled { noteWaiter = nil }
                    guard !Task.isCancelled, noteStopping else { return }
                    noteStopping = false
                    // Still running after the wait: say so, as for any second Generate.
                    if integrations.inferenceQueue.hasJob(labelled: jobLabel) {
                        alert(.message("A note for this session is already being written."))
                    } else {
                        generate()
                    }
                }
            } else {
                alert(.message("A note for this session is already being written."))
            }
            return
        }
        noteStopping = false
        // Cancel any background digest in flight for this session so this note
        // doesn't wait behind it, and builds the digest inline with live progress.
        integrations.digests.cancel(session.id)
        let format = shownFormat
        generatingFormat = format
        // What a note finished after the folder locked needs to be saved later.
        let folder = appModel.lastDataRootPath
        let replacing = store.noteTextFingerprint(for: patient, session: session, format: format)
        noteHighWater = ProgressHighWater()
        let depth = settings.noteDepth
        let instructions = settings.noteInstructions[format.rawValue]
        // The profile as saved now: it can be edited while this session is open.
        let patient = appModel.current(self.patient)
        // Snapshot the inputs now; the request itself is only made when the
        // queue starts this job (it may be waiting behind a chat answer).
        let service = integrations.makeAssistantService(report: runner.reporter, clientName: patient.name)
        let transcript = material.transcriptText
        let notes = material.myNotes
        // The transcript's comments, and those on this format's note: a comment
        // on another format's note quotes text this draft doesn't have.
        let sessionComments = settings.includeCommentsInDrafts
            ? material.comments.filter { $0.format == nil || $0.format == format } : []
        let patientBackground = settings.includePatientBackground ? patient.aiBackgroundBlock : ""
        let effort = settings.noteEffort
        let riskPhrases = settings.riskPhrases
        let model = service.model
        let produced = CoverageBox()
        let session = session!
        let runner = runner
        runner.start(
            queue: integrations.inferenceQueue,
            kind: .note,
            label: jobLabel,
            readTitle: "Reading the session",
            writeTitle: "Writing the note",
            // Half a note must not replace a saved one, or stand as this session's.
            keepsPartialOnFailure: false,
            makeStream: { [self] in
                // The job has started: drop the old note so the pane can show
                // progress until the first token.
                if shownFormat == format { summaryText = ""; noteCoverage = nil }
                return LongSessionNote.stream(
                    format: format,
                    transcript: transcript,
                    notes: notes,
                    comments: sessionComments,
                    patientBackground: patientBackground,
                    depth: depth,
                    instructions: instructions,
                    effort: effort,
                    riskPhrases: riskPhrases,
                    service: service,
                    builder: integrations.digests,
                    sessionID: session.id,
                    sessionDate: session.date,
                    folderName: session.folderName,
                    loadDigest: {
                        await Task.detached { store.digest(for: patient, session: session, model: model) }.value
                    },
                    saveDigest: { try store.saveDigest($0, for: patient, session: session) },
                    sectionCache: .store(store, patient: patient, session: session),
                    live: { started, change in runner.update(started: started, change) },
                    coverage: { [self] in
                        produced.text = $0
                        if shownFormat == format { noteCoverage = $0 }
                    }
                )
            },
            onReveal: { [self] text in
                // Scrub speaker codes as it writes, so "Y:" never shows mid-note.
                if shownFormat == format { summaryText = SpeakerCodes.scrub(text, clientName: patient.name) }
            },
            onError: { [self] error in
                if hasLeftScreen {
                    announceFailure(patient: patient, session: session, format: format)
                } else if let incident = AIEngineIncident.from(error: error) {
                    alert(.engine(incident, kind: .note, retry: { [weak self] in self?.generate() }))
                } else {
                    alert(.message(error.localizedDescription))
                }
                // The reveal blanked the pane; put back what is actually saved.
                if shownFormat == format {
                    summaryText = savedNote(for: format)
                    noteCoverage = savedCoverage(for: format)
                }
            },
            onFinish: { [self] raw in
                if noteStopping, discardsStoppedNote {
                    if shownFormat == format {
                        summaryText = savedNote(for: format)
                        noteCoverage = savedCoverage(for: format)
                    }
                    return
                }
                // Save the tidied text, so copy, export and edit see the same
                // paragraphs and labels the pane shows.
                let final = SpeakerCodes.scrub(NoteMarkdown.tidy(raw), clientName: patient.name)
                // Stopped part-way: say the saved note is only what was written so far.
                if noteStopping, !final.isEmpty, !(produced.text ?? "").contains(LongSessionNote.CheckOutcome.stopped.text) {
                    produced.text = [produced.text, LongSessionNote.stoppedEarlyText].compactMap { $0 }.joined(separator: " ")
                    if shownFormat == format { noteCoverage = produced.text }
                }
                guard !final.isEmpty else {
                    // Stopped before the first token, or empty output: the pane
                    // was cleared at start, so put back what is saved.
                    if shownFormat == format {
                        summaryText = savedNote(for: format)
                        noteCoverage = savedCoverage(for: format)
                    }
                    return
                }
                if shownFormat == format { summaryText = final }
                do {
                    try store.saveGeneratedNote(final, for: patient, session: session, format: format, generatedFromTranscript: transcript, coverage: produced.text)
                } catch {
                    if store.isLocked, let folder, !discardsStoppedNote {
                        // The encrypted folder locked while this was written: the
                        // text waits, in memory, for the folder to be unlocked. (A
                        // background draft is written again instead, NOT-085.)
                        integrations.lockedNotes.hold(FinishedNote(
                            text: final, sessionID: session.id, format: format, folder: folder,
                            transcriptFingerprint: NoteFreshness.fingerprint(of: transcript),
                            coverage: produced.text, replacing: replacing
                        ), appModel: appModel) { [weak integrations = self.integrations, weak settings = self.settings] in
                            guard let integrations, let settings else { return }
                            SessionNoteModel.announceReady($0, $1, format, integrations: integrations, settings: settings)
                        }
                    } else if hasLeftScreen {
                        announceFailure(patient: patient, session: session, format: format)
                    } else {
                        alert(.message(error.localizedDescription))
                    }
                    if shownFormat == format {
                        summaryText = savedNote(for: format)
                        noteCoverage = savedCoverage(for: format)
                    }
                    return
                }
                // Record which transcript this note came from (the snapshot the
                // request used, not whatever the transcript is by now).
                if shownFormat == format {
                    refreshHasPreviousNote()
                    noteFingerprint = NoteFreshness.fingerprint(of: transcript)
                    // The format may have been switched away and back during the run.
                    noteCoverage = savedCoverage(for: format)
                }
                sessionUpdated()
                Self.announceReady(patient, session, format, integrations: integrations, settings: settings)
            }
        )
        ownJobID = integrations.inferenceQueue.id(ofJobLabelled: jobLabel)
    }

    /// Says in the main window, and in a notification, that a note failed once
    /// its session was closed. Not for a note the person stopped, or a patient
    /// deleted since.
    private func announceFailure(patient: Patient, session: SessionRecord, format: ProgressNoteFormat) {
        guard !noteStopping, appModel.store?.wasDeleted(patient) != true else { return }
        integrations.noteReady.announce(patient: patient, session: session, format: format, ready: false)
        let notifier = integrations.makeNotifier()
        let policy = PatientLabel.Policy.current(showFullName: settings.notificationsShowPatientNames)
        Task {
            await notifier.post(
                SessionNotifications.summaryProblem(patientName: patient.name, date: session.date, policy: policy))
        }
    }
}
