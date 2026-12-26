import Foundation

/// What callers need from the network: the update feed, the license revocation
/// list, and pinned downloads.
/// Everything goes through the bundled helper; the app itself has no network
/// access. Callers and tests use this protocol, so a fake can stand in.
protocol NetworkHelping: Sendable {
    /// The update feed's bytes.
    func fetchAppcast() async throws -> Data

    /// The signed license revocation list's bytes (unverified; see `RevocationVerifier`).
    /// Which address it comes from is the helper's business; the app can't name one.
    func fetchRevocations() async throws -> Data

    /// Downloads `asset` to `destination`, reporting `0...1` progress, and
    /// keeps it only if its SHA-256 equals `expectedSHA256`. A model continues
    /// from what an interrupted download left. Cancelling the task stops the
    /// transfer, removes what it wrote and throws `CancellationError`.
    func download(
        _ asset: AssetID,
        expectedSHA256: String,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws
}

/// The raw conversation with the helper (one XPC call per command). The real
/// one is `XPCNetworkHelperConnection`; tests substitute a fake.
protocol NetworkHelperConnection: Sendable {
    func checkForUpdates() async throws -> Data
    func fetchRevocations() async throws -> Data
    /// Writes from the position `file` is at, or a little before it, and throws
    /// `NetworkHelperClientError.cannotResume`, with nothing written, when the
    /// server has no answer that continues from there.
    func download(
        asset: AssetID,
        into file: FileHandle,
        progress: @escaping @Sendable (_ bytesWritten: Int64, _ bytesExpected: Int64) -> Void
    ) async throws
}

/// Keeps the Mac from idling to sleep while a file downloads. The screen may
/// still turn off. A seam, so a test can see when it is held.
struct DownloadActivity: Sendable {
    var begin: @Sendable () -> NSObjectProtocol
    var end: @Sendable (NSObjectProtocol) -> Void

    static let system = DownloadActivity(
        begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Downloading a file") },
        end: { ProcessInfo.processInfo.endActivity($0) }
    )
}

/// The app side of the helper: creates the destination file in the app's own
/// container, hands the helper a write-only handle to it, and then — in the app,
/// not the helper — verifies the pinned digest, deleting the file on a mismatch.
/// A model's unfinished file is kept when the transfer fails, for the next
/// download to continue; the digest covers the whole file, however many
/// transfers it came in.
struct NetworkHelperClient: NetworkHelping {
    /// The shared client, wired to the bundled XPC service.
    static let shared = NetworkHelperClient(connection: XPCNetworkHelperConnection())

    private let connection: NetworkHelperConnection
    private let activity: DownloadActivity

    init(connection: NetworkHelperConnection, activity: DownloadActivity = .system) {
        self.connection = connection
        self.activity = activity
    }

    func fetchAppcast() async throws -> Data {
        try await connection.checkForUpdates()
    }

    func fetchRevocations() async throws -> Data {
        try await connection.fetchRevocations()
    }

    func download(
        _ asset: AssetID,
        expectedSHA256: String,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        // Models take minutes to hours, and a sleeping Mac drops the transfer.
        let awake = activity.begin()
        defer { activity.end(awake) }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        let staging = ModelFileInstaller.stagingURL(for: destination, expectedSHA256: expectedSHA256)
        do {
            if asset.isResumable, ModelFileInstaller.bytesOnDisk(at: staging) > 0 {
                do {
                    try await transfer(asset, into: staging, onProgress: onProgress)
                } catch NetworkHelperClientError.cannotResume {
                    // Checked all the same: the whole file may be here, when the
                    // app quit during the check.
                }
                onProgress(1)
                do {
                    return try ModelFileInstaller.installVerified(
                        from: staging, to: destination, expectedSHA256: expectedSHA256)
                } catch ModelDownloadError.integrityCheckFailed {
                    // What was here is not the start of this file, or can't be
                    // continued. It is gone now: start again.
                    onProgress(0)
                }
            } else {
                ModelFileInstaller.removeLeftovers(for: destination)
            }
            try ModelFileInstaller.createStagingFile(at: staging)
            try await transfer(asset, into: staging, onProgress: onProgress)
            onProgress(1)
            // Verifies, then swaps in; on a mismatch the file is deleted.
            try ModelFileInstaller.installVerified(from: staging, to: destination, expectedSHA256: expectedSHA256)
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            if cancelled || !asset.isResumable || ModelFileInstaller.bytesOnDisk(at: staging) == 0 {
                try? FileManager.default.removeItem(at: staging)
            }
            if cancelled { throw CancellationError() }
            throw error
        }
    }

    /// Has the helper add to the end of `staging`. The file is opened write-only
    /// here, so the helper can neither read it back nor reach any other file.
    private func transfer(
        _ asset: AssetID, into staging: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        let handle = try FileHandle(forWritingTo: staging)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try await connection.download(asset: asset, into: handle) { written, expected in
            guard expected > 0 else { return }
            onProgress(min(max(Double(written) / Double(expected), 0), 1))
        }
    }
}

/// Errors from the helper arrive as NSErrors in its domain.
enum NetworkHelperClientError: Error {
    /// The download can't be continued from where the file stands.
    case cannotResume

    static func map(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == NetworkHelperConstants.errorDomain {
            if ns.code == NetworkHelperConstants.cannotResumeCode { return NetworkHelperClientError.cannotResume }
            return ModelDownloadError.downloadFailed(ns.localizedDescription)
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSXPCConnectionInterrupted || ns.code == NSXPCConnectionInvalid {
            return ModelDownloadError.downloadFailed("The network helper stopped unexpectedly. Try again.")
        }
        return error
    }
}

extension NetworkHelperClient {
    /// The helper model downloads go through; a fixture run can make it fail.
    static var forModelDownloads: NetworkHelping {
        #if DEBUG
        if let helper = FixtureMode.modelDownloadHelper { return helper }
        #endif
        return shared
    }
}
