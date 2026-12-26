import Foundation

/// Downloads a GGUF model for the embedded llama.cpp backend, with progress,
/// so getting a working local model never needs a Terminal step. Mirrors
/// `WhisperModelDownloader`; weights land in Application Support and refresh
/// independently of the app binary.
///
/// One app-wide instance (`shared`), so Settings, the setup checklist and the
/// AI-engine alert all see the same transfer: progress survives closing a
/// window, a second request joins the running download instead of racing it on
/// the same file, and Cancel on any of them stops it for all. The transfer
/// itself is made by the bundled network helper (the app has no network access).
final class LlamaModelDownloader: ObservableObject {
    static let shared = LlamaModelDownloader()

    @Published var progress: Double = 0
    @Published var isDownloading = false
    @Published var statusText = ""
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

    /// Fetches a built-in `LlamaModel`, driving `@Published progress`. A call
    /// while the same file is downloading waits for that download; a different
    /// file is refused, and so is a withdrawn model. Loaded weights are dropped
    /// after a successful download so a re-downloaded model is the one that runs.
    @MainActor
    func download(_ model: LlamaModel, to destinationURL: URL, onProgress: @escaping (Double) -> Void = { _ in }) async throws {
        guard !model.isWithdrawn else { throw ModelDownloadError.withdrawn }
        while let running = inFlight {
            if running.task.isCancelled {
                // Cancelled and asked for again: starts once the first has stopped.
                _ = await running.task.result
                continue
            }
            guard running.destination == destinationURL else {
                throw ModelDownloadError.downloadFailed("Another AI model is downloading. Try again when it finishes.")
            }
            return try await running.task.value
        }
        let task = Task { @MainActor in
            defer { inFlight = nil }
            try await fetch(model.asset, to: destinationURL, onProgress: onProgress)
            LlamaRuntime.unloadAll()
        }
        inFlight = (destinationURL, task)
        try await task.value
    }

    /// Stops the running download, if there is one, on every screen that shows
    /// it. What it had written is removed.
    @MainActor
    func cancel() { inFlight?.task.cancel() }

    /// `ModelDownloadProvider`: the direct-download (HTTP) implementation of the
    /// seam. Drives `@Published progress`/`isDownloading` for the Settings UI and
    /// also forwards progress to `onProgress`, verifying the pinned digest before
    /// the file is accepted.
    @MainActor
    func fetch(
        _ asset: ModelAsset,
        to destinationURL: URL,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        let directory = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // First, so an unfinished download this one replaces doesn't take the room it needs.
        let bytesHere = LeftoverDownloads.prepare(
            for: destinationURL, expectedSHA256: asset.expectedSHA256, among: LlamaModel.allCases.map(\.fileName))

        isDownloading = true
        progress = 0
        statusText = "Downloading model…"
        lastError = nil
        defer {
            isDownloading = false
            statusText = ""
        }

        guard let model = LlamaModel(rawValue: asset.id) else {
            throw ModelDownloadError.downloadFailed("That model isn't one Aletheia can download.")
        }
        do {
            try ModelDiskSpace.verify(
                sizeMB: asset.approximateSizeMB, bytesHere: bytesHere, at: directory, availableBytes: availableBytes)
            try await helper.download(
                AssetID(model),
                expectedSHA256: asset.expectedSHA256,
                to: destinationURL
            ) { [weak self] fraction in
                let status = Self.statusLabel(forProgress: fraction)
                DispatchQueue.main.async {
                    self?.progress = fraction
                    self?.statusText = status
                    onProgress(fraction)
                }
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

extension LlamaModelDownloader: ModelDownloadProvider {}

extension LlamaModelDownloader {
    static func statusLabel(forProgress fraction: Double) -> String {
        if fraction >= 1.0 {
            return "Verifying downloaded model…"
        }
        return "Downloading model… (\(Int(min(max(fraction, 0), 1) * 100))%)"
    }
}
