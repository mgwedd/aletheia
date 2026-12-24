@testable import Aletheia
import AppKit
import Foundation
import XCTest

// MARK: - Fakes

/// A network helper that reports a fixed run of progress, then leaves a file at the destination.
private final class ProgressHelperFake: NetworkHelping, @unchecked Sendable {
    let steps: [Double]
    private(set) var downloads = 0
    init(steps: [Double]) { self.steps = steps }
    func fetchAppcast() async throws -> Data { Data() }
    func fetchRevocations() async throws -> Data { Data() }
    func download(
        _ asset: AssetID, expectedSHA256: String, to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        downloads += 1
        for step in steps { onProgress(step) }
        try Data("model".utf8).write(to: destination)
    }
}

/// A network helper that can't be reached, counting the downloads asked of it.
private final class UnreachableHelperFake: NetworkHelping, @unchecked Sendable {
    private(set) var downloads = 0
    func fetchAppcast() async throws -> Data { throw ModelDownloadError.downloadFailed("unreachable") }
    func fetchRevocations() async throws -> Data { throw ModelDownloadError.downloadFailed("unreachable") }
    func download(
        _ asset: AssetID, expectedSHA256: String, to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        downloads += 1
        throw ModelDownloadError.downloadFailed("The network helper isn't available.")
    }
}

/// The conversation with the sandboxed helper for one file: sends what is
/// missing from the file the app hands it, or part of that when told to stop.
private final class ModelConnectionFake: NetworkHelperConnection, @unchecked Sendable {
    enum Ending { case finishes, losesTheConnection, hangsUntilCancelled }

    let file: Data
    var ending: Ending
    private let lock = NSLock()
    private var sizes: [Int] = []
    /// The bytes sent in each transfer.
    var sent: [Int] { lock.withLock { sizes } }

    init(file: Data, ending: Ending) {
        self.file = file
        self.ending = ending
    }

    func checkForUpdates() async throws -> Data { Data() }
    func fetchRevocations() async throws -> Data { Data() }
    func download(
        asset: AssetID, into handle: FileHandle,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let start = Int(try handle.offset())
        let end = ending == .finishes ? file.count : start + (file.count - start) / 2
        try handle.write(contentsOf: file[start..<end])
        progress(Int64(end), Int64(file.count))
        lock.withLock { sizes.append(end - start) }
        switch ending {
        case .finishes: return
        case .losesTheConnection: throw ModelDownloadError.downloadFailed("The network connection was lost.")
        case .hangsUntilCancelled: while true { try await Task.sleep(nanoseconds: 60_000_000_000) }
        }
    }
}

// MARK: - Subjects

/// A model download stopped with Cancel, on both screens that showed it.
struct CancelledDownload {
    let failuresShown: Int
    let filesLeft: [String]
    /// The model's card right after.
    let card: ModelCardPresentation
    /// Transfers once Download was clicked again.
    let transfersAfterDownloadingAgain: Int
}

/// A model download that was interrupted and asked for again.
struct ContinuedDownload {
    let size: Int
    let sentFirst: Int
    let sentAfterwards: Int
    let countedAsTheModelMeanwhile: Bool
    let matchesTheOriginal: Bool
}

/// A failed model download, as its alert shows it.
struct FailedDownload {
    let title: String
    let reason: String
    let actions: [String]
    /// Downloads the helper was asked for after choosing Try Again.
    let downloadsAfterTryAgain: Int
    let downloadsBefore: Int
    /// Where Report a Bug goes.
    let reportedTo: URL?
}

/// The panes Settings lists in its sidebar.
struct SettingsSidebarList {
    let titles: [String]
}

/// The choices on a fresh install.
struct SettingsDefaults {
    let autoTranscribe: Bool
    let keepRawAudio: Bool
    let notificationNames: Bool
    let autoCheckForUpdates: Bool
}

/// A model download seen from the progress bar.
struct DownloadProgress {
    let midway: ModelCardPresentation
    let finished: ModelCardPresentation
    let finishedFraction: Double
}

/// One model asked for by two screens.
struct SharedDownload {
    let transfers: Int
    let installed: Bool
}

/// The engine picker and what backs it.
struct EnginePicker {
    let options: [AssistantBackend]
    let appleIntelligenceBlocked: Bool
}

/// What shows about a model before it downloads.
struct ModelLicense {
    let name: String
    let url: URL
    let attribution: String?
}

/// The risk phrase list.
struct RiskPhraseList {
    let phrases: [String]
    let isDefault: Bool
}

/// The Note format pane's choices, after a relaunch.
struct NoteFormatChoices {
    let format: ProgressNoteFormat
    let depth: AnswerDepth
    let includeComments: Bool
    let includeBackground: Bool
    let formatsOffered: [ProgressNoteFormat]
    let depthsOffered: [AnswerDepth]
}

/// The result of pointing the data folder somewhere.
struct DataFolderRow {
    let chosen: URL
    let shownPath: String
    let button: String
    let folderAfterRelaunch: URL?
}

/// Reset to Defaults and Clear All, before and after the yes.
struct RiskPhraseConfirmation {
    let asked: RiskPhraseEditor.Confirmation?
    let listWhileAsking: [String]
    let listAfterNo: [String]
    let listAfterYes: [String]
}

struct RecordingPane {
    let readoutOff: [String]?
    let readoutOn: [String]?
}

struct FolderAttempt {
    let message: String?
    let folderAfter: URL?
    let folderBefore: URL?
}

/// A data folder moved onto this Mac.
struct FolderMove {
    let sheetShowsForSyncedFolder: Bool
    let sheetHiddenWhileLocked: Bool
    let copyMatches: Bool
    let originalStillThere: Bool
    let reboundTo: URL?
    let destination: URL
    let choices: [String]
    let originalGoneAfterDelete: Bool
}

/// What Legal and Licenses hold.
struct LegalPane {
    let items: [String]
    let links: [URL]
    let noticeBlocks: Int
    let noticesLoaded: Bool
}

/// The built-in models offered for a Mac of a given memory size.
/// The built-in model settings has selected, and what else it offers.
struct SelectedBuiltInModel {
    let shortName: String
    let offered: [String]
    /// What is selected the launch after, once the weights' check no longer decides.
    let shortNameNextLaunch: String
}

struct OfferedBuiltInModels {
    let shortNames: [String]
    let medGemmaShortName: String
    /// The model a Mac with no choice made starts on.
    let defaultShortName: String
}

/// What a fresh install starts with on one kind of Mac.
struct FreshInstallSetup {
    let speechModel: String
    let noteEffort: String
    let sessionAskEffort: String
    let patientAskEffort: String
    let runsOnGPU: Bool
    /// The most the AI reads at once, in tokens, with the default model.
    let readingBudgetTokens: Int
    /// Why speech and the AI can't run, as Settings and the engines say it; nil when they can.
    let cannotRunReason: String?
    /// Whether "Write the summary after recording" starts on.
    let summarizesAfterRecording: Bool
    /// The setup sheet's suggestion to turn it on, when the sheet offers it.
    let summarySuggestion: SummarySuggestion?
}

/// The setup sheet's suggestion to write the summary after recording.
struct SummarySuggestion {
    let title: String
    let detail: String
}

/// License terms for the medical models.
struct MedicalModelLicenses {
    let medGemma4BLicense: String
    let medGemma27BLicense: String
    let apertus8BLicense: String
    let allUseHTTPS: Bool
}

/// The appearance after a choice and a relaunch.
struct AppearanceChoice {
    let appliedName: NSAppearance.Name?
    let afterRelaunch: AppearancePreference
}

/// Light or Dark, as the Appearance control names them.
enum AppearanceMode { case light, dark }

// MARK: - Given

// MARK: - When

extension When {
    func openSettings() -> SettingsSidebarList {
        let registry = app.appModel.featureRegistry
        let offered = SettingsAvailability.encryptionOffered(
            isEnabled: false, moduleInBuild: registry.contains(id: AtRestEncryptionFeatureModule.id))
        return SettingsSidebarList(titles: SettingsPane.available(encryptionOffered: offered).map(\.title))
    }

    func lookAtDefaults() -> SettingsDefaults {
        SettingsDefaults(
            autoTranscribe: app.settings.autoTranscribeAfterRecording,
            keepRawAudio: app.settings.keepAudioRecordings,
            notificationNames: app.settings.notificationsShowPatientNames,
            autoCheckForUpdates: app.settings.autoCheckForUpdates)
    }

    func chooseAppearance(_ mode: AppearanceMode) -> AppearanceChoice {
        app.settings.appearance = mode == .light ? .light : .dark
        let applied = NSApplication.shared.appearance?.name
        app.relaunch(tier: app.tier)
        let after = app.settings.appearance
        // Leave the host app as it was found.
        app.settings.appearance = .default
        return AppearanceChoice(appliedName: applied, afterRelaunch: after)
    }

    /// Downloads the speech model and returns the card as it reads mid-way and when done.
    func downloadSpeechModel() async throws -> DownloadProgress {
        let helper = ProgressHelperFake(steps: [0.25, 0.5, 1.0])
        let downloader = WhisperModelDownloader(helper: helper)
        let model = app.settings.whisperModel
        let target = app.root.appendingPathComponent("speech-model.bin")
        let midway = ModelCardPresentation(
            installed: false, isDownloading: true, progress: 0.5, sizeMB: model.approximateSizeMB)
        try await downloader.download(model, to: target)
        // Progress reaches the main queue a beat after the download returns.
        try await eventually("the speech model bar to read 100%") { downloader.progress == 1.0 }
        let finished = ModelCardPresentation(
            installed: FileManager.default.fileExists(atPath: target.path),
            isDownloading: downloader.isDownloading, progress: downloader.progress,
            sizeMB: model.approximateSizeMB)
        return DownloadProgress(midway: midway, finished: finished, finishedFraction: downloader.progress)
    }

    /// The speech model asked for again before its first download has finished,
    /// as when Settings is closed and opened again.
    func askForTheSpeechModelFromTwoScreens() async throws -> SharedDownload {
        let helper = ProgressHelperFake(steps: [0.5, 1.0])
        let downloader = WhisperModelDownloader(helper: helper)
        let model = app.settings.whisperModel
        let target = app.root.appendingPathComponent("shared-speech-model.bin")
        let first = Task { @MainActor in try await downloader.download(model, to: target) }
        let second = Task { @MainActor in try await downloader.download(model, to: target) }
        try await first.value
        try await second.value
        return SharedDownload(
            transfers: helper.downloads, installed: FileManager.default.fileExists(atPath: target.path))
    }

    /// Starts the speech model download on two screens, then clicks Cancel on one.
    func cancelTheSpeechModelDownload() async throws -> CancelledDownload {
        let connection = ModelConnectionFake(file: Data(repeating: 1, count: 1000), ending: .hangsUntilCancelled)
        let downloader = WhisperModelDownloader(helper: NetworkHelperClient(connection: connection))
        let model = app.settings.whisperModel
        let folder = app.root.appendingPathComponent("speech-models", isDirectory: true)
        let target = folder.appendingPathComponent(model.fileName)
        return try await cancelDownload(
            into: folder, connection: connection, sizeMB: model.approximateSizeMB,
            start: { try await downloader.download(model, to: target) },
            cancel: { downloader.cancel() }, isDownloading: { downloader.isDownloading })
    }

    /// The same for the built-in AI model.
    func cancelTheAIModelDownload() async throws -> CancelledDownload {
        let connection = ModelConnectionFake(file: Data(repeating: 1, count: 1000), ending: .hangsUntilCancelled)
        let downloader = LlamaModelDownloader(helper: NetworkHelperClient(connection: connection))
        let model = app.settings.llamaModel
        let folder = app.root.appendingPathComponent("ai-models", isDirectory: true)
        let target = folder.appendingPathComponent(model.fileName)
        return try await cancelDownload(
            into: folder, connection: connection, sizeMB: model.approximateSizeMB,
            start: { try await downloader.download(model, to: target) },
            cancel: { downloader.cancel() }, isDownloading: { downloader.isDownloading })
    }

    private func cancelDownload(
        into folder: URL, connection: ModelConnectionFake, sizeMB: Int,
        start: @escaping @MainActor () async throws -> Void,
        cancel: @MainActor () -> Void, isDownloading: @MainActor () -> Bool
    ) async throws -> CancelledDownload {
        let settingsScreen = Task { @MainActor in try await start() }
        let setupScreen = Task { @MainActor in try await start() }
        try await eventually("half the model to arrive") { connection.sent.count == 1 }
        cancel()
        var failures = 0
        for screen in [settingsScreen, setupScreen] {
            do {
                try await screen.value
            } catch {
                if ModelDownloadFailure(error, retry: {}) != nil { failures += 1 }
            }
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let card = ModelCardPresentation(
            installed: !left.isEmpty, isDownloading: isDownloading(), progress: 0, sizeMB: sizeMB)

        let again = Task { @MainActor in try await start() }
        try await eventually("the download to start again") { connection.sent.count == 2 }
        cancel()
        _ = await again.result
        return CancelledDownload(
            failuresShown: failures, filesLeft: left, card: card,
            transfersAfterDownloadingAgain: connection.sent.count)
    }

    /// Loses the connection halfway through a model, then asks for it again
    /// with nothing of the first try in memory, as after quitting and reopening.
    func downloadAModelInTwoGoes() async throws -> ContinuedDownload {
        let file = Data((0..<1000).map { UInt8($0 % 251) })
        let connection = ModelConnectionFake(file: file, ending: .losesTheConnection)
        let model = app.settings.llamaModel
        let folder = app.root.appendingPathComponent("continued-models", isDirectory: true)
        let target = folder.appendingPathComponent(model.fileName)
        func download() async throws {
            try await NetworkHelperClient(connection: connection)
                .download(AssetID(model), expectedSHA256: sha256Hex(file), to: target) { _ in }
        }
        do {
            try await download()
            XCTFail("the connection should have been lost")
        } catch {}
        let counted = LlamaRuntime.isDownloaded(model, in: folder)
        connection.ending = .finishes
        try await download()
        return ContinuedDownload(
            size: file.count, sentFirst: connection.sent.first ?? 0,
            sentAfterwards: connection.sent.dropFirst().reduce(0, +),
            countedAsTheModelMeanwhile: counted,
            matchesTheOriginal: try Data(contentsOf: target) == file)
    }

    /// A speech model download while the network helper can't be reached;
    /// then each of the alert's actions.
    func downloadSpeechModelThatFails() async throws -> FailedDownload {
        let helper = UnreachableHelperFake()
        let downloader = WhisperModelDownloader(helper: helper)
        let model = app.settings.whisperModel
        let target = app.root.appendingPathComponent("speech-model.bin")
        var retried: Task<Void, Never>?
        func attempt() async -> ModelDownloadFailure? {
            do {
                try await downloader.download(model, to: target)
                return nil
            } catch {
                return ModelDownloadFailure(error) {
                    retried = Task { _ = await attempt() }
                }
            }
        }
        let first = await attempt()
        let failure = try XCTUnwrap(first, "the download should have failed")
        let before = helper.downloads
        var opened: URL?
        failure.perform(.reportBug) { opened = $0 }
        failure.perform(.tryAgain)
        await retried?.value
        return FailedDownload(
            title: ModelDownloadFailure.title, reason: failure.reason,
            actions: ModelDownloadFailure.Action.allCases.map(\.title),
            downloadsAfterTryAgain: helper.downloads, downloadsBefore: before, reportedTo: opened)
    }

    /// The data folder row, and the folder in use after the app is quit and reopened.
    func chooseDataFolderThenRelaunch() throws -> DataFolderRow {
        let chosen = app.root.appendingPathComponent("chosen-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try app.settings.setDataRoot(chosen)
        let shown = DataFolderDisplay.text(for: app.settings.dataRootURL)
        app.relaunch(tier: app.tier)
        return DataFolderRow(
            chosen: chosen, shownPath: shown, button: DataFolderDisplay.chooseButton,
            folderAfterRelaunch: app.settings.dataRootURL)
    }

    /// The cards for the speech model and for each built-in model, before anything downloads.
    func lookAtModelCards() -> [ModelCardPresentation] {
        let speech = ModelCardPresentation(
            installed: false, isDownloading: false, progress: 0, sizeMB: app.settings.whisperModel.approximateSizeMB)
        return [speech] + LlamaModel.allCases.map {
            ModelCardPresentation(installed: false, isDownloading: false, progress: 0, sizeMB: $0.approximateSizeMB)
        }
    }

    func lookAtEnginePicker() -> EnginePicker {
        EnginePicker(
            options: AssistantBackend.selectableOptions(
                embeddedLlamaAvailable: app.appModel.featureRegistry.contains(id: EmbeddedLlamaFeatureModule.id),
                appleIntelligenceBlocked: Integrations.appleIntelligenceBlocked),
            appleIntelligenceBlocked: Integrations.appleIntelligenceBlocked)
    }

    func pickBuiltInModels() -> [ModelLicense] {
        LlamaModel.allCases.map {
            app.settings.llamaModel = $0
            return ModelLicense(
                name: app.settings.llamaModel.licenseName, url: app.settings.llamaModel.licenseURL,
                attribution: app.settings.llamaModel.attribution)
        }
    }

    func downloadStatusLabels(atProgress values: [Double]) -> [String] {
        values.map(LlamaModelDownloader.statusLabel(forProgress:))
    }

    func addRiskPhrase(_ text: String) -> RiskPhraseList {
        app.settings.addRiskPhrase(text)
        return lookAtRiskPhrases()
    }

    func removeRiskPhrase(_ text: String) -> RiskPhraseList {
        app.settings.riskPhrases.removeAll { $0 == text }
        return lookAtRiskPhrases()
    }

    func askToResetRiskPhrases() -> RiskPhraseConfirmation {
        app.settings.addRiskPhrase("custom phrase")
        var editor = RiskPhraseEditor()
        editor.askToReset()
        let asked = editor.pending
        let whileAsking = app.settings.riskPhrases
        editor.cancel()
        let afterNo = app.settings.riskPhrases
        RiskPhraseEditor.apply(.resetToDefaults, to: app.settings)
        return RiskPhraseConfirmation(
            asked: asked, listWhileAsking: whileAsking, listAfterNo: afterNo, listAfterYes: app.settings.riskPhrases)
    }

    func resetRiskPhrases() -> RiskPhraseList {
        app.settings.resetRiskPhrases()
        return lookAtRiskPhrases()
    }

    func lookAtRiskPhrases() -> RiskPhraseList {
        RiskPhraseList(
            phrases: app.settings.riskPhrases,
            isDefault: app.settings.riskPhrases == LongSessionNote.defaultRiskPhrases)
    }

    func setNoteFormat(
        _ formatName: String, noteDepth depthName: String, comments: Bool, background: Bool
    ) -> NoteFormatChoices {
        app.settings.progressNoteFormat = ProgressNoteFormat.allCases.first { $0.displayName == formatName } ?? .default
        app.settings.noteDepth = AnswerDepth.allCases.first { $0.displayName == depthName } ?? .default
        app.settings.includeCommentsInDrafts = comments
        app.settings.includePatientBackground = background
        app.relaunch(tier: app.tier)
        return NoteFormatChoices(
            format: app.settings.progressNoteFormat, depth: app.settings.noteDepth,
            includeComments: app.settings.includeCommentsInDrafts,
            includeBackground: app.settings.includePatientBackground,
            formatsOffered: ProgressNoteFormat.allCases, depthsOffered: AnswerDepth.allCases)
    }

    func turnOnRecordingDiagnostics() -> Bool {
        let before = app.settings.debugDiagnosticsEnabled
        app.settings.debugDiagnosticsEnabled = true
        app.relaunch(tier: app.tier)
        return !before && app.settings.debugDiagnosticsEnabled
    }

    /// The recording pane with the setting off, then on: the readout rows it shows each time.
    func openRecordingPane() -> RecordingPane {
        let sample = CallAudioDiagnostics(
            preflightGranted: true, currentBuild: "acceptance", confirmedBuild: nil, attemptedThisLaunch: false,
            workedThisLaunch: false, lastStart: .notTried, streamRunning: false, streamDisrupted: false,
            buffersReceived: 0, bytesWritten: nil, disruptions: 0, firstFailure: nil)
        app.settings.debugDiagnosticsEnabled = false
        let off = RecordingDiagnostics.readout(enabled: app.settings.debugDiagnosticsEnabled) { sample }
        app.settings.debugDiagnosticsEnabled = true
        let on = RecordingDiagnostics.readout(enabled: app.settings.debugDiagnosticsEnabled) { sample }
        return RecordingPane(readoutOff: off?.map(\.label), readoutOn: on?.map(\.label))
    }

    func lookAtLegal() -> LegalPane {
        let text = ThirdPartyNotices.load()
        return LegalPane(
            items: SettingsLegalItem.all.map(\.id),
            links: Legal.Document.allCases.map(\.url),
            noticeBlocks: text.map { ThirdPartyNotices.blocks(from: $0).count } ?? 0,
            noticesLoaded: text != nil)
    }

    /// Points the data folder at a folder; a refused folder throws before anything is saved.
    func chooseDataFolderInCloudSyncedFolder() -> FolderAttempt {
        chooseDataFolder(DataFolderPolicy.realHome
            .appendingPathComponent("Library/CloudStorage/Dropbox/Aletheia", isDirectory: true))
    }

    func chooseDataFolderInICloudDrive() -> FolderAttempt {
        chooseDataFolder(DataFolderPolicy.realHome
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Aletheia", isDirectory: true))
    }

    /// A new folder on this Mac, which nothing but a busy session refuses.
    func chooseAnotherDataFolder() -> FolderAttempt {
        let folder = app.root.appendingPathComponent("another-folder", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return chooseDataFolder(folder)
    }

    /// Restores a backup into a new folder, which would open that folder.
    func restoreABackup() async -> FolderAttempt {
        let before = app.settings.dataRootURL
        let outcome = await app.appModel.restoreBackup(
            archive: app.root.appendingPathComponent("a-backup"), passphrase: "correct horse battery staple",
            into: app.root.appendingPathComponent("restored", isDirectory: true))
        var message: String?
        if case .failed(let reason) = outcome { message = reason }
        return FolderAttempt(message: message, folderAfter: app.settings.dataRootURL, folderBefore: before)
    }

    private func chooseDataFolder(_ url: URL) -> FolderAttempt {
        let before = app.settings.dataRootURL
        var message: String?
        do { try app.settings.setDataRoot(url) } catch { message = error.localizedDescription }
        return FolderAttempt(message: message, folderAfter: app.settings.dataRootURL, folderBefore: before)
    }

    /// Copies a synced folder to a local one the way the move sheet does.
    func moveSyncedFolderToThisMac() throws -> FolderMove {
        let synced = DataFolderPolicy.realHome
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Aletheia", isDirectory: true)
        let source = app.root.appendingPathComponent("synced-source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("p1"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: source.appendingPathComponent("p1/patient.json"))
        let destination = app.root.appendingPathComponent("local", isDirectory: true).appendingPathComponent("Aletheia Data")
        var rebound: URL?
        try DataFolderMove.copyAndRebind(source: source, destination: destination) { rebound = $0 }
        let stillThere = FileManager.default.fileExists(atPath: source.path)
        let copyMatches = (try? DataFolderMove.verifyCopy(source, destination)) == true
        try DataFolderMove.deleteOriginal(source)
        let goneAfterDelete = !FileManager.default.fileExists(atPath: source.path)
        return FolderMove(
            sheetShowsForSyncedFolder: DataFolderPolicy.verdict(for: synced) != .ok
                && DataFolderPolicy.presentsMoveSheet(requested: true, appLocked: false),
            sheetHiddenWhileLocked: !DataFolderPolicy.presentsMoveSheet(requested: true, appLocked: true),
            copyMatches: copyMatches,
            originalStillThere: stillThere,
            reboundTo: rebound, destination: destination,
            choices: DataFolderMoveChoice.allCases.map(\.title),
            originalGoneAfterDelete: goneAfterDelete)
    }

    func lookAtBuiltInModels(onMacWithMemoryGB memoryGB: Int, appleSilicon: Bool = true) -> OfferedBuiltInModels {
        let hardware = HardwareCapabilities(
            isAppleSilicon: appleSilicon, physicalMemoryGB: memoryGB, coreCount: 8,
            chipDescription: appleSilicon ? "Apple M-Test" : "Intel Test")
        let offered = LlamaModel.offered(for: hardware)
        let recommendation = ModelAdvisor.recommend(for: hardware)
        let suite = "acceptance.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = AppSettings(defaults: defaults, hardware: hardware) { _ in false }
        return OfferedBuiltInModels(
            shortNames: offered.map(\.shortName),
            medGemmaShortName: recommendation.medGemmaModel.shortName,
            defaultShortName: fresh.llamaModel.shortName)
    }

    /// Sets the app up for the first time on an Intel or Apple silicon Mac.
    func setUpFresh(onIntelMac intel: Bool, memoryGB: Int, withAVX2 avx2: Bool = true) -> FreshInstallSetup {
        let hardware = HardwareCapabilities(
            isAppleSilicon: !intel, physicalMemoryGB: memoryGB, coreCount: 4,
            chipDescription: intel ? "Intel Core i5-Test" : "Apple M-Test", hasAVX2: avx2)
        let suite = "acceptance.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, hardware: hardware) { _ in false }
        return FreshInstallSetup(
            speechModel: settings.whisperModel.shortName,
            noteEffort: settings.noteEffort.displayName,
            sessionAskEffort: settings.sessionChatEffort.displayName,
            patientAskEffort: settings.patientChatEffort.displayName,
            runsOnGPU: InferenceCompute.usesGPU(on: hardware),
            readingBudgetTokens: ModelAdvisor.contextBudgetTokens(for: hardware, model: settings.llamaModel),
            cannotRunReason: InferenceCompute.unsupportedReason(on: hardware),
            summarizesAfterRecording: settings.summarizesAfterRecording,
            summarySuggestion: FirstRunSummaryStep.isOffered(isAppleSilicon: hardware.isAppleSilicon)
                ? SummarySuggestion(title: FirstRunSummaryStep.title, detail: FirstRunSummaryStep.detail) : nil)
    }

    /// Opens settings for the first time after an update, on a Mac with this
    /// much memory, with these models (by short name) downloaded and no model
    /// ever chosen.
    func openAfterUpdating(onMacWithMemoryGB memoryGB: Int, downloaded: [String]) -> SelectedBuiltInModel {
        let hardware = HardwareCapabilities(
            isAppleSilicon: true, physicalMemoryGB: memoryGB, coreCount: 8, chipDescription: "Apple M-Test")
        let suite = "acceptance.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, hardware: hardware) { downloaded.contains($0.shortName) }
        let reopened = AppSettings(defaults: defaults, hardware: hardware) { _ in false }
        return SelectedBuiltInModel(
            shortName: settings.llamaModel.shortName,
            offered: LlamaModel.offered(for: hardware, including: settings.llamaModel).map(\.shortName),
            shortNameNextLaunch: reopened.llamaModel.shortName)
    }

    /// Opens settings on a Mac where `chosen` was picked in an earlier version,
    /// with these models (by short name) downloaded.
    func openHavingChosen(_ chosen: String, onMacWithMemoryGB memoryGB: Int, downloaded: [String]) -> SelectedBuiltInModel {
        let hardware = HardwareCapabilities(
            isAppleSilicon: true, physicalMemoryGB: memoryGB, coreCount: 8, chipDescription: "Apple M-Test")
        let suite = "acceptance.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let isDownloaded = { (model: LlamaModel) in downloaded.contains(model.shortName) }
        let earlier = AppSettings(defaults: defaults, hardware: hardware)
        if let model = LlamaModel.allCases.first(where: { $0.shortName == chosen }) { earlier.llamaModel = model }
        let settings = AppSettings(defaults: defaults, hardware: hardware, isDownloaded: isDownloaded)
        let reopened = AppSettings(defaults: defaults, hardware: hardware, isDownloaded: isDownloaded)
        return SelectedBuiltInModel(
            shortName: settings.llamaModel.shortName,
            offered: LlamaModel.offered(for: hardware, including: settings.llamaModel, isDownloaded: isDownloaded)
                .map(\.shortName),
            shortNameNextLaunch: reopened.llamaModel.shortName)
    }

    func lookAtMedicalModelLicenses() -> MedicalModelLicenses {
        let models: [LlamaModel] = [.medgemma15_4b, .medgemma_27b, .apertus8b_meditronFO]
        let https = models.allSatisfy {
            $0.licenseURL.scheme == "https" && ($0.acceptableUseURL.map { $0.scheme == "https" } ?? true)
        }
        return MedicalModelLicenses(
            medGemma4BLicense: LlamaModel.medgemma15_4b.licenseName,
            medGemma27BLicense: LlamaModel.medgemma_27b.licenseName,
            apertus8BLicense: LlamaModel.apertus8b_meditronFO.licenseName,
            allUseHTTPS: https)
    }
}

// MARK: - Then

extension Then where Subject == SettingsSidebarList {
    func listsPanes(_ titles: [String]) { expectEqual(subject.titles, titles, "the Settings panes") }
}

extension Then where Subject == SettingsDefaults {
    func areTheFreshInstallDefaults() {
        expect(subject.autoTranscribe, "automatic transcription should be on")
        expect(!subject.keepRawAudio, "keeping raw audio should be off")
        expect(!subject.notificationNames, "names in notifications should be off")
    }
}

extension Then where Subject == FreshInstallSetup {
    func startsWithSpeechModel(_ name: String) {
        expectEqual(subject.speechModel, name, "the speech model on a fresh install")
    }
    func startsWithEffort(_ name: String) {
        expectEqual(subject.noteEffort, name, "the note's AI effort on a fresh install")
        expectEqual(subject.sessionAskEffort, name, "Ask's AI effort on a fresh install")
        expectEqual(subject.patientAskEffort, name, "patient Ask's AI effort on a fresh install")
    }
    func runsOnTheCPU() { expect(!subject.runsOnGPU, "speech and the AI should run on the CPU") }
    func runsOnTheGPU() { expect(subject.runsOnGPU, "speech and the AI should run on the GPU") }
    func readsAtMost(tokens: Int) {
        expectEqual(subject.readingBudgetTokens, tokens, "the most the AI reads at once")
    }
    func saysItCannotRunSpeechOrTheAI() {
        let reason = subject.cannotRunReason ?? ""
        expect(reason.contains(Copy.cannotRunSpeechOrAI), "expected the can't-run reason, got \(reason)")
        expect(reason.contains(Copy.needsAVX2), "the reason should say what the Mac lacks, got \(reason)")
    }
    func leavesTheSummaryAfterRecordingOff() {
        expect(!subject.summarizesAfterRecording, "\(Copy.summarizeAfterRecording) should be off on a fresh install")
    }
    func suggestsWritingTheSummaryAfterRecording() {
        guard let suggestion = subject.summarySuggestion else {
            XCTFail("the setup sheet should suggest writing the summary after recording"); return
        }
        expectEqual(suggestion.title, Copy.summarySuggestionTitle, "the suggestion's title")
        expect(suggestion.detail.contains(Copy.summariesTakeAWhile), "the suggestion should say summaries take a while: \(suggestion.detail)")
        expect(suggestion.detail.contains(Copy.notificationWhenReady), "the suggestion should mention the notification: \(suggestion.detail)")
    }
    func doesNotSuggestWritingTheSummaryAfterRecording() {
        expect(subject.summarySuggestion == nil, "the setup sheet should not suggest writing the summary after recording")
    }
    func canRunSpeechAndTheAI() {
        expect(subject.cannotRunReason == nil, "no can't-run notice expected, got \(subject.cannotRunReason ?? "")")
    }
}

extension Then where Subject == AppearanceChoice {
    func appliedAtOnce(_ mode: AppearanceMode) {
        expectEqual(subject.appliedName, mode == .light ? .aqua : .darkAqua, "the app's appearance")
    }
    func staysAfterRelaunch(_ mode: AppearanceMode) {
        expectEqual(subject.afterRelaunch, mode == .light ? .light : .dark, "the appearance after relaunch")
    }
}

extension Then where Subject == DownloadProgress {
    func barFilled() {
        expectEqual(subject.midway.rows.contains(.progress(fraction: 0.5)), true, "a percent bar while downloading")
        expectEqual(subject.finishedFraction, 1.0, "the final progress")
        expectEqual(ModelCardPresentation.percentText(subject.finishedFraction), "100%", "the bar's caption when full")
        expectEqual(subject.finished.chip, "Installed", "the card's label once downloaded")
        expect(subject.finished.rows.contains(.installed), "the Installed row should replace the bar")
    }
}

extension Then where Subject == SharedDownload {
    func downloadedItOnce() {
        expectEqual(subject.transfers, 1, "the number of transfers")
        expect(subject.installed, "the model should be installed for both screens")
    }
}

extension Then where Subject == CancelledDownload {
    func showsNoError() {
        expectEqual(subject.failuresShown, 0, "download alerts after Cancel")
    }

    func leavesNothingBehind() {
        expectEqual(subject.filesLeft, [], "files left of the cancelled download")
    }

    func offersDownloadAgain() {
        expectEqual(subject.card.chip, "Not downloaded", "the card's label after Cancel")
        expect(subject.card.rows.contains { if case .downloadPrompt = $0 { return true } else { return false } },
               "the card should offer Download again")
        expectEqual(subject.transfersAfterDownloadingAgain, 2, "transfers after clicking Download again")
    }
}

extension Then where Subject == ContinuedDownload {
    func continuedFromWhereItStopped() {
        expect(subject.sentFirst > 0, "the first try should have brought part of the model")
        expectEqual(subject.sentFirst + subject.sentAfterwards, subject.size, "bytes sent over both tries")
    }

    func usedOnlyTheWholeCheckedFile() {
        expect(!subject.countedAsTheModelMeanwhile, "half a model should not count as downloaded")
        expect(subject.matchesTheOriginal, "the finished model should be the whole file")
    }
}

extension Then where Subject == FailedDownload {
    func saysWhy() {
        expect(subject.title.contains("download"), "the alert's title: \(subject.title)")
        expectEqual(subject.reason, "The network helper isn't available.", "the reason shown")
    }

    func offersTryAgainAndReportABug() {
        expectEqual(subject.actions, ["Try Again", "Report a Bug"], "the alert's actions")
    }

    func tryAgainStartsTheDownloadAgain() {
        expectEqual(subject.downloadsAfterTryAgain, subject.downloadsBefore + 1, "downloads after Try Again")
    }

    func reportABugOpensTheBugForm() {
        expectEqual(subject.reportedTo, FeedbackLink.url(.bug), "where Report a Bug goes")
    }
}

extension Then where Subject == EnginePicker {
    func offersOnly(_ names: [String]) { expectEqual(subject.options.map(\.displayName), names, "the engine options") }
    func keepsAppleIntelligenceOff() {
        expect(subject.appleIntelligenceBlocked, "Apple Intelligence should stay off")
        expect(!subject.options.contains(.appleIntelligence), "Apple Intelligence should not be offered")
    }
    func isHidden() {
        expect(!AssistantBackend.offersEngineChoice(subject.options), "the Engine menu should be hidden with only one engine")
    }
}

extension Then where Subject == [ModelCardPresentation] {
    func showTheLicenseLinkBeforeTheDownload() {
        for card in subject {
            let link = card.rows.firstIndex(of: .licenseLink)
            let download = card.rows.firstIndex { if case .downloadPrompt = $0 { return true } else { return false } }
            expect(link != nil && download != nil, "a card should have a license link and a download: \(card.rows)")
            if let link, let download { expect(link < download, "the license link should sit above the download: \(card.rows)") }
        }
    }
}

extension Then where Subject == DataFolderRow {
    func showsPathAndChoose() {
        expectEqual(subject.shownPath, subject.chosen.path, "the path in the row")
        expectEqual(subject.button, "Choose…", "the button next to the path")
    }

    func isStillInUseAfterRelaunch() {
        expectEqual(
            subject.folderAfterRelaunch?.resolvingSymlinksInPath().path,
            subject.chosen.resolvingSymlinksInPath().path, "the data folder after relaunch")
    }
}

extension Then where Subject == RiskPhraseConfirmation {
    func asksBeforeReplacingTheList() {
        expectEqual(subject.asked, .resetToDefaults, "what Reset to Defaults asks")
        expect(subject.listWhileAsking.contains("custom phrase"), "the list should not change while asking")
        expect(subject.listAfterNo.contains("custom phrase"), "saying no should keep the list")
        expectEqual(subject.listAfterYes, LongSessionNote.defaultRiskPhrases, "the list after saying yes")
    }
}

extension Then where Subject == RecordingPane {
    func gainsADiagnosticsReadout() {
        expect(subject.readoutOff == nil, "the recording pane should have no readout while the setting is off")
        expect(subject.readoutOn?.contains("Preflight granted") == true, "the readout should show the call-audio state: \(subject.readoutOn ?? [])")
    }
}

extension Then where Subject == [ModelLicense] {
    func eachShowsALicenseLink() {
        expect(!subject.isEmpty, "there should be built-in models to pick")
        for license in subject {
            expect(!license.name.isEmpty, "a model has no license name")
            expectEqual(license.url.scheme, "https", "the scheme of \(license.name)'s license link")
        }
    }
}

extension Then where Subject == [String] {
    func read(_ labels: [String]) {
        expect(
            zip(subject, labels).allSatisfy { $0.hasPrefix($1) } && subject.count == labels.count,
            "expected status lines starting \(labels), found \(subject)")
    }
}

extension Then where Subject == RiskPhraseList {
    func lists(_ phrase: String) { expect(subject.phrases.contains(phrase), "\"\(phrase)\" should be listed") }
    func doesNotList(_ phrase: String) { expect(!subject.phrases.contains(phrase), "\"\(phrase)\" should be gone") }
    func isTheDefaultList() { expect(subject.isDefault, "the list should be the built-in one") }
    func isCustomised() { expect(!subject.isDefault, "the list should differ from the built-in one") }
}

extension Then where Subject == NoteFormatChoices {
    func keeps(_ formatName: String, noteDepth depthName: String, comments: Bool, background: Bool) {
        expectEqual(subject.format.displayName, formatName, "the default format")
        expectEqual(subject.depth.displayName, depthName, "the note depth")
        expectEqual(subject.includeComments, comments, "comments in drafts")
        expectEqual(subject.includeBackground, background, "patient background in drafts")
        expect(subject.formatsOffered.count > 1 && subject.depthsOffered.count > 1, "there should be choices")
    }
}

extension Then where Subject == Bool {
    func wasTurnedOn(_ what: String) { expect(subject, "\(what) should turn on and stay on") }
}

extension Then where Subject == LegalPane {
    func holdsTermsAndNotices() {
        expectEqual(subject.links.count, 2, "terms links")
        expectEqual(subject.items, ["Terms of Service", "Privacy Policy", "Consent Guide…"], "what the Legal card holds")
        expect(subject.noticesLoaded, "the third-party notices should be in the build")
        expect(subject.noticeBlocks > 0, "the third-party notices should have content")
    }
}

extension Given {
    /// Answers as the app does while its recorder is at work.
    func aSessionIsBeingRecorded() {
        app.settings.dataFolderChangeRefusal = { DataFolderChange.refusal(recording: true, transcribing: false) }
    }

    func theRecordingHasFinished() {
        app.settings.dataFolderChangeRefusal = { DataFolderChange.refusal(recording: false, transcribing: false) }
    }
}

extension Then where Subject == FolderAttempt {
    func isInUse() {
        expect(subject.message == nil, "expected the folder to be accepted, found \(subject.message ?? "")")
        expect(subject.folderAfter != subject.folderBefore, "expected the chosen folder to be in use")
    }

    func wasRefused(saying text: String) {
        expect(subject.message?.contains(text) == true, "expected a message with \"\(text)\", found \(subject.message ?? "none")")
        expectEqual(subject.folderAfter, subject.folderBefore, "the data folder after the refusal")
    }
}

extension Then where Subject == FolderMove {
    func offersToCopyAndVerify() {
        expect(subject.sheetShowsForSyncedFolder, "the Move data to this Mac sheet should show for a synced folder")
        expect(subject.sheetHiddenWhileLocked, "the sheet should wait behind the app lock")
        expect(subject.copyMatches, "the copy should verify against the original")
        expectEqual(subject.reboundTo, subject.destination, "the folder Aletheia now uses")
        expect(subject.originalStillThere, "the original should stay until you delete it")
        expectEqual(subject.choices, ["Keep original for now", "Delete original folder…"], "the choices after the copy")
        expect(subject.originalGoneAfterDelete, "choosing Delete should remove the original")
    }
}

extension Then where Subject == OfferedBuiltInModels {
    func offersMedicalModels(_ medGemma: String) {
        expect(subject.shortNames.contains(medGemma), "\(medGemma) should be offered: \(subject.shortNames)")
        expect(!subject.shortNames.contains("MedLlama 2 7B"), "the 4K model should not be offered")
    }

    func doesNotOffer(_ name: String) {
        expect(!subject.shortNames.contains(name), "\(name) should not be offered: \(subject.shortNames)")
    }

    /// The model this Mac starts on, and the MedGemma size it is recommended.
    func startsOn(_ name: String) {
        expectEqual(subject.defaultShortName, name, "the built-in model a fresh install starts on")
        expectEqual(subject.medGemmaShortName, name, "the MedGemma size recommended for this Mac")
    }
}

extension Then where Subject == MedicalModelLicenses {
    func usesTerms(medGemmaTerms: String) {
        expectEqual(subject.medGemma4BLicense, medGemmaTerms, "MedGemma 1.5 4B's license")
        expectEqual(subject.medGemma27BLicense, medGemmaTerms, "MedGemma 27B's license")
        expectEqual(subject.apertus8BLicense, "Apache License 2.0", "Apertus 8B MeditronFO's license")
        expect(subject.allUseHTTPS, "every medical model's license and acceptable-use link should use https")
    }
}

extension Then where Subject == SelectedBuiltInModel {
    func keeps(_ name: String) {
        expectEqual(subject.shortName, name, "the selected built-in model")
        expectEqual(subject.shortNameNextLaunch, name, "the selected built-in model, next launch")
    }

    func stillOffers(_ name: String) {
        expect(subject.offered.contains(name), "\(name) should be offered: \(subject.offered)")
    }

    func doesNotOffer(_ name: String) {
        expect(!subject.offered.contains(name), "\(name) should not be offered: \(subject.offered)")
    }

    func selects(_ name: String) { expectEqual(subject.shortName, name, "the selected built-in model") }
}

// MARK: - Free memory after (SETTINGS-21)

/// The Free memory after choice in the Built-in model card.
struct FreeMemoryAfterSetting {
    let offered: [String]
    let onFreshInstall: String
    let afterChoosingAndRelaunching: String
    let chosen: String
}

/// What happened to the loaded model over a stretch of simulated time.
struct IdleStretch {
    let timeoutMinutes: Int
    /// Minutes from the start at which the model was unloaded, if it was.
    let unloadedAtMinute: Double?
    /// When anything the model is needed for last ended, or the user last touched the app.
    let lastNeededAtMinute: Double
    /// Whether an unload happened while a recording, transcription or AI job was underway.
    let unloadedWhileBusy: Bool
    let checkEveryMinutes: Double
}

extension When {
    func chooseFreeMemoryAfterThenRelaunch(_ choice: String) -> FreeMemoryAfterSetting {
        let offered = ModelUnloadTimeout.allCases
        let fresh = offered.first { $0.rawValue == app.settings.modelUnloadMinutes }?.displayName ?? ""
        app.settings.modelUnloadMinutes = offered.first { $0.displayName == choice }?.rawValue ?? 0
        app.relaunch(tier: app.tier)
        let kept = offered.first { $0.rawValue == app.settings.modelUnloadMinutes }?.displayName ?? ""
        return FreeMemoryAfterSetting(
            offered: offered.map(\.displayName), onFreshInstall: fresh,
            afterChoosingAndRelaunching: kept, chosen: choice)
    }

    /// Leaves the app for `minutes` with the model loaded. The user touches the
    /// app at `touchesAt`; something needs the model (recording, transcription,
    /// a queued or running AI job) during `busy`.
    func leaveTheAppAlone(
        freeMemoryAfter timeout: Int, forMinutes minutes: Double,
        touchesAt: [Double] = [], busy: ClosedRange<Double>? = nil
    ) -> IdleStretch {
        let suite = "acceptance.settings.idle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults) { _ in false }
        settings.modelUnloadMinutes = timeout

        let start = Date(timeIntervalSinceReferenceDate: 0)
        var clock = 0.0
        var unloadedAt: Double?
        var unloadedWhileBusy = false
        let isBusy = { busy?.contains(clock) ?? false }
        let unloader = ModelIdleUnloader(
            settings: settings, isBusy: isBusy,
            now: { start.addingTimeInterval(clock * 60) },
            unload: { _ in
                if unloadedAt == nil { unloadedAt = clock }
                if isBusy() { unloadedWhileBusy = true }
            })

        let step = ModelIdleUnloader.checkInterval / 60
        var pendingTouches = touchesAt.sorted()
        while clock <= minutes {
            while let touch = pendingTouches.first, touch <= clock {
                unloader.recordActivity()
                pendingTouches.removeFirst()
            }
            unloader.tick()
            clock += step
        }
        let lastNeeded = max(touchesAt.max() ?? 0, busy?.upperBound ?? 0)
        return IdleStretch(
            timeoutMinutes: timeout, unloadedAtMinute: unloadedAt, lastNeededAtMinute: lastNeeded,
            unloadedWhileBusy: unloadedWhileBusy, checkEveryMinutes: step)
    }
}

extension Then where Subject == FreeMemoryAfterSetting {
    func offers(_ choices: [String]) {
        expectEqual(subject.offered, choices, "\(Copy.freeMemoryAfter) choices")
    }
    func startsAt(_ choice: String) {
        expectEqual(subject.onFreshInstall, choice, "\(Copy.freeMemoryAfter) on a fresh install")
    }
    func keepsTheChoiceAfterRelaunch() {
        expectEqual(subject.afterChoosingAndRelaunching, subject.chosen, "\(Copy.freeMemoryAfter) after relaunch")
    }
}

extension Then where Subject == IdleStretch {
    /// Unloaded a full timeout after the model was last needed, and no sooner.
    func unloadsAFullTimeoutAfterLastNeeded() {
        guard let unloaded = subject.unloadedAtMinute else {
            XCTFail("the model should be unloaded \(subject.timeoutMinutes) minutes after it was last needed"); return
        }
        let due = subject.lastNeededAtMinute + Double(subject.timeoutMinutes)
        expect(unloaded >= due - subject.checkEveryMinutes,
               "unloaded at minute \(unloaded), before \(subject.timeoutMinutes) idle minutes (due \(due))")
        expect(unloaded <= due + subject.checkEveryMinutes,
               "unloaded at minute \(unloaded), long after it was due at \(due)")
    }
    func keepsTheModelLoaded() {
        expect(subject.unloadedAtMinute == nil,
               "the model should stay loaded, but was unloaded at minute \(subject.unloadedAtMinute ?? -1)")
    }
    func neverUnloadsWhileTheModelIsNeeded() {
        expect(!subject.unloadedWhileBusy, "the model was unloaded during a recording, transcription or AI job")
    }
}
