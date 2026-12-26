import ScreenCaptureKit
import XCTest
@testable import Aletheia

final class CallAudioRestartPolicyTests: XCTestCase {
    private struct Gone: Error {}

    private func stream(_ code: SCStreamError.Code) -> NSError {
        NSError(domain: SCStreamErrorDomain, code: code.rawValue)
    }

    func testAStreamThatEndedByItselfIsTriedAFewTimesWithLongerWaits() {
        var policy = CallAudioRestartPolicy(delays: [1, 3])
        XCTAssertEqual(policy.nextDelay(after: stream(.noDisplayList)), 1)
        XCTAssertEqual(policy.nextDelay(after: Gone()), 3)
        XCTAssertNil(policy.nextDelay(after: Gone()))
    }

    func testAStreamTheUserEndedIsNeverTriedAgain() {
        for error in [stream(.userStopped), stream(.userDeclined), SystemAudioCaptureError.permissionDenied] as [Error] {
            var policy = CallAudioRestartPolicy()
            XCTAssertNil(policy.nextDelay(after: error), "\(error)")
            XCTAssertEqual(policy.tries, 0)
        }
    }

    func testAMissingDisplayOrAnotherSystemsErrorIsNotTheUsersChoice() {
        XCTAssertFalse(CallAudioRestartPolicy.wasEndedByUser(SystemAudioCaptureError.noDisplayAvailable))
        XCTAssertFalse(CallAudioRestartPolicy.wasEndedByUser(
            NSError(domain: NSCocoaErrorDomain, code: SCStreamError.Code.userStopped.rawValue)))
    }

    func testTriesStartOverOnlyAfterAStreamThatKeptRunning() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var policy = CallAudioRestartPolicy(delays: [1, 3])
        _ = policy.nextDelay(after: Gone())

        policy.streamStarted(at: t0)
        policy.streamStopped(at: t0.addingTimeInterval(5))
        XCTAssertEqual(policy.nextDelay(after: Gone()), 3, "a stream that keeps failing runs out of tries")

        policy.streamStarted(at: t0)
        policy.streamStopped(at: t0.addingTimeInterval(CallAudioRestartPolicy.settledAfter))
        XCTAssertEqual(policy.nextDelay(after: Gone()), 1)
    }

    func testANewRecordingGetsAllItsTries() {
        var policy = CallAudioRestartPolicy(delays: [2])
        _ = policy.nextDelay(after: Gone())
        policy.reset()
        XCTAssertEqual(policy.nextDelay(after: Gone()), 2)
    }
}

final class BoundedWaitTests: XCTestCase {
    func testWorkThatNeverReturnsIsNotWaitedFor() async {
        let hung = Task.detached { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        defer { hung.cancel() }
        let began = Date()
        await BoundedWait.run(limit: 0.05) { _ = await hung.value }
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
    }

    func testWorkThatReturnsIsWaitedForAndNoLonger() async {
        let began = Date()
        let finished = expectation(description: "finished")
        await BoundedWait.run(limit: 60) { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
    }
}
