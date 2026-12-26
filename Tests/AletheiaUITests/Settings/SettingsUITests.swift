import XCTest

/// Built-in model choices in Settings > AI and models.
final class SettingsUITests: AcceptanceCase {
    func test_SETTINGS_15() {
        // A model chosen in an earlier version that is not on this Mac and can no
        // longer be downloaded: the default is selected instead.
        given.licensedAppWithMemory(gb: 16, model: Copy.apertus8BID)
        let paneGemma4B = when.openAIAndModelsSettings()
        then(paneGemma4B).showsSelectedModel(Copy.medGemma4BOption)
        then(paneGemma4B).showsLicense(Copy.healthAIFoundationsTerms)

        // The same choice with the model on this Mac stays.
        given.licensedAppWithMemory(gb: 16, model: Copy.apertus8BID, downloaded: [Copy.apertus8BID])
        let paneApertus = when.openAIAndModelsSettings()
        then(paneApertus).showsSelectedModel(Copy.apertus8BOption)
        then(paneApertus).showsLicense("Apache License 2.0")

        given.licensedAppWithMemory(gb: 32, model: Copy.medGemma27BID)
        let paneGemma27B = when.openAIAndModelsSettings()
        then(paneGemma27B).showsSelectedModel(Copy.medGemma27BOption)
        then(paneGemma27B).showsLicense(Copy.healthAIFoundationsTerms)
    }

    func test_SETTINGS_16_anUpdateKeepsTheDownloadedModel() {
        given.updatedAppWithMemory(gb: 16, downloaded: Copy.llama8BID)
        let pane = when.openAIAndModelsSettings()
        then(pane).showsSelectedModel(Copy.llama8BOption)
    }

    func test_SETTINGS_17() {
        given.licensedAppWhoseDownloadsFail()
        let pane = when.openAIAndModelsSettings()
        let alert = when.startADownload(on: pane)
        then(alert).offers(["Try Again", "Report a Bug"])
        let again = when.tryAgain(alert)
        then(again).offers(["Try Again", "Report a Bug"])
    }

    func test_SETTINGS_18() {
        given.freshInstallOnAnIntelMac()
        then(when.openSummaries()).summarizesTheSessionInParts()
        let ask = when.openAskTab()
        then(ask.effort).hasChosen("Fast")
        let pane = when.openAIAndModelsSettings()
        then(pane).showsSelectedSpeechModel(Copy.baseSpeechOption)
    }

    func test_SETTINGS_19() {
        given.anIntelMacWithoutAVX2()
        let pane = when.openAIAndModelsSettings()
        then(pane).saysThisMacCannotRunSpeechOrTheAI()
    }

    func test_SETTINGS_20_writingTheSummaryAfterRecordingStartsOffOnIntel() {
        given.freshInstallOnAnIntelMac()
        then(when.openGeneralSettings()).summarizeAfterRecordingIsOff()
    }

    func test_SETTINGS_20_writingTheSummaryAfterRecordingStartsOffOnAppleSilicon() {
        given.freshInstallOnAnAppleSiliconMac()
        then(when.openGeneralSettings()).summarizeAfterRecordingIsOff()
    }

    func test_SETTINGS_21() {
        given.freshInstallOnAnAppleSiliconMac()
        let pane = when.openAIAndModelsSettings()
        then(pane).showsFreeMemoryAfter("10 minutes")
        then(pane).offersFreeMemoryAfter(["5 minutes", "10 minutes", "15 minutes"])
    }

    func test_SETTINGS_23_cancelInSettings() {
        given.licensedAppWhoseDownloadsRunOn()
        let pane = when.openAIAndModelsSettings()
        let running = when.startALongDownload(on: pane)
        then(running).canBeCancelled()
        when.cancel(running)
        then(running).hasStoppedWithNoError()
    }
}
