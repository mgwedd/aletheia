import Foundation

/// One margin comment the therapist anchored to a piece of a transcript
/// (Google-Docs style). `quotedText` is the passage it's attached to; `body` is
/// what the therapist wrote.
struct SessionComment: Identifiable, Equatable {
    let id: String
    var quotedText: String
    var body: String
    let createdAt: Date
    var updatedAt: Date
    /// Seconds into the session that this comment's passage falls at, derived
    /// from the transcript's time codes when the comment is created. nil when the
    /// passage couldn't be located (e.g. no quote, or a hand-typed passage).
    var anchorSeconds: Double?
    /// UTF-16 offset (`NSRange.location`) of the start of `quotedText` in the
    /// transcript when the comment was created. Quoted text alone can't tell
    /// apart two selections of a word that repeats (every line starts with the
    /// speaker label), so this pins the comment to the occurrence the therapist
    /// actually selected. nil on comments written before this field existed.
    var quoteStart: Int?
    /// Google-Docs-style resolution: a resolved comment drops its transcript
    /// highlight and collapses into the rail's "Resolved" section, but is kept
    /// (never silently deleted) so the therapist can reopen it. Defaults to
    /// false, and older payloads written before this field simply decode as
    /// unresolved.
    var resolved: Bool
    /// The progress note format this comment is anchored to (e.g. .soap, .summary),
    /// or nil if anchored to the session transcript.
    var format: ProgressNoteFormat?

    init(
        id: String,
        quotedText: String,
        body: String,
        createdAt: Date,
        updatedAt: Date,
        anchorSeconds: Double? = nil,
        quoteStart: Int? = nil,
        resolved: Bool = false,
        format: ProgressNoteFormat? = nil
    ) {
        self.id = id
        self.quotedText = quotedText
        self.body = body
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.anchorSeconds = anchorSeconds
        self.quoteStart = quoteStart
        self.resolved = resolved
        self.format = format
    }
}

/// Local database for the therapist's own annotations — inline transcript
/// comments, freeform per-session notes, per-session assistant chat, and
/// per-patient chat threads. These are PHI, and the user asked for a real
/// local database, so this is SQLite living *inside the chosen data folder*
/// (`<dataRoot>/Aletheia.sqlite`) — it backs up with everything else and
/// never leaves the Mac.
///
/// As of Arch v2 (2) (#65/#74/#76) this class is a thin domain-named adapter,
/// not the storage itself: the actual reading and writing happens in
/// `AnnotationRepository` and `ChatRepository`, both built on the generic
/// `PersistenceCore` (`SQLitePersistenceCore` here). The bespoke `comments` /
/// `notes` / `chat_threads` / `session_chats` tables this class used to own
/// directly are gone — everything now lives in the core's one `records`
/// table — which is a clean cut rather than a migration, since there are no
/// existing installs to carry forward.
///
/// This type is kept, under its original name and with its original method
/// signatures, purely so its existing callers — `Store` (which shares one
/// instance with it for chat data) and views that reach
/// `AppModel.commentStore` directly for comments/notes — need no changes for
/// this slice. See the PR description for that coordination trade-off.
///
/// Session-scoped rows (comments, notes, session chat) are keyed by the
/// session's `UUID` — assigned once at creation and persisted in the session's
/// `session.json` — and patient-scoped rows (chat threads) by the patient's
/// `UUID`. Identity is never derived from a folder name or slug, so annotations
/// follow a session or patient even if the on-disk folder is renamed or moved.
final class CommentStore {
    private let root: URL
    private let core: SQLitePersistenceCore
    private let annotations: AnnotationRepository
    private let chats: ChatRepository
    /// Kept only for `reencrypt(to:)`, which needs to know the protector the
    /// store's current payloads are sealed under before re-sealing them.
    private let protector: FileProtector

    /// Called with the session after one of its comments or its notes was
    /// saved, edited, resolved or deleted (`Store` uses it to keep the search
    /// index in step). Runs on the saving thread; must not block.
    var onSessionAnnotationsChanged: ((UUID) -> Void)?

    /// Receives an activity-log entry (action, record id, note) for each comment
    /// or note changed, or comment or chat thread deleted. Never carries text.
    var onAudit: ((AuditAction, String?, AuditDetail?) -> Void)?

    /// Called when a stored note or session chat exists but can't be decoded
    /// (it reads as empty meanwhile; the record itself is left in place).
    var onRecordDecodeFailure: (() -> Void)? {
        didSet {
            annotations.onDecodeFailure = onRecordDecodeFailure
            chats.onDecodeFailure = onRecordDecodeFailure
        }
    }

    /// Every record kind this store's data lives under, for operations that
    /// must walk everything regardless of which repository owns it.
    private static let allKinds = ["comment", AnnotationRepository.noteKind, AnnotationRepository.legacyNoteKind, "sessionChat", "chatThread"]

    /// The database file for a given data folder — the single SQLite store all
    /// annotations, notes, and chat threads live in.
    static func databaseURL(root: URL) -> URL {
        root.appendingPathComponent("Aletheia.sqlite")
    }

    /// Non-throwing convenience kept for existing callers and tests: `nil` on any
    /// failure. `AppModel` uses `init(opening:)` so it can say *why*.
    convenience init?(root: URL, protector: FileProtector = .passthrough) {
        do {
            try self.init(opening: root, protector: protector)
        } catch {
            return nil
        }
    }

    /// Opens the database in `root`, or throws a `DatabaseOpenFailure` (newer
    /// schema, refused/failed migration, corrupt or locked file, …). In a folder a
    /// newer version wrote it is only read: every save returns false.
    init(opening root: URL, protector: FileProtector = .passthrough) throws {
        let readOnly = DataSchema.isFromNewerApp(root: root)
        let core = try SQLitePersistenceCore(opening: Self.databaseURL(root: root), readOnly: readOnly)
        self.root = root
        self.core = core
        self.protector = protector
        self.annotations = AnnotationRepository(core: core, protector: protector)
        self.chats = ChatRepository(core: core, protector: protector)
        if !readOnly { annotations.migrateLegacyNotes() }
    }

    /// Runs one change to the database, or answers `refused` without making it
    /// while the folder is being encrypted or decrypted: the conversion rewrites
    /// every record, and would leave out a change it didn't see.
    private func writing<T>(otherwise refused: T, _ change: () -> T) -> T {
        (try? protector.writing(change)) ?? refused
    }

    // MARK: - Comments

    func comments(sessionID: UUID) -> [SessionComment] {
        annotations.comments(sessionID: sessionID)
    }

    /// The session's comments, or an error when any of them can't be read.
    func readComments(sessionID: UUID) throws -> [SessionComment] {
        try annotations.readComments(sessionID: sessionID)
    }

    /// Comments for one specific note format, or transcript comments when `format == nil`.
    func comments(sessionID: UUID, format: ProgressNoteFormat?) -> [SessionComment] {
        annotations.comments(sessionID: sessionID).filter { $0.format == format }
    }

    @discardableResult
    func addComment(
        sessionID: UUID,
        quotedText: String,
        body: String,
        anchorSeconds: Double? = nil,
        quoteStart: Int? = nil,
        format: ProgressNoteFormat? = nil,
        now: Date = Date()
    ) -> SessionComment? {
        let added = writing(otherwise: nil) {
            annotations.addComment(
                sessionID: sessionID,
                quotedText: quotedText,
                body: body,
                anchorSeconds: anchorSeconds,
                quoteStart: quoteStart,
                format: format,
                now: now
            )
        }
        if added != nil {
            onSessionAnnotationsChanged?(sessionID)
            onAudit?(.phiAmended, sessionID.uuidString, AuditDetail.comment)
        }
        return added
    }

    @discardableResult
    func updateComment(id: String, body: String, now: Date = Date()) -> Bool {
        let updated = writing(otherwise: false) { annotations.updateComment(id: id, body: body, now: now) }
        if updated {
            commentChanged(id)
            onAudit?(.phiAmended, annotations.sessionID(ofComment: id)?.uuidString, AuditDetail.comment)
        }
        return updated
    }

    @discardableResult
    func setCommentResolved(id: String, resolved: Bool, now: Date = Date()) -> Bool {
        let updated = writing(otherwise: false) { annotations.setCommentResolved(id: id, resolved: resolved, now: now) }
        if updated { commentChanged(id) }
        return updated
    }

    @discardableResult
    func deleteComment(id: String) -> Bool {
        // Looked up first: once the row is gone, so is the session it was on.
        let session = onSessionAnnotationsChanged == nil && onAudit == nil ? nil : annotations.sessionID(ofComment: id)
        let deleted = writing(otherwise: false) { annotations.deleteComment(id: id) }
        if deleted, let session { onSessionAnnotationsChanged?(session) }
        if deleted { onAudit?(.phiDeleted, session?.uuidString, AuditDetail.comment) }
        return deleted
    }

    private func commentChanged(_ id: String) {
        guard let onSessionAnnotationsChanged, let session = annotations.sessionID(ofComment: id) else { return }
        onSessionAnnotationsChanged(session)
    }

    // MARK: - Psychotherapy note
    // The therapist's private per-session note. The names stay `note` /
    // `saveNote`; the text is kept apart from the record (`AIContextPolicy`).

    func note(sessionID: UUID) -> String {
        annotations.note(sessionID: sessionID)
    }

    /// The note, empty only when there is none; throws when it can't be read.
    func readNote(sessionID: UUID) throws -> String {
        try annotations.readNote(sessionID: sessionID)
    }

    /// `previous`: the text the caller last read or saved. A stored note that
    /// differs from it is kept, and this returns false.
    @discardableResult
    func saveNote(sessionID: UUID, text: String, replacing previous: String? = nil, now: Date = Date()) -> Bool {
        let saved = writing(otherwise: false) {
            annotations.saveNote(sessionID: sessionID, text: text, replacing: previous, now: now)
        }
        if saved {
            onSessionAnnotationsChanged?(sessionID)
            if noteAuditDue(for: sessionID, now: now) {
                onAudit?(.phiAmended, sessionID.uuidString, AuditDetail.therapistNote)
            }
        }
        return saved
    }

    /// The therapist's own note saves on every edit while they type, so one
    /// entry covers all the saves of a session within this many seconds.
    static let noteAuditWindow: TimeInterval = 60
    private var lastNoteAudit: [UUID: Date] = [:]
    private let noteAuditLock = NSLock()

    private func noteAuditDue(for sessionID: UUID, now: Date) -> Bool {
        noteAuditLock.lock()
        defer { noteAuditLock.unlock() }
        if let last = lastNoteAudit[sessionID], now.timeIntervalSince(last) >= 0, now.timeIntervalSince(last) < Self.noteAuditWindow {
            return false
        }
        lastNoteAudit[sessionID] = now
        return true
    }

    // MARK: - Chat threads

    /// A patient's chat threads, most-recently-active first. Titles and the
    /// message payload are sealed at rest like every other PHI value.
    func chatThreads(patientID: UUID) -> [ChatThread] {
        chats.chatThreads(patientID: patientID)
    }

    /// Whether the thread is stored; throws when that can't be told or it can't be opened.
    func hasChatThread(id: UUID) throws -> Bool {
        try chats.hasChatThread(id: id)
    }

    @discardableResult
    func saveChatThread(_ thread: ChatThread, patientID: UUID) -> Bool {
        writing(otherwise: false) { chats.saveChatThread(thread, patientID: patientID) }
    }

    @discardableResult
    func deleteChatThread(id: UUID, patientID: UUID) -> Bool {
        let deleted = writing(otherwise: false) { chats.deleteChatThread(id: id, patientID: patientID) }
        if deleted { onAudit?(.phiDeleted, id.uuidString, AuditDetail.chatThread) }
        return deleted
    }

    // MARK: - Session chat

    /// The assistant conversation held on one session's transcript.
    func sessionChat(sessionID: UUID) -> [ChatMessage] {
        chats.sessionChat(sessionID: sessionID)
    }

    /// The conversation, empty only when there is none; throws when it can't be read.
    func readSessionChat(sessionID: UUID) throws -> [ChatMessage] {
        try chats.readSessionChat(sessionID: sessionID)
    }

    /// `previous`: the conversation the caller last read or saved. A stored one
    /// that differs from it is kept, and this returns false.
    @discardableResult
    func saveSessionChat(
        _ messages: [ChatMessage], sessionID: UUID, replacing previous: [ChatMessage]? = nil, now: Date = Date()
    ) -> Bool {
        writing(otherwise: false) {
            chats.saveSessionChat(messages, sessionID: sessionID, replacing: previous, now: now)
        }
    }

    // MARK: - Patient purge

    /// The kind of the record that says a patient's rows were purged. It holds
    /// the patient's random id and nothing else, and goes once their files have.
    private static let purgeKind = "patientPurge"

    /// Purges every database row associated with a patient (all chat threads
    /// owned by the patient, and all comments, notes, and session chats for the
    /// patient's sessions) and records that it did (`isPurged`), in one
    /// transaction. On failure returns false with every row still there.
    @discardableResult
    func purgePatientRecords(patientID: UUID, sessionIDs: [UUID]) -> Bool {
        writing(otherwise: false) {
            core.removeAll(
                ownerID: patientID, itemIDs: sessionIDs,
                recording: PersistedRecord(id: patientID.uuidString, kind: Self.purgeKind, payload: Data()))
        }
    }

    /// Whether the patient's rows were purged and their files may still be
    /// waiting to be removed; nil when the database couldn't be read.
    func isPurged(patientID: UUID) -> Bool? {
        core.contains(kind: Self.purgeKind, id: patientID.uuidString)
    }

    /// Drops the note that the patient's rows were purged. Returns false when
    /// the database refused the write.
    @discardableResult
    func forgetPurge(patientID: UUID) -> Bool {
        writing(otherwise: false) { core.remove(kind: Self.purgeKind, id: patientID.uuidString) }
    }

    // MARK: - Snapshot

    /// Writes a consistent, compact copy of the database to `destination` using
    /// SQLite's `VACUUM INTO`, delegated to the underlying core. Safe to call
    /// while the store is open. `destination` must not already exist and its
    /// parent directory must. Returns false on any SQLite error.
    @discardableResult
    func snapshot(to destination: URL) -> Bool {
        core.snapshot(to: destination)
    }

    // MARK: - Migration

    /// Re-seals every record's payload from this store's protector to
    /// `newProtector` (open with the current one, seal with the new one), so
    /// turning encryption on or off converts the whole database in place — the
    /// same contract this method had over the old bespoke tables, now
    /// implemented as one generic pass over every kind via `PersistenceCore`.
    /// Returns false on any storage error, including a read that stopped early.
    @discardableResult
    func reencrypt(to newProtector: FileProtector) -> Bool {
        reseal(to: newProtector) { _ in true }
    }

    /// Seals the records a conversion left readable. Sealed ones aren't touched.
    func sealPlaintextRecords() -> Bool {
        protector.isEncrypting && reseal(to: protector) { !RecordPayloadCodec.isSealed($0.payload) }
    }

    /// Whether every record can be read, and opened with this store's key.
    var everyRecordOpens: Bool {
        guard let records = try? core.readEveryRecord() else { return false }
        return records.allSatisfy { RecordPayloadCodec.openedText(from: $0.payload, using: protector) != nil }
    }

    private func reseal(to newProtector: FileProtector, where included: (PersistedRecord) -> Bool) -> Bool {
        guard let records = try? core.readEveryRecord() else { return false }
        // A row that can't be opened or sealed is left untouched and fails the
        // pass, but the remaining rows are still converted.
        var ok = true
        for record in records where included(record) {
            guard let payload = RecordPayloadCodec.reseal(record.payload, from: protector, to: newProtector) else {
                ok = false
                continue
            }
            var resealed = record
            resealed.payload = payload
            guard core.put(resealed) else { return false }
        }
        return ok
    }

    /// Database rows with envelopes that fail authentication or cannot be
    /// opened under the current key. The original payload is never changed.
    /// Finding them reads and opens every row, so a store that isn't encrypting,
    /// where no row counts as unreadable, doesn't look.
    var unreadableEntries: [UnreadableEntry] {
        guard protector.isEncrypting else { return [] }
        return Self.allKinds.flatMap { kind in
            core.allRecords(kind: kind).compactMap { record in
                guard RecordPayloadCodec.hasUnreadableEnvelope(record.payload, using: protector) else { return nil }
                return UnreadableEntry(
                    kind: .databaseRecord, reason: .notReadable,
                    folder: root,
                    recordIdentifier: "\(kind)|\(record.id)"
                )
            }
        }
    }
}
