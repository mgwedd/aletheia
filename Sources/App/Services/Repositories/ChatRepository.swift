import Foundation

/// Typed repository for the therapist's assistant conversations — a session's
/// own chat and a patient's multi-thread chat history — sitting on the
/// generic `PersistenceCore` (Arch v2 (2), #65/#74/#76) rather than owning any
/// SQL of its own.
///
///   sessionChat — kind "sessionChat", a singleton per session keyed by
///                 `sessionID.uuidString`, `itemID = sessionID`.
///   chatThread  — kind "chatThread", a collection scoped by
///                 `ownerID = patientID`; the core hands back oldest-created
///                 first, so this repository re-sorts most-recently-updated
///                 first for display.
///
/// Encoding/encryption is handled by `RecordPayloadCodec`, not this type.
final class ChatRepository {
    private static let sessionChatKind = "sessionChat"
    private static let chatThreadKind = "chatThread"

    private let core: PersistenceCore
    private let protector: FileProtector
    /// Called when a stored session chat can't be decoded, so the caller can
    /// report it instead of the chat reading as empty.
    var onDecodeFailure: (() -> Void)?

    init(core: PersistenceCore, protector: FileProtector) {
        self.core = core
        self.protector = protector
    }

    // MARK: - Session chat

    func sessionChat(sessionID: UUID) -> [ChatMessage] {
        (try? readSessionChat(sessionID: sessionID)) ?? []
    }

    /// The stored conversation, empty only when there is none. Throws when it
    /// can't be read or decoded.
    func readSessionChat(sessionID: UUID) throws -> [ChatMessage] {
        let record: PersistedRecord?
        do { record = try core.readRecord(kind: Self.sessionChatKind, id: sessionID.uuidString) } catch {
            throw DatabaseReadError.readFailed
        }
        guard let record else { return [] }
        if let messages = RecordPayloadCodec.decode([ChatMessage].self, from: record.payload, using: protector) {
            return messages
        }
        if protector.isLocked { throw FileProtector.ProtectorError.locked }
        onDecodeFailure?()
        throw DatabaseReadError.recordUnreadable
    }

    /// Upserts a session's chat by its session id. An empty conversation
    /// removes the record rather than storing an empty payload, so the store
    /// stays tidy for the many sessions that are never chatted about. Refuses
    /// (returns false) to replace or remove a stored chat that can't be read or decoded.
    ///
    /// `previous` is the conversation the caller last read from, or saved to, the
    /// database. When a different one is stored, the caller never saw it: it is
    /// kept, and this returns false. Nil replaces whatever is there. Compared by
    /// message id, since a stored date is rounded.
    @discardableResult
    func saveSessionChat(
        _ messages: [ChatMessage], sessionID: UUID, replacing previous: [ChatMessage]? = nil, now: Date = Date()
    ) -> Bool {
        let existing: PersistedRecord?
        do { existing = try core.readRecord(kind: Self.sessionChatKind, id: sessionID.uuidString) } catch { return false }
        // An unreadable conversation looks empty; never replace or clear it.
        guard RecordPayloadCodec.mayOverwrite(existing, using: protector) else { return false }
        if let existing, RecordPayloadCodec.isDamaged([ChatMessage].self, payload: existing.payload, using: protector) {
            return false
        }
        if let previous, let existing,
           let stored = RecordPayloadCodec.decode([ChatMessage].self, from: existing.payload, using: protector),
           !stored.isEmpty, stored.map(\.id) != previous.map(\.id) {
            return false
        }
        guard !messages.isEmpty else {
            return core.remove(kind: Self.sessionChatKind, id: sessionID.uuidString)
        }
        guard let data = RecordPayloadCodec.encode(messages, using: protector) else { return false }
        let createdAt = existing?.createdAt ?? now
        let record = PersistedRecord(
            id: sessionID.uuidString, kind: Self.sessionChatKind, itemID: sessionID,
            payload: data, createdAt: createdAt, updatedAt: now
        )
        return core.put(record)
    }

    // MARK: - Chat threads

    private struct ChatThreadPayload: Codable {
        var title: String
        var messages: [ChatMessage]
    }

    /// A patient's chat threads, most-recently-active first.
    func chatThreads(patientID: UUID) -> [ChatThread] {
        core.records(kind: Self.chatThreadKind, ownerID: patientID)
            .compactMap(makeThread)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Whether a thread with this id is stored. Throws when that can't be told, or
    /// when it is stored but can't be opened.
    func hasChatThread(id: UUID) throws -> Bool {
        let record: PersistedRecord?
        do { record = try core.readRecord(kind: Self.chatThreadKind, id: id.uuidString) } catch {
            throw DatabaseReadError.readFailed
        }
        guard let record else { return false }
        guard RecordPayloadCodec.decode(ChatThreadPayload.self, from: record.payload, using: protector) != nil else {
            throw DatabaseReadError.recordUnreadable
        }
        return true
    }

    /// Inserts a thread or updates it in place (by id). `createdAt` and the
    /// owning patient are fixed at insert; edits carry title/messages/updatedAt
    /// — matching the original SQL's `ON CONFLICT DO UPDATE SET title = …,
    /// updated_at = …, messages = …` (which leaves `patient_id`/`created_at`
    /// alone on an update).
    @discardableResult
    func saveChatThread(_ thread: ChatThread, patientID: UUID) -> Bool {
        let existing: PersistedRecord?
        do { existing = try core.readRecord(kind: Self.chatThreadKind, id: thread.id.uuidString) } catch { return false }
        guard RecordPayloadCodec.mayOverwrite(existing, using: protector) else { return false }
        let payload = ChatThreadPayload(title: thread.title, messages: thread.messages)
        guard let data = RecordPayloadCodec.encode(payload, using: protector) else { return false }
        let record = PersistedRecord(
            id: thread.id.uuidString, kind: Self.chatThreadKind,
            ownerID: existing?.ownerID ?? patientID,
            payload: data,
            createdAt: existing?.createdAt ?? thread.createdAt,
            updatedAt: thread.updatedAt
        )
        return core.put(record)
    }

    /// Removes a thread, but only when it actually belongs to `patientID` —
    /// matching the original `DELETE ... WHERE id = ? AND patient_id = ?`,
    /// which is a no-op (not an error) for a mismatched or absent thread.
    @discardableResult
    func deleteChatThread(id: UUID, patientID: UUID) -> Bool {
        let stored: PersistedRecord?
        do { stored = try core.readRecord(kind: Self.chatThreadKind, id: id.uuidString) } catch { return false }
        guard let existing = stored else { return true }
        guard existing.ownerID == patientID else { return true }
        return core.remove(kind: Self.chatThreadKind, id: id.uuidString)
    }

    /// A record whose id isn't a UUID can't happen from this repository's own
    /// writes, so that row is dropped. Legacy plaintext that isn't valid thread
    /// JSON still surfaces with best-effort text; a sealed payload that can't be
    /// opened is omitted and reported by `CommentStore.unreadableEntries`.
    private func makeThread(_ record: PersistedRecord) -> ChatThread? {
        guard let id = UUID(uuidString: record.id) else { return nil }
        if let payload = RecordPayloadCodec.decode(ChatThreadPayload.self, from: record.payload, using: protector) {
            return ChatThread(
                id: id, title: payload.title, createdAt: record.createdAt,
                updatedAt: record.updatedAt, messages: payload.messages
            )
        }
        guard let garbled = RecordPayloadCodec.openedText(from: record.payload, using: protector) else { return nil }
        return ChatThread(id: id, title: garbled, createdAt: record.createdAt, updatedAt: record.updatedAt, messages: [])
    }
}
