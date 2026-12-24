import Foundation

/// The chats with a question still being worked on, by session and by patient,
/// so leaving the screen never loses one: opened again, the screen gets the
/// same chat back with its answer still coming, instead of a second one whose
/// next save would replace the first's.
///
/// In memory only. A chat is let go the moment it has nothing under way, and
/// all of them before the data folder locks, another one opens or the app quits
/// (`closeAll`).
@MainActor
final class RunningChats {
    private var sessions: [UUID: SessionChatModel] = [:]
    private var patients: [UUID: PatientChatModel] = [:]

    /// The session's chat if it has a question under way, else a new one.
    func chat(session id: UUID) -> SessionChatModel { sessions[id] ?? SessionChatModel() }

    /// The patient's chat if it has a question under way, else a new one.
    func chat(patient id: UUID) -> PatientChatModel { patients[id] ?? PatientChatModel() }

    func keep(_ chat: SessionChatModel, session id: UUID, while busy: Bool) {
        if busy {
            sessions[id] = chat
        } else if sessions[id] === chat {
            sessions[id] = nil
        }
    }

    func keep(_ chat: PatientChatModel, patient id: UUID, while busy: Bool) {
        if busy {
            patients[id] = chat
        } else if patients[id] === chat {
            patients[id] = nil
        }
    }

    /// The data folder is about to lock or change, or the app is quitting: ends
    /// every run, with its question saved while the folder can still be written.
    func closeAll() {
        let sessionChats = Array(sessions.values)
        let patientChats = Array(patients.values)
        sessions = [:]
        patients = [:]
        for chat in sessionChats { chat.close() }
        for chat in patientChats { chat.close() }
    }
}

extension RunningChats: ShutdownJob {
    func shutDown() async { closeAll() }
}
