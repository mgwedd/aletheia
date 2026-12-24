import Foundation

/// What a session's note and chat are written from: the saved transcript, the
/// therapist's own notes and the margin comments. Shared by the note and chat
/// models so both read the same material.
@MainActor
final class SessionInputs: ObservableObject {
    @Published var transcriptText = ""
    @Published var myNotes = ""
    @Published var comments: [SessionComment] = []

    /// My Notes as last read from, or saved to, the database. Every save says it
    /// replaces this text, so a stored note this screen never read is kept.
    private var storedNotes = ""

    /// Reads My Notes and the comments: when the session opens, and again when a
    /// database that couldn't be opened opens after all. Anything typed in between
    /// is kept, after the stored note. My Notes that can't be read are left as they are.
    func loadAnnotations(sessionID: UUID, from appModel: AppModel) {
        guard let database = appModel.commentStore else { return }
        comments = database.comments(sessionID: sessionID)
        guard let saved = try? database.readNote(sessionID: sessionID) else { return }
        take(savedNotes: saved)
        saveNotes(sessionID: sessionID, in: appModel)
    }

    /// Saves My Notes when they changed. If the stored note turns out not to be the
    /// one read here, it is brought in and both are saved.
    func saveNotes(sessionID: UUID, in appModel: AppModel) {
        guard myNotes != storedNotes else { return }
        if appModel.saveNote(sessionID: sessionID, text: myNotes, replacing: storedNotes) {
            storedNotes = myNotes
            return
        }
        guard let database = appModel.commentStore,
              let saved = try? database.readNote(sessionID: sessionID), saved != storedNotes else { return }
        take(savedNotes: saved)
        if appModel.saveNote(sessionID: sessionID, text: myNotes, replacing: storedNotes) { storedNotes = myNotes }
    }

    private func take(savedNotes saved: String) {
        let text = Self.combined(saved: saved, lastRead: storedNotes, typed: myNotes)
        storedNotes = saved
        if myNotes != text { myNotes = text }
    }

    /// What the editor holds once `saved` was read under text typed on `lastRead`:
    /// the saved note, then the unsaved text when the saved note isn't the one it
    /// was typed on.
    static func combined(saved: String, lastRead: String, typed: String) -> String {
        if typed == lastRead || typed == saved { return saved }
        if saved == lastRead || saved.isEmpty { return typed }
        let unsaved = typed.hasPrefix(lastRead) ? String(typed.dropFirst(lastRead.count)) : typed
        let addition = unsaved.trimmingCharacters(in: .whitespacesAndNewlines)
        return addition.isEmpty ? saved : saved + "\n\n" + addition
    }
}

/// Something a generation wants the person to see.
enum AIAlert {
    /// The plain "Something went wrong" alert.
    case message(String)
    /// The AI engine is down or missing its model; `retry` re-runs the request
    /// once the person has fixed it.
    case engine(AIEngineIncident, kind: EngineRetryKind, retry: () -> Void)
}

/// Holds what a long-session note says it was written from, between the run's
/// first report and the save, whatever the picker shows meanwhile.
final class CoverageBox {
    var text: String?
}
