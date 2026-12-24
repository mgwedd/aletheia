import SwiftUI

private struct LockGenerationKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    /// How many times the app lock has engaged. Set by the lock cover of each
    /// window, so every sheet presented from that window sees it.
    var lockGeneration: Int {
        get { self[LockGenerationKey.self] }
        set { self[LockGenerationKey.self] = newValue }
    }
}

private struct PatientContentCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the app lock, the passphrase cover or the missing-keystore cover
    /// is over this window. Set by the window's lock cover.
    var isPatientContentCovered: Bool {
        get { self[PatientContentCoveredKey.self] }
        set { self[PatientContentCoveredKey.self] = newValue }
    }
}

private struct PatientWindowTitle: ViewModifier {
    @Environment(\.isPatientContentCovered) private var isCovered
    let title: String

    func body(content: Content) -> some View {
        content.navigationTitle(LockCoverPolicy.windowTitle(title, isCovered: isCovered))
    }
}

private struct DismissOnLock: ViewModifier {
    @Environment(\.lockGeneration) private var generation
    @State private var shownGeneration: Int?
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { shownGeneration = generation }
            .onChange(of: generation) { _, current in
                guard let shown = shownGeneration,
                      LockSheetPolicy.shouldDismiss(presentedGeneration: shown, currentGeneration: current)
                else { return }
                shownGeneration = current
                action()
            }
    }
}

extension View {
    /// The window's title where it names a patient or a session: the app's name
    /// while a lock cover is up. Use it instead of `navigationTitle`.
    func patientWindowTitle(_ title: String) -> some View {
        modifier(PatientWindowTitle(title: title))
    }

    /// Runs `action` when the app locks, for the view that owns sheets: it resets
    /// the flags that present them, so they close and do not return on unlock.
    func dismissOnLock(_ action: @escaping () -> Void) -> some View {
        modifier(DismissOnLock(action: action))
    }
}
