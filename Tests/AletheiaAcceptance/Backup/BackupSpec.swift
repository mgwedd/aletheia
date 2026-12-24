import XCTest

final class BackupSpec: AcceptanceCase {
    func test_BACKUP_01() async throws {
        given.buildIs(.release)
        then(when.lookAtBackupProtection()).leavesFolderOutOfBackupsByDefault()
    }

    func test_BACKUP_02() async throws {
        given.buildIs(.release)
        when.keepDataOutOfBackups(false)
        then(when.lookAtBackupProtection()).leavesFolderInBackups()

        when.keepDataOutOfBackups(true)
        then(when.lookAtBackupProtection()).leavesFolderOutOfBackups()
    }

    func test_BACKUP_03() async throws {
        try pending("Show backups folder in Finder is a button action inside SettingsView that calls NSWorkspace; no seam to observe it without a UI driver")
    }

    func test_BACKUP_04() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        try await given.sessions(1, for: jane)

        let snapshots = try when.deletePatientAndLookAtSnapshots(jane)

        then(snapshots).holdsASnapshotTakenBeforeTheDelete()
    }

    func test_BACKUP_05() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        try given.sessionOnFile(for: jane, transcript: "Therapist: hello.", note: "Opening note.", comment: "Follow up")
        try given.folderWrittenByOlderVersion(patient: jane)

        let opened = when.openDataFolder()

        then(opened).wasUpgradedInPlace()
        then(try when.lookAtRecords(of: jane)).isIntact(
            patient: "Jane Doe", transcript: "Therapist: hello.", note: "Opening note.", comment: "Follow up")
    }

    func test_BACKUP_06() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        try given.sessionOnFile(for: jane, transcript: "Therapist: hello.")
        try given.folderWrittenByNewerVersion()

        let opened = when.openDataFolder()

        then(opened).askedForANewerApp()
        then(opened).leftFilesUntouched()

        let after = when.closeTheAlertAndAddRecords(to: opened, sessionFor: jane)
        then(after).askedForANewerApp()
        then(after).leftFilesUntouched()
        then(after).addedNoFiles()
    }

    func test_BACKUP_07() async throws {
        let healthy = try await given.patient(named: "Sam Lee")
        let broken = try await given.patient(named: "Jane Doe")
        try given.sessionOnFile(for: healthy, transcript: "Therapist: hello.")
        let damaged = try given.corruptRecord(of: broken)

        given.appRelaunched()

        let footer = try when.lookAtUnreadableFooter(healthy: healthy)
        then(footer).saysOneRecordCouldntBeRead()
        then(footer).opensEverythingElse("Sam Lee", transcript: "Therapist: hello.")
        then(damaged).isLeftUntouched()
    }

    func test_BACKUP_08() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        try given.sessionOnFile(for: jane, transcript: "zebra-marker-transcript", note: "zebra-marker-note", comment: "zebra-marker-comment")

        let result = try await when.backUpNowToAnotherFolder(containingSecret: "zebra-marker")

        then(result).wroteAnArchive()
        then(result).holdsNoReadableSessionText()
    }

    func test_BACKUP_09() async throws {
        try pending("restoring a backup archive isn't built yet (BAK-010); there is no restore path to drive")
    }

    func test_BACKUP_10() async throws {
        let jane = try await given.patient(named: "Jane Doe")
        let session = try given.session(for: jane, privateNote: "Watch my own reaction.", asked: "How was sleep?")
        try given.databaseCannotBeOpened()

        let screen = when.open(session)
        when.write("Ask the supervisor.", inMyNotesOn: screen)
        when.ask("What's in my notes?", on: screen)

        try when.freeTheDatabaseAndTryAgain(on: screen)

        then(screen).privateNoteReads(["Watch my own reaction.", "Ask the supervisor."])
        then(screen).conversationHolds(["How was sleep?", "What's in my notes?"])

        when.write("Bring it up in March.", inMyNotesOn: screen)
        then(screen).privateNoteReads(["Watch my own reaction.", "Ask the supervisor.", "Bring it up in March."])
    }
}
