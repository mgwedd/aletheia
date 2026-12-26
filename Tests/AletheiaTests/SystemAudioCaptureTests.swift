import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import Aletheia

/// `SystemAudioCapture.startStream()` makes one `SCShareableContent` call, so a
/// declined grant must surface as Aletheia's own actionable message rather
/// than a raw ScreenCaptureKit error. The live calls can't run here, but the
/// mapping they feed into can.
final class SystemAudioCaptureTests: XCTestCase {
    func testPermissionDeniedMessageIsActionable() {
        let message = SystemAudioCaptureError.permissionDenied.errorDescription
        XCTAssertTrue(message?.contains("Screen & System Audio Recording") == true)
    }

    // MARK: pausing and writing

    @MainActor
    func testAPauseDoesNotOutliveAStopWithNoStream() async {
        let capture = SystemAudioCapture()
        capture.isPaused = true
        await capture.stop()
        XCTAssertFalse(capture.isPaused, "a pause left on would drop the next recording's call audio")
    }

    private func buffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        return buffer
    }

    @MainActor
    func testOnlySavedAudioCountsAsHeard() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("call-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let capture = SystemAudioCapture()
        try capture.open(at: url)

        capture.isPaused = true
        capture.track.write(try buffer(), level: 0.5)
        XCTAssertEqual(capture.writtenLevel.latest(maxAge: 60), 0, "a dropped buffer isn't recorded sound")

        capture.isPaused = false
        capture.track.write(try buffer(), level: 0.5)
        XCTAssertEqual(capture.writtenLevel.latest(maxAge: 60), 0.5)
    }

    func testAFailedWriteIsReportedOnce() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString)", isDirectory: true)
        let track = CallTrackFile()
        track.open(at: missing.appendingPathComponent("call.caf"))

        XCTAssertNotNil(track.write(try buffer(), level: 0.5))
        XCTAssertNil(track.write(try buffer(), level: 0.5), "once is enough")
        XCTAssertEqual(track.writtenLevel.latest(maxAge: 60), 0)
    }

    @MainActor
    func testAPauseBeforeTheStreamHasOpenedIsKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("call-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let capture = SystemAudioCapture()
        try capture.open(at: url)
        capture.isPaused = true

        capture.track.write(try buffer(), level: 0.5)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing said while paused is saved")
    }

    func testAudioFromAStreamThatWasGivenUpOnIsNotWanted() {
        let track = CallTrackFile()
        let old = NSObject(), new = NSObject()
        track.open(at: FileManager.default.temporaryDirectory.appendingPathComponent("call-\(UUID().uuidString).caf"))
        track.accept(from: ObjectIdentifier(old))
        track.accept(from: ObjectIdentifier(new))
        XCTAssertFalse(track.accepts(ObjectIdentifier(old)))
        XCTAssertTrue(track.accepts(ObjectIdentifier(new)))
        track.close()
        XCTAssertFalse(track.accepts(ObjectIdentifier(new)))
    }

    // MARK: single display fetch

    private struct Fetch: Error {}

    private func declined() -> NSError {
        NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
    }

    func testFirstDisplayIsReturnedAfterExactlyOneFetch() async throws {
        var calls = 0
        let display = try await SystemAudioCapture.firstDisplay { () -> [Int] in
            calls += 1
            return [7, 8]
        }
        XCTAssertEqual(display, 7)
        XCTAssertEqual(calls, 1)
    }

    func testNoDisplaysIsReported() async {
        do {
            _ = try await SystemAudioCapture.firstDisplay { () -> [Int] in [] }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? SystemAudioCaptureError, .noDisplayAvailable)
        }
    }

    func testUserDeclinedBecomesTheFriendlyPermissionError() async {
        var calls = 0
        do {
            _ = try await SystemAudioCapture.firstDisplay { () -> [Int] in
                calls += 1
                throw self.declined()
            }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? SystemAudioCaptureError, .permissionDenied)
        }
        XCTAssertEqual(calls, 1, "a denied fetch must not be retried or re-probed")
    }

    func testOtherFailuresPassThroughUnchanged() async {
        do {
            _ = try await SystemAudioCapture.firstDisplay { () -> [Int] in throw Fetch() }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is Fetch)
        }
    }

    func testOnlyUserDeclinedCountsAsAccessDenied() {
        XCTAssertTrue(SystemAudioCapture.isAccessDenied(declined()))
        XCTAssertFalse(SystemAudioCapture.isAccessDenied(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.noDisplayList.rawValue)))
        XCTAssertFalse(SystemAudioCapture.isAccessDenied(NSError(domain: NSCocoaErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)))
    }
}
