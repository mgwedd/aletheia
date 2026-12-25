import Foundation

/// The chat screens' own wording, in one place so screens and tests agree.
enum ChatWords {
    /// The empty Ask tab and chat: `subject` is "this session" or the patient's name.
    static func emptyTitle(about subject: String) -> String { "Ask a question about \(subject)" }
    static func windowTitle(patientName: String) -> String { "Ask about \(patientName)" }
    static let patientGone = "This patient is no longer available."
    static let compactedChip = "Conversation compacted"
    /// What VoiceOver calls a question's bubble and the answer under it, which
    /// otherwise differ only in where they sit.
    static let questionLabel = "Your question"
    static let answerLabel = "Answer"
    /// What VoiceOver says once the model is done, by the message the chat then
    /// ends with; nil when nothing was added (it failed, or was stopped at once).
    static func spokenWhenDone(endingWith last: ChatRole?) -> String? {
        switch last {
        case .assistant: return "Answer finished"
        case .summary: return compactedChip
        case .user, nil: return nil
        }
    }
    /// What the chat names the person it sits under, for a session's Ask tab.
    static let thisSession = "this session"
    /// A thread's right-click menu in the Chats list, in order.
    static let renameThread = "Rename"
    static let deleteThread = "Delete"
    static let threadMenu = [renameThread, deleteThread]

    /// Clear beside Compact: empties the chat at once.
    static let clear = "Clear"
    /// The Chats list's button that deletes every thread, and its confirmation.
    static let deleteAllChats = "Delete All Chats…"
    static func deleteAllTitle(patientName: String) -> String { "Delete all chats about \(patientName)?" }
    static let deleteAllMessage = "Every chat in this list is deleted. This can't be undone."
    static let deleteAllButton = "Delete All"
}
