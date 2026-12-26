import XCTest
@testable import Aletheia

final class LlamaModelTests: XCTestCase {
    func testCatalogIsWellFormed() {
        for model in LlamaModel.allCases {
            XCTAssertFalse(model.displayName.isEmpty)
            XCTAssertFalse(model.shortName.isEmpty)
            XCTAssertGreaterThan(model.approximateSizeMB, 0)
            XCTAssertTrue(model.fileName.hasSuffix(".gguf"))
            XCTAssertEqual(model.downloadURL.scheme, "https")
            XCTAssertEqual(LlamaModel(rawValue: model.rawValue), model)
        }
    }

    func testEveryModelHasA64CharLowercaseHexPin() {
        for model in LlamaModel.allCases {
            XCTAssertNotNil(model.expectedSHA256.range(of: "^[0-9a-f]{64}$", options: .regularExpression),
                            "\(model.rawValue) needs a SHA-256 pin")
        }
    }

    func testExpectedBytesMatchThePinnedSizes() {
        XCTAssertEqual(LlamaModel.llama31_8b.expectedBytes, 6_036_116_480)
        XCTAssertEqual(LlamaModel.gemma4_e2b.expectedBytes, 2_841_481_184)
        XCTAssertEqual(LlamaModel.medgemma15_4b.expectedBytes, 2_489_894_976)
        XCTAssertEqual(LlamaModel.medgemma_27b.expectedBytes, 16_546_405_376)
        XCTAssertEqual(LlamaModel.apertus8b_meditronFO.expectedBytes, 5_057_886_624)
        for model in LlamaModel.allCases {
            XCTAssertEqual(Int64(model.approximateSizeMB), (model.expectedBytes + 500_000) / 1_000_000, "\(model)")
        }
    }

    func testDownloadURLsArePinnedToACommit() {
        for model in LlamaModel.allCases {
            XCTAssertNotNil(model.revision.range(of: "^[0-9a-f]{40}$", options: .regularExpression))
            let url = model.downloadURL.absoluteString
            XCTAssertTrue(url.contains("/resolve/\(model.revision)/\(model.fileName)"), url)
            XCTAssertFalse(url.contains("/resolve/main/"), url)
            XCTAssertTrue(url.hasPrefix("https://huggingface.co/"), url)
        }
    }

    /// AppSettings loads with `LlamaModel(rawValue:) ?? .recommended(for:)`, so a
    /// persisted raw value from a retired model must not resolve (and not crash).
    func testRetiredRawValuesFallBackToRecommended() {
        for legacy in ["llama-3.2-1b-instruct-q4_k_m", "llama-3.2-3b-instruct-q4_k_m",
                       "medllama-2-7b-q4_k_s", "medgemma-4b-it-q4_k_m"] {
            XCTAssertNil(LlamaModel(rawValue: legacy))
            XCTAssertEqual(LlamaModel(rawValue: legacy) ?? .recommended(for: Self.mac(gb: 16)), .medgemma15_4b)
        }
    }

    private static func mac(gb: Int) -> HardwareCapabilities {
        HardwareCapabilities(isAppleSilicon: true, physicalMemoryGB: gb, coreCount: 8, chipDescription: "Test")
    }

    /// The 27B model is there to choose, never picked for anyone: MedGemma 4B
    /// is the default however much memory the Mac has.
    func testRecommendedIsMedGemma4BOnEveryMac() {
        for gb in [8, 16, 32, 48, 64, 128] {
            XCTAssertEqual(LlamaModel.recommended(for: Self.mac(gb: gb)), .medgemma15_4b, "\(gb) GB Apple silicon")
        }
        for gb in [8, 64] {
            let intel = HardwareCapabilities(isAppleSilicon: false, physicalMemoryGB: gb, coreCount: 8, chipDescription: "Intel")
            XCTAssertEqual(LlamaModel.recommended(for: intel), .medgemma15_4b, "\(gb) GB Intel")
        }
    }

    /// The default medical model is MedGemma 4B at every size of Mac; the 27B
    /// model stays available to choose.
    func testMedGemmaDefaultIsTheSameOnEveryMac() {
        for gb in [8, 16, 24, 31, 32, 48, 64, 128] {
            XCTAssertEqual(LlamaModel.medGemma(for: Self.mac(gb: gb)), .medgemma15_4b, "\(gb) GB")
        }
        XCTAssertTrue(LlamaModel.medgemma_27b.isSupported(on: Self.mac(gb: 48)), "still there to choose")
    }

    func testExperimentalApertusRequiresSixteenGBOnAnyMac() {
        XCTAssertFalse(LlamaModel.apertus8b_meditronFO.isSupported(on: Self.mac(gb: 8)))
        XCTAssertTrue(LlamaModel.apertus8b_meditronFO.isSupported(on: Self.mac(gb: 16)))
        let intel = HardwareCapabilities(isAppleSilicon: false, physicalMemoryGB: 16, coreCount: 8, chipDescription: "Intel")
        XCTAssertTrue(LlamaModel.apertus8b_meditronFO.isSupported(on: intel))
        XCTAssertFalse(LlamaModel.medgemma_27b.isSupported(on: intel))
    }

    func testCuratedOfferAndPriorGeneralSelection() {
        XCTAssertEqual(LlamaModel.offered(for: Self.mac(gb: 16)), [.medgemma15_4b])
        XCTAssertEqual(LlamaModel.offered(for: Self.mac(gb: 32)), [.medgemma15_4b, .medgemma_27b])
        let intel = HardwareCapabilities(isAppleSilicon: false, physicalMemoryGB: 16, coreCount: 8, chipDescription: "Intel")
        XCTAssertEqual(LlamaModel.offered(for: intel), [.medgemma15_4b])
        XCTAssertEqual(
            LlamaModel.offered(for: Self.mac(gb: 16), including: .llama31_8b),
            [.medgemma15_4b, .llama31_8b]
        )
    }

    // MARK: A model that can no longer be downloaded

    func testWithdrawnModelIsOfferedOnlyWhereItIsInstalledOrSelected() {
        XCTAssertEqual(LlamaModel.allCases.filter(\.isWithdrawn), [.apertus8b_meditronFO])
        XCTAssertFalse(LlamaModel.recommended(for: Self.mac(gb: 16)).isWithdrawn)
        XCTAssertEqual(
            LlamaModel.offered(for: Self.mac(gb: 16), isDownloaded: { $0 == .apertus8b_meditronFO }),
            [.medgemma15_4b, .apertus8b_meditronFO])
        XCTAssertEqual(
            LlamaModel.offered(for: Self.mac(gb: 16), including: .apertus8b_meditronFO),
            [.medgemma15_4b, .apertus8b_meditronFO])
        XCTAssertEqual(
            LlamaModel.offered(for: Self.mac(gb: 8), isDownloaded: { $0 == .apertus8b_meditronFO }),
            [.medgemma15_4b], "too little memory for it")
    }

    func testReplacementPrefersAModelAlreadyOnThisMac() {
        XCTAssertEqual(LlamaModel.replacement(on: Self.mac(gb: 16)) { _ in false }, .medgemma15_4b)
        XCTAssertEqual(LlamaModel.replacement(on: Self.mac(gb: 32)) { $0 == .medgemma_27b }, .medgemma_27b)
        XCTAssertEqual(LlamaModel.replacement(on: Self.mac(gb: 16)) { $0 == .llama31_8b }, .llama31_8b)
        XCTAssertEqual(LlamaModel.replacement(on: Self.mac(gb: 32)) { _ in true }, .medgemma15_4b)
    }

    @MainActor
    func testWithdrawnModelIsNeverRequestedFromTheHelper() async {
        let helper = CountingHelper()
        let downloader = LlamaModelDownloader(helper: helper)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).gguf")
        do {
            try await downloader.download(.apertus8b_meditronFO, to: target)
            XCTFail("a withdrawn model can't be downloaded")
        } catch {
            XCTAssertEqual(error as? ModelDownloadError, .withdrawn)
            XCTAssertTrue(ModelDownloadFailure(error, retry: {})?.actions.isEmpty == true, "trying again can't help")
        }
        XCTAssertEqual(helper.downloads, 0)
        XCTAssertEqual(
            ModelDownloadFailure(ModelDownloadError.downloadFailed("x"), retry: {})?.actions,
            ModelDownloadFailure.Action.allCases)
    }

    func testContextWindowsMatchTrainedLengths() {
        XCTAssertEqual(LlamaModel.llama31_8b.contextWindowTokens, 131_072)
        XCTAssertEqual(LlamaModel.gemma4_e2b.contextWindowTokens, 131_072)
        XCTAssertEqual(LlamaModel.medgemma15_4b.contextWindowTokens, 131_072)
        XCTAssertEqual(LlamaModel.medgemma_27b.contextWindowTokens, 131_072)
        XCTAssertEqual(LlamaModel.apertus8b_meditronFO.contextWindowTokens, 65_536)
    }

    func testFileNamesAreUnique() {
        let names = LlamaModel.allCases.map(\.fileName)
        XCTAssertEqual(Set(names).count, names.count)
    }
}

/// Counts the downloads asked of the network helper and makes none.
private final class CountingHelper: NetworkHelping, @unchecked Sendable {
    private(set) var downloads = 0
    func fetchAppcast() async throws -> Data { Data() }
    func fetchRevocations() async throws -> Data { Data() }
    func download(
        _ asset: AssetID, expectedSHA256: String, to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws { downloads += 1 }
}

final class LlamaRuntimeTests: XCTestCase {
    func testWithdrawnModelCountsAsDownloadedOnlyWhileItsFileIsWhole() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let model = LlamaModel.apertus8b_meditronFO
        XCTAssertFalse(LlamaRuntime.isDownloaded(model, in: dir))

        let file = dir.appendingPathComponent(model.fileName)
        try Data("part".utf8).write(to: file)
        XCTAssertFalse(LlamaRuntime.isDownloaded(model, in: dir), "a damaged copy can't be downloaded again")

        // A sparse file of the right length: no disk space is used.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(model.expectedBytes))
        try handle.close()
        XCTAssertTrue(LlamaRuntime.isDownloaded(model, in: dir))

        // Any other model counts when its file is there: a damaged one can be downloaded again.
        try Data("part".utf8).write(to: dir.appendingPathComponent(LlamaModel.gemma4_e2b.fileName))
        XCTAssertTrue(LlamaRuntime.isDownloaded(.gemma4_e2b, in: dir))
    }

    func testRetiredDownloadsCanBeRemovedWithoutDeletingTheCurrentModel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let retired = try XCTUnwrap(LlamaRuntime.retiredModelFiles.first)
        let oldURL = dir.appendingPathComponent(retired.fileName)
        let currentURL = dir.appendingPathComponent(LlamaModel.medgemma15_4b.fileName)
        try Data("old".utf8).write(to: oldURL)
        try Data("current".utf8).write(to: currentURL)
        XCTAssertEqual(LlamaRuntime.retiredDownloadedModels(in: dir).map(\.id), [retired.id])
        try LlamaRuntime.removeRetiredModel(retired, in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentURL.path))
    }

    func testModelURLIsUnderModelsDirectoryWithFileName() {
        let url = LlamaRuntime.modelURL(for: .llama31_8b)
        XCTAssertEqual(url.lastPathComponent, LlamaModel.llama31_8b.fileName)
        XCTAssertTrue(url.deletingLastPathComponent().lastPathComponent == "Models")
    }

    func testUnusedDownloadedModelsAndRemoveModel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let gemmaURL = dir.appendingPathComponent(LlamaModel.gemma4_e2b.fileName)
        try Data("weights".utf8).write(to: gemmaURL)
        try Data("resume".utf8).write(to: gemmaURL.appendingPathExtension("resume"))
        try Data("half".utf8).write(
            to: ModelFileInstaller.stagingURL(for: gemmaURL, expectedSHA256: LlamaModel.gemma4_e2b.expectedSHA256))

        XCTAssertEqual(LlamaRuntime.unusedDownloadedModels(besides: .llama31_8b, in: dir), [.gemma4_e2b])
        XCTAssertTrue(LlamaRuntime.unusedDownloadedModels(besides: .gemma4_e2b, in: dir).isEmpty)

        try LlamaRuntime.removeModel(.gemma4_e2b, in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
        XCTAssertTrue(LlamaRuntime.unusedDownloadedModels(besides: .llama31_8b, in: dir).isEmpty)
    }
}

final class LlamaInstallVerifiedTests: XCTestCase {
    private func tmpDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func testMismatchKeepsExistingGoodModelAndRemovesPartial() throws {
        let dir = try tmpDir()
        let dest = dir.appendingPathComponent("m.gguf")
        let download = dir.appendingPathComponent("tmp-download")
        try Data("good".utf8).write(to: dest)
        try Data("bad".utf8).write(to: download)
        XCTAssertThrowsError(try ModelFileInstaller.installVerified(
            from: download, to: dest, expectedSHA256: String(repeating: "0", count: 64)))
        XCTAssertEqual(try Data(contentsOf: dest), Data("good".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["m.gguf"])
    }

    func testMatchReplacesExistingAndLeavesNoPartialOrResumeFile() throws {
        let dir = try tmpDir()
        let dest = dir.appendingPathComponent("m.gguf")
        let download = dir.appendingPathComponent("tmp-download")
        try Data("old".utf8).write(to: dest)
        try Data("new".utf8).write(to: download)
        try Data("resume".utf8).write(to: dest.appendingPathExtension("resume"))
        let sha = try ModelDigest.sha256(ofFileAt: download)
        try ModelFileInstaller.installVerified(from: download, to: dest, expectedSHA256: sha)
        XCTAssertEqual(try Data(contentsOf: dest), Data("new".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["m.gguf"])
    }

    func testDiskSpaceCheckRefusesWhenVolumeIsTooFull() throws {
        let dir = try tmpDir()
        let sizeMB = LlamaModel.gemma4_e2b.approximateSizeMB
        let neededMB = sizeMB + ModelDiskSpace.headroomMB
        XCTAssertThrowsError(
            try ModelDiskSpace.verify(sizeMB: sizeMB, at: dir) { _ in Int64(neededMB) * 1_000_000 - 1 }
        ) { error in
            XCTAssertEqual(error as? ModelDownloadError, .insufficientDiskSpace(neededMB: neededMB))
        }

        // MB of 10^6 bytes, like the model sizes: exactly what the message asks for is enough.
        XCTAssertNoThrow(
            try ModelDiskSpace.verify(sizeMB: sizeMB, at: dir) { _ in Int64(neededMB) * 1_000_000 }
        )
    }

    /// The unfinished file of `model` beside `dest`, `megabytes` long (sparse: no disk space is used).
    private func unfinished(_ model: LlamaModel, for dest: URL, megabytes: Int) throws -> URL {
        let staging = ModelFileInstaller.stagingURL(for: dest, expectedSHA256: model.expectedSHA256)
        try ModelFileInstaller.createStagingFile(at: staging)
        let handle = try FileHandle(forWritingTo: staging)
        try handle.truncate(atOffset: UInt64(megabytes) * 1_000_000)
        try handle.close()
        return staging
    }

    /// Only the part still to come needs room, and a refusal keeps the part that is there.
    @MainActor
    func testAContinuedDownloadNeedsRoomOnlyForTheRest() async throws {
        let model = LlamaModel.medgemma15_4b
        let dest = try tmpDir().appendingPathComponent("m.gguf")
        let staging = try unfinished(model, for: dest, megabytes: 2000)
        let neededMB = model.approximateSizeMB - 2000 + ModelDiskSpace.headroomMB
        let needed = Int64(neededMB) * 1_000_000

        let refused = CountingHelper()
        do {
            try await LlamaModelDownloader(helper: refused) { _ in needed - 1 }.download(model, to: dest)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? ModelDownloadError, .insufficientDiskSpace(neededMB: neededMB))
        }
        XCTAssertEqual(refused.downloads, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))

        let helper = CountingHelper()
        try await LlamaModelDownloader(helper: helper) { _ in needed }.download(model, to: dest)
        XCTAssertEqual(helper.downloads, 1)
    }

    /// Recordings need the room more than an unfinished download does.
    @MainActor
    func testAnUnfinishedDownloadIsNotLeftOnANearlyFullDisk() async throws {
        let model = LlamaModel.medgemma15_4b
        let dest = try tmpDir().appendingPathComponent("m.gguf")
        let staging = try unfinished(model, for: dest, megabytes: 100)
        do {
            try await LlamaModelDownloader(helper: CountingHelper()) { _ in 1_000_000 }.download(model, to: dest)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(error is ModelDownloadError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    /// What an earlier version of a model left must not count against this one.
    @MainActor
    func testLeftoverFromAnInterruptedDownloadIsRemovedBeforeTheSpaceCheck() async throws {
        let dest = try tmpDir().appendingPathComponent("m.gguf")
        let leftover = ModelFileInstaller.stagingURL(for: dest, expectedSHA256: String(repeating: "0", count: 64))
        try Data("half".utf8).write(to: leftover)
        let helper = CountingHelper()
        let downloader = LlamaModelDownloader(helper: helper) { _ in
            FileManager.default.fileExists(atPath: leftover.path) ? 0 : Int64.max
        }
        try await downloader.download(.medgemma15_4b, to: dest)
        XCTAssertEqual(helper.downloads, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    }

    func testStatusLabelShowsVerificationAt100Percent() {
        XCTAssertEqual(LlamaModelDownloader.statusLabel(forProgress: 0.42), "Downloading model… (42%)")
        XCTAssertEqual(LlamaModelDownloader.statusLabel(forProgress: 1.0), "Verifying downloaded model…")
    }

    func testDiskSpaceCheckAllowsUnknownVolumeCapacityAndFormatsError() throws {
        let dir = try tmpDir()
        XCTAssertNoThrow(
            try ModelDiskSpace.verify(sizeMB: LlamaModel.llama31_8b.approximateSizeMB, at: dir) { _ in nil }
        )
        let err = ModelDownloadError.insufficientDiskSpace(neededMB: 3353)
        XCTAssertEqual(
            err.errorDescription,
            "Not enough free disk space to download the model (at least 3.4 GB required)."
        )
    }
}
