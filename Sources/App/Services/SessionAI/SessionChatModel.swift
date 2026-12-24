import Combine
import Foundation

/// One session's Ask tab: the conversation, the answer being written and the
/// rules around sending, stopping, compacting and saving.
@MainActor
final class SessionChatModel: ObservableObject {
    let runner = ChatStreamRunner()

    @Published var messages: [ChatMessage] = []
    /// A question held for a compaction that failed or was stopped; the
    /// composer takes it back so nothing typed is lost.
    @Published var returnedQuestion: String? { didSet { holdWhileBusy() } }
    @Published private(set) var isSending = false { didSet { holdWhileBusy() } }
    /// How much this chat's answers say: starts at the Settings default
    /// (`AppSettings.askDepth`) and is changed from the Ask bar.
    @Published var depth: AnswerDepth = .default

    var alert: (AIAlert) -> Void = { _ in }

    /// The conversation as last read from, or saved to, the database. Every save says
    /// it replaces this one, so a stored conversation this screen never read is kept.
    private var stored: [ChatMessage] = []
    /// The answer the last run wrote, so a notice about it shows only under it.
    private var lastAnswerID: UUID?
    /// The last run read a summary of the session that never finished.
    private var readUnfinishedSummary = false
    /// The conversation as it is saved if the run under way has to end before
    /// it is answered: everything asked, the unanswered question last.
    private var messagesIfClosed: [ChatMessage] = []
    private var bag = Set<AnyCancellable>()
    private var appModel: AppModel!
    private var integrations: Integrations!
    private var settings: AppSettings!
    private(set) var patient: Patient!
    private(set) var session: SessionRecord!
    private(set) var material = SessionInputs()

    init() {
        runner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
    }

    /// Sets the chat up for the screen showing it. One picked up again with its
    /// answer still coming keeps the depth chosen for it.
    func configure(
        appModel: AppModel, integrations: Integrations, settings: AppSettings,
        patient: Patient, session: SessionRecord, material: SessionInputs
    ) {
        self.appModel = appModel
        self.integrations = integrations
        self.settings = settings
        if !isSending { depth = settings.askDepth }
        self.patient = patient
        self.session = session
        self.material = material
    }

    /// Loads the saved conversation. One with a question under way is ahead of
    /// what is saved, so it stays as it is, and so does one that can't be read.
    func load() {
        guard !isSending, let saved = try? appModel.store?.readSessionChat(for: patient, session: session) else { return }
        stored = saved
        messages = saved
    }

    /// Reads the conversation again after a database that couldn't be opened opened
    /// after all, keeping anything asked meanwhile. While an answer is being written
    /// this waits for its save, which does the same.
    func reload() {
        guard !isSending, appModel != nil, let store = appModel.store,
              let saved = try? store.readSessionChat(for: patient, session: session) else { return }
        take(saved: saved)
        if messages.map(\.id) != stored.map(\.id) { save() }
    }

    /// Puts the conversation the database holds before the messages it has never had.
    private func take(saved: [ChatMessage]) {
        let known = Set(stored.map(\.id)).union(saved.map(\.id))
        messages = saved + messages.filter { !known.contains($0.id) }
        stored = saved
    }

    /// Saves the conversation on screen. If the stored one turns out not to be the
    /// one read here, it is brought in and both are saved.
    private func save() {
        let patient = patient!
        let session = session!
        appModel.attemptSave("chat") {
            guard let store = appModel.store else { throw DatabaseWriteError.databaseUnavailable }
            do {
                try store.saveSessionChat(messages, for: patient, session: session, replacing: stored)
            } catch DatabaseWriteError.writeFailed {
                let saved = try store.readSessionChat(for: patient, session: session)
                guard saved.map(\.id) != stored.map(\.id) else { throw DatabaseWriteError.writeFailed }
                take(saved: saved)
                try store.saveSessionChat(messages, for: patient, session: session, replacing: stored)
            }
            stored = messages
        }
    }

    /// Keeps this chat for its session while anything typed isn't saved yet.
    private func holdWhileBusy() {
        guard let integrations, let session else { return }
        integrations.chats.keep(self, session: session.id, while: isSending || returnedQuestion != nil)
    }

    /// The data folder is about to lock or change: ends the run and saves the
    /// question without an answer. The part already written is not kept, since
    /// nothing would say it was cut short.
    func close() {
        runner.abandon()
        messages = messagesIfClosed
        messagesIfClosed = []
        returnedQuestion = nil
        isSending = false
        if messages.last?.role == .user { save() }
    }

    /// Caveats about the last answer, shown above the composer.
    var notices: [String] {
        var list: [String] = []
        if runner.progress.stats?.possiblyTruncated == true && !isSending {
            list.append(AIRunStats.truncationNotice)
        }
        if runner.endedEarly && !isSending, let lastAnswerID, messages.last?.id == lastAnswerID {
            list.append(AIRunStats.endedEarlyNotice)
        }
        if readUnfinishedSummary && !isSending, let lastAnswerID, messages.last?.id == lastAnswerID {
            list.append(LongSessionChat.unfinishedSummaryNotice)
        }
        return list
    }

    func stop() { runner.stop() }

    func send(_ question: String) {
        guard let store = appModel.store else { return }
        let userMessage = ChatMessage(role: .user, text: question)
        // A question about My Notes is answered from them here, without the
        // model, which never reads them.
        if let reply = MyNotesLookup.answer(question: question, notes: material.myNotes) {
            messages.append(userMessage)
            messages.append(ChatMessage(role: .assistant, text: reply, fromMyNotes: true))
            save()
            return
        }
        // Past ChatMemory's budget, compact first so the answer still has the
        // whole conversation, the earlier part in summary.
        if ChatMemory.needsCompaction(messages, window: integrations.makeAssistantService().budget) {
            compact("", then: { [weak self] in
                // Closed meanwhile: the question is already saved.
                guard let self, self.isSending else { return }
                self.send(question)
            }, otherwise: { [weak self] in self?.returnedQuestion = question }, holding: question)
            return
        }
        messages.append(userMessage)
        messagesIfClosed = messages
        isSending = true
        let assistantID = UUID()
        lastAnswerID = assistantID
        readUnfinishedSummary = false
        // The profile as saved now: it can be edited while this session is open.
        let patient = appModel.current(self.patient)
        // Snapshot the inputs now; the request itself is only made when the
        // queue starts this job (it may be waiting behind the note).
        let service = integrations.makeAssistantService(report: runner.reporter, clientName: patient.name)
        let transcript = material.transcriptText
        let notes = material.myNotes
        let sessionComments = material.comments
        let patientBackground = settings.includePatientBackground ? patient.aiBackgroundBlock : ""
        let history = messages
        let effort = settings.sessionChatEffort
        let riskPhrases = settings.riskPhrases
        let depth = self.depth
        let model = service.model
        let session = session!
        let runner = runner
        runner.start(
            queue: integrations.inferenceQueue,
            kind: .sessionChat,
            label: "session question",
            readTitle: "Reading the session",
            writeTitle: "Writing the answer",
            makeStream: { [self] in
                LongSessionChat.stream(
                    transcript: transcript,
                    notes: notes,
                    comments: sessionComments,
                    patientBackground: patientBackground,
                    history: history,
                    question: question,
                    effort: effort,
                    depth: depth,
                    riskPhrases: riskPhrases,
                    sessionID: session.id,
                    sessionDate: session.date,
                    folderName: session.folderName,
                    service: service,
                    builder: integrations.digests,
                    loadDigest: {
                        await Task.detached { store.digest(for: patient, session: session, model: model) }.value
                    },
                    saveDigest: { try store.saveDigest($0, for: patient, session: session) },
                    sectionCache: .store(store, patient: patient, session: session),
                    onUnfinishedSummary: { [weak self] in self?.readUnfinishedSummary = true },
                    live: { started, change in runner.update(started: started, change) },
                    coverage: { _ in }
                )
            },
            onReveal: { [self] text in messages.upsert(id: assistantID, role: .assistant, text: text) },
            onError: { [self] error in
                isSending = false
                // No empty answer is saved under the question.
                messages.removeAll { $0.id == assistantID }
                if let incident = AIEngineIncident.from(error: error) {
                    // The question stays in the conversation (nothing is lost if the
                    // alert is cancelled); a retry takes the unanswered turn out
                    // first so the question is asked once.
                    alert(.engine(incident, kind: .chat, retry: { [weak self] in
                        self?.messages.removeTurn(startingAt: userMessage.id)
                        self?.send(question)
                    }))
                } else {
                    alert(.message(error.localizedDescription))
                }
                save()
            },
            onFinish: { [self] text in
                isSending = false
                // Stopped before its first word: no empty answer is saved either.
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages.removeAll { $0.id == assistantID }
                }
                save()
            },
            // Cancelled while waiting: the question never ran, so take it back
            // out of the conversation rather than leave it unanswered.
            onCancelledWhileQueued: { [self] in
                messages.removeAll { $0.id == userMessage.id }
                isSending = false
            }
        )
    }

    /// Empties this session's conversation. Refused while an answer is
    /// being written; on a failed write the stored conversation stays.
    func clear() {
        guard !isSending, let store = appModel.store else { return }
        let patient = patient!
        let session = session!
        appModel.attemptSave("chat") { try store.clearSessionChat(for: patient, session: session) }
        load()
    }

    /// Replaces the conversation so far with the model's summary of it
    /// (`/compact`, the Compact button, or a send past the budget), then runs
    /// `next`, or `abandoned` if it doesn't finish. A stopped or failed summary
    /// is discarded: a partial one would stand in for messages it doesn't cover.
    /// `question` is the one waiting on it, if any.
    func compact(
        _ focus: String, then next: (() -> Void)? = nil, otherwise abandoned: (() -> Void)? = nil,
        holding question: String? = nil
    ) {
        guard appModel.store != nil, !messages.isEmpty else { return }
        messagesIfClosed = messages + (question.map { [ChatMessage(role: .user, text: $0)] } ?? [])
        isSending = true
        lastAnswerID = nil
        let summaryID = UUID()
        let patient = appModel.current(self.patient)
        let service = integrations.makeAssistantService(report: runner.reporter, clientName: patient.name)
        let history = messages
        runner.start(
            queue: integrations.inferenceQueue,
            kind: .sessionChat,
            label: "conversation summary",
            readTitle: "Reading the conversation",
            writeTitle: "Summarizing the conversation",
            makeStream: { service.streamCompaction(history: history, focus: focus) },
            // No card until the summary has words: an empty one would only flash.
            onReveal: { [self] text in
                guard !text.isEmpty else { return }
                messages.upsert(id: summaryID, role: .summary, text: text)
            },
            onError: { [self] error in
                isSending = false
                messages.removeAll { $0.id == summaryID }
                abandoned?()
                alert(.message(error.localizedDescription))
            },
            onFinish: { [self] text in
                guard !runner.wasStopped, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    isSending = false
                    messages.removeAll { $0.id == summaryID }
                    abandoned?()
                    return
                }
                if let at = messages.firstIndex(where: { $0.id == summaryID }) { messages.removeSubrange(..<at) }
                save()
                if let next {
                    DispatchQueue.main.async { next() }
                } else {
                    isSending = false
                }
            },
            onCancelledWhileQueued: { [self] in
                isSending = false
                abandoned?()
            }
        )
    }
}
