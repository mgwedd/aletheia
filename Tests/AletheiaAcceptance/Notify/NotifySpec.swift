import XCTest

final class NotifySpec: AcceptanceCase {
    func test_NOTIFY_01() async throws {
        try pending("Transcription runs through the concrete Integrations notifier and Whisper with no injection seam; the permission prompt is an OS dialog that needs a UI driver")
    }

    func test_NOTIFY_02() async throws {
        let shown = when.transcriptionFinishes(for: "Jane Doe")

        then(shown).isTitled(Copy.notifyTranscriptReady)
        then(shown).namesNoPatient("Jane Doe")
    }

    func test_NOTIFY_03() async throws {
        let shown = when.transcriptionOfSilenceFinishes(for: "Jane Doe")

        then(shown).isTitled(Copy.notifyNeedsAttention)
    }

    func test_NOTIFY_04() async throws {
        let shown = when.noteIsGenerated(for: "Jane Doe")

        then(shown).isTitled(Copy.notifySummaryReady)
    }

    func test_NOTIFY_05() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        try given.exportSession(for: jane)

        let shown = try await when.exportFinishes()

        then(shown).isTitled(Copy.notifyExportReady)
        then(shown).namesNoPatient("Jane Doe")
    }

    func test_NOTIFY_06() async throws {
        given.appIsUnlocked()
        given.showPatientNamesInNotifications(true)

        let shown = when.transcriptionFinishes(for: "Jane Doe")

        then(shown).namesPatientInFull("Jane Doe")
    }

    func test_NOTIFY_07() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        try given.exportSession(for: jane)

        let shown = try await when.everyNotificationIsShown(for: "Jane Doe")

        then(shown).namePatientNowhere("Jane Doe")
    }

    func test_NOTIFY_08() async throws {
        addTeardownBlock { @MainActor in self.given.appIsUnlocked() }
        given.showPatientNamesInNotifications(true)
        given.appIsLocked()

        let shown = when.transcriptionFinishes(for: "Jane Doe")

        then([shown]).namePatientNowhere("Jane Doe")
    }

    func test_NOTIFY_09() async throws {
        let bench = try given.recordingBench()
        defer { bench.cleanUp() }
        let visit = try await given.aPatientWithASession(named: "Jane Doe")
        await when.pressRecord(on: bench, visit)

        when.recordInSilence(on: bench, seconds: 89)
        then(bench).warnsOfNothing()

        when.recordInSilence(on: bench, seconds: 60)
        then(bench).notifiedOnceEach([Copy.notifyNoCallAudio, Copy.notifyNoMicrophoneSound])
        then(bench.notifications).namePatientNowhere("Jane Doe")
        then(bench).warnsAlikeInMainWindowAndMenuBar(count: 2)

        when.hearSound(on: bench, mic: 0.3, call: 0.3)
        then(bench).warnsOfNothing()
    }

    func test_NOTIFY_10() async throws {
        let bench = try given.recordingBench()
        defer { bench.cleanUp() }
        var visit = try await given.aPatientWithASession(named: "Jane Doe")

        for _ in 1...5 {
            await when.recordASession(on: bench, visit, withCallAudio: false)
            visit = try given.anotherSession(for: visit)
        }
        let fiveNotices = Array(repeating: Copy.notifyNoCallAudio, count: 5)
        then(bench).notifiedOnceEach(fiveNotices)

        await when.recordASession(on: bench, visit, withCallAudio: false)
        then(bench).notifiedOnceEach(fiveNotices)
        then(bench).warnsAlikeInMainWindowAndMenuBar(count: 1)

        visit = try given.anotherSession(for: visit)
        await when.recordASession(on: bench, visit, withCallAudio: true)
        visit = try given.anotherSession(for: visit)
        await when.recordASession(on: bench, visit, withCallAudio: false)
        then(bench).notifiedOnceEach(fiveNotices + [Copy.notifyNoCallAudio])
    }
}
