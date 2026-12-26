import CryptoKit
import XCTest
@testable import Aletheia

/// Stands in for the XPC connection: writes canned bytes into the handle the
/// client opened, and reports canned progress.
private final class FakeConnection: NetworkHelperConnection, @unchecked Sendable {
    var payload = Data()
    var failure: Error?
    var feed = Data()
    var revocations = Data()
    private(set) var requested: [AssetID] = []

    func checkForUpdates() async throws -> Data { feed }
    func fetchRevocations() async throws -> Data { revocations }

    func download(
        asset: AssetID,
        into file: FileHandle,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        requested.append(asset)
        progress(0, Int64(payload.count))
        try file.write(contentsOf: payload.prefix(payload.count / 2))
        progress(Int64(payload.count / 2), Int64(payload.count))
        if let failure { throw failure }
        try file.write(contentsOf: payload.suffix(from: payload.count / 2))
        progress(Int64(payload.count), Int64(payload.count))
    }
}

/// A server and the helper in front of it: sends `file` from wherever the
/// app's file stands, as the helper does.
private final class ServerConnection: NetworkHelperConnection, @unchecked Sendable {
    var file: Data
    /// The connection drops after this many bytes of a transfer.
    var dropsAfter: Int?
    /// False for a server that only ever sends a file from its start.
    var continues = true
    /// Where each transfer started.
    private(set) var starts: [Int] = []

    init(file: Data) { self.file = file }

    func checkForUpdates() async throws -> Data { Data() }
    func fetchRevocations() async throws -> Data { Data() }

    func download(
        asset: AssetID,
        into handle: FileHandle,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let start = Int(try handle.offset())
        starts.append(start)
        if start > 0, !continues || start >= file.count { throw NetworkHelperClientError.cannotResume }
        let end = min(start + (dropsAfter ?? file.count), file.count)
        try handle.write(contentsOf: file[start..<end])
        progress(Int64(end), Int64(file.count))
        if dropsAfter != nil { throw ModelDownloadError.downloadFailed("The network connection was lost.") }
    }
}

final class NetworkHelperClientTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("client-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    func testMatchingDigestInstallsTheFileAndLeavesNothingElse() async throws {
        let fake = FakeConnection()
        fake.payload = Data((0..<4096).map { UInt8($0 % 251) })
        let destination = dir.appendingPathComponent("model.bin")
        try await NetworkHelperClient(connection: fake)
            .download(.whisperBaseEn, expectedSHA256: sha(fake.payload), to: destination) { _ in }
        XCTAssertEqual(try Data(contentsOf: destination), fake.payload)
        XCTAssertEqual(leftovers(), ["model.bin"])
        XCTAssertEqual(fake.requested, [.whisperBaseEn])
    }

    func testDigestMismatchIsRejectedAndNothingIsLeftBehind() async throws {
        let fake = FakeConnection()
        fake.payload = Data("tampered bytes".utf8)
        let destination = dir.appendingPathComponent("model.bin")
        do {
            try await NetworkHelperClient(connection: fake)
                .download(.llama31_8b, expectedSHA256: sha(Data("the real bytes".utf8)), to: destination) { _ in }
            XCTFail("a wrong digest must be rejected")
        } catch let error as ModelDownloadError {
            guard case .integrityCheckFailed = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(leftovers(), [], "the downloaded file is deleted")
    }

    func testMismatchKeepsAnExistingGoodFile() async throws {
        let destination = dir.appendingPathComponent("model.bin")
        try Data("good".utf8).write(to: destination)
        let fake = FakeConnection()
        fake.payload = Data("bad".utf8)
        do {
            try await NetworkHelperClient(connection: fake)
                .download(.whisperBaseEn, expectedSHA256: sha(Data("other".utf8)), to: destination) { _ in }
            XCTFail("expected rejection")
        } catch is ModelDownloadError {}
        XCTAssertEqual(try Data(contentsOf: destination), Data("good".utf8))
        XCTAssertEqual(leftovers(), ["model.bin"])
    }

    func testProgressIsForwardedAsAFractionEndingAtOne() async throws {
        let fake = FakeConnection()
        fake.payload = Data(repeating: 1, count: 1000)
        let seen = Box()
        try await NetworkHelperClient(connection: fake)
            .download(.whisperSmallEn, expectedSHA256: sha(fake.payload), to: dir.appendingPathComponent("m.bin")) { seen.add($0) }
        let values = seen.values
        XCTAssertTrue(values.contains(0.5), "\(values)")
        XCTAssertEqual(values.last, 1)
        XCTAssertEqual(values, values.sorted())
    }

    // MARK: - An interrupted download

    private let modelBytes = Data((0..<1000).map { UInt8($0 % 249) })
    private var model: URL { dir.appendingPathComponent("m.bin") }
    private var staging: URL { ModelFileInstaller.stagingURL(for: model, expectedSHA256: sha(modelBytes)) }

    /// Downloads `modelBytes` with a client of its own, as after a relaunch.
    private func download(_ asset: AssetID = .whisperBaseEn, from server: ServerConnection) async throws {
        try await NetworkHelperClient(connection: server)
            .download(asset, expectedSHA256: sha(modelBytes), to: model) { _ in }
    }

    private func interrupt(_ server: ServerConnection, after bytes: Int, asset: AssetID = .whisperBaseEn) async {
        server.dropsAfter = bytes
        do {
            try await download(asset, from: server)
            XCTFail("expected the connection to drop")
        } catch {
            XCTAssertEqual(error as? ModelDownloadError, .downloadFailed("The network connection was lost."))
        }
        server.dropsAfter = nil
    }

    func testAnInterruptedModelContinuesFromTheBytesItHas() async throws {
        let server = ServerConnection(file: modelBytes)
        await interrupt(server, after: 400)
        await interrupt(server, after: 300)

        XCTAssertEqual(leftovers(), [staging.lastPathComponent], "never at the model's own path")
        XCTAssertEqual(try Data(contentsOf: staging), modelBytes.prefix(700))
        XCTAssertTrue(BackupExclusion.isExcluded(at: staging))
        let mode = try FileManager.default.attributesOfItem(atPath: staging.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)

        try await download(from: server)
        XCTAssertEqual(server.starts, [0, 400, 700])
        XCTAssertEqual(try Data(contentsOf: model), modelBytes)
        XCTAssertEqual(leftovers(), ["m.bin"])
        XCTAssertFalse(BackupExclusion.isExcluded(at: model), "only the unfinished file is kept out of backups")
    }

    func testAServerThatCannotContinueStartsOver() async throws {
        let server = ServerConnection(file: modelBytes)
        server.continues = false
        await interrupt(server, after: 400)
        try await download(from: server)
        XCTAssertEqual(server.starts, [0, 400, 0])
        XCTAssertEqual(try Data(contentsOf: model), modelBytes)
        XCTAssertEqual(leftovers(), ["m.bin"])
    }

    func testADamagedStartIsDownloadedAgain() async throws {
        let server = ServerConnection(file: modelBytes)
        await interrupt(server, after: 400)
        try Data(repeating: 0, count: 400).write(to: staging)
        try await download(from: server)
        XCTAssertEqual(server.starts, [0, 400, 0])
        XCTAssertEqual(try Data(contentsOf: model), modelBytes)
    }

    /// The server's file is not the pinned one any more: one fresh start, then the failure.
    func testAChangedFileIsRefusedAndLeavesNothing() async throws {
        let server = ServerConnection(file: modelBytes)
        await interrupt(server, after: 400)
        server.file = Data(repeating: 9, count: 1000)
        do {
            try await download(from: server)
            XCTFail("a file that isn't the pinned one must be refused")
        } catch let error as ModelDownloadError {
            guard case .integrityCheckFailed = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(server.starts, [0, 400, 0])
        XCTAssertEqual(leftovers(), [])
    }

    /// The app quit during the check: the whole file is there and only needs checking.
    func testAWholeUncheckedFileIsUsedWithoutDownloadingItAgain() async throws {
        let server = ServerConnection(file: modelBytes)
        await interrupt(server, after: 1000)
        try await download(from: server)
        XCTAssertEqual(server.starts, [0, 1000])
        XCTAssertEqual(try Data(contentsOf: model), modelBytes)
    }

    func testAFailureBeforeTheFirstByteLeavesNothing() async {
        await interrupt(ServerConnection(file: modelBytes), after: 0)
        XCTAssertEqual(leftovers(), [])
    }

    func testAnUpdateIsAlwaysDownloadedWhole() async throws {
        let server = ServerConnection(file: modelBytes)
        await interrupt(server, after: 400, asset: .updateArchive)
        XCTAssertEqual(leftovers(), [])
        // What a run that crashed left, of this release and of an earlier one.
        try modelBytes.prefix(400).write(to: staging)
        try Data("old".utf8).write(to: ModelFileInstaller.stagingURL(for: model, expectedSHA256: sha(Data("old".utf8))))
        try await download(.updateArchive, from: server)
        XCTAssertEqual(server.starts, [0, 0])
        XCTAssertEqual(leftovers(), ["m.bin"])
    }

    // MARK: - Cancel

    /// Cancelled once every byte is there but before it is checked and installed.
    func testCancelDuringTheCheckInstallsNothing() async throws {
        let server = ServerConnection(file: modelBytes)
        try Data("good".utf8).write(to: model)
        let digest = sha(modelBytes), target = model
        let task = Task {
            try await NetworkHelperClient(connection: server)
                .download(.whisperBaseEn, expectedSHA256: digest, to: target) { fraction in
                    if fraction == 1 { withUnsafeCurrentTask { (current: UnsafeCurrentTask?) -> Void in current?.cancel() } }
                }
        }
        do {
            try await task.value
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: model), Data("good".utf8), "an installed model stays")
        XCTAssertEqual(leftovers(), ["m.bin"])
    }

    func testAppcastPassesThrough() async throws {
        let fake = FakeConnection()
        fake.feed = Data(#"{"version":"9"}"#.utf8)
        let data = try await NetworkHelperClient(connection: fake).fetchAppcast()
        XCTAssertEqual(data, fake.feed)
    }

    func testRevocationListPassesThrough() async throws {
        let fake = FakeConnection()
        fake.revocations = Data("ALETR1.e30.AAAA".utf8)
        let data = try await NetworkHelperClient(connection: fake).fetchRevocations()
        XCTAssertEqual(data, fake.revocations)
    }

    func testHelperErrorsAreMappedToDownloadFailures() {
        let helperError = NSError(domain: NetworkHelperConstants.errorDomain, code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "The helper won't connect to example.com."])
        XCTAssertEqual(
            NetworkHelperClientError.map(helperError) as? ModelDownloadError,
            .downloadFailed("The helper won't connect to example.com."))
        let refusal = NSError(domain: NetworkHelperConstants.errorDomain, code: HelperError.cannotResume.code)
        XCTAssertEqual(NetworkHelperClientError.map(refusal) as? NetworkHelperClientError, .cannotResume)
    }

    /// A helper that can't be reached is reported as a failure, never as a
    /// silent cancellation.
    func testMissingServiceIsAFailureNotACancellation() async {
        let connection = XPCNetworkHelperConnection(serviceName: "com.aletheia.no-such-service-\(UUID().uuidString)")
        do {
            _ = try await connection.checkForUpdates()
            XCTFail("expected a failure")
        } catch {
            XCTAssertFalse(error is CancellationError, "got \(error)")
            XCTAssertTrue(error is ModelDownloadError, "got \(error)")
        }
    }

    /// The Mac is kept awake for the whole transfer and let go afterwards,
    /// also when the transfer fails.
    func testTheMacStaysAwakeOnlyWhileAFileDownloads() async throws {
        for failure in [nil, ModelDownloadError.downloadFailed("boom")] {
            let fake = FakeConnection()
            fake.payload = Data(repeating: 3, count: 100)
            fake.failure = failure
            let held = Box()
            let activity = DownloadActivity(begin: { held.add(1); return NSObject() }, end: { _ in held.add(-1) })
            let during = Box()
            try? await NetworkHelperClient(connection: fake, activity: activity)
                .download(.whisperBaseEn, expectedSHA256: sha(fake.payload), to: dir.appendingPathComponent("m.bin")) { _ in
                    during.add(held.values.reduce(0, +))
                }
            XCTAssertFalse(during.values.isEmpty)
            XCTAssertTrue(during.values.allSatisfy { $0 == 1 }, "\(during.values)")
            XCTAssertEqual(held.values, [1, -1])
        }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return stored }
}
