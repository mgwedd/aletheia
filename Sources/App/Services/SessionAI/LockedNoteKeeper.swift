import Combine
import Foundation

/// A finished AI note that couldn't be saved because its encrypted folder had
/// locked. Holds what saving it needs and no more: of the transcript and the
/// note it replaces, only fingerprints.
struct FinishedNote {
    let text: String
    let sessionID: UUID
    let format: ProgressNoteFormat
    /// The data folder it was written for (`AppModel.lastDataRootPath`).
    let folder: String
    /// `NoteFreshness.fingerprint` of the transcript it was written from.
    let transcriptFingerprint: String
    let coverage: String?
    /// Fingerprint of the session's note in `format` when the run began, nil for none.
    let replacing: String?

    /// What came of saving it (`Store.saveFinishedNote`).
    enum Outcome {
        case saved(Patient, SessionRecord)
        /// The note it was to replace was edited, replaced or signed meanwhile.
        case noteChanged
        case sessionGone
    }
}

/// Keeps notes that finished after their encrypted folder locked, and saves
/// them when that folder is unlocked. In memory only, as unsaved edits are, so
/// the lock never has to keep the folder's key for them. Quitting drops them, and
/// so does opening another folder: a client's text isn't kept behind other records.
@MainActor
final class LockedNoteKeeper {
    static let noteChangedMessage = "A note finished while Aletheia was locked, but that session's note was changed "
        + "or signed in the meantime, so the new one wasn't saved. Generate it again if you still want it."
    static let folderChangedMessage = "A note finished after its data folder was locked or closed, and another folder was "
        + "opened, so the note wasn't saved. Open that folder and generate it again if you still want it."

    private struct Held {
        let note: FinishedNote
        let onSaved: @MainActor (Patient, SessionRecord) -> Void
    }

    private var held: [Held] = []
    private var watcher: AnyCancellable?
    /// The store the held notes were last tried on: one that failed is tried
    /// again at the next unlock (a new store), not at every change of the list.
    private weak var triedOn: Store?

    /// How many notes are waiting for an unlock.
    var count: Int { held.count }

    /// Holds `note` until its folder can be written again, which may be now, if
    /// it was locked and unlocked while the note was being written.
    /// `onSaved` gets the patient and session it was saved for.
    func hold(
        _ note: FinishedNote, appModel: AppModel, onSaved: @escaping @MainActor (Patient, SessionRecord) -> Void
    ) {
        held.append(Held(note: note, onSaved: onSaved))
        triedOn = nil
        // An unlock rebuilds the stores and then lists the patients. `patients`
        // publishes before it changes; look once the change has landed.
        watcher = appModel.$patients.receive(on: DispatchQueue.main).sink { [weak self, weak appModel] _ in
            guard let self, let appModel else { return }
            self.save(into: appModel)
        }
    }

    private func save(into appModel: AppModel) {
        // Another folder is open, locked or not: never saved there, and not kept.
        if let folder = appModel.lastDataRootPath, held.contains(where: { $0.note.folder != folder }) {
            held.removeAll { $0.note.folder != folder }
            appModel.errorMessage = Self.folderChangedMessage
            if held.isEmpty { watcher = nil }
        }
        guard !held.isEmpty, let store = appModel.store, !store.isLocked, store !== triedOn else { return }
        triedOn = store
        var left: [Held] = []
        var saved: [(held: Held, patient: Patient, session: SessionRecord)] = []
        for item in held {
            do {
                switch try store.saveFinishedNote(item.note) {
                case let .saved(patient, session): saved.append((item, patient, session))
                case .noteChanged: appModel.errorMessage = Self.noteChangedMessage
                case .sessionGone: break
                }
            } catch {
                left.append(item)
                if !store.isLocked { appModel.errorMessage = error.localizedDescription }
            }
        }
        held = left
        if held.isEmpty { watcher = nil }
        guard !saved.isEmpty else { return }
        appModel.refreshPatients()
        for item in saved { item.held.onSaved(item.patient, item.session) }
    }
}
