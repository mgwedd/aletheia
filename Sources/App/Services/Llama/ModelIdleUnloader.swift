import AppKit
import Foundation

/// When an idle Aletheia may unload the built-in model.
///
/// The idle clock is the later of: the user's last mouse or keyboard event in
/// the app, and the last moment anything that is about to need the model was
/// underway (a recording, a transcription, a queued or running AI job). The
/// engine adds its own condition: nothing in flight and no use since the
/// cutoff (`LlamaEngine.unloadIfIdle`).
enum ModelIdlePolicy {
    /// The cutoff to unload against, or nil while the app has been idle less
    /// than `timeoutMinutes`.
    static func unloadCutoff(lastActivity: Date, timeoutMinutes: Int, now: Date) -> Date? {
        let cutoff = now.addingTimeInterval(-TimeInterval(timeoutMinutes * 60))
        return lastActivity <= cutoff ? cutoff : nil
    }
}

/// Frees the built-in model's memory once Aletheia has been idle for the
/// Settings timeout (`AppSettings.modelUnloadMinutes`). The next request
/// reloads it.
@MainActor
final class ModelIdleUnloader {
    private let settings: AppSettings
    private let isBusy: () -> Bool
    private let now: () -> Date
    private let unload: (Date) -> Void
    private(set) var lastActivity: Date
    private var timer: Timer?
    private var activityMonitor: Any?

    /// Coarse on purpose: the shortest timeout is five minutes.
    static let checkInterval: TimeInterval = 30

    init(
        settings: AppSettings,
        isBusy: @escaping () -> Bool,
        now: @escaping () -> Date = Date.init,
        unload: @escaping (Date) -> Void = { LlamaRuntime.unloadIdle(since: $0) }
    ) {
        self.settings = settings
        self.isBusy = isBusy
        self.now = now
        self.unload = unload
        self.lastActivity = now()
    }

    /// Watches the user's activity in the app and checks the clock periodically.
    func start() {
        activityMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel, .flagsChanged]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.recordActivity() }
            return event
        }
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func recordActivity() {
        lastActivity = now()
    }

    /// One check: busy work counts as activity; otherwise unload once the
    /// app has been idle for the timeout.
    func tick() {
        if isBusy() {
            recordActivity()
            return
        }
        if let cutoff = ModelIdlePolicy.unloadCutoff(
            lastActivity: lastActivity, timeoutMinutes: settings.modelUnloadMinutes, now: now()) {
            unload(cutoff)
        }
    }
}
