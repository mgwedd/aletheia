import AppKit
import Combine
import Foundation

/// Prepares session summaries (digests) in the background, only for sessions
/// that need one (`DigestSchedulePolicy.needsSummary`), only while nothing else
/// is going on (`DigestSchedulePolicy.pauseReason`), newest first. Each build
/// goes through `DigestBuilder.ensureDigest`, whose section summaries are kept
/// as they are written, so a pause or a quit loses at most the section in
/// progress. Nothing here sends anything off the Mac: every call is to the
/// local model through the shared `InferenceQueue`, at its lowest priority.
@MainActor
final class DigestScheduler: ObservableObject {
    /// One patient's sessions that need a summary, and how many have one.
    struct Count: Equatable {
        var ready: Int
        var needed: Int
    }

    /// What the scheduler reads from the rest of the app, each time it looks.
    struct Context {
        let store: Store
        let patients: [Patient]
        let service: AssistantService
    }

    @Published private(set) var counts: [UUID: Count] = [:]
    @Published private(set) var pauseReason: DigestPauseReason?
    /// The patient whose session is being summarized right now.
    @Published private(set) var buildingPatientID: UUID?
    /// "Prepare now" was asked for and the work it started isn't done.
    @Published private(set) var preparingNow = false

    private let builder: DigestBuilder
    private let queue: InferenceQueue
    private let settings: AppSettings
    /// Where the "still paused" alert goes; set by `Integrations`.
    var notifier: AppNotifying?
    /// Writes the notes asked for by "Write the summary after recording"; set by the app.
    var drafter: AutoNoteDrafter?
    private var context: () -> Context? = { nil }
    /// Recording, transcription, lock and power state (the scheduler adds the
    /// model, the user's pause, "Prepare now" and failures itself).
    private var activity: () -> DigestActivity = { DigestActivity() }

    private var work: [DigestSchedulePolicy.Candidate] = []
    private var patientsByID: [UUID: Patient] = [:]
    private var sessionsByID: [UUID: SessionRecord] = [:]
    private var needsScan = true
    private var nextScanAt = Date.distantPast
    private var lastFailure: Date?
    private var wasLocked = false
    private var firstSession: UUID?
    private var firstPatient: UUID?
    private var buildingSessionID: UUID?
    private var loop: Task<Void, Never>?
    /// Tells the current loop apart from one that was stopped and replaced.
    private var loopID = UUID()
    private var scanning: Task<Void, Never>?
    private let scanMemory = DigestScanMemory()
    private var poller: Task<Void, Never>?
    /// A session whose note is to be written on its own.
    private struct NoteWork {
        let patient: Patient
        let session: SessionRecord
        /// Tries that ended without a note, counting those before a quit.
        var tries: Int
        /// After a failed try: not again before this.
        var notBefore: Date?
    }

    /// Oldest first.
    private var noteWork: [NoteWork] = []
    /// How many sessions' notes are waiting to be written (or being written).
    var notesWanted: Int { noteWork.count }
    /// The session whose note is being written for `noteWork`.
    private var draftingSessionID: UUID?
    /// Patients being looked at again (`patientOpened`): a session's note waits
    /// until it is known whether its summary is needed first.
    private var looking: Set<UUID> = []
    private var watchers: [AnyCancellable] = []

    /// The clock for the scan interval and failure back-off.
    private let now: () -> Date

    init(builder: DigestBuilder, queue: InferenceQueue, settings: AppSettings, now: @escaping () -> Date = Date.init) {
        self.builder = builder
        self.queue = queue
        self.settings = settings
        self.now = now
    }

    /// Connects the scheduler to the app and starts it: it looks again whenever
    /// the AI queue or the settings change, and every few seconds for
    /// recording, transcription, the lock and power. Stops when the app quits.
    func attach(context: @escaping () -> Context?, activity: @escaping () -> DigestActivity) {
        self.context = context
        self.activity = activity
        watchers = [
            queue.objectWillChange.sink { [weak self] _ in
                Task { @MainActor in self?.evaluate() }
            },
            settings.objectWillChange.sink { [weak self] _ in
                Task { @MainActor in self?.evaluate() }
            },
            NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            },
        ]
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let scheduler = self else { return }
                scheduler.evaluate()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// Stops everything (quitting). Finished sections stay on disk for next time.
    func stop() {
        poller?.cancel()
        poller = nil
        watchers = []
        scanning?.cancel()
        scanning = nil
        halt()
    }

    // MARK: - Requests from the screens

    /// A session was opened: if it needs a summary and has none, it goes first.
    /// Its patient is looked at again (it may have a new or edited transcript).
    func sessionOpened(patient: Patient, session: SessionRecord) {
        firstSession = session.id
        patientOpened(patient)
    }

    /// Try again now after a failed build (the session's Retry): no waiting out the pause after a failure.
    func retry(patient: Patient, session: SessionRecord) {
        lastFailure = nil
        builder.cancel(session.id)
        sessionOpened(patient: patient, session: session)
    }

    /// A transcript was saved (recorded, transcribed or edited): its patient
    /// is looked at again, and the session goes first if it needs a summary.
    func transcriptSaved(patient: Patient, session: SessionRecord) {
        sessionOpened(patient: patient, session: session)
    }

    /// A recording was transcribed and "Write the summary after recording" is
    /// on: its note is written when the background work may run, after its
    /// summary if it needs one, and before other sessions' summaries. `tries` is
    /// how many failed before the app was last quit.
    func noteWanted(patient: Patient, session: SessionRecord, tries: Int = 0) {
        guard !noteWork.contains(where: { $0.session.id == session.id }) else { return }
        noteWork.append(NoteWork(patient: patient, session: session, tries: tries))
        evaluate()
    }

    /// The patient's page or chat is open: their sessions go first, and their
    /// sessions are looked at again (one patient, not the whole library).
    func patientOpened(_ patient: Patient) {
        firstPatient = patient.id
        reorder()
        guard let ctx = context() else { return }
        let store = ctx.store
        let room = ctx.service.budget.availableCharacters(reserving: DigestSchedulePolicy.promptOverhead)
        let memory = scanMemory
        looking.insert(patient.id)
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                DigestScheduler.scanSessions(store: store, patients: [patient], room: room, memory: memory)
            }.value
            self?.looking.remove(patient.id)
            self?.merge(result, patient: patient.id)
            self?.evaluate()
        }
    }

    /// A recording ended. The user's pause stays on, so if summaries are waiting, say so.
    func recordingStopped() {
        guard settings.summariesPaused, counts.values.contains(where: { $0.ready < $0.needed }) else { return }
        guard let notifier else { return }
        Task { await notifier.post(SessionNotifications.transcriptionPausedWithWorkPending()) }
    }

    func perform(_ action: DigestSchedulePolicy.Action, patientID: UUID) {
        switch action {
        case .pause:
            settings.summariesPaused = true
            preparingNow = false
        case .resume:
            settings.summariesPaused = false
        case .prepareNow:
            preparingNow = true
            lastFailure = nil
            for index in noteWork.indices { noteWork[index].notBefore = nil }
            firstPatient = patientID
            reorder()
        }
        evaluate()
    }

    /// The status line and control for one patient; nil when it needs no summaries.
    func status(for patientID: UUID) -> (text: String, action: DigestSchedulePolicy.Action?)? {
        guard let count = counts[patientID] else { return nil }
        return DigestSchedulePolicy.status(
            ready: count.ready, needed: count.needed, pause: pauseReason, building: buildingPatientID == patientID)
    }

    // MARK: - Running

    /// Looks at what else is going on: looks for work when it is time to,
    /// pauses (stopping a build in progress) or starts building.
    func evaluate() {
        var now = activity()
        now.userPaused = settings.summariesPaused
        // The setting lifts only the battery pause; Low Power Mode still pauses.
        if settings.prepareSummariesOnBattery { now.onBattery = false }
        now.preparingNow = preparingNow
        now.recentFailure = lastFailure.map { self.now().timeIntervalSince($0) < DigestSchedulePolicy.failureBackoff } ?? false
        // Other AI work, apart from the note written here: that note waits for
        // it, and the summaries wait for both.
        let draftLabel = drafter?.runningLabel
        func other(_ job: InferenceQueue.JobInfo) -> Bool { job.kind != .digest && job.label != draftLabel }
        let otherBusy = queue.running.map(other) ?? false || queue.waiting.contains(where: other)
        now.modelBusy = otherBusy || (drafter?.isRunning ?? false)
        if wasLocked && !now.locked { needsScan = true }
        wasLocked = now.locked

        let reason = DigestSchedulePolicy.pauseReason(now)
        if pauseReason != reason { pauseReason = reason }
        var forNote = now
        forNote.modelBusy = otherBusy
        evaluateNote(reason: DigestSchedulePolicy.pauseReason(forNote))

        // Looking for work reads and decrypts transcripts but asks nothing of the
        // model, so it runs even while paused, except while locked, recording or transcribing.
        let mayScan = !now.locked && !now.recording && !now.transcribing
        if mayScan, scanning == nil, needsScan || (work.isEmpty && loop == nil && self.now() >= nextScanAt) {
            startScan()
        }
        if reason != nil {
            halt()
            return
        }
        guard loop == nil, scanning == nil, !work.isEmpty else { return }
        let id = UUID()
        loopID = id
        loop = Task { [weak self] in
            await self?.run(id: id)
        }
    }

    /// Starts, stops or finishes the note "Write the summary after recording"
    /// asked for. It gives way like the summaries do; other AI work only holds
    /// back its start, since the queue runs one job at a time anyway.
    private func evaluateNote(reason: DigestPauseReason?) {
        guard let drafter else { return }
        guard settings.summarizesAfterRecording else {
            noteWork = []
            if draftingSessionID != nil { drafter.stopAndDiscard() }
            if !drafter.isRunning { draftingSessionID = nil; drafter.clear() }
            return
        }
        if let id = draftingSessionID {
            if drafter.isRunning {
                // Gave way: nothing is kept, and the note is written again later.
                if let reason, reason != .modelBusy {
                    drafter.stopAndDiscard()
                    draftingSessionID = nil
                }
                return
            }
            draftingSessionID = nil
            drafter.clear()
            noteEnded(id, drafter: drafter)
        }
        // A stopped note still winding down.
        if drafter.isRunning { return }
        drafter.clear()
        guard reason == nil, scanning == nil, drafter.canReadSessions else { return }
        guard let next = noteWork.first(where: { isReady($0) }) else { return }
        guard drafter.wants(patient: next.patient, session: next.session) else {
            noteWork.removeAll { $0.session.id == next.session.id }
            return
        }
        if drafter.start(patient: next.patient, session: next.session) {
            draftingSessionID = next.session.id
        }
    }

    /// Whether a waiting note may start. Its summary goes first, when it needs
    /// one, so the note doesn't wait behind a summary it would build itself;
    /// but not one that has failed, which would hold the note back for good.
    private func isReady(_ item: NoteWork) -> Bool {
        let id = item.session.id
        if let notBefore = item.notBefore, now() < notBefore { return false }
        if looking.contains(item.patient.id) || buildingSessionID == id { return false }
        return builder.failures[id] != nil || !work.contains { $0.sessionID == id }
    }

    /// A note's run ended by itself. If the session still wants one, that try
    /// failed: it is tried again after a pause, up to
    /// `DigestSchedulePolicy.noteTries` times, and then the therapist is told.
    private func noteEnded(_ id: UUID, drafter: AutoNoteDrafter) {
        // Locked as it ended: nothing could be saved, so it is written again later.
        guard drafter.canReadSessions, let index = noteWork.firstIndex(where: { $0.session.id == id }) else { return }
        let item = noteWork[index]
        guard drafter.wants(patient: item.patient, session: item.session) else {
            noteWork.remove(at: index)
            return
        }
        noteWork[index].tries += 1
        guard noteWork[index].tries >= DigestSchedulePolicy.noteTries else {
            noteWork[index].notBefore = now().addingTimeInterval(DigestSchedulePolicy.failureBackoff)
            return
        }
        noteWork.remove(at: index)
        guard let notifier else { return }
        let content = SessionNotifications.summaryNotWritten(
            patientName: item.patient.name, date: item.session.date,
            policy: .current(showFullName: settings.notificationsShowPatientNames))
        Task { await notifier.post(content) }
    }

    private func startScan() {
        guard let ctx = context() else { return }
        needsScan = false
        let store = ctx.store
        let patients = ctx.patients
        let room = ctx.service.budget.availableCharacters(reserving: DigestSchedulePolicy.promptOverhead)
        let memory = scanMemory
        scanning = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                DigestScheduler.scanSessions(store: store, patients: patients, room: room, memory: memory)
            }.value
            guard let self else { return }
            self.scanning = nil
            self.apply(result)
            if self.work.isEmpty {
                self.preparingNow = false
                self.nextScanAt = self.now().addingTimeInterval(DigestSchedulePolicy.rescanInterval)
            }
            self.evaluate()
        }
    }

    /// Stops the build loop and the build in progress; that session is first next time.
    private func halt() {
        loop?.cancel()
        loop = nil
        loopID = UUID()
        if let id = buildingSessionID {
            builder.cancel(id)
        }
    }

    private func run(id: UUID) async {
        defer {
            if loopID == id {
                loop = nil
                buildingSessionID = nil
                buildingPatientID = nil
            }
        }
        while !Task.isCancelled, loopID == id {
            guard let ctx = context() else { return }
            guard let next = work.first else {
                // Everything that needs a summary has one; look again later.
                preparingNow = false
                nextScanAt = self.now().addingTimeInterval(DigestSchedulePolicy.rescanInterval)
                return
            }
            // The patient as they are now: the name may have changed since the scan.
            guard let patient = ctx.patients.first(where: { $0.id == next.patientID }) ?? patientsByID[next.patientID],
                  let session = sessionsByID[next.sessionID] else {
                work.removeFirst()
                continue
            }
            let store = ctx.store
            let transcript = await Task.detached(priority: .utility) {
                (try? store.readTranscript(for: patient, session: session)) ?? nil
            }.value
            if Task.isCancelled { return }
            var service = ctx.service
            service.clientName = patient.name
            guard let transcript, !transcript.isEmpty,
                  let build = builder.ensureDigest(
                    for: patient, session: session, transcript: transcript, store: store, service: service)
            else {
                // No transcript any more, or a note is building this one itself.
                work.removeAll { $0.sessionID == session.id }
                continue
            }
            buildingSessionID = session.id
            buildingPatientID = patient.id
            await build.value
            buildingSessionID = nil
            buildingPatientID = nil
            // Paused part-way: this session stays first, its finished sections kept.
            if Task.isCancelled { return }
            work.removeAll { $0.sessionID == session.id }
            if builder.failures[session.id] != nil {
                // Try again after a pause; this one goes last.
                work.append(next)
                lastFailure = self.now()
                evaluate()
                return
            }
            if var count = counts[patient.id] {
                count.ready = min(count.needed, count.ready + 1)
                counts[patient.id] = count
            }
        }
    }

    private func apply(_ result: ScanResult) {
        patientsByID = result.patients
        sessionsByID = result.sessions
        counts = result.counts
        work = result.work
        reorder()
    }

    /// One patient looked at again: their counts and waiting sessions replaced.
    private func merge(_ result: ScanResult, patient: UUID) {
        if let found = result.patients[patient] { patientsByID[patient] = found }
        for (id, session) in result.sessions { sessionsByID[id] = session }
        counts[patient] = result.counts[patient]
        work.removeAll { $0.patientID == patient && $0.sessionID != buildingSessionID }
        for item in result.work where !work.contains(item) { work.append(item) }
        reorder()
    }

    private func reorder() {
        work = DigestSchedulePolicy.order(work, session: firstSession, patient: firstPatient)
    }

    struct ScanResult {
        var patients: [UUID: Patient] = [:]
        var sessions: [UUID: SessionRecord] = [:]
        var counts: [UUID: Count] = [:]
        var work: [DigestSchedulePolicy.Candidate] = []
    }

    /// Which sessions of `patients` need a summary and which have one (from any
    /// model: the text is about the same transcript). No model calls. Sessions
    /// `memory` knows are read again only if their files changed since: the whole
    /// library is looked through every `rescanInterval` for as long as the app is open.
    nonisolated static func scanSessions(
        store: Store, patients: [Patient], room: Int, memory: DigestScanMemory
    ) -> ScanResult {
        var result = ScanResult()
        for patient in patients {
            if Task.isCancelled { break }
            result.patients[patient.id] = patient
            let sessions = (try? store.listSessions(for: patient)) ?? []
            var items: [(session: SessionRecord, characters: Int, readsWhole: Bool, ready: Bool)] = []
            var history = 0
            for session in sessions {
                // Taken before reading, so a save in between reads as a change next time.
                let stamp = store.summaryStamp(for: patient, session: session)
                if let known = memory.finding(for: session.id, stamp: stamp, clientName: patient.name) {
                    items.append((session, known.characters, known.readsWhole, known.ready))
                    history += known.characters
                    continue
                }
                guard let read = try? store.readTranscript(for: patient, session: session),
                      !read.isEmpty else { continue }
                let ready = store.anyCurrentDigest(for: patient, session: session, transcript: read) != nil
                let found = DigestScanMemory.Finding(
                    characters: read.count, readsWhole: LongSessionNote.readsWhole(read), ready: ready)
                memory.remember(found, for: session.id, stamp: stamp, clientName: patient.name)
                items.append((session, found.characters, found.readsWhole, found.ready))
                history += found.characters
            }
            var count = Count(ready: 0, needed: 0)
            for item in items where DigestSchedulePolicy.needsSummary(
                transcriptCharacters: item.characters, historyCharacters: history, room: room,
                readsWhole: item.readsWhole
            ) {
                count.needed += 1
                if item.ready {
                    count.ready += 1
                } else {
                    result.sessions[item.session.id] = item.session
                    result.work.append(.init(patientID: patient.id, sessionID: item.session.id, date: item.session.date))
                }
            }
            if count.needed > 0 { result.counts[patient.id] = count }
        }
        return result
    }
}

/// What the scheduler's scans found in each session, for as long as its transcript
/// and summary files stay as they were. Holds sizes and yes-or-no answers, no
/// text and no names. Thread-safe.
final class DigestScanMemory: @unchecked Sendable {
    struct Finding: Equatable {
        let characters: Int
        let readsWhole: Bool
        let ready: Bool
    }

    private struct Entry {
        let stamp: Store.SummaryStamp
        /// A summary counts only while it calls the client by their current name.
        let nameHash: Int
        let finding: Finding
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    /// nil when the session is new here, or its files or its client's name changed.
    func finding(for session: UUID, stamp: Store.SummaryStamp?, clientName: String) -> Finding? {
        lock.lock()
        defer { lock.unlock() }
        guard let stamp, let entry = entries[session],
              entry.stamp == stamp, entry.nameHash == clientName.hashValue else { return nil }
        return entry.finding
    }

    /// A summary that is there but didn't count is looked at again each time: it
    /// may only have failed to read.
    func remember(_ finding: Finding, for session: UUID, stamp: Store.SummaryStamp?, clientName: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let stamp, finding.ready || !stamp.hasDigest else {
            entries[session] = nil
            return
        }
        entries[session] = Entry(stamp: stamp, nameHash: clientName.hashValue, finding: finding)
    }
}

extension DigestScheduler: ShutdownJob {
    /// The summary being built, so it goes first next launch (every other
    /// session that still needs one is found again by the launch scan), and the
    /// notes still to be written, which nothing else would find.
    func interruptedWork() -> [InterruptedWork] {
        var items: [InterruptedWork] = []
        if let id = buildingSessionID, let session = sessionsByID[id] {
            items.append(InterruptedWork(kind: .digest, patientID: session.patientId, sessionFolder: session.folderName))
        }
        for item in noteWork {
            items.append(InterruptedWork(
                kind: .note, patientID: item.patient.id, sessionFolder: item.session.folderName, tries: item.tries))
        }
        return items
    }

    /// Cancels the build loop and the build in progress, and waits for the
    /// loop to return (it waits on the build, whose model calls are queue jobs
    /// the queue's own shutdown cancels).
    func shutDown() async {
        let running = loop
        stop()
        await running?.value
    }
}
