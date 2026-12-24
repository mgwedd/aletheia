import CryptoKit
import Foundation

/// What has been typed in the open session and not saved.
struct UnsavedEdits: OptionSet {
    let rawValue: Int

    static let transcript = UnsavedEdits(rawValue: 1 << 0)
    static let note = UnsavedEdits(rawValue: 1 << 1)
    /// A comment being written that has words in it.
    static let comment = UnsavedEdits(rawValue: 1 << 2)

    var promptTitle: String {
        if self == .transcript { return "Save your transcript edits?" }
        if self == .note { return "Save your note edits?" }
        if self == .comment { return "Save your comment?" }
        return "Save your edits?"
    }

    var promptMessage: String {
        if self == .transcript { return "This session's transcript has changes you haven't saved." }
        if self == .note { return "This session's progress note has changes you haven't saved." }
        if self == .comment { return "You started a comment in this session and haven't saved it." }
        var parts: [String] = []
        if contains(.transcript) { parts.append("the transcript") }
        if contains(.note) { parts.append("the progress note") }
        if contains(.comment) { parts.append("a comment") }
        return "This session has changes you haven't saved: \(parts.joined(separator: " and "))."
    }

    /// Why an export can't start while these are unsaved, or nil when it can. Exports
    /// are made from what is saved, so the file would differ from the screen. Comments
    /// are in no export of the record, so one being written doesn't matter.
    var exportRefusal: String? {
        guard contains(.transcript) || contains(.note) else { return nil }
        return "The open session has edits you haven't saved, so nothing was exported. Save or discard them, then export again."
    }
}

/// Lets the session list ask the open session whether it holds edits to the
/// transcript, the progress note or a comment that haven't been saved, before the
/// selection moves to a different session.
///
/// The open `SessionDetailView` attaches closures that read its live state; the
/// owner of the session list (which is what changes the selection) consults
/// them. Nothing here persists anything by itself.
@MainActor
final class UnsavedTranscriptGuard: ObservableObject {
    /// The view whose closures are attached.
    private var owner: UUID?
    private var editsCheck: () -> UnsavedEdits = { [] }
    private var saveAction: () -> Bool = { true }
    private var discardAction: () -> Void = {}
    /// The one attached to the open session, for Settings, which exports every
    /// record from its own sheet.
    private(set) static weak var ofOpenSession: UnsavedTranscriptGuard?

    /// What the open session has that was not saved.
    var unsavedEdits: UnsavedEdits { editsCheck() }

    var hasUnsavedEdits: Bool { !unsavedEdits.isEmpty }

    /// - owner: identifies the view attaching, for `detach(owner:)`.
    /// - edits: what is unsaved right now.
    /// - save: saves them; returns false if the save failed (edits are kept).
    /// - discard: throws the edits away.
    func attach(
        owner: UUID, edits: @escaping () -> UnsavedEdits,
        save: @escaping () -> Bool, discard: @escaping () -> Void
    ) {
        self.owner = owner
        editsCheck = edits
        saveAction = save
        discardAction = discard
        Self.ofOpenSession = self
    }

    /// Lets go of `owner`'s session. When one session replaces another, the new
    /// view can appear before the old one goes, so only the view that is still
    /// attached can detach.
    func detach(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        editsCheck = { [] }
        saveAction = { true }
        discardAction = {}
        if Self.ofOpenSession === self { Self.ofOpenSession = nil }
    }

    /// Saves the open session's edits. True if there was nothing to save or the
    /// save succeeded.
    func save() -> Bool { saveAction() }

    func discard() { discardAction() }
}

/// Unsaved transcript edits that were on screen when a session view went away by
/// a route that can't ask first (switching patient, a search result, a Spotlight
/// hit). Kept in memory only, per session, and handed back — still unsaved — the
/// next time that session opens, so a stray click doesn't throw work away.
@MainActor
enum UnsavedTranscriptDrafts {
    private static var drafts: [UUID: String] = [:]

    /// Remembers `draft` for the session, or forgets it if it matches `saved`.
    static func stash(_ draft: String, saved: String, for sessionID: UUID) {
        if draft == saved {
            drafts[sessionID] = nil
        } else {
            drafts[sessionID] = draft
        }
    }

    /// The remembered draft for the session, removing it.
    static func take(for sessionID: UUID) -> String? {
        drafts.removeValue(forKey: sessionID)
    }

    #if DEBUG
    /// Forgets every draft, so one test's drafts never reach the next.
    static func forgetAll() { drafts = [:] }
    #endif
}

/// The same for a progress note being edited, kept per session and format: a
/// change of format from Settings or "Open Note" can't ask first either.
@MainActor
enum UnsavedNoteDrafts {
    private struct Key: Hashable {
        let sessionID: UUID
        let format: ProgressNoteFormat
    }

    struct Draft: Equatable {
        let text: String
        /// The saved note the edit started from.
        let original: String
    }

    private static var drafts: [Key: Draft] = [:]

    /// Remembers `draft`, or forgets it if there is nothing in it to save over `saved`.
    static func stash(_ draft: String, saved: String, for sessionID: UUID, format: ProgressNoteFormat) {
        let key = Key(sessionID: sessionID, format: format)
        drafts[key] = NoteEditing.canSave(draft: draft, original: saved) ? Draft(text: draft, original: saved) : nil
    }

    /// Another format with a remembered draft for the session, when `format` has none.
    static func otherFormat(than format: ProgressNoteFormat, for sessionID: UUID) -> ProgressNoteFormat? {
        guard drafts[Key(sessionID: sessionID, format: format)] == nil else { return nil }
        return ProgressNoteFormat.allCases.first { drafts[Key(sessionID: sessionID, format: $0)] != nil }
    }

    /// The remembered draft for the session's note in `format`, removing it.
    static func take(for sessionID: UUID, format: ProgressNoteFormat) -> Draft? {
        drafts.removeValue(forKey: Key(sessionID: sessionID, format: format))
    }

    #if DEBUG
    /// Forgets every draft, so one test's drafts never reach the next.
    static func forgetAll() { drafts = [:] }
    #endif
}

/// The same for a comment being typed: on the transcript (`format` nil), or on
/// the note in one format. It comes back only over the text it was begun on,
/// since its passage is found by position.
@MainActor
enum UnsavedCommentDrafts {
    private struct Key: Hashable {
        let sessionID: UUID
        let format: ProgressNoteFormat?
    }

    struct Draft: Equatable {
        let quote: String
        /// Where the passage starts in the text, when that is known.
        let start: Int?
        let body: String
    }

    /// `textDigest` stands for the transcript or note the comment was begun on,
    /// which isn't kept in memory just for this.
    private static var drafts: [Key: (draft: Draft, textDigest: Data)] = [:]

    private static func digest(of text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    /// Remembers a comment begun on `text`.
    static func stash(_ draft: Draft, for sessionID: UUID, format: ProgressNoteFormat?, on text: String) {
        drafts[Key(sessionID: sessionID, format: format)] = (draft, digest(of: text))
    }

    /// The remembered comment if `text` is still what it was begun on, removing it.
    static func take(for sessionID: UUID, format: ProgressNoteFormat?, on text: String) -> Draft? {
        let key = Key(sessionID: sessionID, format: format)
        guard let kept = drafts[key], kept.textDigest == digest(of: text) else { return nil }
        drafts[key] = nil
        return kept.draft
    }

    /// Another format with a remembered comment for the session that can come back
    /// (`note` gives each format's note as it is now), when `format` has none.
    static func otherFormat(
        than format: ProgressNoteFormat, for sessionID: UUID, note: (ProgressNoteFormat) -> String
    ) -> ProgressNoteFormat? {
        guard drafts[Key(sessionID: sessionID, format: format)] == nil else { return nil }
        return ProgressNoteFormat.allCases.first { other in
            guard let kept = drafts[Key(sessionID: sessionID, format: other)] else { return false }
            return kept.textDigest == digest(of: note(other))
        }
    }

    #if DEBUG
    /// Forgets every comment, so one test's never reach the next.
    static func forgetAll() { drafts = [:] }
    #endif
}

/// A question typed in Ask and not sent, kept in memory only when its box goes
/// off screen (another tab, session or patient, the app lock), by the session
/// or patient it is about.
@MainActor
enum UnsentQuestions {
    private static var drafts: [UUID: String] = [:]

    /// Remembers `draft`, or forgets it if it is blank.
    static func stash(_ draft: String, for id: UUID) {
        drafts[id] = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft
    }

    /// The remembered question, removing it.
    static func take(for id: UUID) -> String? {
        drafts.removeValue(forKey: id)
    }

    #if DEBUG
    /// Forgets every question, so one test's never reach the next.
    static func forgetAll() { drafts = [:] }
    #endif
}
