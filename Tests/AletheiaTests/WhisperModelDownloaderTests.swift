import XCTest
@testable import Aletheia

/// A network helper whose downloads wait until `release`.
private final class HeldHelper: NetworkHelping, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var count = 0

    var downloads: Int { lock.withLock { count } }

    func fetchAppcast() async throws -> Data { Data() }
    func fetchRevocations() async throws -> Data { Data() }
    func download(
        _ asset: AssetID, expectedSHA256: String, to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock {
                count += 1
                waiting.append(continuation)
            }
        }
        try Data("model".utf8).write(to: destination)
    }

    func release() {
        let held = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiting = [] }
            return waiting
        }
        held.forEach { $0.resume() }
    }
}

final class WhisperModelDownloaderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-dl-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func testReplaceIsAtomic() throws {
        let model = dir.appendingPathComponent("model.bin")
        try Data("old".utf8).write(to: model)

        // A failed replace leaves the existing model in place.
        let missing = dir.appendingPathComponent("missing.bin")
        XCTAssertThrowsError(try WhisperModelFile.replace(model, with: missing))
        XCTAssertEqual(try Data(contentsOf: model), Data("old".utf8))

        // A good replace swaps the contents and consumes the new file.
        let fresh = dir.appendingPathComponent("fresh.bin")
        try Data("new".utf8).write(to: fresh)
        try WhisperModelFile.replace(model, with: fresh)
        XCTAssertEqual(try Data(contentsOf: model), Data("new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testReplaceCreatesMissingDestination() throws {
        let model = dir.appendingPathComponent("model.bin")
        let fresh = dir.appendingPathComponent("fresh.bin")
        try Data("new".utf8).write(to: fresh)
        try WhisperModelFile.replace(model, with: fresh)
        XCTAssertEqual(try Data(contentsOf: model), Data("new".utf8))
    }

    func testLoadRefusesWrongSizeModel() async throws {
        let model = dir.appendingPathComponent("model.bin")
        try Data(repeating: 1, count: 10).write(to: model)
        XCTAssertThrowsError(try WhisperModelFile.verifySize(at: model, expectedBytes: 11)) {
            XCTAssertEqual($0 as? WhisperTranscriberError, .modelSizeMismatch)
        }
        XCTAssertNoThrow(try WhisperModelFile.verifySize(at: model, expectedBytes: 10))

        let transcriber = WhisperTranscriber(modelPath: model, expectedBytes: 11)
        do {
            _ = try await transcriber.transcribeSession(micURL: nil, callURL: nil) { _ in }
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? WhisperTranscriberError, .modelSizeMismatch)
        }
    }

    /// Settings closed and opened again, or Settings and Setup both open: one
    /// transfer, and both callers get its result.
    @MainActor
    func testASecondRequestForTheSameModelJoinsTheRunningDownload() async throws {
        let helper = HeldHelper()
        let downloader = WhisperModelDownloader(helper: helper)
        let target = dir.appendingPathComponent("model.bin")
        let first = Task { @MainActor in try await downloader.download(.baseEn, to: target) }
        let second = Task { @MainActor in try await downloader.download(.baseEn, to: target) }
        while helper.downloads == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(downloader.isDownloading)

        do {
            try await downloader.download(.smallEn, to: dir.appendingPathComponent("other.bin"))
            XCTFail("a different model must wait its turn")
        } catch {
            XCTAssertEqual(
                error as? ModelDownloadError,
                .downloadFailed("Another speech model is downloading. Try again when it finishes."))
        }

        helper.release()
        try await first.value
        try await second.value
        XCTAssertEqual(helper.downloads, 1)
        XCTAssertFalse(downloader.isDownloading)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    /// Settings and the setup checklist must show the same transfer.
    func testEveryScreenUsesTheSharedDownloader() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/Views")
        for file in ["SettingsView.swift", "SetupChecklistView.swift"] {
            let text = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains("WhisperModelDownloader.shared"), file)
            XCTAssertFalse(text.contains("WhisperModelDownloader("), file)
        }
    }

    @MainActor
    func testTooLittleSpaceStopsTheDownloadBeforeItStarts() async {
        let helper = HeldHelper()
        let downloader = WhisperModelDownloader(helper: helper) { _ in 1_000_000_000 }
        do {
            try await downloader.download(.largeV3, to: dir.appendingPathComponent("model.bin"))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(
                error as? ModelDownloadError,
                .insufficientDiskSpace(neededMB: WhisperModel.largeV3.approximateSizeMB + ModelDiskSpace.headroomMB))
        }
        XCTAssertEqual(helper.downloads, 0)
    }

    /// Before the first download the models folder doesn't exist; the space is still known.
    func testFreeSpaceIsReadForAFolderNotMadeYet() throws {
        let missing = dir.appendingPathComponent("Aletheia/Models", isDirectory: true)
        XCTAssertGreaterThan(try XCTUnwrap(ModelDiskSpace.availableBytes(at: missing)), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    // MARK: - Leftovers of an interrupted download

    func testSweepRemovesOnlyThePartialFilesOfKnownModels() throws {
        let model = dir.appendingPathComponent("model.bin")
        let others = ["model.bin", "notes.txt.download", "notes.txt.partial", "audio.caf"]
        for name in others + ["model.bin.download", "model.bin.partial"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        LeftoverDownloads.sweep([model])
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left.sorted(), others.sorted())
    }

    func testSweepCoversEveryModelTheAppStores() {
        let names = Set(LeftoverDownloads.destinations.map(\.lastPathComponent))
        XCTAssertTrue(names.isSuperset(of: WhisperModel.allCases.map(\.fileName)))
        XCTAssertTrue(names.isSuperset(of: LlamaModel.allCases.map(\.fileName)))
        XCTAssertTrue(names.isSuperset(of: LlamaRuntime.retiredModelFiles.map(\.fileName)))
        XCTAssertEqual(WhisperModelFile.url(for: AppSettings.shared.whisperModel), AppSettings.shared.whisperModelPath)
    }

    func testSweepLeavesAnotherProcessesDownloadAlone() {
        XCTAssertTrue(LeftoverDownloads.shouldSweep(environment: [:], anotherCopyIsRunning: false))
        XCTAssertFalse(LeftoverDownloads.shouldSweep(environment: [:], anotherCopyIsRunning: true))
        XCTAssertFalse(LeftoverDownloads.shouldSweep(
            environment: ["XCTestConfigurationFilePath": "/x"], anotherCopyIsRunning: false))
    }

    func testPinnedSizesAreSet() {
        for model in WhisperModel.allCases { XCTAssertGreaterThan(model.expectedBytes, 100_000_000) }
    }
}
