import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import Aletheia

/// `SystemAudioCapture.start()` makes one `SCShareableContent` call, so a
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
        capture.fileURL = url

        capture.isPaused = true
        capture.write(try buffer(), level: 0.5)
        XCTAssertEqual(capture.writtenLevel.latest(maxAge: 60), 0, "a dropped buffer isn't recorded sound")

        capture.isPaused = false
        capture.write(try buffer(), level: 0.5)
        XCTAssertEqual(capture.writtenLevel.latest(maxAge: 60), 0.5)
    }

    @MainActor
    func testAFailedWriteIsReportedOnceAndNotAsAStoppedStream() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString)", isDirectory: true)
        let capture = SystemAudioCapture()
        capture.fileURL = missing.appendingPathComponent("call.caf")
        var failures = 0
        var stops = 0
        capture.onWriteFailure = { _ in failures += 1 }
        capture.onError = { _ in stops += 1 }

        capture.write(try buffer(), level: 0.5)
        capture.write(try buffer(), level: 0.5)

        XCTAssertEqual(failures, 1)
        XCTAssertEqual(stops, 0)
        XCTAssertEqual(capture.writtenLevel.latest(maxAge: 60), 0)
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
