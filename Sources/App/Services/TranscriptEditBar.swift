import Foundation

/// What the bar above the transcript shows. Save and Discard (and the note
/// about unsaved edits) appear only while there are edits to save; with none,
/// there is no bar at all.
enum TranscriptEditBar {
    static let unsavedNote = "Edits to the transcript are not saved yet"

    static func showsEditControls(isDirty: Bool) -> Bool {
        isDirty
    }

    static func statusNote(isDirty: Bool) -> String? {
        isDirty ? unsavedNote : nil
    }

    /// Why Save can't save the edits right now, or nil when it can.
    static func saveRefusal(isSigned: Bool, hasDataFolder: Bool) -> String? {
        if isSigned {
            return "A note for this session is signed, so the transcript can't be changed. Your edits are still here: "
                + "reopen the note as a draft to save them, or discard them."
        }
        if !hasDataFolder {
            return "Couldn't save the transcript because the data folder isn't available. Your edits are still here."
        }
        return nil
    }
}
