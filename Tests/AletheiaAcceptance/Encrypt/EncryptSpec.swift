import XCTest

final class EncryptSpec: AcceptanceCase {
    private let secret = "panic attacks since March"

    func test_ENCRYPT_01() async throws {
        given.buildIs(.release)
        then(when.lookForEncryptionControls()).offersNone()

        given.buildIs(.dev)
        then(when.lookForEncryptionControls()).offersEncryption()
    }

    func test_ENCRYPT_02() async throws {
        then(await when.typePassphrase("short pass")).keepsContinueDisabled()
        then(await when.typePassphrase("abc")).readsWeak()
    }

    func test_ENCRYPT_03() async throws {
        let step = try when.reachTheRecoveryKeyStep()

        then(step).shows24Words()
        then(step).copyWordsKeepsThemOffClipboardManagers()
        then(step).savesThePDFOutsideTheDataFolderOnly()
    }

    func test_ENCRYPT_04() async throws {
        try pending("the two acknowledgement boxes are private view state; needs a UI driver")
    }

    func test_ENCRYPT_05() async throws {
        let session = try await given.aSession(withSecret: secret)
        then(try when.openFilesInTerminal(of: session)).showsReadableContent()

        try await when.turnOnEncryption()

        let folder = try when.openFilesInTerminal(of: session)
        then(folder).showsNoReadableContent()
        then(folder).keepsFolderNamesReadable()
    }

    func test_ENCRYPT_06() async throws {
        try await given.aSession(withSecret: secret)
        try await given.encryptionOn()
        given.unlockAutomaticallyOnThisMacIsOff()

        let reopened = when.reopen()

        then(reopened).asksForThePassphrase()
        then(reopened).showsNoPatients()

        when.enterPassphrase(EncryptionFixtures.passphrase, in: reopened)

        then(reopened).showsPatients(["Jane Doe"])
    }

    func test_ENCRYPT_07() async throws {
        try await given.aSession(withSecret: secret)
        try await given.encryptionOn()
        given.unlockAutomaticallyOnThisMacIsOff()
        _ = when.reopen()

        let attempts = when.enterWrongPassphrase(times: 5)

        then(attempts).saysItDidntUnlockTheData()
        then(attempts).addsAWait()
    }

    func test_ENCRYPT_08() async throws {
        let session = try await given.aSession(withSecret: secret)
        let recoveryKey = try await given.encryptionOn()

        let change = try when.changePassphrase(
            to: "a different long passphrase", recoveryKey: recoveryKey, seeded: session)

        then(change).asksForTheCurrentPassphrase()
        then(change).opensWithOnlyTheNewPassphrase()
        then(change).keepsTheRecoveryKeyWorking()
    }

    func test_ENCRYPT_09() async throws {
        let session = try await given.aSession(withSecret: secret)
        try await given.encryptionOn()

        let off = try await when.turnOffEncryption(seeded: session)

        then(off).keptTheKeyWhileAFileCouldNotBeDecrypted()
        then(off).decryptedEverythingBeforeRemovingTheKey()
    }

    func test_ENCRYPT_10() async throws {
        let session = try await given.aSession(withSecret: secret)
        try await given.encryptionOn()

        let stopped = try await when.stopRecordingAfterTheFolderLocked(of: session)

        then(stopped).keepsTheAudioOutOfTheSessionFolder()
        then(stopped).doesNotStartTranscription()

        let reopened = try when.reopenAndEnterThePassphrase(after: stopped)

        then(reopened).addsTheAudioToTheSession()
    }

    func test_ENCRYPT_11() async throws {
        let session = try await given.aSession(withSecret: secret)
        try await given.encryptionOn()

        let attempt = try await when.turnOffEncryptionDuringARecording(of: session)

        then(attempt).isRefusedWhileRecording()
        then(attempt).staysEncrypted()
        then(attempt).goesThroughOnceTheRecordingEnded()
    }

    func test_ENCRYPT_12() async throws {
        let recoveryKey = try await given.encryptionOn()
        given.unlockAutomaticallyOnThisMacIsOff()

        let cancelled = await when.addAWayIn(touchIDSucceeds: false)
        then(cancelled).askedForTouchIDEachTime()
        then(cancelled).changedNothing(keeping: recoveryKey)

        let confirmed = await when.addAWayIn(touchIDSucceeds: true)
        then(confirmed).askedForTouchIDEachTime()
        then(confirmed).madeBothChanges(replacing: recoveryKey)
    }

    func test_ENCRYPT_13() async throws {
        let session = try await given.aSession(withSecret: secret)
        try await given.encryptionOn()

        let meanwhile = try await when.workWhileEncryptionIsTurnedOff(with: session)

        then(meanwhile).coversTheWindowsWithTheProgress()
        then(meanwhile).refusesEverythingElse()
        then(meanwhile).opensTheFolderAgainOnceItHasFinished(showing: ["Jane Doe"])
    }
}

extension Then where Subject == TurningOff {
    func coversTheWindowsWithTheProgress() {
        expect(subject.coveredByTheConversion, "expected the conversion to cover the windows while the files are decrypted")
        expect(subject.progressShown != nil, "expected it to show how far it has come")
        expect(subject.patientsShown.isEmpty, "expected no patient meanwhile, found \(subject.patientsShown)")
    }

    func refusesEverythingElse() {
        expectEqual(subject.recordingRefusal, Copy.waitForTheConversion, "the refusal of a recording")
        expectEqual(subject.backupRefusal, Copy.waitForTheConversion, "the refusal of a backup")
        expectEqual(subject.refusalOfANewSession, Copy.waitForTheConversion, "the refusal of a new session")
        expectEqual(subject.refusalOfASecondOne, Copy.waitForTheConversion, "the refusal of a second Turn Off")
    }

    func opensTheFolderAgainOnceItHasFinished(showing names: [String]) {
        expect(subject.offAfterwards, "expected encryption to be off")
        expectEqual(subject.patientsAfterwards, names, "the patients once it has finished")
    }
}

extension Then where Subject == AddedWayIn {
    func askedForTouchIDEachTime() {
        expectEqual(subject.prompts, 2, "Touch ID prompts, one per change")
    }

    func changedNothing(keeping recoveryKey: String) {
        expect(!subject.keyKeptOnThisMac, "expected the key not to be kept on this Mac after cancelling")
        expect(subject.opens(recoveryKey), "expected the recovery key to keep working after cancelling")
    }

    func madeBothChanges(replacing recoveryKey: String) {
        expect(subject.keyKeptOnThisMac, "expected the key to be kept on this Mac")
        expect(!subject.opens(recoveryKey), "expected the earlier recovery key to stop working")
    }
}

extension Then where Subject == TurnedOffDuringRecording {
    func isRefusedWhileRecording() {
        expect((subject.refusal ?? "").hasPrefix(Copy.waitForTheRecording),
               "expected Turn Off to be refused during a recording, found \(String(describing: subject.refusal))")
    }

    func staysEncrypted() {
        expect(!subject.secretReadableAfterRefusal, "expected nothing to be decrypted by a refused Turn Off")
        expect(subject.keyKeptAfterRefusal, "expected the key to be kept")
    }

    func goesThroughOnceTheRecordingEnded() {
        expect(subject.offAfterTheRecording, "expected Turn Off to work once the recording ended")
    }
}
