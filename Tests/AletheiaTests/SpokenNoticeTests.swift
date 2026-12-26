#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import Aletheia

/// What VoiceOver is told when something on screen changes by itself.
@MainActor
final class SpokenNoticeTests: XCTestCase {
    private var heard: [String] = []
    private var window: NSWindow!

    override func setUp() async throws {
        heard = []
        SpokenNotice.heard = { [weak self] in self?.heard.append($0) }
        window = TestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    }

    override func tearDown() async throws {
        SpokenNotice.heard = nil
        window.orderOut(nil)
        window = nil
    }

    private func show(_ view: some View) {
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        settle()
    }

    private func settle() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    private final class Line: ObservableObject { @Published var text: String? }

    private struct Host: View {
        @ObservedObject var line: Line
        var body: some View { Text("Line").spoken(line.text) }
    }

    func testALineIsSpokenWhenItAppearsAndWhenItChanges() {
        let line = Line()
        show(Host(line: line))
        XCTAssertEqual(heard, [], "nothing to say yet")
        line.text = "First"
        settle()
        line.text = "First"
        settle()
        XCTAssertEqual(heard, ["First"], "said once")
        line.text = "Second"
        settle()
        line.text = nil
        settle()
        XCTAssertEqual(heard, ["First", "Second"])
    }

    private final class Cover: ObservableObject { @Published var isUp = true }

    private struct CoveredHost: View {
        @ObservedObject var cover: Cover
        @ObservedObject var line: Line
        var body: some View {
            Text("Line").spoken(line.text).environment(\.isPatientContentCovered, cover.isUp)
        }
    }

    func testALineBehindALockCoverIsSpokenOnceItLifts() {
        let cover = Cover()
        let line = Line()
        line.text = "First"
        show(CoveredHost(cover: cover, line: line))
        XCTAssertEqual(heard, [], "nothing is said from behind the lock")
        cover.isUp = false
        settle()
        XCTAssertEqual(heard, ["First"])
        cover.isUp = true
        settle()
        cover.isUp = false
        settle()
        XCTAssertEqual(heard, ["First"], "said once, not after every unlock")
    }

    func testLinesPostedTogetherAreSpokenAsOne() {
        XCTAssertEqual(SpokenNotice.together(["Recording started"]), "Recording started")
        XCTAssertEqual(SpokenNotice.together(["Recording started", "Storage is low."]), "Recording started. Storage is low.")
        XCTAssertEqual(SpokenNotice.together([]), "")
    }

    /// The last check's answer stays on the screen; opening Settings doesn't say it again.
    func testAnUpdateCheckIsSpokenByThePressAndNotByTheLine() throws {
        let settings = try source("Sources/App/Views/SettingsView.swift")
        XCTAssertTrue(settings.contains("if let status = updateService.manualCheckResult?.statusText { SpokenNotice.post(status) }"))
        XCTAssertFalse(settings.contains(".spoken(status)"))
    }

    func testAProblemWithTheRecordingIsSpokenAsItsStripAppears() {
        show(SecurityAlertStrip(message: SecurityAlert.recordingNotSaving.message, onDismiss: {}))
        XCTAssertEqual(heard, [SecurityAlert.recordingNotSaving.message])
    }

    func testAFailedSaveIsSpoken() throws {
        show(SaveFailureStrip(subject: "note", showDoctorButton: false, onOpenDoctor: {}, onDismiss: {}))
        XCTAssertEqual(heard.count, 1)
        XCTAssertTrue(try XCTUnwrap(heard.first).hasPrefix("Couldn't save your note."))
    }

    func testSetAsideRecordingsAreSpoken() {
        show(SetAsideRecordingsStrip(count: 2, onReview: {}))
        XCTAssertEqual(heard, [SetAsideRecordings.warningText(count: 2)])
    }

    // MARK: Ask

    private final class Conversation: ObservableObject {
        @Published var messages: [ChatMessage] = []
        @Published var isSending = false
    }

    private struct AskHost: View {
        @ObservedObject var chat: Conversation
        var body: some View {
            ChatPaneView(title: "this session", messages: $chat.messages, isSending: chat.isSending, onSend: { _ in })
        }
    }

    func testAnAnswerIsSaidToBeFinishedOnceTheModelIsDone() {
        let chat = Conversation()
        chat.messages = [ChatMessage(role: .user, text: "Earlier"), ChatMessage(role: .assistant, text: "Reply")]
        show(AskHost(chat: chat))
        XCTAssertEqual(heard, [], "opening a chat says nothing")
        chat.messages.append(ChatMessage(role: .user, text: "And now?"))
        chat.isSending = true
        settle()
        chat.messages.append(ChatMessage(role: .assistant, text: "Now this."))
        settle()
        XCTAssertEqual(heard, [], "still writing")
        chat.isSending = false
        settle()
        XCTAssertEqual(heard, ["Answer finished"])
    }

    /// A question taken back while it waited leaves the answer before it last.
    func testAnAnswerFromBeforeIsNotSaidToBeFinished() {
        let chat = Conversation()
        chat.messages = [ChatMessage(role: .user, text: "Earlier"), ChatMessage(role: .assistant, text: "Reply")]
        show(AskHost(chat: chat))
        chat.messages.append(ChatMessage(role: .user, text: "And now?"))
        chat.isSending = true
        settle()
        chat.messages.removeLast()
        chat.isSending = false
        settle()
        XCTAssertEqual(heard, [])
    }

    func testNothingIsSaidWhenNoAnswerCame() {
        XCTAssertNil(ChatWords.spokenWhenDone(endingWith: .user))
        XCTAssertNil(ChatWords.spokenWhenDone(endingWith: nil))
        XCTAssertEqual(ChatWords.spokenWhenDone(endingWith: .summary), "Conversation compacted")
    }

    // MARK: The locked folder

    private final class Lock: ObservableObject { @Published var isOn = true }

    private struct PassphraseHost: View {
        @ObservedObject var lock: Lock
        @State private var passphrase = ""
        var body: some View {
            ThemeSecureField(label: "Passphrase", text: $passphrase, takesFocus: true)
                .disabled(lock.isOn)
                .frame(width: 300)
        }
    }

    func testThePassphraseFieldTakesTheCursorOnceTheAppLockLifts() throws {
        try XCTSkipIf(TestHost.runsInBackground(), "the test host runs in the background; CI runs this in the foreground")
        let lock = Lock()
        window.contentView = NSHostingView(rootView: PassphraseHost(lock: lock))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        settle()
        try XCTSkipUnless(window.isKeyWindow, "the test window can't become key while another app is frontmost")
        XCTAssertFalse(window.firstResponder is NSTextView, "nothing is typed behind the lock")
        lock.isOn = false
        let deadline = Date().addingTimeInterval(2)
        while !(window.firstResponder is NSTextView), Date() < deadline { settle() }
        XCTAssertTrue(window.firstResponder is NSTextView, "first responder: \(String(describing: window.firstResponder))")
    }

    func testTheUnlockScreenSpeaksEveryRefusal() throws {
        let unlock = try source("Sources/App/Views/FolderUnlockView.swift")
        XCTAssertTrue(unlock.contains("takesFocus: true"))
        XCTAssertEqual(unlock.components(separatedBy: "show(failureMessage(for: error))").count - 1, 2, "passphrase and recovery key")
        XCTAssertTrue(unlock.contains("SpokenNotice.post(message)"))
    }

    // MARK: Recording and transcription

    /// A pause is lifted while a Stop is still saving the files; that is not a resume.
    func testStoppingAPausedRecordingIsSaidOnce() async {
        let recorder = SessionRecorder()
        var moments: [RecordingMoment] = []
        recorder.onMoment = { moments.append($0) }
        recorder.pause()
        recorder.resume()
        XCTAssertEqual(moments, [], "nothing is recording")
        recorder.beginSimulatedRecordingForTesting()
        recorder.pause()
        await recorder.stop()
        XCTAssertEqual(moments, [.started, .paused, .stopped])
    }

    func testHowATranscriptionEndedIsSaidUnlessItWasCancelled() {
        XCTAssertEqual(TranscriptionOutcome.completed.spoken, "Transcript ready")
        XCTAssertEqual(TranscriptionOutcome.completedOneSided(notice: "Only you.").spoken, "Transcript ready. Only you.")
        XCTAssertEqual(TranscriptionOutcome.completedAudioKept(notice: "Still on disk.").spoken, "Transcript ready. Still on disk.")
        XCTAssertEqual(TranscriptionOutcome.blank(notice: "No speech was detected.").spoken, "No speech was detected.")
        XCTAssertEqual(TranscriptionOutcome.failed(message: "No model").spoken, "Transcription needs attention")
        XCTAssertNil(TranscriptionOutcome.cancelled.spoken)
    }

    /// The recorder, the transcriber and the lock are wired to speak in one place,
    /// so nothing depends on a window being open.
    func testTheAppSpeaksForTheRecorderTheTranscriberAndTheLock() throws {
        let app = try source("Sources/App/AletheiaApp.swift")
        XCTAssertTrue(app.contains("recorder.onMoment = { SpokenNotice.post($0.spoken) }"))
        XCTAssertTrue(app.contains("transcription.onEnded = { if let words = $0.spoken { SpokenNotice.post(words) } }"))
        XCTAssertTrue(app.contains("SpokenNotice.post(MenuBarPanel.Strings.locked)"))
        XCTAssertTrue(app.contains("SpokenNotice.post(reason)"))
        XCTAssertTrue(app.contains("MenuBarExtra(MenuBarPanel.iconName("))
    }

    private func source(_ path: String) throws -> String {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
    }
}
#endif
