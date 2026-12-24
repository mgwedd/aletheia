import AppKit

/// Unfinished model files, left by a download that was interrupted: the
/// connection dropped, or the app quit, crashed or lost power. The next download
/// of the same model continues one. They can be many GB and no screen lists
/// them, so any that can't or won't be continued is removed.
enum LeftoverDownloads {
    /// Where a model is stored and the digest its download must match, or nil
    /// when it can't be downloaded any more.
    struct StoredModel {
        let url: URL
        let expectedSHA256: String?
    }

    /// Every model the app stores or once stored. The sweep looks beside these files only.
    static var models: [StoredModel] {
        let speech = WhisperModel.allCases.map { model in
            StoredModel(url: WhisperModelFile.url(for: model), expectedSHA256: model.expectedSHA256)
        }
        let ai = LlamaModel.allCases.map { model in
            StoredModel(
                url: LlamaRuntime.modelURL(for: model),
                expectedSHA256: model.isWithdrawn ? nil : model.expectedSHA256)
        }
        let retired = LlamaRuntime.retiredModelFiles.map { file in
            StoredModel(url: LlamaRuntime.modelsDirectory.appendingPathComponent(file.fileName), expectedSHA256: nil)
        }
        return speech + ai + retired
    }

    /// An unfinished file nobody has continued for this long is removed at launch.
    static let keptFor: TimeInterval = 7 * 24 * 60 * 60

    /// Removes the unfinished files of `models`, never a finished model. One
    /// that the next download would continue stays for `keptFor`, but not when it
    /// is dated that far ahead: the clock was wrong, and it would never grow old.
    static func sweep(_ models: [StoredModel] = LeftoverDownloads.models, now: Date = Date()) {
        for model in models {
            var kept: URL?
            if let sha256 = model.expectedSHA256 {
                let staging = ModelFileInstaller.stagingURL(for: model.url, expectedSHA256: sha256)
                if let written = lastWritten(staging), abs(now.timeIntervalSince(written)) < keptFor { kept = staging }
            }
            ModelFileInstaller.removeLeftovers(for: model.url, except: kept)
        }
    }

    private static func lastWritten(_ file: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return attributes?[.modificationDate] as? Date
    }

    /// Runs the sweep before this launch can start a download.
    static func sweepAtLaunch() {
        if shouldSweep() { sweep() }
    }

    /// Before `destination` downloads: removes the unfinished files that this
    /// download supersedes (another version of it, or another of `fileNames`,
    /// the models of its kind) and returns how many bytes of it are already here.
    static func prepare(for destination: URL, expectedSHA256: String, among fileNames: [String]) -> Int64 {
        let folder = destination.deletingLastPathComponent()
        for name in fileNames where name != destination.lastPathComponent {
            ModelFileInstaller.removeLeftovers(for: folder.appendingPathComponent(name))
        }
        let staging = ModelFileInstaller.stagingURL(for: destination, expectedSHA256: expectedSHA256)
        ModelFileInstaller.removeLeftovers(for: destination, except: staging)
        return ModelFileInstaller.bytesOnDisk(at: staging)
    }

    /// False when another process may be downloading into the same container:
    /// a second copy of the app, or the app this process stands in for while it
    /// hosts tests or a fixture run.
    static func shouldSweep(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        anotherCopyIsRunning: Bool = LeftoverDownloads.anotherCopyIsRunning
    ) -> Bool {
        #if DEBUG
        if FixtureMode.isActive { return false }
        #endif
        return !TestHost.isHostingTests(environment: environment) && !anotherCopyIsRunning
    }

    static var anotherCopyIsRunning: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .contains { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    }
}
