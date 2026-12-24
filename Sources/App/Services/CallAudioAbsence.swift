import Foundation

/// Counts recordings in a row that had no call audio, so a therapist who sees
/// clients in person isn't notified about it every session. The banner and the
/// menu bar line still show; only the system notification stops, and it comes
/// back once a recording has call audio again.
///
/// Only a number is remembered. Without `defaults` it lasts for this launch.
struct CallAudioAbsence {
    /// Recordings in a row that are notified before their silence counts as usual.
    static let limit = 5
    private static let key = "recordingsWithoutCallAudio"

    private let defaults: UserDefaults?
    private(set) var count: Int

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        count = defaults?.integer(forKey: Self.key) ?? 0
    }

    var isUsual: Bool { count >= Self.limit }

    mutating func note(hadCallAudio: Bool) {
        count = hadCallAudio ? 0 : count + 1
        defaults?.set(count, forKey: Self.key)
    }
}
