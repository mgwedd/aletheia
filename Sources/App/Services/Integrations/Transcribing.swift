import Foundation

/// What one of a session's two recordings gave the transcript.
enum TrackResult: Equatable {
    /// There was no recording of this side.
    case missing
    /// The recording is empty or silent throughout.
    case silent
    /// The recording has audible sound, but no speech was found in it.
    case noSpeech
    /// Speech was found.
    case speech
}

/// A finished transcript, and what each recording contributed to it, so a
/// one-sided transcript can be told from a complete one.
struct SessionTranscription: Equatable {
    var text: String
    var mic: TrackResult = .speech
    var call: TrackResult = .speech

    /// Whether every line came from the microphone.
    var hasOnlyTheMicrophone: Bool { mic == .speech && call != .speech }

    /// The dismissible notice for a transcript made from the microphone alone,
    /// or nil when the call was transcribed too (or was the only side heard).
    /// Not an alert: a session held in person has no call side by design.
    var oneSidedNotice: String? {
        guard hasOnlyTheMicrophone else { return nil }
        let reason = call == .noSpeech
            ? "No speech was found in the call audio"
            : "Only your microphone was recorded"
        return reason + ", so every line is labeled You. "
            + "If this was a call, the other person's words may be missing or under You."
    }
}

/// The speech-to-text integration.
///
/// Another adapter seam: the only implementation is `WhisperTranscriber`
/// (whisper.cpp linked into the app — no external CLI,
/// no MacWhisper, no Homebrew), but any engine that turns the session's
/// audio files into a transcript can conform. The recording/transcription
/// UI depends on this protocol, not on Whisper specifically.
protocol Transcribing {
    /// Whether the engine is ready to run (e.g. the model has been downloaded).
    var isReady: Bool { get }

    /// Transcribe a session's mic and/or call recordings into one merged,
    /// timestamped, speaker-labeled transcript. Progress (stage plus overall
    /// 0...1 completion) may be reported from any thread.
    ///
    /// The result also says what each recording held.
    ///
    /// Honors task cancellation: cancelling the calling task stops the work
    /// promptly and throws `CancellationError`, returning no partial text.
    func transcribeSession(
        micURL: URL?,
        callURL: URL?,
        onProgress: @escaping (TranscriptionProgress) -> Void
    ) async throws -> SessionTranscription
}
