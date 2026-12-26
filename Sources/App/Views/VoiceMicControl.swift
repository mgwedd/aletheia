import SwiftUI
import AppKit

/// The round mic at the trailing edge of the chat composer: press and hold to
/// dictate, release to stop. VoiceOver's press and Space, which can't hold it,
/// start it and stop it in turn. Draws nothing at all when on-device recognition
/// isn't available, permission was refused, a reply is being sent, or a
/// session is being recorded (`VoiceInputPolicy.showsMic`).
struct VoiceMicControl: View {
    static let accessibilityIdentifier = "chat.voice.mic"
    static let tooltip = "Press and hold to record"
    /// What VoiceOver calls it, which is what a press does.
    static func accessibilityName(isRecording: Bool) -> String { isRecording ? "Stop dictating" : "Dictate" }
    static let accessibilityHelp = "Press once to start and again to stop. Recognized on this Mac."

    @Binding var draft: String
    var isSending: Bool
    var isSessionRecording: Bool
    /// Changes when the draft is sent, so a late result can't refill the box.
    var resetToken: Int
    /// Told whether this Mac can dictate at all (it may still be hidden for a
    /// send or a recording), so the box can keep room for it.
    var onAvailableChange: (Bool) -> Void = { _ in }

    @StateObject private var dictation: VoiceDictation
    @Environment(\.isPatientContentCovered) private var isCovered
    @State private var isPressed = false
    @State private var escMonitor: Any?

    init(
        draft: Binding<String>,
        isSending: Bool,
        isSessionRecording: Bool,
        resetToken: Int,
        input: VoiceInput?,
        onAvailableChange: @escaping (Bool) -> Void = { _ in }
    ) {
        _draft = draft
        self.isSending = isSending
        self.isSessionRecording = isSessionRecording
        self.resetToken = resetToken
        self.onAvailableChange = onAvailableChange
        // Evaluated once, when the view first appears.
        _dictation = StateObject(wrappedValue: VoiceDictation(input: input ?? SpeechVoiceInput()))
    }

    var body: some View {
        let shown = dictation.showsMic(isSending: isSending, isSessionRecording: isSessionRecording)
        let available = dictation.showsMic(isSending: false, isSessionRecording: false)
        return Group {
            if shown {
                MicButtonFace(isRecording: dictation.isRecording)
                    .background(VoiceMicMarker())
                    .gesture(hold)
                    .help(Self.tooltip)
                    .accessibilityElement()
                    .accessibilityLabel(Self.accessibilityName(isRecording: dictation.isRecording))
                    .accessibilityHint(Text(Self.accessibilityHelp))
                    .accessibilityIdentifier(Self.accessibilityIdentifier)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggle() }
                    // Reached with Tab while keyboard navigation is on, as a button is.
                    .focusable(interactions: .activate)
                    .onKeyPress(.space, phases: .down) { _ in
                        toggle()
                        return .handled
                    }
            }
        }
        .onChange(of: available, initial: true) { _, now in onAvailableChange(now) }
        .onChange(of: dictation.isRecording) { _, recording in
            recording ? installEscMonitor() : removeEscMonitor()
        }
        .onChange(of: resetToken) { _, _ in dictation.detach() }
        .onChange(of: isSending) { _, sending in if sending { dictation.detach() } }
        .onChange(of: isSessionRecording) { _, recording in if recording { dictation.detach() } }
        .onChange(of: draft) { _, text in dictation.draftChanged(to: text) }
        // Started with one press, nobody holds the button: the microphone goes off
        // when the app locks or the user turns to another app. The words so far stay.
        .onChange(of: isCovered) { _, covered in if covered { dictation.release() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            dictation.release()
        }
        .onDisappear {
            dictation.detach()
            removeEscMonitor()
        }
    }

    /// Down starts, up stops. A zero-distance drag reports both.
    private var hold: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard !isPressed else { return }
                isPressed = true
                let current = draft
                Task {
                    await dictation.press(currentDraft: current) { draft = $0 }
                    // Released while permission was being asked or the engine started.
                    if !isPressed { dictation.release() }
                }
            }
            .onEnded { _ in
                isPressed = false
                dictation.release()
            }
    }

    private func toggle() {
        guard !isPressed else { return }
        let current = draft
        Task { await dictation.toggle(currentDraft: current) { draft = $0 } }
    }

    private func installEscMonitor() {
        guard escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard VoiceInputPolicy.isCancelKey(keyCode: event.keyCode) else { return event }
            dictation.cancel()
            return nil
        }
    }

    private func removeEscMonitor() {
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        escMonitor = nil
    }
}

/// The mic's look: a plain glyph in a 28pt hit area, muted until hovered;
/// while held, the recording tint with a soft pulse behind it.
private struct MicButtonFace: View {
    let isRecording: Bool
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { QuietUI.reducesMotion(systemReduceMotion) }
    @State private var isHovered = false
    @State private var pulse = false

    var body: some View {
        let side: CGFloat = 28
        ZStack {
            if isRecording {
                Circle()
                    .fill(Theme.recordingTint.color)
                    .frame(width: side, height: side)
                    .scaleEffect(pulse ? 1.4 : 1)
                    .opacity(pulse ? 0 : 0.9)
            }
            Image(systemName: isRecording ? "mic.fill" : "mic")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(isRecording ? Theme.recordingFill.color : (isHovered ? Theme.text.color : Theme.muted.color))
        }
        .frame(width: side, height: side)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isRecording)
        .onChange(of: isRecording, initial: true) { _, recording in
            guard recording, !reduceMotion else { pulse = false; return }
            pulse = false
            withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { pulse = true }
        }
    }
}

/// An empty AppKit view behind the mic, so a hosted-view test can tell whether
/// the mic is in the hierarchy (SwiftUI's own nodes aren't visible to AppKit).
final class VoiceMicMarkerView: NSView {}

private struct VoiceMicMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> VoiceMicMarkerView { VoiceMicMarkerView() }
    func updateNSView(_ view: VoiceMicMarkerView, context: Context) {}
}
