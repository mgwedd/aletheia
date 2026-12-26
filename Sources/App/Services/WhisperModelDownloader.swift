import Foundation

enum ModelDownloadError: LocalizedError, Equatable {
    case noDestination
    case downloadFailed(String)
    case integrityCheckFailed(expected: String, actual: String)
    case insufficientDiskSpace(neededMB: Int)
    /// The model is no longer available from its source (`LlamaModel.isWithdrawn`).
    case withdrawn

    var errorDescription: String? {
        switch self {
        case .noDestination: return "No download destination was set."
        case .downloadFailed(let message): return "Couldn't download the model: \(message)"
        case .integrityCheckFailed:
            return "The downloaded model failed its integrity check and was discarded. Please try downloading it again."
        case .insufficientDiskSpace(let neededMB):
            // In GB as Finder counts them, rounded up so "at least" stays true.
            let formatted = String(format: "%.1f GB", (Double(neededMB) / 100).rounded(.up) / 10)
            return "Not enough free disk space to download the model (at least \(formatted) required)."
        case .withdrawn:
            return "This model can no longer be downloaded. Choose another in Settings › AI and models."
        }
    }
}

/// Downloads a whisper.cpp ggml model file from Hugging Face, with progress, so
/// getting a working transcription model never requires a Terminal or Homebrew.
///
/// The transfer is made by the bundled network helper (the app has no network
/// access); this class asks it for the model by `AssetID`, then the client
/// verifies the pinned SHA-256 and swaps the file in.
///
/// One app-wide instance (`shared`), like `LlamaModelDownloader`, so Settings
/// and the setup checklist see the same transfer: progress survives closing a
/// window, a second request joins the running download, and Cancel on either
/// stops it for both.
final class WhisperModelDownloader: ObservableObject {
    static let shared = WhisperModelDownloader()

    @Published var progress: Double = 0
    @Published var isDownloading = false
    @Published var lastError: String?

    private let helper: NetworkHelping
    private let availableBytes: (URL) -> Int64?
    /// The running `download`, so a second caller waits on it.
    @MainActor private var inFlight: (destination: URL, task: Task<Void, Error>)?

    init(
        helper: NetworkHelping = NetworkHelperClient.forModelDownloads,
        availableBytes: @escaping (URL) -> Int64? = ModelDiskSpace.availableBytes(at:)
    ) {
        self.helper = helper
        self.availableBytes = availableBytes
    }

    /// Fetches a speech model, driving `@Published progress`. A call while the
    /// same file is downloading waits for that download; a different file is refused.
    @MainActor
    func download(_ model: WhisperModel, to destinationURL: URL) async throws {
        while let running = inFlight {
            if running.task.isCancelled {
                // Cancelled and asked for again: starts once the first has stopped.
                _ = await running.task.result
                continue
            }
            guard running.destination == destinationURL else {
                throw ModelDownloadError.downloadFailed("Another speech model is downloading. Try again when it finishes.")
            }
            return try await running.task.value
        }
        let task = Task { @MainActor in
            defer { inFlight = nil }
            try await fetch(model, to: destinationURL)
        }
        inFlight = (destinationURL, task)
        try await task.value
    }

    /// Stops the running download, if there is one, on every screen that shows
    /// it. What it had written is removed.
    @MainActor
    func cancel() { inFlight?.task.cancel() }

    @MainActor
    private func fetch(_ model: WhisperModel, to destinationURL: URL) async throws {
        let directory = destinationURL.deletingLastPathComponent()
        // First, so an unfinished download this one replaces doesn't take the room it needs.
        let bytesHere = LeftoverDownloads.prepare(
            for: destinationURL, expectedSHA256: model.expectedSHA256, among: WhisperModel.allCases.map(\.fileName))

        isDownloading = true
        progress = 0
        lastError = nil
        defer { isDownloading = false }

        do {
            try ModelDiskSpace.verify(
                sizeMB: model.approximateSizeMB, bytesHere: bytesHere, at: directory, availableBytes: availableBytes)
            try await helper.download(
                AssetID(model),
                expectedSHA256: model.expectedSHA256,
                to: destinationURL
            ) { [weak self] fraction in
                DispatchQueue.main.async { self?.progress = fraction }
            }
        } catch {
            if !(error is CancellationError) { lastError = error.localizedDescription }
            // An unfinished file isn't worth filling the disk for: recordings need the room.
            if ModelDiskSpace.isNearlyFull(at: directory, availableBytes: availableBytes) {
                ModelFileInstaller.removeLeftovers(for: destinationURL)
            }
            throw error
        }
    }
}

enum WhisperModelFile {
    /// On-disk location of a downloaded speech model.
    static func url(for model: WhisperModel) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aletheia", isDirectory: true)
            .appendingPathComponent(model.fileName)
    }

    /// Puts `new` at `destination` without a window where neither model exists:
    /// an existing file is swapped atomically, so a failure leaves it untouched.
    static func replace(_ destination: URL, with new: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: new)
        } else {
            try fm.moveItem(at: new, to: destination)
        }
    }

    /// Cheap load-time check that the stored model is the pinned size.
    static func verifySize(at url: URL, expectedBytes: Int64) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let actual = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        guard actual == expectedBytes else {
            throw WhisperTranscriberError.modelSizeMismatch
        }
    }
}
