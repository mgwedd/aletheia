import Foundation

/// Carries word between a conversion of the data folder, which runs off the main
/// thread, and `EncryptionManager`: how far it has come, and that the app is
/// quitting, so it stops at the next file.
final class ConversionMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var current: EncryptionManager.Conversion
    private let onChange: @Sendable (EncryptionManager.Conversion) -> Void

    /// `onChange` runs on the converting thread, at most once per whole percent.
    init(
        _ step: EncryptionManager.Conversion.Step,
        onChange: @escaping @Sendable (EncryptionManager.Conversion) -> Void
    ) {
        current = EncryptionManager.Conversion(step: step, fraction: 0)
        self.onChange = onChange
    }

    var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
    }

    /// The next step starts, from nothing.
    func begin(_ step: EncryptionManager.Conversion.Step) {
        change(to: EncryptionManager.Conversion(step: step, fraction: 0))
    }

    /// How much of the current step is done, 0 to 1.
    func report(_ fraction: Double) {
        lock.lock()
        let step = current.step
        lock.unlock()
        change(to: EncryptionManager.Conversion(step: step, fraction: (fraction * 100).rounded(.down) / 100))
    }

    private func change(to next: EncryptionManager.Conversion) {
        lock.lock()
        let isNew = next != current
        current = next
        lock.unlock()
        if isNew { onChange(next) }
    }
}
