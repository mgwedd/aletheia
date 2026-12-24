import Foundation

/// Why a patient wasn't deleted. In every case their files, notes, comments
/// and chats are all still there, and the message says so.
enum PatientDeletionError: LocalizedError, Equatable {
    /// One of their sessions is being recorded or transcribed.
    case inUse(String)
    /// The database isn't open, so their notes, comments and chats can't be deleted from it.
    case databaseUnavailable
    /// The database is open but wouldn't take the change.
    case databaseRefused
    /// Something in the folder is locked or can't be changed.
    case filesLocked
    /// The delete failed and so did putting the folder back; the next launch does that.
    case notPutBack

    var errorDescription: String? {
        switch self {
        case .inUse(let reason):
            return reason
        case .databaseUnavailable:
            return "Aletheia's database isn't open, so this patient's notes, comments and chats can't be deleted from it. "
                + "Nothing was deleted. Fix the database problem shown in the main window, then try again."
        case .databaseRefused:
            return "The database didn't accept the change, so nothing was deleted. The disk may be full or the file locked."
        case .filesLocked:
            return "Some of this patient's files are locked or can't be changed, so nothing was deleted. "
                + "Unlock them in Finder or check the folder's permissions, then try again."
        case .notPutBack:
            return "Deleting failed, and this patient's folder couldn't be put back in the list yet. "
                + "Nothing was lost. Quit and reopen Aletheia to bring the patient back."
        }
    }
}

/// What a delete that went through couldn't do.
struct PatientDeletionOutcome: Equatable {
    /// Some files couldn't be removed; the next launch tries again.
    var filesLeft = false
    /// A session's `session.json` couldn't be read, so what the database holds for it couldn't be found.
    var sessionsUnmatched = false
    /// The safety copy of the database couldn't be made.
    var snapshotMissing = false

    static let filesLeftText = "Some of their files couldn't be removed from your data folder yet. "
        + "Aletheia will try again the next time it opens."
    static let sessionsUnmatchedText = "One or more of their sessions were damaged, so any private notes, comments or chats "
        + "from those sessions couldn't be matched to them and may remain in Aletheia's database."
    static let snapshotMissingText = "The safety copy of the database that Aletheia takes before a delete couldn't be made."

    /// What to tell the user, or nil when everything went.
    var notice: String? {
        var parts: [String] = []
        if filesLeft { parts.append(Self.filesLeftText) }
        if sessionsUnmatched { parts.append(Self.sessionsUnmatchedText) }
        if snapshotMissing { parts.append(Self.snapshotMissingText) }
        return parts.isEmpty ? nil : (["The patient was deleted."] + parts).joined(separator: " ")
    }
}

/// Whether a patient can be deleted right now. Stopping a recording and
/// finishing a transcription both write into the session's folder, so neither
/// may be going on when it is deleted.
enum PatientDeletionPolicy {
    static let recording = "This patient is being recorded. Stop the recording, then delete the patient."
    static let transcribing = "One of this patient's sessions is being transcribed. Wait for it to finish or cancel it, then delete the patient."

    /// Why not, or nil. `sessions` are the ids of the patient's sessions.
    @MainActor
    static func refusal(
        for patient: Patient, sessions: [UUID], recorder: SessionRecorder?, transcription: TranscriptionCoordinator?
    ) -> String? {
        if let recorder {
            // The staging session is known from before the recording starts until its files are saved.
            let staging = recorder.stagingSessionID.map { sessions.contains($0) } ?? false
            if staging || recorder.active?.patientID == patient.id { return recording }
        }
        if let transcription, sessions.contains(where: { transcription.job(for: $0) != nil || transcription.isWaiting($0) }) {
            return transcribing
        }
        return nil
    }
}
