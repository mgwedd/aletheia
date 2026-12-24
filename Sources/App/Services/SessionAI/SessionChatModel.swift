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
    @Published var returnedQuestion: String?
    @Published var isSending = false
    /// How much this chat's answers say: starts at the Settings default
    /// (`AppSettings.askDepth`) and is changed from the Ask bar.
    @Published var depth: AnswerDepth = .default

    var alert: (AIAlert) -> Void = { _ in }

    /// The answer the last run wrote, so a notice about it shows only under it.
    private var lastAnswerID: UUID?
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

    func configure(
        appModel: AppModel, integrations: Integrations, settings: AppSettings,
        patient: Patient, session: SessionRecord, material: SessionInputs
    ) {
        self.appModel = appModel
        self.integrations = integrations
        self.settings = settings
        depth = settings.askDepth
        self.patient = patient
        self.session = session
        self.material = material
    }

    /// Loads the saved conversation.
    func load() {
        guard let store = appModel.store else { return }
        messages = store.loadSessionChat(for: patient, session: session)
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
            let saved = messages
            appModel.attemptSave("chat") { try store.saveSessionChat(saved, for: self.patient, session: self.session) }
            return
        }
        // Past ChatMemory's budget, compact first so the answer still has the
        // whole conversation, the earlier part in summary.
        if ChatMemory.needsCompaction(messages, window: integrations.makeAssistantService().budget) {
            compact("", then: { [weak self] in self?.send(question) }, otherwise: { [weak self] in self?.returnedQuestion = question })
            return
        }
        messages.append(userMessage)
        isSending = true
        let assistantID = UUID()
        lastAnswerID = assistantID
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
                    live: { started, change in runner.update(started: started, change) },
                    coverage: { _ in }
                )
            },
            onReveal: { [self] text in messages.upsert(id: assistantID, role: .assistant, text: text) },
            onError: { [self] error in
                isSending = false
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
            },
            onFinish: { [self] _ in
                isSending = false
                appModel.attemptSave("chat") { try store.saveSessionChat(messages, for: patient, session: session) }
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
    func compact(_ focus: String, then next: (() -> Void)? = nil, otherwise abandoned: (() -> Void)? = nil) {
        guard let store = appModel.store, !messages.isEmpty else { return }
        isSending = true
        lastAnswerID = nil
        let summaryID = UUID()
        let patient = appModel.current(self.patient)
        let service = integrations.makeAssistantService(report: runner.reporter, clientName: patient.name)
        let history = messages
        let session = session!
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
                appModel.attemptSave("chat") { try store.saveSessionChat(messages, for: patient, session: session) }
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
