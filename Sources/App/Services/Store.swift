import Foundation

/// The only notes the activity log gets for a change to a record: the kind of
/// record, never a name or any text.
enum StoreError: LocalizedError {
    case noDataRoot
    /// The data folder itself is gone while it is open, most often because its
    /// disk was disconnected: a missing record says nothing about what exists.
    case dataFolderUnreachable
    case patientNotFound
    case patientFolderMigrationIncomplete
    case sessionNotFound
    /// A session folder's `session.json` is present but couldn't be read or
    /// decoded. The file is **never** rewritten and no replacement identity is
    /// minted: the session's comments, notes and chat are keyed by the id inside
    /// it, so inventing a new one would silently orphan them. `folder` is the
    /// session folder; `underlying` is the read/decode error (kept for
    /// diagnostics only, and deliberately not part of the user-facing message).
    case sessionMetadataUnreadable(folder: URL, underlying: Error)
    /// A session folder has no `session.json` and one couldn't be saved (for
    /// example a read-only folder), so the session can't be given a stable id.
    case sessionMetadataUnwritable(folder: URL, underlying: Error)
    /// A saved note (or its generated baseline) exists but couldn't be read, so
    /// it was not replaced.
    case noteUnreadable
    /// A session folder name that isn't a single plain folder name.
    case invalidFolderName
    /// Raw audio that couldn't be removed.
    case recordingNotDeleted
    /// A patient name that is empty once whitespace is trimmed.
    case blankPatientName
    /// The note (or the transcript it was written from) is signed, so it can't be
    /// replaced. Reopen the note as a new draft first.
    case noteSigned
    /// The saved note is not the text the person was looking at, so it was
    /// neither signed nor replaced.
    case noteChanged
    /// The session's note is signed, so its consent record is fixed.
    case consentLocked
    /// A consent record exists but couldn't be read, so it was not replaced.
    case consentUnreadable

    var errorDescription: String? {
        switch self {
        case .noteSigned:
            return "This note is signed and can't be changed. Reopen it as a new draft to edit it."
        case .noteChanged:
            return "This note changed since it was opened, so nothing was signed or saved."
        case .noDataRoot: return "No data folder has been chosen yet. Open Settings to pick one."
        case .dataFolderUnreachable: return DataFolderUnavailable.whileOpen
        case .patientNotFound: return "That patient couldn't be found on disk."
        case .patientFolderMigrationIncomplete: return "The patient folder upgrade must finish before records can be changed. Reopen Aletheia after resolving the folder issue."
        case .sessionNotFound: return "That session couldn't be found on disk."
        // No patient names, note text or paths here: the folder is available
        // as a structured value on the case for callers that want to show it.
        case .sessionMetadataUnreadable:
            return "Aletheia couldn't read this session's identity file (session.json). "
                + "The original file was left untouched."
        case .sessionMetadataUnwritable:
            return "Aletheia couldn't save an identity file (session.json) for this session folder. "
                + "The folder was left as it was."
        case .noteUnreadable:
            return "Aletheia couldn't read the saved note for this session, so it was left as it is. "
                + "Nothing was replaced."
        case .invalidFolderName: return "That session folder name isn't valid."
        case .recordingNotDeleted:
            return "The recording couldn't be deleted from your data folder."
        case .blankPatientName: return "A patient needs a name."
        case .consentLocked: return RecordingConsent.lockedBySignedNote
        case .consentUnreadable:
            return "Aletheia couldn't read this session's consent record, so it was left as it is."
        }
    }
}

/// All disk I/O lives here. Layout, on purpose, is plain and Finder-browsable:
///
///   <dataRoot>/Patients/<Patient-UUID>/patient.json
///   <dataRoot>/Patients/<Patient-UUID>/YYYY-MM-DD_Session/
///       session.json       (the session's stable id + date)
///       mic.caf            (therapist's microphone)
///       call.caf            (the other side of the call, captured system audio)
///       transcript.txt
///       summary.txt        (the most recently generated note, any format)
///       note.<format>.txt  (one progress note per format, e.g. note.soap.txt)
///       note.<format>.meta.json  (fingerprint of the transcript that note was generated from)
///       digest.json        (section + session digests of the transcript, see `SessionDigest`)
///       consent.json       (the session's recording consent, see `ConsentRecord`)
///
/// Identity is a persisted `UUID`, never the path. A patient's id lives in
/// `patient.json`, a session's in `session.json` — both assigned once at
/// creation. Patient folder names are opaque UUIDs; session folder names are
/// dates. Both can be renamed: the SQLite store
/// (`CommentStore`) keys comments/notes/chats on those ids, so annotations
/// follow a session or patient across a rename or move. A folder that turns up
/// without a `session.json` (created before this scheme, or dropped in by hand)
/// is minted an id on first listing and stays stable from then on. A
/// `session.json` that *is* present but unreadable is different: that is
/// corruption, so it's reported (`UnreadableEntry`) and never overwritten, and
/// an undecodable `patient.json` is likewise reported rather than skipped
/// silently. See `Store.unreadableEntries`.
///
/// Conversations (per-patient chat threads and each session's assistant chat)
/// used to live in JSON files here (`ChatThreads/`, the legacy single-thread
/// `patient_chat.json`, and per-session `chat.json`); they're now rows in the
/// SQLite store (`CommentStore`), reached through the same `loadChatThreads` /
/// `loadSessionChat` API. Any leftover files are imported into the DB on first
/// access and then removed (see `migrateLegacyChatThreads` /
/// `migrateLegacySessionChat`). Transcripts, summaries, and audio stay as files.
///
/// `gatherPatientContext` is the one place cross-transcript context gets
/// assembled for the chat feature. It's intentionally naive (concatenate
/// everything) so it's the single spot to swap in real retrieval later.

/// A session's persisted identity, stored as `session.json` inside the session
/// folder. `id` is assigned once at creation and is the key everything in the
/// database references; `date` is persisted too so the session keeps its date
/// even once the folder name is no longer the source of truth (it's renamable).
private struct SessionMetadata: Codable {
    let id: UUID
    let date: Date
}

final class Store {
    private let root: URL
    private let fileManager = FileManager.default
    /// Transparently seals/opens every PHI file this store reads or writes.
    /// `.passthrough` (the default) is a byte-for-byte no-op, so the store
    /// behaves exactly as before when encryption is off.
    private let protector: FileProtector
    /// SQLite-backed store for the therapist's annotations. Chat threads now live
    /// here too; this store owns the file→DB migration but the DB is the same one
    /// `AppModel` exposes for comments/notes. Built from the same root/protector
    /// when not injected, so direct `Store(root:)` construction (tests) still
    /// gets a working thread store.
    private let commentStore: CommentStore?
    /// The persistent search index kept in step with transcripts (see
    /// `SearchIndex`). nil for stores that don't maintain one (tests, App Intents).
    private let searchIndex: SearchIndex?
    /// Patient/session records found on disk but unreadable, as of the most
    /// recent listing of each. Guarded by a lock because listings can run from
    /// App Intents and background work as well as the UI.
    private let unreadableLock = NSLock()
    private var recordedUnreadable: [UnreadableEntry] = []
    /// Sessions whose notes and comments are queued for the index (see
    /// `refreshSearchMaterial`), so a burst of saves queues one refresh.
    private let refreshLock = NSLock()
    private var queuedRefreshes = Set<UUID>()
    /// The folder each session was last found in by its id, so the next lookup
    /// needn't list every patient (`locateSession`). Guarded by `refreshLock`.
    private var knownFolders: [UUID: URL] = [:]
    private let dateFolderFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Result of reconciling this data folder's schema stamp with the version
    /// this build understands, computed once when the store opens.
    let schemaCompatibility: SchemaCompatibility

    /// Receives an activity-log entry (action, record id, note) for each record
    /// created, saved or deleted. The note is one of `AuditDetail.recordKinds`; it never
    /// carries a name or text.
    var onAudit: ((AuditAction, String?, AuditDetail?) -> Void)?

    /// - Parameter openDatabaseIfMissing: when `commentStore` is nil, whether to
    ///   try opening the database here. `AppModel` passes `false` because it has
    ///   already tried (and recorded *why* it failed); a second attempt here could
    ///   disagree with the state it published.
    init(root: URL, protector: FileProtector = .passthrough, commentStore: CommentStore? = nil, openDatabaseIfMissing: Bool = true, searchIndex: SearchIndex? = nil) {
        self.root = root
        self.searchIndex = searchIndex
        self.commentStore = commentStore ?? (openDatabaseIfMissing ? CommentStore(root: root, protector: protector) : nil)
        let compatibility = Store.reconcileSchema(at: root, protector: protector)
        self.schemaCompatibility = compatibility
        if case .needsNewerApp = compatibility {
            self.protector = protector.readOnly
        } else {
            self.protector = protector
        }
        self.commentStore?.onRecordDecodeFailure = { [weak self] in
            guard let self else { return }
            self.recordStoredDamage(folder: root, file: "Aletheia.sqlite", reason: .undecodable)
        }
        // Comments and the therapist's own notes are saved straight to the
        // database by the views; this keeps the index in step with them.
        if searchIndex != nil {
            self.commentStore?.onSessionAnnotationsChanged = { [weak self] sessionID in
                self?.refreshSearchMaterial(sessionID: sessionID)
            }
        }
    }

    // MARK: - Schema

    /// Serializes opening a folder within the process: the app and an App
    /// Intent can each build a `Store` at the same moment, and two folder
    /// migrations racing over the same directories could undo each other.
    private static let reconcileLock = NSLock()

    private static func reconcileSchema(at root: URL, protector: FileProtector) -> SchemaCompatibility {
        reconcileLock.lock()
        defer { reconcileLock.unlock() }
        let fileManager = FileManager.default
        try? SecureFS.createDirectory(at: root)
        let metaURL = root.appendingPathComponent(DataSchema.metadataFileName)
        let current = DataSchema.currentVersion
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

        if let data = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder().decode(StoreMetadata.self, from: data) {
            if meta.schemaVersion > current {
                return .needsNewerApp(dataVersion: meta.schemaVersion, appVersion: current)
            }
            if meta.schemaVersion < current {
                if meta.schemaVersion < 2 {
                    do {
                        let outcome = try PatientFolderMigration.run(root: root, protector: protector)
                        // Damaged records were left as they are: keep the old
                        // stamp so the next open tries them again.
                        if outcome.skippedUnreadable > 0 { return .ok }
                    } catch {
                        return .migrationFailed
                    }
                }
                writeMetadata(StoreMetadata(schemaVersion: current, lastWrittenBy: appVersion), to: metaURL)
                return .upgraded(fromVersion: meta.schemaVersion)
            }
            return .ok
        }

        // An unstamped legacy folder can contain named patient directories.
        // Treat it as v1 and migrate before claiming the current version.
        if fileManager.fileExists(atPath: root.appendingPathComponent("Patients").path) {
            do {
                let outcome = try PatientFolderMigration.run(root: root, protector: protector)
                if outcome.skippedUnreadable > 0 {
                    writeMetadata(StoreMetadata(schemaVersion: 1, lastWrittenBy: appVersion), to: metaURL)
                    return .ok
                }
            } catch {
                return .migrationFailed
            }
        }
        writeMetadata(StoreMetadata(schemaVersion: current, lastWrittenBy: appVersion), to: metaURL)
        return .ok
    }

    private static func writeMetadata(_ meta: StoreMetadata, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(meta) {
            try? SecureFS.write(data, to: url)
        }
    }

    /// Whether a newer version of Aletheia wrote this folder. This one shows what is
    /// in it and changes nothing: `protector` refuses every write, and what doesn't
    /// go through it calls `requireNotFromNewerApp`.
    private var isFromNewerApp: Bool {
        if case .needsNewerApp = schemaCompatibility { return true }
        return false
    }

    private func requireNotFromNewerApp() throws {
        if isFromNewerApp { throw FileProtector.ProtectorError.folderNeedsNewerApp }
    }

    /// Asked before a folder that isn't there is taken for a patient or list that is empty.
    private func requireDataFolder() throws {
        if !fileManager.fileExists(atPath: root.path) { throw StoreError.dataFolderUnreachable }
    }

    private var patientsDir: URL { root.appendingPathComponent("Patients", isDirectory: true) }

    // MARK: - Patients

    /// Healthy patients only, alphabetically. A patient whose `patient.json`
    /// can't be read is left out of this list but is **not** silently dropped:
    /// it's recorded in `unreadableEntries` (use `patientListing()` to get the
    /// list and the damaged records together).
    func listPatients() throws -> [Patient] {
        try patientListing().patients
    }

    /// Patients that read cleanly plus the records that didn't. Never deletes or
    /// rewrites an unreadable `patient.json`. A file sealed while the folder is
    /// locked isn't damage (the app's lock screen covers that), so it's skipped
    /// without being reported. Throws when the data folder isn't there.
    func patientListing() throws -> PatientListing {
        try requireDataFolder()
        try SecureFS.createDirectory(at: patientsDir)
        let entries = try fileManager.contentsOfDirectory(at: patientsDir, includingPropertiesForKeys: nil)
        var patients: [Patient] = []
        var unreadable: [UnreadableEntry] = []
        for dir in entries where !Store.isBeingDeleted(dir) {
            let file = dir.appendingPathComponent("patient.json")
            let data: Data
            do {
                guard let present = try protector.dataIfPresent(at: file) else { continue }
                data = present
            } catch FileProtector.ProtectorError.locked {
                continue
            } catch {
                unreadable.append(UnreadableEntry(kind: .patientRecord, reason: .notReadable, folder: dir))
                continue
            }
            do {
                patients.append(Store.locatedIn(dir, try JSONDecoder.aletheia.decode(Patient.self, from: data)))
            } catch {
                unreadable.append(UnreadableEntry(kind: .patientRecord, reason: .undecodable, folder: dir))
            }
        }
        recordUnreadable(unreadable) { $0.kind == .patientRecord }
        return PatientListing(
            patients: patients.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            unreadable: unreadable.sorted { $0.id < $1.id }
        )
    }

    // MARK: - Unreadable records

    /// Records found unreadable by the most recent listings (patients, plus each
    /// patient's sessions as they've been listed). A plain snapshot for the UI
    /// and the Doctor health check; contains no patient names or note text.
    var unreadableEntries: [UnreadableEntry] {
        unreadableLock.lock()
        defer { unreadableLock.unlock() }
        return (recordedUnreadable + (commentStore?.unreadableEntries ?? [])).sorted { $0.id < $1.id }
    }

    /// The damaged files met so far (`UnreadableEntry.Kind.storedRecord`). Known
    /// already: unlike `unreadableEntries`, asking doesn't read the database.
    var damagedStoredFiles: [UnreadableEntry] {
        unreadableLock.lock()
        defer { unreadableLock.unlock() }
        return recordedUnreadable.filter { $0.kind == .storedRecord }.sorted { $0.id < $1.id }
    }

    /// Lists every patient and every patient's sessions, and returns everything
    /// that couldn't be read. Unlike `unreadableEntries` (which only knows what's
    /// been listed so far) this is a complete pass, for a health check. Like any
    /// listing it gives a legacy session folder without a `session.json` its
    /// identity file; it never touches an unreadable one. The session folders of
    /// a patient whose own `patient.json` is unreadable can't be scanned.
    @discardableResult
    func scanForUnreadableEntries() -> [UnreadableEntry] {
        recordUnreadable([]) { $0.kind == .sessionRecord }
        if let listing = try? patientListing() {
            for patient in listing.patients {
                _ = try? sessionListing(for: patient)
            }
        }
        return unreadableEntries
    }

    /// Replaces the recorded entries matching `scope` with `entries`.
    private func recordUnreadable(_ entries: [UnreadableEntry], replacing scope: (UnreadableEntry) -> Bool) {
        unreadableLock.lock()
        defer { unreadableLock.unlock() }
        recordedUnreadable.removeAll(where: scope)
        recordedUnreadable.append(contentsOf: entries)
    }

    /// Notes a stored file or database record that exists but couldn't be read,
    /// so it shows up in the damaged-records list instead of reading as empty.
    private func recordStoredDamage(folder: URL, file: String, reason: UnreadableEntry.Reason) {
        let entry = UnreadableEntry(kind: .storedRecord, reason: reason, folder: folder, fileLabel: file)
        unreadableLock.lock()
        defer { unreadableLock.unlock() }
        if !recordedUnreadable.contains(where: { $0.id == entry.id }) {
            recordedUnreadable.append(entry)
        }
    }

    func createPatient(name: String) throws -> Patient {
        try requireNotFromNewerApp()
        guard schemaCompatibility != .migrationFailed else { throw StoreError.patientFolderMigrationIncomplete }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StoreError.blankPatientName }
        try SecureFS.createDirectory(at: patientsDir)
        var id = UUID()
        while fileManager.fileExists(atPath: patientsDir.appendingPathComponent(id.uuidString).path) {
            id = UUID()
        }
        let patient = Patient(id: id, name: name, slug: id.uuidString)
        try SecureFS.createDirectory(at: patientDir(for: patient))
        try save(patient)
        onAudit?(.phiCreated, patient.id.uuidString, AuditDetail.patient)
        return patient
    }

    func save(_ patient: Patient) throws {
        try requireNotFromNewerApp()
        guard schemaCompatibility != .migrationFailed else { throw StoreError.patientFolderMigrationIncomplete }
        let data = try JSONEncoder.aletheia.encode(patient)
        try SecureFS.createDirectory(at: patientDir(for: patient))
        try protector.write(data, to: patientDir(for: patient).appendingPathComponent("patient.json"))
    }

    /// The folder a `patient.json` was found in is where that patient's
    /// sessions are. A recorded `slug` can disagree with it: a folder upgrade
    /// interrupted between moving a folder and rewriting its record, or a
    /// folder renamed by hand. Trusting the slug there would hide the sessions
    /// and send new ones to a folder with no patient record.
    static func locatedIn(_ folder: URL, _ patient: Patient) -> Patient {
        let name = folder.lastPathComponent
        guard patient.slug != name else { return patient }
        return Patient(
            id: patient.id, name: patient.name, notes: patient.notes, createdAt: patient.createdAt,
            slug: name, clinicalHistory: patient.clinicalHistory, medications: patient.medications,
            recordingConsentAttestedAt: patient.recordingConsentAttestedAt,
            recordingConsentPolicy: patient.recordingConsentPolicy)
    }

    func patientDir(for patient: Patient) -> URL {
        patientsDir.appendingPathComponent(patient.slug, isDirectory: true)
    }

    // MARK: - Deleting a patient

    /// Starts the name a patient's folder has from the moment it is taken out
    /// of the list until its files are gone: ".deleting-<patient id>".
    private static let deletingPrefix = ".deleting-"
    /// One delete, or one finishing of an earlier one, at a time in the process.
    private static let deletionLock = NSLock()
    /// Patients deleted since launch: a chat answer still being written for one
    /// of them must not be saved. Guarded by `deletionLock`.
    private static var deletedPatients = Set<UUID>()

    private static func isBeingDeleted(_ folder: URL) -> Bool {
        folder.lastPathComponent.hasPrefix(deletingPrefix)
    }

    /// The folders hidden by deletes of this patient. More than one only when
    /// the patient was restored from a backup while an earlier one was still there.
    private func hiddenFolders(of patientID: UUID) throws -> [URL] {
        let folders = try fileManager.contentsOfDirectory(at: patientsDir, includingPropertiesForKeys: nil)
        return folders.filter { Store.isBeingDeleted($0) && Store.patientID(ofHidden: $0) == patientID }
    }

    private static func patientID(ofHidden folder: URL) -> UUID? {
        UUID(uuidString: String(folder.lastPathComponent.dropFirst(deletingPrefix.count).prefix(36)))
    }

    /// Whether the patient was deleted since launch and hasn't been put back.
    /// Goes by the delete itself, so a folder that is only locked, unreadable
    /// or on a disk that is away never counts as deleted.
    func wasDeleted(_ patient: Patient) -> Bool {
        Store.deletionLock.lock()
        defer { Store.deletionLock.unlock() }
        return Store.deletedPatients.contains(patient.id)
            && !fileManager.fileExists(atPath: patientDir(for: patient).path)
    }

    /// Deletes a patient and all associated clinical data. Checks first that
    /// all of it can go, and then:
    /// 1. Hides the patient's folder with one rename.
    /// 2. Takes a safety snapshot of the SQLite database (`pre-delete-patient`) in `.backups/snapshots/`,
    ///    and goes on without it if it can't be made.
    /// 3. Purges the patient's database rows (chat threads, comments, notes, session chats) in one transaction.
    ///    This is the point of no return: until it commits, any failure puts the folder back and throws,
    ///    and a crash is undone at the next launch (`finishInterruptedDeletions`).
    /// 4. Purges the patient's search index entries and staged audio, then removes the folder.
    ///
    /// Damage doesn't stop it: a session whose `session.json` can't be read is
    /// deleted with the rest, and the outcome says that its rows couldn't be
    /// found. It also says when no snapshot could be made, and when some files
    /// couldn't be removed yet: they stay hidden, and the next launch tries again.
    @discardableResult
    func deletePatient(
        _ patient: Patient, stagingRoot: URL = Store.stagingDirectoryURL
    ) throws -> PatientDeletionOutcome {
        Store.deletionLock.lock()
        defer { Store.deletionLock.unlock() }
        guard !protector.isLocked else { throw FileProtector.ProtectorError.locked }
        try requireNotFromNewerApp()
        let dir = try recordedFolder(of: patient)
        // Without the database the patient's notes, comments and chats would stay in it for good.
        guard let commentStore else { throw PatientDeletionError.databaseUnavailable }
        guard canRemoveEverything(in: dir) else { throw PatientDeletionError.filesLocked }
        let listing = try sessionListing(for: Store.locatedIn(dir, patient))
        var outcome = PatientDeletionOutcome()
        // Those rows are found by session id, which a damaged session no longer gives.
        outcome.sessionsUnmatched = !listing.unreadable.isEmpty

        // Folders an earlier delete left hidden, when the patient was restored from a backup since. If that delete
        // went through they go now, because its note in the database is cleared next. (Clearing it also shows that
        // the database takes writes.) If it didn't, they go with the rest below.
        var earlier = try hiddenFolders(of: patient.id)
        let sessionIDs = listing.sessions.map(\.id) + earlier.flatMap { self.sessionIDs(in: $0) }
        guard let purgedBefore = commentStore.isPurged(patientID: patient.id) else { throw PatientDeletionError.databaseRefused }
        if purgedBefore {
            for folder in earlier {
                guard removeFolder(folder) else { throw PatientDeletionError.filesLocked }
            }
            earlier = []
        }
        guard commentStore.forgetPurge(patientID: patient.id) else { throw PatientDeletionError.databaseRefused }

        var hidden = patientsDir.appendingPathComponent(Store.deletingPrefix + patient.id.uuidString, isDirectory: true)
        if fileManager.fileExists(atPath: hidden.path) {
            hidden = patientsDir.appendingPathComponent("\(hidden.lastPathComponent)-\(UUID().uuidString)", isDirectory: true)
        }
        do { try fileManager.moveItem(at: dir, to: hidden) } catch { throw PatientDeletionError.filesLocked }
        outcome.snapshotMissing = !makeDeletionSnapshot(of: commentStore)
        guard commentStore.purgePatientRecords(patientID: patient.id, sessionIDs: sessionIDs) else {
            do { try fileManager.moveItem(at: hidden, to: dir) } catch { throw PatientDeletionError.notPutBack }
            throw PatientDeletionError.databaseRefused
        }

        Store.deletedPatients.insert(patient.id)
        onAudit?(.phiDeleted, patient.id.uuidString, AuditDetail.patient)

        // Purge search index documents and session entries, now and again after
        // any save of this patient's text still queued for the index.
        searchIndex?.purgePatient(patient.id.uuidString, sessions: sessionIDs.map(\.uuidString))
        purgeSearchTextInBackground(patientID: patient.id, sessionIDs: sessionIDs)
        searchIndex?.progress.forget(sessions: sessionIDs.map(\.uuidString))
        TranscriptCompactor.clearCache()

        // Remove unreadable records cache entries matching this patient or its folder
        recordUnreadable([], replacing: { $0.patientId == patient.id || $0.folder.path.hasPrefix(dir.path) })

        for folder in [hidden] + earlier {
            if !removeFiles(in: folder, sessionIDs: sessionIDs, stagingRoot: stagingRoot) { outcome.filesLeft = true }
        }
        if !outcome.filesLeft { commentStore.forgetPurge(patientID: patient.id) }
        return outcome
    }

    /// Takes the safety snapshot. Tries again after a moment: SQLite refuses it
    /// while another thread is in the middle of reading from the same connection.
    private func makeDeletionSnapshot(of commentStore: CommentStore) -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.1) }
            if DatabaseSnapshotManager(root: root).makeSnapshot(of: commentStore, reason: "pre-delete-patient") != nil { return true }
        }
        return false
    }

    private func purgeSearchTextInBackground(patientID: UUID, sessionIDs: [UUID]) {
        guard let index = searchIndex else { return }
        let sessions = sessionIDs.map(\.uuidString)
        index.async {
            index.purgePatient(patientID.uuidString, sessions: sessions)
            index.compactIfNeeded()
        }
    }

    /// Settles deletes that an earlier run of the app didn't get to the end of.
    /// When the patient's rows were purged, removes the files that are left.
    /// When they weren't, nothing was deleted: puts the folder back in the
    /// list. When the database can't say which, leaves everything as it is.
    /// For the app to call when it opens the folder; other stores built over it
    /// must not, or they could undo a delete under way.
    func finishInterruptedDeletions(stagingRoot: URL = Store.stagingDirectoryURL) {
        switch schemaCompatibility {
        case .ok, .upgraded: break
        case .needsNewerApp, .migrationFailed: return
        }
        guard let commentStore else { return }
        Store.deletionLock.lock()
        defer { Store.deletionLock.unlock() }
        let folders = ((try? fileManager.contentsOfDirectory(at: patientsDir, includingPropertiesForKeys: nil)) ?? [])
            .filter(Store.isBeingDeleted)
            // The longer name is the later delete (`hiddenFolders(of:)`), so that is the copy to put back.
            .sorted { $0.lastPathComponent.count > $1.lastPathComponent.count }
        for hidden in folders {
            guard let id = Store.patientID(ofHidden: hidden), let purged = commentStore.isPurged(patientID: id) else { continue }
            let listed = patientsDir.appendingPathComponent(id.uuidString, isDirectory: true)
            if purged {
                // A patient restored from a backup since has the same sessions: only the hidden folder is
                // the deleted one's, not what is staged or indexed.
                let restored = fileManager.fileExists(atPath: listed.path)
                let sessions = restored ? [] : sessionIDs(in: hidden)
                // The delete may have been cut short before it got to the search index.
                if !restored { purgeSearchTextInBackground(patientID: id, sessionIDs: sessions) }
                if removeFiles(in: hidden, sessionIDs: sessions, stagingRoot: stagingRoot),
                   (try? hiddenFolders(of: id))?.isEmpty == true {
                    commentStore.forgetPurge(patientID: id)
                }
            } else {
                // Fails, leaving the hidden folder alone, when a folder with that name is there again.
                try? fileManager.moveItem(at: hidden, to: listed)
            }
        }
    }

    /// The folder whose `patient.json` holds this patient's id: the one they
    /// were listed in, or another if it was renamed since. A record damaged or
    /// lost since they were listed doesn't make that folder anyone else's.
    private func recordedFolder(of patient: Patient) throws -> URL {
        let expected = patientDir(for: patient)
        let recorded: UUID?
        do { recorded = try recordedPatientID(in: expected) } catch { return expected }
        if recorded == patient.id { return expected }
        let folders = try fileManager.contentsOfDirectory(at: patientsDir, includingPropertiesForKeys: nil)
        for folder in folders where !Store.isBeingDeleted(folder) {
            if let id = try? recordedPatientID(in: folder), id == patient.id { return folder }
        }
        if recorded == nil, fileManager.fileExists(atPath: expected.path) { return expected }
        throw StoreError.patientNotFound
    }

    /// The id in a folder's `patient.json`; nil when it has none.
    private func recordedPatientID(in folder: URL) throws -> UUID? {
        guard let data = try protector.dataIfPresent(at: folder.appendingPathComponent("patient.json")) else { return nil }
        return try JSONDecoder.aletheia.decode(Patient.self, from: data).id
    }

    /// Whether everything in `folder` looks removable: nothing locked in
    /// Finder, no folder that can't be read or changed. Asked before a delete
    /// starts, because removing a folder stops at the first item it can't
    /// remove, with the ones before it already gone.
    private func canRemoveEverything(in folder: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isUserImmutableKey, .isSystemImmutableKey]
        var readAll = true
        guard let walk = fileManager.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { _, _ in
                readAll = false
                return false
            }) else { return false }
        for item in [folder] + walk.compactMap({ $0 as? URL }) {
            guard let values = try? item.resourceValues(forKeys: keys) else { return false }
            if values.isUserImmutable == true || values.isSystemImmutable == true { return false }
            if values.isDirectory == true, !fileManager.isWritableFile(atPath: item.path) { return false }
        }
        return readAll
    }

    /// The ids of the sessions in a deleted patient's folder, as far as they can still be read.
    private func sessionIDs(in folder: URL) -> [UUID] {
        let entries = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { entry in
            guard let data = try? Data(contentsOf: sessionMetadataURL(for: entry)) else { return nil }
            return (try? JSONDecoder.aletheia.decode(SessionMetadata.self, from: data))?.id
        }
    }

    /// Removes a deleted patient's staged audio and then their folder. The
    /// folder goes last because it is what says which audio is theirs.
    private func removeFiles(in folder: URL, sessionIDs: [UUID], stagingRoot: URL) -> Bool {
        guard OrphanAudioSweep.removeStagedAudio(for: sessionIDs, stagingRoot: stagingRoot) else { return false }
        return removeFolder(folder)
    }

    /// Removes a patient's folder, `patient.json` last: if the rest can't go
    /// yet, what is left still says whose it is, and is listed again should it
    /// ever be put back (after an older database is restored, say).
    private func removeFolder(_ folder: URL) -> Bool {
        let entries = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var emptied = true
        for entry in entries where entry.lastPathComponent != "patient.json" {
            do { try fileManager.removeItem(at: entry) } catch { emptied = false }
        }
        guard emptied else { return false }
        return (try? fileManager.removeItem(at: folder)) != nil
    }

    // MARK: - Sessions

    struct PatientSessionMeta: Equatable {
        var count: Int
        var newestDate: Date?
    }

    /// Fast scan of the patient's directory for session folders without opening
    /// or decoding files. Used by the patient list sidebar row to display session
    /// count and most recent session date without per-row disk reads.
    func fastSessionMeta(for patient: Patient) -> PatientSessionMeta {
        let dir = patientDir(for: patient)
        guard let entries = try? fileManager.contentsOfDirectory(atPath: dir.path) else {
            return PatientSessionMeta(count: 0, newestDate: nil)
        }
        var count = 0
        var newestDate: Date?
        for name in entries {
            guard name.hasSuffix("_Session") || name.contains("_Session-") else { continue }
            count += 1
            let prefix = String(name.prefix(10))
            if let date = dateFolderFormatter.date(from: prefix) {
                if newestDate == nil || date > newestDate! {
                    newestDate = date
                }
            }
        }
        return PatientSessionMeta(count: count, newestDate: newestDate)
    }

    /// Which sessions a patient's folder holds, by when something in it was last
    /// added, removed or renamed. Two equal stamps mean the same session folders.
    struct SessionFoldersStamp: Equatable {
        let path: String
        let changed: Date
    }

    /// nil when that can't be told: no folder, or one changed in the last two
    /// seconds, which is as finely as some disks tell the time.
    func sessionFoldersStamp(for patient: Patient, now: Date = Date()) -> SessionFoldersStamp? {
        let path = patientDir(for: patient).path
        guard let changed = (try? fileManager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
              now.timeIntervalSince(changed) > 2 else { return nil }
        return SessionFoldersStamp(path: path, changed: changed)
    }

    /// Healthy sessions only, newest first. A session whose `session.json` is
    /// present but unreadable is left out of this list but recorded in
    /// `unreadableEntries` (use `sessionListing(for:)` to get both together).
    func listSessions(for patient: Patient) throws -> [SessionRecord] {
        try sessionListing(for: patient).sessions
    }

    /// Sessions that read cleanly plus the folders whose identity file didn't.
    /// A damaged one is never given a new id and its file is never rewritten.
    /// Throws when the data folder isn't there, rather than list no sessions.
    func sessionListing(for patient: Patient) throws -> SessionListing {
        let dir = patientDir(for: patient)
        let ownsEntry: (UnreadableEntry) -> Bool = { $0.kind == .sessionRecord && $0.patientId == patient.id }
        guard fileManager.fileExists(atPath: dir.path) else {
            try requireDataFolder()
            recordUnreadable([], replacing: ownsEntry)
            return SessionListing(sessions: [], unreadable: [])
        }
        let entries = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
        var sessions: [SessionRecord] = []
        var unreadable: [UnreadableEntry] = []
        for folder in entries {
            guard let isDir = try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, isDir else { continue }
            // A hidden folder is a session still being created.
            guard !folder.lastPathComponent.hasPrefix(".") else { continue }
            // A session folder is one carrying a `session.json` identity record,
            // or (legacy / manually created) one named "…_Session". The latter
            // is minted an id on sight so it becomes stable from here on.
            let hasMetadata = fileManager.fileExists(atPath: sessionMetadataURL(for: folder).path)
            guard hasMetadata || folder.lastPathComponent.hasSuffix("_Session") else { continue }
            let record: SessionRecord
            do {
                record = try makeSessionRecord(for: patient, folder: folder)
            } catch StoreError.sessionMetadataUnwritable {
                unreadable.append(UnreadableEntry(
                    kind: .sessionRecord, reason: .couldNotSaveIdentity, folder: folder, patientId: patient.id))
                continue
            } catch StoreError.sessionMetadataUnreadable(_, let underlying) {
                unreadable.append(UnreadableEntry(
                    kind: .sessionRecord,
                    reason: underlying is DecodingError ? .undecodable : .notReadable,
                    folder: folder,
                    patientId: patient.id))
                continue
            } catch {
                unreadable.append(UnreadableEntry(
                    kind: .sessionRecord, reason: .notReadable, folder: folder, patientId: patient.id))
                continue
            }
            sessions.append(record)
        }
        recordUnreadable(unreadable, replacing: ownsEntry)
        return SessionListing(
            sessions: sessions.sorted { $0.date > $1.date },
            unreadable: unreadable.sorted { $0.id < $1.id }
        )
    }

    /// One session by folder name. Throws `StoreError.sessionNotFound` when the
    /// folder isn't there and `StoreError.sessionMetadataUnreadable` when its
    /// `session.json` is present but damaged (the file is left as it was).
    func loadSession(for patient: Patient, folderName: String) throws -> SessionRecord {
        guard !folderName.isEmpty, folderName != ".", folderName != "..",
              !folderName.contains("/"), !folderName.contains("\\") else {
            throw StoreError.invalidFolderName
        }
        let patientFolder = patientDir(for: patient).standardizedFileURL
        let folder = patientFolder.appendingPathComponent(folderName, isDirectory: true).standardizedFileURL
        guard folder.path.hasPrefix(patientFolder.path + "/") else { throw StoreError.invalidFolderName }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw StoreError.sessionNotFound
        }
        return try makeSessionRecord(for: patient, folder: folder)
    }

    private func makeSessionRecord(for patient: Patient, folder: URL) throws -> SessionRecord {
        let meta = try sessionMetadata(for: folder)
        return SessionRecord(
            id: meta.id,
            patientId: patient.id,
            date: meta.date,
            folderName: folder.lastPathComponent,
            hasRecording: fileManager.fileExists(atPath: folder.appendingPathComponent("call.caf").path)
                || fileManager.fileExists(atPath: folder.appendingPathComponent("mic.caf").path),
            hasTranscript: fileManager.fileExists(atPath: folder.appendingPathComponent("transcript.txt").path),
            hasSummary: fileManager.fileExists(atPath: folder.appendingPathComponent("summary.txt").path)
        )
    }

    func createSession(for patient: Patient, on date: Date = Date()) throws -> SessionRecord {
        try requireNotFromNewerApp()
        let dir = patientDir(for: patient)
        let dayString = dateFolderFormatter.string(from: date)
        // Build the folder, identity file included, under a hidden name and then
        // rename it into place. A listing running at the same time (background
        // sweeps list sessions) never sees a session folder without its
        // `session.json`, which it would otherwise give a second id.
        let meta = SessionMetadata(id: UUID(), date: date)
        let staged = dir.appendingPathComponent(".new-session-\(meta.id.uuidString)", isDirectory: true)
        try SecureFS.createDirectory(at: staged)
        do {
            try writeSessionMetadata(meta, to: sessionMetadataURL(for: staged))
        } catch {
            try? fileManager.removeItem(at: staged)
            throw error
        }
        var folderName = "\(dayString)_Session"
        var suffix = 2
        while true {
            if !fileManager.fileExists(atPath: dir.appendingPathComponent(folderName).path) {
                // rename(2) fails rather than replace a folder that appeared meanwhile.
                if rename(staged.path, dir.appendingPathComponent(folderName).path) == 0 { break }
                if errno != EEXIST && errno != ENOTEMPTY {
                    let code = errno
                    try? fileManager.removeItem(at: staged)
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            }
            folderName = "\(dayString)_Session-\(suffix)"
            suffix += 1
        }
        onAudit?(.phiCreated, meta.id.uuidString, AuditDetail.session)
        return SessionRecord(id: meta.id, patientId: patient.id, date: date, folderName: folderName)
    }

    // MARK: - Session identity

    /// The `session.json` identity file for a session folder.
    private func sessionMetadataURL(for sessionDir: URL) -> URL {
        sessionDir.appendingPathComponent("session.json")
    }

    /// Reads a session folder's persisted identity.
    ///
    /// * `session.json` **missing** — a folder from before this scheme (#64), or
    ///   one a therapist created by hand in Finder. It's minted an id and that is
    ///   persisted, so it's stable from then on. The date falls back to the folder
    ///   name's leading `YYYY-MM-DD`.
    /// * `session.json` **present but unreadable/undecodable** — corruption. Throws
    ///   `StoreError.sessionMetadataUnreadable` and touches nothing: minting a new
    ///   id here would orphan the session's comments, notes and chat (keyed by the
    ///   old id in SQLite), and rewriting the file would destroy the evidence a
    ///   repair or backup restore needs.
    ///
    /// Written as **plaintext**, not through the `protector`: it carries no name
    /// or note text — only a UUID and the session date, and that date is already
    /// visible in the cleartext folder name. Keeping it plaintext also keeps
    /// identity independent of the encryption toggle (`DataMigrator` doesn't
    /// rewrite this file), so turning encryption on/off can never orphan a
    /// session by leaving its id file unreadable.
    private func sessionMetadata(for sessionDir: URL) throws -> SessionMetadata {
        let url = sessionMetadataURL(for: sessionDir)
        if fileManager.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                return try JSONDecoder.aletheia.decode(SessionMetadata.self, from: data)
            } catch {
                throw StoreError.sessionMetadataUnreadable(folder: sessionDir, underlying: error)
            }
        }
        let dateString = String(sessionDir.lastPathComponent.prefix(10))
        let date = dateFolderFormatter.date(from: dateString) ?? Date.distantPast
        let meta = SessionMetadata(id: UUID(), date: date)
        do {
            try writeSessionMetadata(meta, to: url)
        } catch {
            // An id that isn't persisted would change on every listing and
            // orphan whatever gets attached to it, so don't hand it out.
            throw StoreError.sessionMetadataUnwritable(folder: sessionDir, underlying: error)
        }
        return meta
    }

    private func writeSessionMetadata(_ meta: SessionMetadata, to url: URL) throws {
        try requireNotFromNewerApp()
        let data = try JSONEncoder.aletheia.encode(meta)
        try SecureFS.write(data, to: url)
    }

    func sessionDir(for patient: Patient, session: SessionRecord) -> URL {
        patientDir(for: patient).appendingPathComponent(session.folderName, isDirectory: true)
    }

    /// The private staging root where live audio files are recorded before being
    /// sealed into the patient session folder. Created with 0o700 permissions.
    static var stagingDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aletheia", isDirectory: true)
            .appendingPathComponent("Staging", isDirectory: true)
    }

    static func stagingDir(for sessionID: UUID, in stagingRoot: URL = stagingDirectoryURL) -> URL {
        stagingRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    func stagingMicURL(for session: SessionRecord, in stagingRoot: URL = stagingDirectoryURL) -> URL {
        Store.stagingDir(for: session.id, in: stagingRoot).appendingPathComponent("mic.caf")
    }

    func stagingCallURL(for session: SessionRecord, in stagingRoot: URL = stagingDirectoryURL) -> URL {
        Store.stagingDir(for: session.id, in: stagingRoot).appendingPathComponent("call.caf")
    }

    func micRecordingURL(for patient: Patient, session: SessionRecord) -> URL {
        sessionDir(for: patient, session: session).appendingPathComponent("mic.caf")
    }

    func callRecordingURL(for patient: Patient, session: SessionRecord) -> URL {
        sessionDir(for: patient, session: session).appendingPathComponent("call.caf")
    }

    /// Imports an audio file as the session's recording (`mic.caf`).
    func importRecording(from source: URL, for patient: Patient, session: SessionRecord) throws {
        try importRecordings(from: [source], for: patient, session: session)
    }

    /// Imports one audio file as the session's recording (`mic.caf`), or two
    /// as its microphone and call tracks (`mic.caf`, `call.caf`), sealed like
    /// a recording made in the app. Refused when the session's note is signed
    /// or it already has a recording, so nothing is ever replaced.
    func importRecordings(from sources: [URL], for patient: Patient, session: SessionRecord) throws {
        if hasSignedNote(for: patient, session: session) { throw StoreError.noteSigned }
        let mic = micRecordingURL(for: patient, session: session)
        let call = callRecordingURL(for: patient, session: session)
        if FileManager.default.fileExists(atPath: mic.path) || FileManager.default.fileExists(atPath: call.path) {
            throw AudioImportError.sessionHasRecording
        }
        let tracks = try AudioImport.tracks(for: sources)
        var pairs = [(source: tracks.mic, destination: mic)]
        if let callSource = tracks.call { pairs.append((callSource, call)) }
        try AudioImport.importRecordings(pairs, protector: protector)
        onAudit?(.phiCreated, session.id.uuidString, AuditDetail.audioRecording)
    }

    /// A readable copy of a recording that may be sealed. When it had to be
    /// decrypted, the copy is a temporary file the caller must move or delete
    /// (`isTemporary == true`); otherwise it's `url` itself.
    func readableRecording(at url: URL) throws -> (url: URL, isTemporary: Bool) {
        try protector.decryptedCopyOfLargeFile(at: url)
    }

    /// Encryption is on but the folder key isn't held, so sealed records can't be read.
    var isLocked: Bool { protector.isLocked }

    /// Removes a session's raw audio (`mic.caf` / `call.caf`) from disk. Called
    /// after transcription when `AudioRetentionPolicy` says the audio should not
    /// be kept (the transcript-only default), so the recording — the most
    /// sensitive artifact a session produces — doesn't linger. An absent file is
    /// a no-op. Both files are attempted; if either can't be removed this throws
    /// `StoreError.recordingNotDeleted`, so the caller can tell the user the
    /// audio is still on disk.
    ///
    /// Clearing up after a transcription passes `includingStaged: false`: audio
    /// still in the staging folder hasn't been in any transcript.
    func deleteRecordings(for patient: Patient, session: SessionRecord, includingStaged: Bool = true) throws {
        try requireNotFromNewerApp()
        var failed = false
        var removed = false
        for url in [micRecordingURL(for: patient, session: session), callRecordingURL(for: patient, session: session)] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do { try FileManager.default.removeItem(at: url); removed = true } catch { failed = true }
        }
        let staging = Store.stagingDir(for: session.id)
        if includingStaged, FileManager.default.fileExists(atPath: staging.path) {
            do { try FileManager.default.removeItem(at: staging); removed = true } catch { failed = true }
        }
        if removed { onAudit?(.phiDeleted, session.id.uuidString, AuditDetail.audioRecording) }
        if failed { throw StoreError.recordingNotDeleted }
    }

    func transcript(for patient: Patient, session: SessionRecord) -> String? {
        (try? readTranscript(for: patient, session: session)) ?? nil
    }

    /// Like `transcript(for:session:)`, but a transcript that exists and can't be
    /// read (locked, tampered, I/O error) throws instead of reading as "no
    /// transcript". nil still means there is no transcript file.
    func readTranscript(for patient: Patient, session: SessionRecord) throws -> String? {
        let url = sessionDir(for: patient, session: session).appendingPathComponent("transcript.txt")
        return try protector.stringIfPresent(at: url)
    }

    func saveTranscript(_ text: String, for patient: Patient, session: SessionRecord) throws {
        if hasSignedNote(for: patient, session: session) { throw StoreError.noteSigned }
        let url = sessionDir(for: patient, session: session).appendingPathComponent("transcript.txt")
        try protector.write(text, to: url)
        onAudit?(.phiAmended, session.id.uuidString, AuditDetail.transcript)
        // Index in the background; the save itself never waits on it.
        if let index = searchIndex {
            let item = Store.indexItem(SessionSearch.Document(
                date: session.date, tag: "", kind: .transcript, text: text, session: session.id, patient: patient.id))
            let stamp = Store.stamp(of: url)
            let key = session.id.uuidString
            index.progress.beginWrite(session: key)
            index.async {
                index.replace(
                    session: key, patient: patient.id.uuidString, kinds: [.transcript],
                    items: [item], stamp: stamp)
                index.progress.endWrite(session: key)
            }
        }
    }

    // MARK: - Raw transcript

    /// Saves what the transcriber produced, then makes it the working transcript.
    /// The raw text goes to `transcript.raw.txt` the first time and to
    /// `transcript.raw.<n>.txt` after that, so the original is never overwritten
    /// by a later transcription or by the clinician's edits. Refused (before
    /// anything is written) once a note is signed.
    func saveTranscribedText(_ text: String, for patient: Patient, session: SessionRecord) throws {
        if hasSignedNote(for: patient, session: session) { throw StoreError.noteSigned }
        let dir = sessionDir(for: patient, session: session)
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        try protector.write(text, to: dir.appendingPathComponent(NoteLifecycle.nextRawTranscriptName(existing: existing)))
        try saveTranscript(text, for: patient, session: session)
    }

    /// The raw transcript files kept for a session, oldest first (the original
    /// first), as `(file name, text)`.
    func rawTranscripts(for patient: Patient, session: SessionRecord) -> [(name: String, text: String)] {
        let dir = sessionDir(for: patient, session: session)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter(NoteLifecycle.isRawTranscriptName)
            .sorted { Store.rawIndex($0) < Store.rawIndex($1) }
        return names.compactMap { name in
            guard let text = (try? protector.stringIfPresent(at: dir.appendingPathComponent(name))) ?? nil else { return nil }
            return (name, text)
        }
    }

    private static func rawIndex(_ name: String) -> Int {
        let middle = name.dropFirst("transcript.raw.".count).dropLast(".txt".count)
        return Int(middle) ?? 1
    }

    // MARK: - Search index

    /// Modification time and size of a file: enough to tell whether a transcript
    /// changed. `SearchIndexStaleness.noTranscript` when there is no file.
    private static func stamp(of url: URL) -> String? {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return SearchIndexStaleness.stamp(
            exists: FileManager.default.fileExists(atPath: url.path),
            modified: values?.contentModificationDate, size: values?.fileSize)
    }

    private static func indexItem(_ d: SessionSearch.Document) -> SearchIndex.Item {
        SearchIndex.Item(
            session: d.session?.uuidString ?? "", patient: d.patient?.uuidString, kind: d.kind.rawValue,
            date: d.date.timeIntervalSinceReferenceDate, fingerprint: SearchIndex.fingerprint(of: d.text), text: d.text)
    }

    /// One session for the sweep to bring up to date.
    struct SearchIndexTarget {
        let patient: Patient
        let session: SessionRecord
        /// Whether the transcript must be read: it changed, was never indexed, or can't be stamped.
        let transcriptStale: Bool
    }

    /// What the sweep has to do, from one listing of the data folder.
    struct SearchIndexPlan {
        /// Every listed session, in the order to index them (`SearchIndexStaleness.order`).
        let targets: [SearchIndexTarget]
        /// Every listed session's id: what `drop(sessionsNotIn:)` keeps.
        let live: Set<String>
        /// Whether every patient and session listed cleanly, so a session missing
        /// from the listing really is gone (otherwise nothing is dropped).
        let complete: Bool

        /// Sessions whose transcript is not in the index as it is now.
        var staleSessions: Set<String> {
            Set(targets.filter { $0.transcriptStale }.map { $0.session.id.uuidString })
        }
    }

    /// Lists every patient and session and compares each transcript's stamp
    /// with the one the index recorded. nil when there is no index, it can't be
    /// read, or the folder can't be listed.
    func searchIndexPlan() -> SearchIndexPlan? {
        guard let index = searchIndex, let stored = index.allStamps(), let listing = try? patientListing() else { return nil }
        var complete = true
        // A patient record sealed while locked is skipped silently by the listing, so count folders too.
        let folders = ((try? fileManager.contentsOfDirectory(at: patientsDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { !Store.isBeingDeleted($0) && fileManager.fileExists(atPath: $0.appendingPathComponent("patient.json").path) }
        if folders.count != listing.patients.count || !listing.unreadable.isEmpty { complete = false }
        var targets: [SearchIndexTarget] = []
        var live = Set<String>()
        for patient in listing.patients {
            guard let sessions = try? sessionListing(for: patient) else { complete = false; continue }
            if !sessions.unreadable.isEmpty { complete = false }
            for session in sessions.sessions {
                let id = session.id.uuidString
                live.insert(id)
                let url = sessionDir(for: patient, session: session).appendingPathComponent("transcript.txt")
                let stale = SearchIndexStaleness.needsIndexing(current: Store.stamp(of: url), stored: stored[id])
                targets.append(SearchIndexTarget(patient: patient, session: session, transcriptStale: stale))
            }
        }
        return SearchIndexPlan(targets: SearchIndexStaleness.order(targets), live: live, complete: complete)
    }

    /// Stores one session's current text: its notes and comments always (they
    /// are small), its transcript when `transcriptStale`. Returns false, leaving
    /// what is indexed as it was, when the transcript can't be read (locked).
    @discardableResult
    func indexSearchTarget(_ target: SearchIndexTarget) -> Bool {
        guard let index = searchIndex else { return false }
        let patient = target.patient
        let session = target.session
        var kinds: [SessionSearch.Kind] = [.sessionNotes, .comment, .note]
        var documents: [SessionSearch.Document] = []
        var stamp: String?
        if target.transcriptStale {
            kinds.append(.transcript)
            let url = sessionDir(for: patient, session: session).appendingPathComponent("transcript.txt")
            stamp = Store.stamp(of: url)   // taken before reading, so a save in between reads as a change next time
            do {
                if let text = try readTranscript(for: patient, session: session) {
                    documents.append(.init(
                        date: session.date, tag: "", kind: .transcript, text: text, session: session.id, patient: patient.id))
                }
            } catch {
                return false
            }
        }
        documents += searchMaterial(for: patient, session: session)
        index.replace(
            session: session.id.uuidString, patient: patient.id.uuidString, kinds: kinds,
            items: documents.map(Store.indexItem), stamp: stamp)
        return true
    }

    /// Brings the search index in line with the data folder, synchronously:
    /// indexes sessions whose transcript changed since last time (by
    /// modification time and size), refreshes every session's notes and
    /// comments, and drops sessions that no longer exist. The app runs the same
    /// steps in the background with `SearchIndexSweep`. A transcript that can't
    /// be read (folder locked) is left as it was, and nothing is dropped unless
    /// every patient and session listed and read cleanly.
    func syncSearchIndex(shouldContinue: () -> Bool = { true }) {
        guard let index = searchIndex else { return }
        index.progress.beginChecking()
        guard let plan = searchIndexPlan() else { return }
        index.progress.checked(stale: plan.staleSessions)
        var everyTargetRead = true
        for target in plan.targets {
            guard shouldContinue() else { return }
            if !indexSearchTarget(target) { everyTargetRead = false }
            index.progress.indexed(session: target.session.id.uuidString)
        }
        if plan.complete, everyTargetRead, shouldContinue() { dropDeletedSessionsFromIndex() }
    }

    /// Drops what the index holds of sessions no longer in the data folder. Lists
    /// the folder again rather than trusting the sweep's first listing: a sweep
    /// waits while a session is recorded, and that session must stay. Does
    /// nothing unless every patient and session lists cleanly.
    func dropDeletedSessionsFromIndex() {
        guard let index = searchIndex, let now = searchIndexPlan(), now.complete else { return }
        index.drop(sessionsNotIn: now.live)
    }

    /// A session's notes and comments as the index stores them: what the patient
    /// chat searches (`sessionMaterialParts`, so the chat finds them already
    /// stored), plus resolved comments, which the chat leaves out but global
    /// search finds.
    private func searchMaterial(for patient: Patient, session: SessionRecord) -> [SessionSearch.Document] {
        var parts = sessionMaterialParts(for: patient, session: session, forAI: false)
        if let resolved = Store.resolvedCommentsText(commentStore?.comments(sessionID: session.id) ?? []) {
            parts.append((kind: .comment, text: resolved))
        }
        return parts.map { part in
            SessionSearch.Document(
                date: session.date, tag: "", kind: part.kind, text: part.text, session: session.id, patient: patient.id)
        }
    }

    /// Resolved comments as one document, written like the chat's comment
    /// lines; nil when there are none.
    static func resolvedCommentsText(_ comments: [SessionComment]) -> String? {
        var lines: [String] = []
        for comment in comments where comment.resolved {
            let quote = comment.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(quote.isEmpty ? "- \(comment.body)" : "- On \u{201C}\(quote)\u{201D}: \(comment.body)")
        }
        return lines.isEmpty ? nil : "Resolved margin comments:\n" + lines.joined(separator: "\n")
    }

    /// Re-indexes a session's notes and comments after a save, in the background.
    /// Saves that come faster than the index keeps up with share one refresh,
    /// which reads the text when it runs, so the last save always wins.
    func refreshSearchMaterial(patient: Patient, session: SessionRecord) {
        scheduleMaterialRefresh(sessionID: session.id) { (patient: patient, session: session) }
    }

    /// The same, for a save that only knows the session (comments, the
    /// therapist's notes); the session is looked up when the refresh runs.
    func refreshSearchMaterial(sessionID: UUID) {
        scheduleMaterialRefresh(sessionID: sessionID) { [weak self] in self?.locateSession(id: sessionID) }
    }

    private func scheduleMaterialRefresh(
        sessionID: UUID, locate: @escaping () -> (patient: Patient, session: SessionRecord)?
    ) {
        guard let index = searchIndex else { return }
        refreshLock.lock()
        let isNew = queuedRefreshes.insert(sessionID).inserted
        refreshLock.unlock()
        guard isNew else { return }
        let key = sessionID.uuidString
        index.progress.beginWrite(session: key)
        index.async { [weak self] in
            defer { index.progress.endWrite(session: key) }
            guard let self else { return }
            self.refreshLock.lock()
            self.queuedRefreshes.remove(sessionID)
            self.refreshLock.unlock()
            guard let found = locate() else { return }
            let documents = self.searchMaterial(for: found.patient, session: found.session)
            index.replace(
                session: key, patient: found.patient.id.uuidString, kinds: [.sessionNotes, .comment, .note],
                items: documents.map(Store.indexItem), stamp: nil)
        }
    }

    /// What a lookup by id found: the session, no such session in a folder that
    /// read cleanly, or no answer because part of the folder couldn't be read.
    enum SessionLookup {
        case found(patient: Patient, session: SessionRecord)
        case absent
        case unsure
    }

    /// Like `locateSession(id:)`, but says when "not found" can't be trusted:
    /// a listing that failed or skipped an unreadable patient or session.
    func lookUpSession(id: UUID) -> SessionLookup {
        guard let listing = try? patientListing() else { return .unsure }
        var unsure = !listing.unreadable.isEmpty
        for patient in listing.patients {
            guard let sessions = try? sessionListing(for: patient) else {
                unsure = true
                continue
            }
            if let session = sessions.sessions.first(where: { $0.id == id }) {
                return .found(patient: patient, session: session)
            }
            if !sessions.unreadable.isEmpty { unsure = true }
        }
        return unsure ? .unsure : .absent
    }

    /// The patient and session with this id: in the folder it was last found in,
    /// if it is still there, else by listing the data folder. My Notes saves on
    /// every edit, and each save looks its session up here.
    func locateSession(id: UUID) -> (patient: Patient, session: SessionRecord)? {
        refreshLock.lock()
        let known = knownFolders[id]
        refreshLock.unlock()
        if let known, let found = sessionStillThere(id: id, in: known) { return found }
        for patient in (try? listPatients()) ?? [] {
            if let session = ((try? listSessions(for: patient)) ?? []).first(where: { $0.id == id }) {
                refreshLock.lock()
                knownFolders[id] = sessionDir(for: patient, session: session)
                refreshLock.unlock()
                return (patient: patient, session: session)
            }
        }
        return nil
    }

    /// The session in `folder` and its patient, both read again now; nil unless
    /// the folder still holds the session with this id.
    private func sessionStillThere(id: UUID, in folder: URL) -> (patient: Patient, session: SessionRecord)? {
        let patientFolder = folder.deletingLastPathComponent()
        guard fileManager.fileExists(atPath: sessionMetadataURL(for: folder).path),
              let data = (try? protector.dataIfPresent(at: patientFolder.appendingPathComponent("patient.json"))) ?? nil,
              let stored = try? JSONDecoder.aletheia.decode(Patient.self, from: data) else { return nil }
        let patient = Store.locatedIn(patientFolder, stored)
        guard let session = try? makeSessionRecord(for: patient, folder: folder), session.id == id else { return nil }
        return (patient: patient, session: session)
    }

    func summary(for patient: Patient, session: SessionRecord) -> String? {
        (try? readSummary(for: patient, session: session)) ?? nil
    }

    /// Like `summary(for:session:)`, but one that exists and can't be read throws
    /// instead of reading as "no summary".
    func readSummary(for patient: Patient, session: SessionRecord) throws -> String? {
        let url = sessionDir(for: patient, session: session).appendingPathComponent("summary.txt")
        do { return try protector.stringIfPresent(at: url) } catch FileProtector.ProtectorError.locked {
            throw FileProtector.ProtectorError.locked
        } catch {
            throw StoreError.noteUnreadable
        }
    }

    func saveSummary(_ text: String, for patient: Patient, session: SessionRecord) throws {
        let url = sessionDir(for: patient, session: session).appendingPathComponent("summary.txt")
        try protector.write(text, to: url)
        refreshSearchMaterial(patient: patient, session: session)
    }

    // MARK: - Per-format progress notes

    /// The file holding a session's note in `format`. Each format keeps its own
    /// note, so switching SOAP → BIRP doesn't overwrite or hide the SOAP one.
    static func noteFileName(for format: ProgressNoteFormat) -> String {
        "note.\(format.rawValue).txt"
    }

    /// Whether `name` is a per-format note file (`note.<format>.txt`). Matched by
    /// shape rather than from `ProgressNoteFormat.allCases` so a file written for
    /// a since-removed format is still recognised (and migrated/sealed with the
    /// rest of the session) instead of being orphaned.
    static func isNoteFileName(_ name: String) -> Bool {
        name.hasPrefix("note.") && name.hasSuffix(".txt") && name.count > "note..txt".count
            && !isNoteSidecarFileName(name)
    }

    /// Companion files kept beside a note, one per format.
    enum NoteSidecar: String, CaseIterable {
        /// What the assistant last generated; edits are detected against it.
        case generated
        /// The user's edited text, kept when a regenerate replaced it.
        case previous
        /// What a long session's note was written from, when not the whole transcript.
        case coverage
    }

    /// The companion file for `format`, e.g. `note.soap.generated.txt`.
    static func noteSidecarFileName(for format: ProgressNoteFormat, _ kind: NoteSidecar) -> String {
        "note.\(format.rawValue).\(kind.rawValue).txt"
    }

    /// Whether `name` is a note companion file. These match the `note.*.txt`
    /// shape but are not notes: `isNoteFileName` excludes them (so patient chat
    /// context doesn't read them as extra notes), while `DataMigrator` includes
    /// them so they are sealed and unsealed with the rest of the session.
    static func isNoteSidecarFileName(_ name: String) -> Bool {
        guard name.hasPrefix("note."), name.hasSuffix(".txt") else { return false }
        let stem = name.dropFirst("note.".count).dropLast(".txt".count)
        guard let dot = stem.lastIndex(of: "."), dot != stem.startIndex else { return false }
        return NoteSidecar(rawValue: String(stem[stem.index(after: dot)...])) != nil
    }

    /// What the previous version of a note was written from: its own coverage
    /// line and transcript marker, kept so Restore Previous brings them back
    /// with it. Named so `isNoteSidecarFileName` and `isNoteMetaFileName` match.
    static func previousNoteCoverageFileName(for format: ProgressNoteFormat) -> String {
        "note.\(format.rawValue).previous.coverage.txt"
    }

    static func previousNoteMetaFileName(for format: ProgressNoteFormat) -> String {
        "note.\(format.rawValue).previous.meta.json"
    }

    /// Where Restore Previous holds the text it is replacing until the
    /// previous version is safely the note.
    static func replacedNoteFileName(for format: ProgressNoteFormat) -> String {
        "note.\(format.rawValue).replaced.previous.txt"
    }

    /// The signature record beside a signed note (`note.<format>.signed.json`).
    static func noteSignatureFileName(for format: ProgressNoteFormat) -> String {
        "note.\(format.rawValue).signed.json"
    }

    /// Whether `name` is a note signature record. Matched by shape, like `isNoteFileName`.
    static func isNoteSignatureFileName(_ name: String) -> Bool {
        name.hasPrefix("note.") && name.hasSuffix(".signed.json") && name.count > "note..signed.json".count
    }

    /// The sidecar recording which transcript a generated note came from
    /// (`note.<format>.meta.json`). See `NoteFreshness`.
    static func noteMetaFileName(for format: ProgressNoteFormat) -> String {
        "note.\(format.rawValue).meta.json"
    }

    /// Whether `name` is a note sidecar. Matched by shape, like `isNoteFileName`.
    static func isNoteMetaFileName(_ name: String) -> Bool {
        name.hasPrefix("note.") && name.hasSuffix(".meta.json") && name.count > "note..meta.json".count
    }

    /// Fingerprint of the transcript the session's `format` note was generated
    /// from, or nil if none was recorded (or it can't be read).
    func noteTranscriptFingerprint(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> String? {
        let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteMetaFileName(for: format))
        guard let data = (try? protector.dataIfPresent(at: url)) ?? nil else { return nil }
        return NoteFreshness.decodeFingerprint(from: data)
    }

    /// The session's saved note in `format`, or nil if that format has none yet.
    ///
    /// Read-only: never writes, so opening a session leaves its folder untouched.
    func note(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> String? {
        (try? readNote(for: patient, session: session, format: format)) ?? nil
    }

    /// Like `note(for:session:format:)`, but a note that exists and can't be read
    /// throws instead of reading as "no note".
    func readNote(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) throws -> String? {
        let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteFileName(for: format))
        do { return try protector.stringIfPresent(at: url) } catch FileProtector.ProtectorError.locked {
            throw FileProtector.ProtectorError.locked
        } catch {
            throw StoreError.noteUnreadable
        }
    }

    /// Saves `text` as the session's note in `format`, and mirrors it to
    /// `summary.txt` so "the latest note" (export, search, chat context, the
    /// session-list badge) keeps working off that one file.
    ///
    /// Pass `generatedFromTranscript` when the note was generated from that
    /// transcript text; its fingerprint is recorded beside the note so a later
    /// edit to the transcript can be detected. Omit it for any other save (the
    /// recorded fingerprint, if any, is left as it was).
    func saveNote(
        _ text: String,
        for patient: Patient,
        session: SessionRecord,
        format: ProgressNoteFormat,
        generatedFromTranscript transcript: String? = nil
    ) throws {
        let dir = sessionDir(for: patient, session: session)
        try requireDraft(for: patient, session: session, format: format)
        try protector.write(text, to: dir.appendingPathComponent(Store.noteFileName(for: format)))
        try saveSummary(text, for: patient, session: session)
        if let transcript {
            let record = try NoteFreshness.encode(fingerprint: NoteFreshness.fingerprint(of: transcript))
            try protector.write(record, to: dir.appendingPathComponent(Store.noteMetaFileName(for: format)))
        }
        onAudit?(.phiAmended, session.id.uuidString, AuditDetail.note)
    }

    // MARK: - Recording consent

    static let consentFileName = "consent.json"

    private func consentURL(for patient: Patient, session: SessionRecord) -> URL {
        sessionDir(for: patient, session: session).appendingPathComponent(Store.consentFileName)
    }

    /// The session's consent record, nil when none was recorded. A record that
    /// exists but can't be read or decoded throws: it is never taken as no consent.
    func consentRecord(for patient: Patient, session: SessionRecord) throws -> ConsentRecord? {
        let data: Data?
        do { data = try protector.dataIfPresent(at: consentURL(for: patient, session: session)) } catch {
            throw StoreError.consentUnreadable
        }
        guard let data else { return nil }
        guard let record = try? JSONDecoder.aletheia.decode(ConsentRecord.self, from: data) else { throw StoreError.consentUnreadable }
        return record
    }

    /// Seals `record` into the session folder and logs the attestation with
    /// the session's ID, the patient's record ID and the method only. Refused
    /// once the session has a signed note, and over a record that can't be read.
    func saveConsentRecord(_ record: ConsentRecord, for patient: Patient, session: SessionRecord) throws {
        if hasSignedNote(for: patient, session: session) { throw StoreError.consentLocked }
        _ = try consentRecord(for: patient, session: session)
        try protector.write(try JSONEncoder.aletheia.encode(record), to: consentURL(for: patient, session: session))
        onAudit?(.recordingConsentAttested, session.id.uuidString,
                 AuditDetail.recordingConsent(patientID: patient.id, method: record.method))
    }

    // MARK: - Session digests

    static let digestFileName = "digest.json"

    private func digestURL(for patient: Patient, session: SessionRecord) -> URL {
        sessionDir(for: patient, session: session).appendingPathComponent(Store.digestFileName)
    }

    /// Section summaries written by a digest build that hasn't finished (see
    /// `SectionDigestCache`), so it can carry on after a pause or a failure.
    static let digestSectionsFileName = "digest-sections.json"

    private func digestSectionsURL(for patient: Patient, session: SessionRecord) -> URL {
        sessionDir(for: patient, session: session).appendingPathComponent(Store.digestSectionsFileName)
    }

    /// The cached section summaries of `session`, by `DigestSchedulePolicy.sectionKey`; empty when none or unreadable.
    func sectionDigestCache(for patient: Patient, session: SessionRecord) -> [String: String] {
        guard let data = (try? protector.dataIfPresent(at: digestSectionsURL(for: patient, session: session))) ?? nil,
              let entries = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return entries
    }

    func saveSectionDigestCache(_ entries: [String: String], for patient: Patient, session: SessionRecord) throws {
        try protector.write(try JSONEncoder().encode(entries), to: digestSectionsURL(for: patient, session: session))
    }

    func saveDigest(_ digest: SessionDigest, for patient: Patient, session: SessionRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try protector.write(try encoder.encode(digest), to: digestURL(for: patient, session: session))
    }

    /// The session's digest if one is stored and still matches the current
    /// transcript, `model` and prompts; nil when missing, unreadable or stale.
    func digest(for patient: Patient, session: SessionRecord, model: String) -> SessionDigest? {
        anyCurrentDigest(for: patient, session: session, model: model)
    }

    /// Reads the stored digest if its version, prompt version, and transcript
    /// fingerprint match the current transcript (and `model`, when specified),
    /// and it doesn't call the client by a first name that has since changed.
    func anyCurrentDigest(
        for patient: Patient,
        session: SessionRecord,
        transcript: String? = nil,
        model: String? = nil
    ) -> SessionDigest? {
        guard let data = (try? protector.dataIfPresent(at: digestURL(for: patient, session: session))) ?? nil,
              let actualTranscript = transcript ?? self.transcript(for: patient, session: session) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let digest = try? decoder.decode(SessionDigest.self, from: data),
              digest.version == SessionDigest.currentVersion,
              Prompts.digestIsCurrent(version: digest.promptVersion, transcript: actualTranscript),
              digest.transcriptFingerprint == NoteFreshness.fingerprint(of: actualTranscript),
              !digest.namesClientDifferently(from: patient.name) else { return nil }
        if let model, digest.model != model { return nil }
        return digest
    }

    /// A session's transcript and stored summary as they are on disk, by time and
    /// size: enough to tell whether either changed since, without reading them.
    struct SummaryStamp: Equatable {
        let transcript: String
        /// `SearchIndexStaleness.noTranscript` when there is no summary file.
        let digest: String

        var hasDigest: Bool { digest != SearchIndexStaleness.noTranscript }
    }

    /// nil when either file is there and can't be stamped.
    func summaryStamp(for patient: Patient, session: SessionRecord) -> SummaryStamp? {
        let transcript = sessionDir(for: patient, session: session).appendingPathComponent("transcript.txt")
        guard let read = Store.stamp(of: transcript),
              let digest = Store.stamp(of: digestURL(for: patient, session: session)) else { return nil }
        return SummaryStamp(transcript: read, digest: digest)
    }

    // MARK: - Notes finished after a lock

    /// Fingerprint of the session's saved note in `format`, nil when it has none.
    func noteTextFingerprint(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> String? {
        guard let text = note(for: patient, session: session, format: format),
              !NoteEditing.normalized(text).isEmpty else { return nil }
        return NoteFreshness.fingerprint(of: text)
    }

    /// Saves a note that finished after its folder locked (`LockedNoteKeeper`).
    /// Its session is found again by id, and the note is saved only if the one it
    /// was to replace is still as it was when the run began: a note edited,
    /// replaced or signed since is left alone. Throws when that can't be told.
    func saveFinishedNote(_ note: FinishedNote) throws -> FinishedNote.Outcome {
        let patient: Patient
        let session: SessionRecord
        switch lookUpSession(id: note.sessionID) {
        case let .found(foundPatient, foundSession):
            patient = foundPatient
            session = foundSession
        case .absent: return .sessionGone
        case .unsure: throw StoreError.sessionNotFound
        }
        let format = note.format
        if try signatureRecord(for: patient, session: session, format: format) != nil { return .noteChanged }
        if noteEditState(for: patient, session: session, format: format) == .unreadable { throw StoreError.noteUnreadable }
        guard noteTextFingerprint(for: patient, session: session, format: format) == note.replacing else { return .noteChanged }
        try saveGeneratedNote(note.text, for: patient, session: session, format: format, coverage: note.coverage)
        try protector.write(
            try NoteFreshness.encode(fingerprint: note.transcriptFingerprint),
            to: sessionDir(for: patient, session: session).appendingPathComponent(Store.noteMetaFileName(for: format)))
        return .saved(patient, session)
    }

    // MARK: - Editing generated notes

    private func noteSidecarURL(_ kind: NoteSidecar, patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> URL {
        sessionDir(for: patient, session: session)
            .appendingPathComponent(Store.noteSidecarFileName(for: format, kind))
    }

    /// The text the assistant last generated for `format`, nil if none was recorded.
    func generatedNoteBaseline(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> String? {
        let url = noteSidecarURL(.generated, patient: patient, session: session, format: format)
        return (try? protector.stringIfPresent(at: url)) ?? nil
    }

    /// The edited text a regenerate replaced for `format`, nil if there is none.
    func previousNote(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> String? {
        let url = noteSidecarURL(.previous, patient: patient, session: session, format: format)
        return (try? protector.stringIfPresent(at: url)) ?? nil
    }

    /// Whether the saved `format` note is untouched generated text, the user's
    /// edit, or absent. `.unreadable` when the note or its baseline exists but
    /// can't be read. Read-only (unlike `note(for:...)`).
    func noteEditState(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> NoteEditState {
        do {
            let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteFileName(for: format))
            let current = try protector.stringIfPresent(at: url)
            let baseline = try protector.stringIfPresent(
                at: noteSidecarURL(.generated, patient: patient, session: session, format: format))
            return NoteEditing.state(current: current, baseline: baseline)
        } catch {
            return .unreadable
        }
    }

    /// Saves a note the assistant just generated. If the note it replaces was
    /// edited by hand, that text is first kept as the previous version; should
    /// that fail, this throws *before* touching the note, so an edit is never
    /// lost to a regenerate. The new text also becomes the baseline that later
    /// edits are measured against.
    func saveGeneratedNote(
        _ text: String,
        for patient: Patient,
        session: SessionRecord,
        format: ProgressNoteFormat,
        generatedFromTranscript transcript: String? = nil,
        coverage: String? = nil
    ) throws {
        let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteFileName(for: format))
        try requireDraft(for: patient, session: session, format: format)
        let state = noteEditState(for: patient, session: session, format: format)
        if state == .unreadable { throw StoreError.noteUnreadable }
        if NoteEditing.shouldArchiveBeforeReplacing(state),
           let edited = try protector.stringIfPresent(at: url) {
            try keepAsPrevious(edited, for: patient, session: session, format: format)
        }
        try saveNote(text, for: patient, session: session, format: format, generatedFromTranscript: transcript)
        try protector.write(text, to: noteSidecarURL(.generated, patient: patient, session: session, format: format))
        // A note written from the whole transcript has no coverage line; drop any old one.
        let coverageURL = noteSidecarURL(.coverage, patient: patient, session: session, format: format)
        if let coverage, !coverage.isEmpty {
            try protector.write(coverage, to: coverageURL)
        } else if FileManager.default.fileExists(atPath: coverageURL.path) {
            // A stale "written from part of the transcript" line would mislabel the new note.
            try FileManager.default.removeItem(at: coverageURL)
        }
    }

    /// Keeps `text`, the note as saved now, as the previous version, with the
    /// coverage line and transcript marker that belong to it.
    private func keepAsPrevious(
        _ text: String, for patient: Patient, session: SessionRecord, format: ProgressNoteFormat
    ) throws {
        let dir = sessionDir(for: patient, session: session)
        let coverage = (try? protector.dataIfPresent(
            at: noteSidecarURL(.coverage, patient: patient, session: session, format: format))) ?? nil
        let meta = (try? protector.dataIfPresent(at: dir.appendingPathComponent(Store.noteMetaFileName(for: format)))) ?? nil
        try protector.write(text, to: noteSidecarURL(.previous, patient: patient, session: session, format: format))
        try putFile(coverage, at: dir.appendingPathComponent(Store.previousNoteCoverageFileName(for: format)))
        try putFile(meta, at: dir.appendingPathComponent(Store.previousNoteMetaFileName(for: format)))
    }

    /// Writes `data` to `url`, or removes the file when there is none.
    private func putFile(_ data: Data?, at url: URL) throws {
        if let data {
            try protector.write(data, to: url)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Throws `noteChanged` unless `text` is what is saved for `format`. The
    /// text a person signs or edits is the one on their screen, which can be
    /// older than the file.
    private func requireSaved(
        _ text: String, for patient: Patient, session: SessionRecord, format: ProgressNoteFormat
    ) throws {
        let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteFileName(for: format))
        let current: String?
        do { current = try protector.stringIfPresent(at: url) } catch { throw StoreError.noteUnreadable }
        if (current ?? "") != text { throw StoreError.noteChanged }
    }

    // MARK: - Signing

    private func signatureURL(patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> URL {
        sessionDir(for: patient, session: session).appendingPathComponent(Store.noteSignatureFileName(for: format))
    }

    /// The stored signature for `format`, nil when the note was never signed.
    /// A record that exists but can't be read or decoded throws, so nothing is
    /// ever saved over a note that might be signed.
    func signatureRecord(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) throws -> SignedNote? {
        let url = signatureURL(patient: patient, session: session, format: format)
        let data: Data?
        do { data = try protector.dataIfPresent(at: url) } catch { throw StoreError.noteUnreadable }
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(SignedNote.self, from: data) else { throw StoreError.noteUnreadable }
        return record
    }

    /// Draft, signed, or altered. Read-only. Older sessions have no record and
    /// read as drafts.
    func noteLifecycle(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) throws -> NoteLifecycle.Status {
        guard let record = try signatureRecord(for: patient, session: session, format: format) else { return .draft }
        let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteFileName(for: format))
        let current: String?
        do { current = try protector.stringIfPresent(at: url) } catch { throw StoreError.noteUnreadable }
        return NoteLifecycle.status(record: record, currentText: current)
    }

    private func requireDraft(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) throws {
        if try signatureRecord(for: patient, session: session, format: format) != nil { throw StoreError.noteSigned }
    }

    /// Whether any format's note in this session is signed.
    func hasSignedNote(for patient: Patient, session: SessionRecord) -> Bool {
        let dir = sessionDir(for: patient, session: session)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.contains(where: Store.isNoteSignatureFileName)
    }

    /// Signs the saved `format` note: stores the signature record (hash, signer,
    /// time) and records `.noteSigned` in the activity log, plus `.aiNoteVerified`
    /// when the note started as AI output. The note must be a readable draft with
    /// text; signing twice is refused. Pass `reviewed`, the text the clinician
    /// had on screen: `noteChanged` is thrown, and nothing signed, if the saved
    /// note is any other.
    @discardableResult
    func signNote(
        for patient: Patient, session: SessionRecord, format: ProgressNoteFormat,
        reviewed: String? = nil,
        signer: String = AuditLog.currentActor, at date: Date = Date()
    ) throws -> SignedNote {
        try requireDraft(for: patient, session: session, format: format)
        if let reviewed { try requireSaved(reviewed, for: patient, session: session, format: format) }
        let state = noteEditState(for: patient, session: session, format: format)
        if state == .unreadable { throw StoreError.noteUnreadable }
        guard let text = note(for: patient, session: session, format: format),
              !NoteEditing.normalized(text).isEmpty else { throw StoreError.noteUnreadable }
        let record = NoteLifecycle.sign(
            text: text, signer: signer, at: date, aiGenerated: NoteLifecycle.isAIGenerated(state))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try protector.write(try encoder.encode(record), to: signatureURL(patient: patient, session: session, format: format))
        onAudit?(.noteSigned, session.id.uuidString, AuditDetail.signedNote(format))
        if record.aiGenerated {
            onAudit?(.aiNoteVerified, session.id.uuidString, AuditDetail.signedNote(format))
        }
        return record
    }

    /// Makes a signed note a draft again, on the clinician's explicit request.
    /// The note text at that moment is kept as the previous version first, then
    /// the signature record is removed, and the activity log records it.
    func reopenSignedNote(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) throws {
        try requireNotFromNewerApp()
        guard try signatureRecord(for: patient, session: session, format: format) != nil else { return }
        let url = sessionDir(for: patient, session: session).appendingPathComponent(Store.noteFileName(for: format))
        let current: String?
        do { current = try protector.stringIfPresent(at: url) } catch { throw StoreError.noteUnreadable }
        if let current { try keepAsPrevious(current, for: patient, session: session, format: format) }
        try FileManager.default.removeItem(at: signatureURL(patient: patient, session: session, format: format))
        onAudit?(.phiAmended, session.id.uuidString, AuditDetail.reopenedSignedNote(format))
    }

    /// What the saved `format` note was written from, if it was not the whole transcript.
    func noteCoverage(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) -> String? {
        let url = noteSidecarURL(.coverage, patient: patient, session: session, format: format)
        return (try? protector.stringIfPresent(at: url)) ?? nil
    }

    /// Saves the user's hand-edited note. The generated baseline is left as it
    /// was, so the note now reads as edited. Pass `original`, the text the edit
    /// started from: `noteChanged` is thrown, and nothing saved, if the saved
    /// note is any other.
    func saveEditedNote(
        _ text: String, for patient: Patient, session: SessionRecord, format: ProgressNoteFormat, original: String? = nil
    ) throws {
        if let original {
            try requireDraft(for: patient, session: session, format: format)
            try requireSaved(original, for: patient, session: session, format: format)
        }
        try saveNote(text, for: patient, session: session, format: format)
    }

    /// Swaps the saved note with its previous version, so restoring is itself
    /// reversible, and with it the coverage line and transcript marker of each.
    /// Returns the restored text, or nil when there is no previous version. If
    /// it fails, both texts are still on disk.
    @discardableResult
    func restorePreviousNote(for patient: Patient, session: SessionRecord, format: ProgressNoteFormat) throws -> String? {
        try requireNotFromNewerApp()
        try requireDraft(for: patient, session: session, format: format)
        guard let previous = previousNote(for: patient, session: session, format: format),
              !NoteEditing.normalized(previous).isEmpty else { return nil }
        let dir = sessionDir(for: patient, session: session)
        let onDisk: String?
        do { onDisk = try protector.stringIfPresent(at: dir.appendingPathComponent(Store.noteFileName(for: format))) } catch {
            throw StoreError.noteUnreadable
        }
        guard let current = onDisk else {
            try saveNote(previous, for: patient, session: session, format: format)
            return previous
        }
        let previousURL = noteSidecarURL(.previous, patient: patient, session: session, format: format)
        let replacedURL = dir.appendingPathComponent(Store.replacedNoteFileName(for: format))
        if current == previous, FileManager.default.fileExists(atPath: replacedURL.path) {
            // The app quit half-way through the last restore: finish it first.
            try SecureFS.replace(previousURL, with: replacedURL)
            return try restorePreviousNote(for: patient, session: session, format: format)
        }
        // Everything is read before anything is written.
        let coverageURL = noteSidecarURL(.coverage, patient: patient, session: session, format: format)
        let previousCoverageURL = dir.appendingPathComponent(Store.previousNoteCoverageFileName(for: format))
        let metaURL = dir.appendingPathComponent(Store.noteMetaFileName(for: format))
        let previousMetaURL = dir.appendingPathComponent(Store.previousNoteMetaFileName(for: format))
        let coverage = (try? protector.dataIfPresent(at: coverageURL)) ?? nil
        let previousCoverage = (try? protector.dataIfPresent(at: previousCoverageURL)) ?? nil
        let meta = (try? protector.dataIfPresent(at: metaURL)) ?? nil
        let previousMeta = (try? protector.dataIfPresent(at: previousMetaURL)) ?? nil

        try protector.write(current, to: replacedURL)
        let saved = Result { try saveNote(previous, for: patient, session: session, format: format) }
        // The save can fail with the note already written; the replaced text
        // then still has to become the previous version.
        if note(for: patient, session: session, format: format) == previous {
            try SecureFS.replace(previousURL, with: replacedURL)
        } else {
            try? FileManager.default.removeItem(at: replacedURL)
        }
        try saved.get()

        try putFile(previousCoverage, at: coverageURL)
        try putFile(coverage, at: previousCoverageURL)
        // A version kept before its marker was recorded has none; the marker of
        // the note it replaces, written later, stays rather than none at all.
        if let previousMeta { try putFile(previousMeta, at: metaURL) }
        try putFile(meta, at: previousMetaURL)
        return previous
    }

    // MARK: - Chat

    /// A session's assistant conversation, read from the DB. Any leftover
    /// `chat.json` (from a build before this offload) is imported into the DB and
    /// removed the first time this runs.
    func loadSessionChat(for patient: Patient, session: SessionRecord) -> [ChatMessage] {
        migrateLegacySessionChat(for: patient, session: session)
        return commentStore?.sessionChat(sessionID: session.id) ?? []
    }

    /// Like `loadSessionChat`, but throws when the conversation can't be read, so
    /// empty means there is none.
    func readSessionChat(for patient: Patient, session: SessionRecord) throws -> [ChatMessage] {
        guard let commentStore else { throw DatabaseReadError.databaseUnavailable }
        migrateLegacySessionChat(for: patient, session: session)
        return try commentStore.readSessionChat(sessionID: session.id)
    }

    /// Throws `DatabaseWriteError` when the chat could not be written (database
    /// unavailable, or the write was rejected) instead of dropping it silently,
    /// and `StoreError.patientNotFound` when the patient was deleted meanwhile.
    /// `previous` is the conversation the caller last read or saved: a stored one
    /// that differs from it is kept, and the write is rejected.
    func saveSessionChat(
        _ messages: [ChatMessage], for patient: Patient, session: SessionRecord, replacing previous: [ChatMessage]? = nil
    ) throws {
        guard !wasDeleted(patient) else { throw StoreError.patientNotFound }
        guard let commentStore else { throw DatabaseWriteError.databaseUnavailable }
        guard commentStore.saveSessionChat(messages, sessionID: session.id, replacing: previous) else {
            throw DatabaseWriteError.writeFailed
        }
    }

    /// Empties a session's Ask conversation. Nothing happens (and nothing is
    /// logged) when it has none. Throws when it could not be read or removed.
    func clearSessionChat(for patient: Patient, session: SessionRecord) throws {
        guard try !readSessionChat(for: patient, session: session).isEmpty else { return }
        guard let commentStore else { throw DatabaseWriteError.databaseUnavailable }
        guard commentStore.saveSessionChat([], sessionID: session.id) else { throw DatabaseWriteError.writeFailed }
        onAudit?(.phiDeleted, session.id.uuidString, AuditDetail.sessionChat)
    }

    /// One-time move of a session's file-based chat into SQLite, then removes the
    /// file. Idempotent: once `chat.json` is gone there's nothing to import. The
    /// file is deleted only after its content is safely written to the DB, so an
    /// interrupted run re-imports rather than losing anything (the upsert is keyed
    /// by session key). Never replaces a conversation already in the database: the
    /// file goes only once that one holds all of its messages. An empty `chat.json`
    /// is just retired.
    private func migrateLegacySessionChat(for patient: Patient, session: SessionRecord) {
        guard let commentStore, !isFromNewerApp else { return }
        let legacyFile = sessionDir(for: patient, session: session).appendingPathComponent("chat.json")
        guard fileManager.fileExists(atPath: legacyFile.path) else { return }
        guard let legacy = loadChat(at: legacyFile) else { return }
        if legacy.isEmpty {
            try? fileManager.removeItem(at: legacyFile)
            return
        }
        guard let stored = try? commentStore.readSessionChat(sessionID: session.id) else { return }
        if stored.isEmpty {
            guard commentStore.saveSessionChat(legacy, sessionID: session.id, replacing: []) else { return }
        } else if !Set(legacy.map(\.id)).isSubset(of: stored.map(\.id)) {
            return
        }
        try? fileManager.removeItem(at: legacyFile)
    }

    func loadPatientChat(for patient: Patient) -> [ChatMessage] {
        loadChat(at: patientDir(for: patient).appendingPathComponent("patient_chat.json")) ?? []
    }

    func savePatientChat(_ messages: [ChatMessage], for patient: Patient) throws {
        try saveChat(messages, at: patientDir(for: patient).appendingPathComponent("patient_chat.json"))
    }

    /// The messages in a chat file; empty when there is no file. nil when the file
    /// exists but can't be read or decoded (it is reported, and left in place).
    private func loadChat(at url: URL) -> [ChatMessage]? {
        do {
            guard let data = try protector.dataIfPresent(at: url) else { return [] }
            return try JSONDecoder.aletheia.decode([ChatMessage].self, from: data)
        } catch FileProtector.ProtectorError.locked {
            return nil
        } catch {
            recordStoredDamage(folder: url.deletingLastPathComponent(), file: url.lastPathComponent,
                               reason: error is DecodingError ? .undecodable : .notReadable)
            return nil
        }
    }

    // MARK: - Chat threads (per-patient, multi-thread)

    /// Legacy location: a patient's chat threads used to live one-JSON-per-file
    /// here. Kept so the one-time migration can find and retire them.
    func chatThreadsDir(for patient: Patient) -> URL {
        patientDir(for: patient).appendingPathComponent("ChatThreads", isDirectory: true)
    }

    /// A patient's chat threads, most-recently-active first, read from the DB.
    /// Any threads still on disk (from a build before this offload) are imported
    /// into the DB and their files removed the first time this runs.
    func loadChatThreads(for patient: Patient) -> [ChatThread] {
        migrateLegacyChatThreads(for: patient)
        return commentStore?.chatThreads(patientID: patient.id) ?? []
    }

    /// Throws `DatabaseWriteError` when the thread could not be written, and
    /// `StoreError.patientNotFound` when the patient was deleted meanwhile.
    func saveChatThread(_ thread: ChatThread, for patient: Patient) throws {
        guard !wasDeleted(patient) else { throw StoreError.patientNotFound }
        guard let commentStore else { throw DatabaseWriteError.databaseUnavailable }
        guard commentStore.saveChatThread(thread, patientID: patient.id) else { throw DatabaseWriteError.writeFailed }
    }

    /// Throws `DatabaseWriteError` when the thread could not be deleted.
    func deleteChatThread(id: UUID, for patient: Patient) throws {
        guard let commentStore else { throw DatabaseWriteError.databaseUnavailable }
        guard commentStore.deleteChatThread(id: id, patientID: patient.id) else { throw DatabaseWriteError.writeFailed }
    }

    /// Empties a chat thread's conversation, keeping the thread in the list.
    /// Throws `DatabaseWriteError` when it could not be written.
    func clearChatThread(_ thread: ChatThread, for patient: Patient) throws {
        var cleared = thread
        cleared.messages = []
        cleared.updatedAt = Date()
        try saveChatThread(cleared, for: patient)
        onAudit?(.phiDeleted, thread.id.uuidString, AuditDetail.chatThread)
    }

    /// Deletes every one of the patient's chat threads. Deletes all it can,
    /// then throws the first failure.
    func deleteChatThreads(for patient: Patient) throws {
        var failure: Error?
        for thread in loadChatThreads(for: patient) {
            do { try deleteChatThread(id: thread.id, for: patient) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// One-time move of a patient's file-based chat into SQLite, then removes the
    /// files so the data folder de-clutters. Idempotent: once the files are gone
    /// there's nothing left to import. Each source file is deleted once its content
    /// is safely in the DB, so an interrupted run re-imports rather than losing
    /// anything. A thread the DB already has is never written over: it is this
    /// file's, with whatever was added since. A file that can't be read is
    /// reported and left in place.
    private func migrateLegacyChatThreads(for patient: Patient) {
        guard let commentStore, !isFromNewerApp else { return }
        let threadsDir = chatThreadsDir(for: patient)
        let legacyChatFile = patientDir(for: patient).appendingPathComponent("patient_chat.json")
        let hasThreadFiles = fileManager.fileExists(atPath: threadsDir.path)
        let hasLegacyChat = fileManager.fileExists(atPath: legacyChatFile.path)
        guard hasThreadFiles || hasLegacyChat else { return }

        if hasThreadFiles {
            // Multi-thread era: import each thread file verbatim.
            let entries = (try? fileManager.contentsOfDirectory(at: threadsDir, includingPropertiesForKeys: nil)) ?? []
            var allImported = true
            for url in entries where url.pathExtension == "json" {
                guard let thread = legacyThread(at: url),
                      let isStored = try? commentStore.hasChatThread(id: thread.id),
                      isStored || commentStore.saveChatThread(thread, patientID: patient.id),
                      (try? fileManager.removeItem(at: url)) != nil
                else { allImported = false; continue }
            }
            if allImported { try? fileManager.removeItem(at: threadsDir) }
        } else if hasLegacyChat {
            // Pre-thread era: the single conversation becomes one thread. Only
            // when there were no thread files, matching the original import rule.
            guard let legacy = loadChat(at: legacyChatFile) else { return }
            if !legacy.isEmpty {
                let thread = ChatThread(
                    title: "",
                    createdAt: legacy.first?.date ?? Date(),
                    updatedAt: legacy.last?.date ?? Date(),
                    messages: legacy
                )
                guard commentStore.saveChatThread(thread, patientID: patient.id) else { return }
            }
        }
        // Retire the legacy single-thread file once its content is in the DB (or
        // it was already superseded by thread files).
        if hasLegacyChat { try? fileManager.removeItem(at: legacyChatFile) }
    }

    /// The thread in a legacy file; nil when it can't be read or decoded (it is
    /// reported, and left in place).
    private func legacyThread(at url: URL) -> ChatThread? {
        do {
            guard let data = try protector.dataIfPresent(at: url) else { return nil }
            return try JSONDecoder.aletheia.decode(ChatThread.self, from: data)
        } catch FileProtector.ProtectorError.locked {
            return nil
        } catch {
            recordStoredDamage(folder: url.deletingLastPathComponent(), file: url.lastPathComponent,
                               reason: error is DecodingError ? .undecodable : .notReadable)
            return nil
        }
    }

    private func saveChat(_ messages: [ChatMessage], at url: URL) throws {
        let data = try JSONEncoder.aletheia.encode(messages)
        try protector.write(data, to: url)
    }

    // MARK: - Search

    /// Sessions for one patient whose transcript or summary matches the
    /// query, newest first. Transcript matches take precedence over summary
    /// matches for the same session (the transcript is the authoritative
    /// record, so that's the excerpt worth showing).
    func searchSessions(for patient: Patient, query: String) -> [SessionSearchResult] {
        guard !TextSearch.queryTerms(query).isEmpty else { return [] }
        let sessions = (try? listSessions(for: patient)) ?? []
        var results: [SessionSearchResult] = []
        for session in sessions {
            if let transcript = transcript(for: patient, session: session), TextSearch.matches(transcript, query: query) {
                results.append(SessionSearchResult(
                    id: session.id,
                    session: session,
                    matchedIn: .transcript,
                    snippet: TextSearch.snippet(from: transcript, query: query) ?? ""
                ))
            } else if let summary = summary(for: patient, session: session), TextSearch.matches(summary, query: query) {
                results.append(SessionSearchResult(
                    id: session.id,
                    session: session,
                    matchedIn: .summary,
                    snippet: TextSearch.snippet(from: summary, query: query) ?? ""
                ))
            }
        }
        return results
    }

    /// The earliest session whose transcript mentions the query — answers
    /// "when did they first bring this up?". Returns nil when nothing matches.
    func firstMention(of query: String, for patient: Patient) -> SessionRecord? {
        guard !TextSearch.queryTerms(query).isEmpty else { return nil }
        // listSessions is newest-first; walk oldest-first to find the first.
        let sessions = ((try? listSessions(for: patient)) ?? []).sorted { $0.date < $1.date }
        return sessions.first { session in
            guard let transcript = transcript(for: patient, session: session) else { return false }
            return TextSearch.matches(transcript, query: query)
        }
    }

    /// Every patient with a name match or at least one matching session,
    /// in the same alphabetical order as `listPatients`.
    func searchAllPatients(query: String) -> [PatientSearchResult] {
        guard !TextSearch.queryTerms(query).isEmpty else { return [] }
        let patients = (try? listPatients()) ?? []
        var results: [PatientSearchResult] = []
        for patient in patients {
            let nameMatched = TextSearch.matches(patient.name, query: query)
            let sessionResults = searchSessions(for: patient, query: query)
            if nameMatched || !sessionResults.isEmpty {
                results.append(PatientSearchResult(
                    id: patient.id,
                    patient: patient,
                    nameMatched: nameMatched,
                    sessionResults: sessionResults
                ))
            }
        }
        return results
    }

    /// Whether a lock holds the search index shut, so `globalSearch` finds
    /// nothing whatever the records hold.
    var isSearchLocked: Bool { searchIndex?.isBlocked == true }

    /// Global search: patients by name, sessions by date, and every note,
    /// comment and transcript, answered from the search index
    /// (`GlobalSearchEngine`). Reads original text only for what it shows, so it
    /// costs about the same for 10 sessions as for 1,000. Falls back to reading
    /// every file (`searchHits`) when there is no index or it can't be read, but
    /// never while a lock holds the index shut: then nothing is read or found.
    /// Off the main thread; stops early when `shouldContinue` turns false.
    func globalSearch(
        query text: String,
        limits: GlobalSearchLimits = GlobalSearchLimits(),
        calendar: Calendar = .current,
        shouldContinue: () -> Bool = { true }
    ) -> GlobalSearchResults {
        let query = GlobalSearchQuery(text)
        guard !query.isEmpty, !isSearchLocked else { return .empty }
        let catalog = searchCatalog()
        guard shouldContinue() else { return .empty }
        if let index = searchIndex {
            if let found = GlobalSearchEngine.search(
                query, catalog: catalog, index: index, reader: searchReader, limits: limits,
                calendar: calendar, shouldContinue: shouldContinue) {
                return found
            }
            guard !index.isBlocked else { return .empty }   // locked while it ran
        }
        let scanned = searchHits(query: text, shouldContinue: shouldContinue)
        return GlobalSearchEngine.scannedResults(query, catalog: catalog, scanned: scanned, limits: limits, calendar: calendar)
    }

    /// Every patient and their sessions, for global search to point results at.
    func searchCatalog() -> GlobalSearchCatalog {
        let patients = (try? listPatients()) ?? []
        return GlobalSearchCatalog(entries: patients.map { patient in
            GlobalSearchCatalog.Entry(patient: patient, sessions: (try? listSessions(for: patient)) ?? [])
        })
    }

    /// How global search reads the original text of the places it shows.
    var searchReader: GlobalSearchReader {
        GlobalSearchReader(
            transcript: { [weak self] patient, session in self?.transcript(for: patient, session: session) },
            notes: { [weak self] patient, session in
                guard let self else { return [] }
                return self.generatedNoteEntries(for: patient, session: session).map { entry -> GlobalSearchNote in
                    // A note from before per-format notes opens as the Summary.
                    var format: ProgressNoteFormat? = entry.format
                    if entry.isLegacy { format = .narrative }
                    return GlobalSearchNote(
                        format: format, label: format?.shortName ?? entry.raw, text: entry.text,
                        key: entry.isLegacy ? "summary" : entry.raw)
                }
            },
            sessionNotes: { [weak self] id in self?.commentStore?.note(sessionID: id) ?? "" },
            comments: { [weak self] id in self?.commentStore?.comments(sessionID: id) ?? [] }
        )
    }

    /// The file-by-file search behind global search when the index can't be
    /// read: every place `query` matches, across all patients. Patients come
    /// alphabetically (as `listPatients`), their sessions newest first. Per
    /// patient: a name match, then for each session its transcript, generated
    /// progress notes, session notes, and comments.
    ///
    /// Everything is read through the same accessors the rest of the app uses
    /// (`transcript`, `note(for:session:format:)`, the comment store), so content
    /// that can't be opened right now (locked, unreadable) simply doesn't match.
    ///
    /// Reads and decrypts every transcript and note, so it belongs off the main
    /// thread. It stops (returning what it has so far) as soon as
    /// `shouldContinue` is false, checked before each patient and session, so a
    /// superseded query doesn't keep scanning a long history.
    func searchHits(query: String, snippetRadius: Int = 40, shouldContinue: () -> Bool = { true }) -> [SearchHit] {
        guard !TextSearch.queryTerms(query).isEmpty else { return [] }
        let patients = (try? listPatients()) ?? []
        var hits: [SearchHit] = []

        func snippet(_ text: String) -> String {
            TextSearch.snippet(from: text, query: query, radius: snippetRadius) ?? ""
        }

        for patient in patients {
            guard shouldContinue() else { return hits }
            if TextSearch.matches(patient.name, query: query) {
                let sessionCount = ((try? listSessions(for: patient)) ?? []).count
                hits.append(SearchHit(
                    id: "patient-\(patient.id.uuidString)",
                    kind: .patient,
                    patient: patient,
                    session: nil,
                    noteLabel: nil,
                    commentSeconds: nil,
                    snippet: sessionCount == 1 ? "1 session" : "\(sessionCount) sessions"
                ))
            }

            for session in (try? listSessions(for: patient)) ?? [] {
                guard shouldContinue() else { return hits }
                func hit(
                    _ kind: SearchKind,
                    _ idSuffix: String,
                    text: String,
                    noteLabel: String? = nil,
                    noteFormat: ProgressNoteFormat? = nil,
                    commentID: String? = nil,
                    seconds: Double? = nil
                ) -> SearchHit {
                    SearchHit(
                        id: "\(kind.rawValue)-\(session.id.uuidString)\(idSuffix)",
                        kind: kind,
                        patient: patient,
                        session: session,
                        noteLabel: noteLabel,
                        noteFormat: noteFormat,
                        commentID: commentID,
                        commentSeconds: seconds,
                        snippet: snippet(text)
                    )
                }

                if let transcript = transcript(for: patient, session: session),
                   TextSearch.matches(transcript, query: query) {
                    hits.append(hit(.transcript, "", text: transcript))
                }

                // Generated notes, one per format. A session from before
                // per-format notes only has `summary.txt`, so that's searched
                // when no per-format note exists (otherwise it just mirrors
                // the latest one).
                var hasFormatNote = false
                for format in ProgressNoteFormat.allCases {
                    guard let text = note(for: patient, session: session, format: format) else { continue }
                    hasFormatNote = true
                    if TextSearch.matches(text, query: query) {
                        hits.append(hit(.note, "-\(format.rawValue)", text: text, noteLabel: format.shortName, noteFormat: format))
                    }
                }
                if !hasFormatNote, let text = summary(for: patient, session: session),
                   TextSearch.matches(text, query: query) {
                    hits.append(hit(.note, "-summary", text: text, noteLabel: ProgressNoteFormat.narrative.shortName, noteFormat: .narrative))
                }

                if let commentStore {
                    let notes = commentStore.note(sessionID: session.id)
                    if TextSearch.matches(notes, query: query) {
                        hits.append(hit(.sessionNotes, "", text: notes))
                    }
                    for comment in commentStore.comments(sessionID: session.id) {
                        // Prefer what the therapist wrote; fall back to the passage it's on.
                        let text: String
                        if TextSearch.matches(comment.body, query: query) {
                            text = comment.body
                        } else if TextSearch.matches(comment.quotedText, query: query) {
                            text = comment.quotedText
                        } else {
                            continue
                        }
                        hits.append(hit(.comment, "-\(comment.id)", text: text, noteLabel: comment.format?.shortName, noteFormat: comment.format, commentID: comment.id, seconds: comment.anchorSeconds))
                    }
                }
            }
        }
        return hits
    }

    // MARK: - Export

    /// The therapist's comments on a session's transcript (none when the database isn't open).
    func comments(for session: SessionRecord) -> [SessionComment] {
        commentStore?.comments(sessionID: session.id) ?? []
    }

    /// The therapist's private psychotherapy note for a session. Only the
    /// separate psychotherapy export and the note editor read it.
    func psychotherapyNote(for session: SessionRecord) -> String {
        commentStore?.note(sessionID: session.id) ?? ""
    }

    /// The two above for an export: they throw when the database isn't open, the
    /// read fails or a record can't be opened, instead of reading as none.
    func readComments(for session: SessionRecord) throws -> [SessionComment] {
        guard let commentStore else { throw DatabaseReadError.databaseUnavailable }
        return try commentStore.readComments(sessionID: session.id)
    }

    func readPsychotherapyNote(for session: SessionRecord) throws -> String {
        guard let commentStore else { throw DatabaseReadError.databaseUnavailable }
        return try commentStore.readNote(sessionID: session.id)
    }

    /// Throws when the transcript or the note exists but can't be read, so the file
    /// never says a session has none when it does.
    func exportSessionMarkdown(patient: Patient, session: SessionRecord) throws -> String {
        var summary = try readSummary(for: patient, session: session)
        if let text = summary, !NoteEditing.normalized(text).isEmpty {
            summary = NoteLifecycle.stamped(text, status: signedStatus(ofText: text, patient: patient, session: session))
        }
        return MarkdownExporter.session(
            date: session.date,
            patientName: patient.name,
            transcript: try readTranscript(for: patient, session: session),
            summary: summary,
            consent: consentExportLines(for: patient, session: session)
        )
    }

    /// The body of an export's "Recording consent" section. A record that
    /// can't be read says so, never "no consent".
    func consentExportLines(for patient: Patient, session: SessionRecord) -> [String] {
        do {
            let record = try consentRecord(for: patient, session: session)
            return RecordingConsent.exportLines(RecordingConsent.status(record: record, patient: patient))
        } catch {
            return [RecordingConsent.unreadableRecord]
        }
    }

    /// The signed status of the note in whichever format holds exactly `text`
    /// (the session summary mirrors the latest note); nil when none is signed.
    func signedStatus(ofText text: String, patient: Patient, session: SessionRecord) -> NoteLifecycle.Status? {
        for format in ProgressNoteFormat.allCases {
            guard note(for: patient, session: session, format: format) == text,
                  let status = try? noteLifecycle(for: patient, session: session, format: format),
                  case .signed = status else { continue }
            return status
        }
        return nil
    }

    // MARK: - Cross-session context (the RAG swap-point)

    /// Concatenates every transcript for a patient, newest first, with dated
    /// headers so the model can cite when something happened. This is the
    /// naive "stuff everything in the prompt" approach; if transcript volume
    /// ever outgrows the model's context window, this is the only function
    /// that needs to change (e.g. to embedding-based retrieval).
    func gatherPatientContext(for patient: Patient) throws -> String {
        let sessions = try listSessions(for: patient)
        var chunks: [String] = []
        let displayFormatter: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .long
            return f
        }()
        for session in sessions {
            guard let transcript = transcript(for: patient, session: session), !transcript.isEmpty else { continue }
            let header = "===== Session \(displayFormatter.string(from: session.date)) ====="
            chunks.append("\(header)\n\(transcript)")
        }
        return chunks.joined(separator: "\n\n")
    }

    /// Relevance-aware variant of `gatherPatientContext`: for a small history
    /// it returns everything (same as above); once the transcripts outgrow
    /// the prompt budget it hands back only the passages most relevant to
    /// `question`. This is the actual retrieval upgrade the naive method was
    /// designed to be swapped for.
    func gatherPatientContext(for patient: Patient, relevantTo question: String) -> String {
        let sessions = (try? listSessions(for: patient)) ?? []
        let documents = sessions.compactMap { session -> TranscriptDocument? in
            guard let transcript = transcript(for: patient, session: session), !transcript.isEmpty else { return nil }
            return TranscriptDocument(date: session.date, text: transcript)
        }
        return PatientContextRetriever.context(for: documents, question: question)
    }

    /// Cap, in characters, on the material added under one session's header besides
    /// its transcript excerpt: the therapist's notes and comments and the
    /// generated notes, combined. These bypass the retriever's ranking, so the
    /// cap keeps one long note from crowding out the transcripts.
    static let patientChatSessionExtrasLimit = 3_000

    /// Shown under a session's header when its transcript exists but couldn't be
    /// read, so the model doesn't take the gap for "never discussed".
    static let unreadableTranscriptMarker = "[transcript could not be read]"

    /// Like `gatherPatientContext(for:relevantTo:)`, but also assigns each
    /// session a short citation tag (`S1` newest first) embedded in its header,
    /// and returns the tag→session mapping. This is what lets the chat show
    /// which sessions an answer drew from (see `Citations`).
    ///
    /// When every transcript fits, each goes in whole under its header with
    /// that session's generated notes, the therapist's own notes and her
    /// transcript comments. When they don't, the history is read by zoom level
    /// (`PatientZoom`, `zoomedPatientContext`): notes and comments, session
    /// summaries, the parts search points at and their summaries, and the
    /// lines around the best hits; no transcript goes in whole. `sources`
    /// lists only the sessions that appear in the text.
    ///
    /// `characterBudget` is the most the whole text may run to (see
    /// `AssistantService.patientContextCharacters`): background, search block,
    /// notes and comments (newest sessions first, up to a third of what is
    /// left) and the rest all come out of it.
    ///
    /// The background and the question are the therapist's own text: over
    /// `TherapistInput.characterLimit` the context carries `inputError` (and
    /// nothing is gathered); a background over a quarter of `characterBudget`
    /// goes in as the parts that match the question, and the coverage says so.
    func gatherCitedPatientContext(
        for patient: Patient,
        relevantTo question: String,
        characterBudget: Int = ContextBudget.current.availableCharacters(reserving: 0),
        includeBackground: Bool = true
    ) -> PatientContext {
        // Prepend the patient's background (clinical history + meds) when enabled
        // so the assistant can draw on it whenever it's relevant, without it having
        // to be requested. Empty when nothing has been entered or when disabled.
        let rawBackground = includeBackground ? patient.aiBackgroundBlock : ""
        do {
            try TherapistInput.check([(question, .question), (rawBackground, .background)])
        } catch let error as TherapistInput.TooLong {
            return PatientContext(text: "", sources: [], inputError: error)
        } catch {}
        let fitted = TherapistInput.fit(rawBackground, room: characterBudget / 4, query: question)
        var context = gatherPatientContext(
            for: patient, relevantTo: question, characterBudget: characterBudget, background: fitted.text)
        if fitted.excerpted { context.coverage.excerptedFields = [.background] }
        return context
    }

    private func gatherPatientContext(
        for patient: Patient,
        relevantTo question: String,
        characterBudget: Int,
        background: String
    ) -> PatientContext {
        let room = max(0, characterBudget - background.count)
        var extrasRemaining = room / 3
        var extrasUsed = 0
        var notesCut = 0
        let sessions = ((try? listSessions(for: patient)) ?? []).sorted { $0.date > $1.date }
        // Same-day sessions share a date key (the retriever groups by date too),
        // so they share one tag and cite as one source.
        var labels: [Date: String] = [:]
        var dates: [Date] = []
        var firstFolder: [Date: String] = [:]
        var extras: [Date: [String]] = [:]
        var documents: [TranscriptDocument] = []
        var searchDocuments: [SessionSearch.Document] = []
        var datedDigests: [PatientDigestMerger.DatedDigest] = []
        var sessionDigests: [ZoomSessionMaterial] = []
        var notesDates = Set<Date>()
        var unreadableDates: [Date] = []
        var unfinishedSummaries: [String: Date] = [:]
        var index = 1
        for session in sessions {
            let parts = sessionMaterialParts(for: patient, session: session)
            let limit = min(Store.patientChatSessionExtrasLimit, extrasRemaining)
            // Generated notes are the model's writing: tagged as material once
            // capped, so a cut can't drop the closing tag.
            var material = (limit > 0 ? Store.capped(parts.map(\.text), limit: limit) : [])
                .enumerated().map { index, block in
                    index < parts.count && parts[index].kind == .note && block != Store.omittedNotesMarker
                        ? UntrustedText(.material, block).rendered : block
                }
            if parts.reduce(0, { $0 + $1.text.count }) > limit { notesCut += 1 }
            let materialSize = material.reduce(0) { $0 + $1.count }
            extrasRemaining -= materialSize
            let hasNotes = !material.isEmpty
            extrasUsed += materialSize + (hasNotes ? 80 : 0)   // 80: its session header
            var transcript: String?
            do {
                transcript = try readTranscript(for: patient, session: session)
            } catch {
                unreadableDates.append(session.date)
                material.insert(Store.unreadableTranscriptMarker, at: 0)
            }
            let transcriptText = transcript ?? ""
            // Tagged by what the session has, not by what this budget kept of it,
            // so the tags match `localToolScope(for:)`.
            guard !transcriptText.isEmpty || !material.isEmpty || !parts.isEmpty else { continue }

            if labels[session.date] == nil {
                labels[session.date] = "S\(index)"
                index += 1
                dates.append(session.date)
                firstFolder[session.date] = session.folderName
            }
            let tag = labels[session.date] ?? ""
            if !transcriptText.isEmpty {
                documents.append(TranscriptDocument(date: session.date, text: transcriptText))
                searchDocuments.append(.init(
                    date: session.date, tag: tag, kind: .transcript, text: transcriptText, session: session.id, patient: patient.id))
                let storedDigest = anyCurrentDigest(for: patient, session: session, transcript: transcriptText)
                if let storedDigest {
                    datedDigests.append(.init(
                        tag: tag,
                        date: session.date,
                        folderName: session.folderName,
                        digest: storedDigest.sessionDigest
                    ))
                    if storedDigest.incomplete == true { unfinishedSummaries[tag] = session.date }
                }
                sessionDigests.append(ZoomSessionMaterial(
                    id: session.id, tag: tag, date: session.date, transcript: transcriptText, digest: storedDigest))
            }
            for part in parts {
                searchDocuments.append(.init(
                    date: session.date, tag: tag, kind: part.kind, text: part.text, session: session.id, patient: patient.id))
            }
            if hasNotes { notesDates.insert(session.date) }
            extras[session.date, default: []].append(contentsOf: material)
        }

        // Search every transcript, note and comment; counts are exact, and the
        // prompt states them. Transcript text comes from the best hits.
        let search = SessionSearch.search(searchDocuments, question: question, characterBudget: room)
        // What the transcripts may use: the room left after the background, the
        // notes kept and the search block (about 120 characters a term, and as
        // many for the dates the question names).
        let searchBlockReserve = 400 + 120 * search.terms.count + (search.dateRange == nil ? 0 : 120)
        let remainingAfterExtras = max(0, room - extrasUsed - searchBlockReserve)
        let filteredDigests = datedDigests.filter { search.dateRange?.contains($0.date) ?? true }
        let selection = PatientContextRetriever.select(
            transcripts: documents, search: search,
            characterBudget: remainingAfterExtras, labels: labels,
            wantsWholeTranscripts: SessionSearch.readsAcrossSessions(question)
        )
        // Counted from what is in `text`: a session whose transcript is
        // unreadable is not counted as read.
        let transcriptDates = Set(documents.map { $0.date }.filter { search.dateRange?.contains($0) ?? true })
        let notesCoverage = (sessions: notesDates.count, cut: notesCut)
        let unreadable = unreadableDates.count
        guard selection.whole else {
            // Too long to send whole: read it by zoom level instead.
            return zoomedPatientContext(
                ZoomInput(
                    background: background, room: remainingAfterExtras, search: search, documents: documents,
                    labels: labels, dates: dates, firstFolder: firstFolder, extras: extras,
                    digests: filteredDigests, sessionDigests: sessionDigests, transcriptDates: transcriptDates,
                    notes: notesCoverage, unreadableDates: unreadableDates, unfinishedSummaries: unfinishedSummaries
                )
            )
        }

        // Everything fits: every transcript whole, with the notes and comments.
        let excerptsByDate = Dictionary(grouping: selection.excerpts, by: { $0.date })
        var blocks: [String] = []
        var sources: [CitationSource] = []
        for date in dates {
            var parts: [String] = []
            parts.append(contentsOf: (excerptsByDate[date] ?? []).map { UntrustedText(.transcript, $0.text).rendered })
            parts.append(contentsOf: extras[date] ?? [])
            // Nothing from this session made it into the context: don't cite it.
            guard !parts.isEmpty, let tag = labels[date], let folderName = firstFolder[date] else { continue }
            let header = PatientContextRetriever.header(date, labels: labels)
            blocks.append("\(header)\n\(parts.joined(separator: "\n\n"))")
            sources.append(CitationSource(tag: tag, date: date, folderName: folderName))
        }
        let sessionsText = blocks.joined(separator: "\n\n")
        let passageDates = transcriptDates.intersection(excerptsByDate.keys)
        // The same sessions by tag, so follow-up lookups of a session already
        // read are not counted again (`TranscriptCoverage.addLookups`).
        let passageTags = Set(passageDates.compactMap { labels[$0] })
        let searchBlock = Prompts.searchBlock(
            search, shown: selection.hitsShown, whole: true, unreadableSessions: unreadable
        )
        let text = [background, searchBlock, sessionsText]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        var coverage = TranscriptCoverage(
            transcriptSessions: selection.totalCount,
            sessionsWithPassages: selection.wholeCount,
            notesSessions: notesDates.count,
            unreadableSessions: unreadable,
            mentions: search.totalMentions - search.similarMentions,
            similarMentions: search.similarMentions,
            searched: !search.terms.isEmpty && !search.unavailable,
            wholeTranscripts: true,
            fullTexts: true,
            notesCutSessions: notesCut,
            passageTags: passageTags
        )
        coverage.unreadableDates = unreadableDates
        coverage.noteSearch(search)
        return PatientContext(
            text: text, sources: sources, unreadableSessions: unreadable, coverage: coverage, sessionTags: labels)
    }

    /// What `zoomedPatientContext` works from, gathered by `gatherCitedPatientContext`.
    private struct ZoomInput {
        let background: String
        /// Characters left for session material after the background, the notes and the search block.
        let room: Int
        let search: SessionSearch.Result
        let documents: [TranscriptDocument]
        let labels: [Date: String]
        /// Session dates with material, newest first.
        let dates: [Date]
        let firstFolder: [Date: String]
        /// Each date's notes and comments, already capped.
        let extras: [Date: [String]]
        /// Current digests of sessions in the question's date range.
        let digests: [PatientDigestMerger.DatedDigest]
        /// Every session with a readable transcript: its tag, date, transcript and current digest.
        let sessionDigests: [ZoomSessionMaterial]
        /// Dates in range with a readable transcript.
        let transcriptDates: Set<Date>
        let notes: (sessions: Int, cut: Int)
        let unreadableDates: [Date]
        /// Sessions, by tag, whose digest is marked incomplete.
        let unfinishedSummaries: [String: Date]
    }

    struct ZoomSessionMaterial {
        let id: UUID
        let tag: String
        let date: Date
        let transcript: String
        let digest: SessionDigest?
    }

    /// The patient's history read by zoom level (`PatientZoom`) when it is too
    /// long to send whole: notes and comments (already in `extras`), session
    /// summaries up to their share, the parts search points at with their
    /// summaries, and the transcript lines around the best hits; or, when
    /// search has no lines to quote, the openings of sessions with no summary
    /// yet in what the summaries' share has left. No transcript goes in whole;
    /// a part is read in full only when the model asks for it.
    private func zoomedPatientContext(_ input: ZoomInput) -> PatientContext {
        let search = input.search
        let shares = PatientZoom.Shares(room: input.room)

        // 1,000 ft: summaries, newest first, older ones merged by month.
        // Each summary kept under its own session header needs room for that header.
        let individualLimit = PatientZoom.individualSummaryLimit(summaryRoom: shares.summaries)
        let digestPlan = PatientDigestMerger.plan(
            digests: input.digests,
            recentIndividualLimit: individualLimit,
            characterBudget: max(0, shares.summaries - individualLimit * PatientZoom.headerAllowance)
        )
        var summariesUsed = digestPlan.individualByDate.count * PatientZoom.headerAllowance
        for block in digestPlan.individualByDate.values { summariesUsed += block.count + 2 }
        for month in digestPlan.monthBlocks { summariesUsed += month.text.count + 2 }

        // 500 ft: the parts of sessions the hits fall in, and the summaries that name the question's words.
        var hitSessions = Set<UUID>()
        for hit in search.hits where hit.kind == .transcript {
            if let id = hit.sessionID { hitSessions.insert(id) }
        }
        var inputs: [PatientZoom.SessionInput] = []
        for material in input.sessionDigests where input.transcriptDates.contains(material.date) {
            let hit = hitSessions.contains(material.id)
            guard material.digest != nil || hit else { continue }
            let parts = material.digest == nil ? TranscriptSections.split(material.transcript) : []
            let lineCount = hit ? LineTable(material.transcript).count : 0
            inputs.append(PatientZoom.SessionInput(
                tag: material.tag, date: material.date, sessionID: material.id,
                digest: material.digest, parts: parts, lineCount: lineCount
            ))
        }
        let ranked = PatientZoom.areas(sessions: inputs, hits: search.hits, stems: PatientZoom.stems(of: search.terms))
        let areasBlock = PatientZoom.areasBlock(ranked, budget: shares.areas)
        let listed = areasBlock?.shown ?? []
        let areasUsed = areasBlock.map { $0.text.count + 2 } ?? 0

        // 100 ft: the summaries of those parts, then the lines around the best hits.
        let sectionAreas = PatientZoom.sectionSummaries(listed, budget: shares.sections)
        var sectionsUsed = 0
        var sectionsByDate: [Date: [String]] = [:]
        for area in sectionAreas {
            let block = PatientZoom.sectionSummaryBlock(area)
            sectionsUsed += block.count + 2 + PatientZoom.headerAllowance
            sectionsByDate[area.date, default: []].append(block)
        }
        let passageRoom = max(0, input.room - summariesUsed - areasUsed - sectionsUsed)
        let hasTranscriptHits = search.hits.contains { $0.kind == .transcript }
        var excerpts: [PatientContextRetriever.Excerpt] = []
        var hitsShown = 0
        if !search.terms.isEmpty, hasTranscriptHits, passageRoom > 200 {
            // The transcripts don't fit `room`, or the question is about one
            // thing: `select` keeps the best hits' lines, never whole transcripts.
            let passages = PatientContextRetriever.select(
                transcripts: input.documents, search: search, characterBudget: passageRoom, labels: input.labels,
                wantsWholeTranscripts: false
            )
            if !passages.fullTexts {
                excerpts = passages.excerpts
                hitsShown = passages.hitsShown
            }
        }
        let excerptsByDate = Dictionary(grouping: excerpts, by: { $0.date })

        // 1,000 ft, continued: with no transcript lines to quote (no words to
        // search for, or none in a transcript), the room the summaries' share
        // keeps for summaries not built yet would go unused. It goes to the
        // openings of those sessions' transcripts instead, newest first.
        var openings: [PatientZoom.Opening] = []
        if excerpts.isEmpty {
            let unsummarized = input.sessionDigests
                .filter { $0.digest == nil && input.transcriptDates.contains($0.date) }
                .map { PatientZoom.OpeningInput(tag: $0.tag, date: $0.date, transcript: $0.transcript) }
            openings = PatientZoom.openings(unsummarized, budget: max(0, shares.summaries - summariesUsed))
        }
        let openingsByDate = Dictionary(grouping: openings, by: { $0.date })
        let openingDates = Set(openings.map(\.date))

        var blocks: [String] = []
        var sources: [CitationSource] = []
        var seenTags = Set<String>()
        for date in input.dates {
            var parts: [String] = []
            if let digestBlock = digestPlan.individualByDate[date] { parts.append(digestBlock) }
            parts.append(contentsOf: (openingsByDate[date] ?? []).map(\.block))
            parts.append(contentsOf: sectionsByDate[date] ?? [])
            parts.append(contentsOf: (excerptsByDate[date] ?? []).map { UntrustedText(.transcript, $0.text).rendered })
            parts.append(contentsOf: input.extras[date] ?? [])
            guard !parts.isEmpty, let tag = input.labels[date], let folderName = input.firstFolder[date] else { continue }
            blocks.append("\(PatientContextRetriever.header(date, labels: input.labels))\n\(parts.joined(separator: "\n\n"))")
            if seenTags.insert(tag).inserted {
                sources.append(CitationSource(tag: tag, date: date, folderName: folderName))
            }
        }
        for month in digestPlan.monthBlocks {
            blocks.append(month.text)
            for source in month.sources where seenTags.insert(source.tag).inserted {
                sources.append(source)
            }
        }
        // A listed part says what search found in that session, so it can be cited.
        for area in listed where !seenTags.contains(area.tag) {
            guard let folderName = input.firstFolder[area.date] else { continue }
            seenTags.insert(area.tag)
            sources.append(CitationSource(tag: area.tag, date: area.date, folderName: folderName))
        }
        sources.sort { $0.date > $1.date }

        let passageDates = input.transcriptDates.intersection(excerptsByDate.keys)
        let passageTags = Set(passageDates.compactMap { input.labels[$0] })
        var digestTags = Set(digestPlan.individualByDate.keys.compactMap { input.labels[$0] })
        for month in digestPlan.monthBlocks { digestTags.formUnion(month.tags) }
        let digestDates = Set(input.digests.map(\.date))
        var searchOnly: [Date] = []
        var noSummary = 0
        for date in input.transcriptDates {
            guard let tag = input.labels[date], !digestTags.contains(tag), !openingDates.contains(date) else { continue }
            searchOnly.append(date)
            if !digestDates.contains(date) { noSummary += 1 }
        }

        let searchBlock = Prompts.searchBlock(
            search, shown: hitsShown, whole: false, layered: true, openings: openingDates.count,
            unreadableSessions: input.unreadableDates.count
        )
        let text = [input.background, searchBlock, areasBlock?.text ?? "", blocks.joined(separator: "\n\n")]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        var coverage = TranscriptCoverage(
            transcriptSessions: input.transcriptDates.count,
            sessionsWithPassages: passageDates.count,
            notesSessions: input.notes.sessions,
            unreadableSessions: input.unreadableDates.count,
            mentions: search.totalMentions - search.similarMentions,
            similarMentions: search.similarMentions,
            searched: !search.terms.isEmpty && !search.unavailable,
            notesCutSessions: input.notes.cut,
            digestSessions: digestPlan.digestSessionCount,
            monthMergedSessions: digestPlan.monthMergedSessionCount,
            passageTags: passageTags,
            digestTags: digestTags
        )
        coverage.layered = true
        coverage.cutDigestSessions = digestPlan.cutSessionCount
        coverage.areas = listed.count
        coverage.summarySections = sectionAreas.count
        coverage.summarySectionTags = Set(sectionAreas.map(\.tag))
        coverage.searchOnlySessions = searchOnly.count
        coverage.searchOnlyDates = searchOnly
        coverage.noSummarySessions = noSummary
        coverage.openingSessions = openingDates.count
        coverage.openingDates = Array(openingDates)
        coverage.unreadableDates = input.unreadableDates
        coverage.unfinishedSummaries = input.unfinishedSummaries
        coverage.noteSearch(search)
        return PatientContext(
            text: text, sources: sources, unreadableSessions: input.unreadableDates.count, coverage: coverage,
            sessionTags: input.labels)
    }

    /// Builds a read-only `LocalToolScope` over all readable sessions of `patient`,
    /// tagged `S1`, `S2`, … in newest-first order matching `gatherCitedPatientContext`.
    /// `tags` are the ones an answer's context already uses (`PatientContext.sessionTags`):
    /// they stay with their sessions, and a session that has come up since takes the
    /// next free number, so a tag never means two sessions within one answer.
    func localToolScope(for patient: Patient, keeping tags: [Date: String] = [:]) -> LocalToolScope {
        let sessions = ((try? listSessions(for: patient)) ?? []).sorted { $0.date > $1.date }
        var labels = tags
        var index = (tags.values.compactMap { Int($0.dropFirst()) }.max() ?? 0) + 1
        var toolSessions: [LocalToolSession] = []
        for session in sessions {
            // An unreadable transcript still takes its tag, as it does in the context.
            var unreadable = false
            var transcriptText = ""
            do {
                transcriptText = try readTranscript(for: patient, session: session) ?? ""
            } catch {
                unreadable = true
            }
            let notes = AIContextPolicy.notes(commentStore?.note(sessionID: session.id) ?? "", for: .patientChat)
            let comments = AssistantService.formatComments(commentStore?.comments(sessionID: session.id) ?? [])
            let generated = generatedNotes(for: patient, session: session)
                .map { "Generated progress note (\($0.0)):\n\($0.1)" }
            let combinedNotes = ([notes] + generated)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            guard !transcriptText.isEmpty || unreadable || !combinedNotes.isEmpty || !comments.isEmpty else { continue }
            if labels[session.date] == nil {
                labels[session.date] = "S\(index)"
                index += 1
            }
            let tag = labels[session.date] ?? "S\(index)"
            let digest = !transcriptText.isEmpty
                ? anyCurrentDigest(for: patient, session: session, transcript: transcriptText)
                : nil
            toolSessions.append(LocalToolSession(
                id: session.id,
                tag: tag,
                date: session.date,
                folderName: session.folderName,
                transcript: transcriptText,
                digest: digest,
                notes: combinedNotes,
                comments: comments
            ))
        }
        return LocalToolScope(sessions: toolSessions)
    }

    /// The blocks the patient-wide chat adds under a session's header besides the
    /// transcript (the caller caps them to `patientChatSessionExtrasLimit` in
    /// total). Order is the therapist's own words first (her notes, then her
    /// comments, as the single-session chat renders them), then generated
    /// notes, so a long generated note is what gets cut. Unreadable notes are
    /// skipped. Each block's kind says what it is, for search.
    private func sessionMaterialParts(
        for patient: Patient, session: SessionRecord, forAI: Bool = true
    ) -> [(kind: SessionSearch.Kind, text: String)] {
        var blocks: [(kind: SessionSearch.Kind, text: String)] = []

        let storedNote = commentStore?.note(sessionID: session.id) ?? ""
        let notes = forAI ? AIContextPolicy.notes(storedNote, for: .patientChat) : storedNote
        let comments = AssistantService.formatComments(commentStore?.comments(sessionID: session.id) ?? [])
        let therapistSections: [(SessionSearch.Kind, String)] = [
            (.sessionNotes, Prompts.therapistMaterial(notes: notes, comments: [])),
            (.comment, Prompts.therapistMaterial(notes: "", comments: comments)),
        ]
        for (kind, section) in therapistSections {
            let trimmed = section.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { blocks.append((kind, trimmed)) }
        }

        for (label, text) in generatedNotes(for: patient, session: session) {
            blocks.append((.note, "Generated progress note (\(label)):\n\(text)"))
        }
        return blocks
    }

    /// A session's generated notes, one per format that has been generated, as
    /// (format label, text). Falls back to the legacy `summary.txt` when no
    /// per-format file exists. Reads files directly rather than through
    /// `note(for:session:format:)`, which adopts a legacy summary by writing.
    private func generatedNotes(for patient: Patient, session: SessionRecord) -> [(String, String)] {
        generatedNoteEntries(for: patient, session: session).map { entry -> (String, String) in
            let label = entry.isLegacy ? "earlier format" : (entry.format?.shortName ?? entry.raw)
            return (label, entry.text)
        }
    }

    /// One generated note file: `raw` is the format part of its name
    /// ("note.soap.txt" -> "soap"); `isLegacy` marks the `summary.txt` of a
    /// session from before per-format notes.
    struct GeneratedNoteEntry {
        let raw: String
        let format: ProgressNoteFormat?
        let text: String
        let isLegacy: Bool
    }

    /// The non-empty generated notes, by file name, trimmed; the legacy summary
    /// when there is no per-format note file at all.
    func generatedNoteEntries(for patient: Patient, session: SessionRecord) -> [GeneratedNoteEntry] {
        let dir = sessionDir(for: patient, session: session)
        let names = ((try? fileManager.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { Store.isNoteFileName($0) }
            .sorted()
        var result: [GeneratedNoteEntry] = []
        for name in names {
            let url = dir.appendingPathComponent(name)
            let text = ((try? protector.stringIfPresent(at: url)) ?? nil) ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let raw = String(name.dropFirst("note.".count).dropLast(".txt".count))
            result.append(GeneratedNoteEntry(raw: raw, format: ProgressNoteFormat(rawValue: raw), text: trimmed, isLegacy: false))
        }
        if names.isEmpty, let legacy = summary(for: patient, session: session) {
            let trimmed = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append(GeneratedNoteEntry(raw: "summary", format: nil, text: trimmed, isLegacy: true))
            }
        }
        return result
    }

    /// Keeps as many of `blocks` as fit in `limit` characters, cutting the block
    /// that crosses the limit with a marker and noting if later ones were left out.
    static let omittedNotesMarker = "[further notes omitted]"

    static func capped(_ blocks: [String], limit: Int) -> [String] {
        var remaining = limit
        var kept: [String] = []
        for block in blocks {
            if remaining <= 0 {
                kept.append(omittedNotesMarker)
                break
            }
            if block.count > remaining {
                kept.append(String(block.prefix(remaining)) + "… [truncated]")
            } else {
                kept.append(block)
            }
            remaining -= block.count
        }
        return kept
    }
}

/// Plain `.iso8601` only has whole-second resolution, which would silently
/// truncate timestamps on every save/reload round trip (harmless for
/// display today, but a needless precision loss). Fractional seconds keep
/// it lossless.
private let aletheiaDateFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

extension JSONEncoder {
    static let aletheia: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(aletheiaDateFormatter.string(from: date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let aletheia: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = aletheiaDateFormatter.date(from: string) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(string)")
            }
            return date
        }
        return decoder
    }()
}
