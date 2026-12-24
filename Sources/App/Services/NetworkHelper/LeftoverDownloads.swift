import AppKit

/// Partial model files left by a run that ended in the middle of a download
/// (it quit, crashed or lost power). They can be many GB, no screen lists them,
/// and nothing resumes them, so they are removed at the next launch.
enum LeftoverDownloads {
    /// Where every model is stored. The sweep looks beside these files only.
    static var destinations: [URL] {
        WhisperModel.allCases.map(WhisperModelFile.url(for:))
            + LlamaModel.allCases.map(LlamaRuntime.modelURL(for:))
            + LlamaRuntime.retiredModelFiles.map { LlamaRuntime.modelsDirectory.appendingPathComponent($0.fileName) }
    }

    /// Removes the partial files of each model in `destinations`, never a
    /// finished model.
    static func sweep(_ destinations: [URL] = LeftoverDownloads.destinations) {
        destinations.forEach(ModelFileInstaller.removeLeftovers(for:))
    }

    /// Runs the sweep before this launch can start a download.
    static func sweepAtLaunch() {
        if shouldSweep() { sweep() }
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
