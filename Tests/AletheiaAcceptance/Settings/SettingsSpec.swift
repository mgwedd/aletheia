import XCTest

final class SettingsSpec: AcceptanceCase {
    func test_SETTINGS_01() async throws {
        given.buildIs(.release)

        then(when.openSettings())
            .listsPanes(["General", "AI and models", "Note format", "Backups", "Security", "License key", "Licenses"])
        try pending("UI driver: ⌘, opening the Settings window")
    }

    func test_SETTINGS_02() async throws {
        let row = try when.chooseDataFolderThenRelaunch()

        then(row).showsPathAndChoose()
        then(row).isStillInUseAfterRelaunch()
    }

    func test_SETTINGS_03() async throws {
        then(when.chooseAppearance(.light)).appliedAtOnce(.light)
        then(when.chooseAppearance(.light)).staysAfterRelaunch(.light)
        then(when.chooseAppearance(.dark)).appliedAtOnce(.dark)
        then(when.chooseAppearance(.dark)).staysAfterRelaunch(.dark)
    }

    func test_SETTINGS_04() async throws {
        then(when.lookAtDefaults()).areTheFreshInstallDefaults()
    }

    func test_SETTINGS_05() async throws {
        then(try await when.downloadSpeechModel()).barFilled()
        then(try await when.askForTheSpeechModelFromTwoScreens()).downloadedItOnce()
    }

    func test_SETTINGS_06() async throws {
        let picker = when.lookAtEnginePicker()

        then(picker).offersOnly([Copy.automaticEngine, Copy.builtInEngine])
        then(picker).isHidden()
        then(picker).keepsAppleIntelligenceOff()
    }

    func test_SETTINGS_07() async throws {
        then(when.pickBuiltInModels()).eachShowsALicenseLink()
        then(when.lookAtModelCards()).showTheLicenseLinkBeforeTheDownload()
    }

    func test_SETTINGS_08() async throws {
        then(when.downloadStatusLabels(atProgress: [0.4, 1.0])).read([Copy.downloadingModel, Copy.verifyingModel])
    }

    func test_SETTINGS_09() async throws {
        then(when.addRiskPhrase("wants to disappear")).lists("wants to disappear")
        then(when.lookAtRiskPhrases()).isCustomised()
        then(when.removeRiskPhrase("wants to disappear")).doesNotList("wants to disappear")
        then(when.resetRiskPhrases()).isTheDefaultList()
        then(when.askToResetRiskPhrases()).asksBeforeReplacingTheList()
    }

    func test_SETTINGS_10() async throws {
        then(when.setNoteFormat("SOAP note", noteDepth: "Detailed", comments: false, background: false))
            .keeps("SOAP note", noteDepth: "Detailed", comments: false, background: false)
    }

    func test_SETTINGS_11() async throws {
        then(when.turnOnRecordingDiagnostics()).wasTurnedOn("Show recording diagnostics")
        then(when.openRecordingPane()).gainsADiagnosticsReadout()
    }

    func test_SETTINGS_12() async throws {
        then(when.lookAtLegal()).holdsTermsAndNotices()
    }

    func test_SETTINGS_13() async throws {
        then(when.chooseDataFolderInICloudDrive()).wasRefused(saying: Copy.staysOnThisMac)
        then(when.chooseDataFolderInCloudSyncedFolder()).wasRefused(saying: Copy.staysOnThisMac)
    }

    func test_SETTINGS_22() async throws {
        given.aSessionIsBeingRecorded()
        then(when.chooseAnotherDataFolder()).wasRefused(saying: Copy.sessionStillBusy)
        then(await when.restoreABackup()).wasRefused(saying: Copy.sessionStillBusy)

        given.theRecordingHasFinished()
        then(when.chooseAnotherDataFolder()).isInUse()
    }

    func test_SETTINGS_14() async throws {
        let move = try when.moveSyncedFolderToThisMac()

        then(move).offersToCopyAndVerify()
    }

    func test_SETTINGS_15() async throws {
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 16))
            .offersMedicalModels(Copy.medGemma4B)
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 16))
            .doesNotOffer(Copy.apertus8B)
        let kept = when.openHavingChosen(Copy.apertus8B, onMacWithMemoryGB: 16, downloaded: [Copy.apertus8B])
        then(kept).keeps(Copy.apertus8B)
        then(kept).stillOffers(Copy.apertus8B)
        let gone = when.openHavingChosen(Copy.apertus8B, onMacWithMemoryGB: 16, downloaded: [])
        then(gone).keeps(Copy.medGemma4B)
        then(gone).doesNotOffer(Copy.apertus8B)
        then(when.openHavingChosen(Copy.apertus8B, onMacWithMemoryGB: 16, downloaded: [Copy.llama8B]))
            .keeps(Copy.llama8B)
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 16))
            .doesNotOffer(Copy.medGemma27B)
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 32))
            .offersMedicalModels(Copy.medGemma27B)
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 48))
            .offersMedicalModels(Copy.medGemma27B)
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 64, appleSilicon: false))
            .doesNotOffer(Copy.medGemma27B)
        for memoryGB in [8, 16, 32, 48, 64, 128] {
            then(when.lookAtBuiltInModels(onMacWithMemoryGB: memoryGB)).startsOn(Copy.medGemma4B)
        }
        then(when.lookAtBuiltInModels(onMacWithMemoryGB: 64, appleSilicon: false)).startsOn(Copy.medGemma4B)
        then(when.lookAtMedicalModelLicenses())
            .usesTerms(medGemmaTerms: Copy.healthAIFoundationsTerms)
    }

    func test_SETTINGS_16() async throws {
        let afterUpdate = when.openAfterUpdating(onMacWithMemoryGB: 16, downloaded: [Copy.llama8B])
        then(afterUpdate).keeps(Copy.llama8B)
        then(afterUpdate).stillOffers(Copy.medGemma4B)

        then(when.openAfterUpdating(onMacWithMemoryGB: 8, downloaded: [Copy.gemmaE2B])).keeps(Copy.gemmaE2B)
        then(when.openAfterUpdating(onMacWithMemoryGB: 16, downloaded: [])).selects(Copy.medGemma4B)
    }

    func test_SETTINGS_17() async throws {
        let failed = try await when.downloadSpeechModelThatFails()
        then(failed).saysWhy()
        then(failed).offersTryAgainAndReportABug()
        then(failed).tryAgainStartsTheDownloadAgain()
        then(failed).reportABugOpensTheBugForm()
    }

    func test_SETTINGS_18() async throws {
        for memoryGB in [8, 16, 32, 64] {
            let intel = when.setUpFresh(onIntelMac: true, memoryGB: memoryGB)
            then(intel).startsWithSpeechModel(Copy.baseSpeechModel)
            then(intel).startsWithEffort(Copy.fastEffort)
            then(intel).runsOnTheCPU()
            then(intel).readsAtMost(tokens: 8_192)
        }
        let appleSilicon = when.setUpFresh(onIntelMac: false, memoryGB: 16)
        then(appleSilicon).startsWithEffort(Copy.normalEffort)
        then(appleSilicon).runsOnTheGPU()
        then(appleSilicon).readsAtMost(tokens: 32_768)
    }

    func test_SETTINGS_19() async throws {
        let oldIntel = when.setUpFresh(onIntelMac: true, memoryGB: 8, withAVX2: false)
        then(oldIntel).saysItCannotRunSpeechOrTheAI()
        then(when.setUpFresh(onIntelMac: true, memoryGB: 8)).canRunSpeechAndTheAI()
        then(when.setUpFresh(onIntelMac: false, memoryGB: 16)).canRunSpeechAndTheAI()
    }

    func test_SETTINGS_20() async throws {
        then(when.setUpFresh(onIntelMac: true, memoryGB: 8)).leavesTheSummaryAfterRecordingOff()
        then(when.setUpFresh(onIntelMac: false, memoryGB: 16)).leavesTheSummaryAfterRecordingOff()
    }

    func test_SETTINGS_21() async throws {
        let choice = when.chooseFreeMemoryAfterThenRelaunch(Copy.fifteenMinutes)
        then(choice).offers([Copy.fiveMinutes, Copy.tenMinutes, Copy.fifteenMinutes])
        then(choice).startsAt(Copy.tenMinutes)
        then(choice).keepsTheChoiceAfterRelaunch()

        for timeout in [5, 10, 15] {
            then(when.leaveTheAppAlone(freeMemoryAfter: timeout, forMinutes: 60)).unloadsAFullTimeoutAfterLastNeeded()
        }
        then(when.leaveTheAppAlone(freeMemoryAfter: 10, forMinutes: 9)).keepsTheModelLoaded()

        let used = when.leaveTheAppAlone(freeMemoryAfter: 10, forMinutes: 60, touchesAt: [4, 9, 13])
        then(used).unloadsAFullTimeoutAfterLastNeeded()

        let longRecording = when.leaveTheAppAlone(freeMemoryAfter: 5, forMinutes: 90, busy: 0...45)
        then(longRecording).neverUnloadsWhileTheModelIsNeeded()
        then(longRecording).unloadsAFullTimeoutAfterLastNeeded()

        let longAnswer = when.leaveTheAppAlone(freeMemoryAfter: 5, forMinutes: 30, touchesAt: [1], busy: 2...20)
        then(longAnswer).neverUnloadsWhileTheModelIsNeeded()
        then(longAnswer).unloadsAFullTimeoutAfterLastNeeded()
    }

    func test_SETTINGS_23() async throws {
        for cancelled in [try await when.cancelTheSpeechModelDownload(), try await when.cancelTheAIModelDownload()] {
            then(cancelled).showsNoError()
            then(cancelled).leavesNothingBehind()
            then(cancelled).offersDownloadAgain()
        }
    }

    func test_SETTINGS_24() async throws {
        let continued = try await when.downloadAModelInTwoGoes()
        then(continued).continuedFromWhereItStopped()
        then(continued).usedOnlyTheWholeCheckedFile()
    }
}
