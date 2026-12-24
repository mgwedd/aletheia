import Foundation

/// Builds the notification content for the app's completion events. Pure
/// functions so the wording and identifiers are unit-testable without the
/// UserNotifications framework.
///
/// Banners show on the lock screen and are kept by macOS, so by default they
/// say only "your session": no name, no initials, no session date. The full name and date
/// appear only when the user turns on "Show patient names in notifications" and
/// the app is unlocked; `PatientLabel` makes that call. Identifiers never carry
/// a name, whatever the setting.
enum SessionNotifications {
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    /// The label for `patientName` and whether it is the full name (so the date
    /// may be shown too).
    private static func label(_ name: String, _ policy: PatientLabel.Policy) -> (text: String, full: Bool) {
        (PatientLabel.text(forName: name, surface: .notification, policy: policy),
         PatientLabel.showsFullName(surface: .notification, policy: policy))
    }

    private static func sessionPhrase(_ name: String, date: Date, _ policy: PatientLabel.Policy) -> String {
        let l = label(name, policy)
        return l.full ? "\(l.text)'s session from \(dateFormatter.string(from: date))" : "Your session"
    }

    static func transcriptionComplete(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "transcription-\(date.timeIntervalSince1970)",
            title: "Transcript ready",
            body: "\(sessionPhrase(patientName, date: date, policy)) has finished transcribing."
        )
    }

    /// A transcription that failed or found no speech, so someone who stepped
    /// away isn't left assuming the transcript is on its way.
    static func transcriptionProblem(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "transcription-problem-\(date.timeIntervalSince1970)",
            title: "Transcription needs attention",
            body: "\(sessionPhrase(patientName, date: date, policy)) wasn't transcribed. Open the session to see why."
        )
    }

    /// The transcript was saved, but only the microphone held speech, so it may
    /// be missing the other person. Sent instead of "Transcript ready", and worded so
    /// that someone who sees clients in person can tell nothing is wrong.
    static func onlyMicrophoneTranscribed(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "transcription-one-sided-\(date.timeIntervalSince1970)",
            title: "Only your microphone was transcribed",
            body: "\(sessionPhrase(patientName, date: date, policy)) has a transcript. If this was a call, the other person's words may be missing or under You."
        )
    }

    /// The transcript was saved, but the recording that should have been
    /// deleted afterwards is still on disk.
    static func recordingNotDeleted(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "recording-kept-\(date.timeIntervalSince1970)",
            title: "Recording still on disk",
            body: "\(sessionPhrase(patientName, date: date, policy)) was transcribed, but its recording couldn't be deleted. Open the session to see why."
        )
    }

    static func summaryReady(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "summary-\(date.timeIntervalSince1970)",
            title: "Summary ready",
            body: "The AI summary for \(label(patientName, policy).full ? sessionPhrase(patientName, date: date, policy) : "your session") is ready to review in Aletheia."
        )
    }

    /// A note that failed after its session was closed, so nobody saw the alert.
    static func summaryProblem(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "summary-problem-\(date.timeIntervalSince1970)",
            title: "Summary needs attention",
            body: "The AI summary for \(label(patientName, policy).full ? sessionPhrase(patientName, date: date, policy) : "your session") wasn't written. Open the session to try again."
        )
    }

    static func longRecordingReminder(patientName: String, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "long-recording",
            title: "Still recording",
            body: "\(label(patientName, policy).full ? "\(label(patientName, policy).text)'s session" : "Your session") has been recording for over 90 minutes. Did you forget to end it?"
        )
    }

    /// The summary "Write the summary after recording" promised couldn't be
    /// written, after several tries.
    static func summaryNotWritten(patientName: String, date: Date, policy: PatientLabel.Policy) -> AppNotificationContent {
        AppNotificationContent(
            identifier: "summary-not-written-\(date.timeIntervalSince1970)",
            title: "Summary not written",
            body: "\(sessionPhrase(patientName, date: date, policy)) has a transcript, but its AI summary couldn't be written. Open the session's Notes tab to try again."
        )
    }

    /// Something is wrong with the recording under way, for a therapist who is in
    /// the call window. Generic: it never names the patient. Nil for alerts that
    /// only the main window shows. The two that also come up when no call was
    /// meant to be recorded make no sound.
    static func recordingProblem(_ alert: SecurityAlert) -> AppNotificationContent? {
        let title: String
        let body: String
        var playsSound = true
        switch alert {
        case .microphoneRestartFailed:
            title = "Microphone stopped"
            body = "Your microphone changed and is no longer being recorded. Open Aletheia to see what to do."
        case .microphoneSilent:
            title = "No sound from your microphone"
            body = "Nothing has been heard from your microphone in this recording. Check that it isn't muted."
        case .callAudioNotRecorded:
            title = "Call audio isn't being recorded"
            body = "Only your microphone is being recorded. Open Aletheia to see what to do."
            playsSound = false
        case .callAudioStopped:
            title = "Call audio stopped"
            body = "Only your microphone is being recorded now. Open Aletheia to see what to do."
        case .callAudioSilent:
            title = "No call audio heard"
            body = "If your client is on a call, make sure it plays through this Mac."
            playsSound = false
        case .recordingNotSaving:
            title = "Recording isn't being saved"
            body = "Some of this recording couldn't be saved. Open Aletheia to see what to do."
        case .repeatedUnlockFailures, .auditLogBroken, .recordingEncryptionDeferred, .recordingNotInSession, .lowDiskSpace:
            return nil
        }
        return AppNotificationContent(
            identifier: "recording-problem-\(alert.id)", title: title, body: body, playsSound: playsSound)
    }

    /// The records export finished. Deliberately generic: a notification can show
    /// on a locked screen, so it never names the patient or the contents.
    static func exportReady() -> AppNotificationContent {
        AppNotificationContent(
            identifier: "records-export",
            title: "Export ready",
            body: "Your records export is ready in Aletheia."
        )
    }

    static func exportFailed() -> AppNotificationContent {
        AppNotificationContent(
            identifier: "records-export",
            title: "Export didn't finish",
            body: "Open Aletheia to see why."
        )
    }

    /// A recording ended while the user's own pause on summaries is still on and
    /// summaries are waiting. Generic: it never names the patient.
    static func transcriptionPausedWithWorkPending() -> AppNotificationContent {
        AppNotificationContent(
            identifier: "digest-paused",
            title: "Transcription is paused with summaries waiting",
            body: "You paused summaries, so they stay paused. Press Resume on the patient's page to prepare them."
        )
    }
}
