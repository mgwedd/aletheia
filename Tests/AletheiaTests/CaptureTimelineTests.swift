import AVFoundation
import XCTest
@testable import Aletheia

/// Both tracks are placed on one timeline, so that a transcript merged from
/// them has the turns in the order they were spoken.
final class CaptureTimelineTests: XCTestCase {
    private var urls: [URL] = []

    override func tearDown() {
        for url in urls { try? FileManager.default.removeItem(at: url) }
        urls = []
        super.tearDown()
    }

    // MARK: Where a buffer belongs

    func testTheFirstSavedAudioIsZeroOnBothTracks() {
        var timeline = RecordingTimeline()
        XCTAssertEqual(timeline.offset(of: 1_000), 0)
        XCTAssertEqual(timeline.offset(of: 1_002.5), 2.5)
        XCTAssertEqual(timeline.offset(of: 999.9), 0, "never before the start")
    }

    func testPausedTimeIsLeftOut() {
        var timeline = RecordingTimeline()
        _ = timeline.offset(of: 100)
        timeline.pause(at: 110)
        timeline.pause(at: 115)  // already paused: keeps the first
        XCTAssertEqual(timeline.offset(of: 130), 10, "stands still while paused")
        timeline.resume(at: 140)
        timeline.resume(at: 150)  // not paused: ignored
        XCTAssertEqual(timeline.offset(of: 109), 9, "audio from before the pause that arrives late")
        XCTAssertEqual(timeline.offset(of: 125), 10)
        XCTAssertEqual(timeline.offset(of: 145), 15)
        timeline.pause(at: 150)
        timeline.resume(at: 160)
        XCTAssertEqual(timeline.offset(of: 165), 25)
    }

    func testAPauseBeforeTheFirstAudioTakesNothingOff() {
        var timeline = RecordingTimeline()
        timeline.pause(at: 10)
        timeline.resume(at: 20)
        XCTAssertEqual(timeline.offset(of: 20), 0)
        XCTAssertEqual(timeline.offset(of: 23), 3)
    }

    func testAStampFromAnotherClockIsReplacedByTheArrivalTime() {
        func start(_ stamp: TimeInterval?) -> TimeInterval {
            CaptureTimeline.startTime(stamp: stamp, arrival: 500, duration: 0.5)
        }
        XCTAssertEqual(start(499.2), 499.2)
        XCTAssertEqual(start(nil), 499.5)
        XCTAssertEqual(start(.nan), 499.5)
        XCTAssertEqual(start(0), 499.5)
        XCTAssertEqual(start(90_000), 499.5)
    }

    // MARK: How much silence that takes

    func testALateStartIsFilledExactly() {
        XCTAssertEqual(TrackPadding.frames(before: 1.5, written: 0, sampleRate: 48_000), 72_000)
        XCTAssertEqual(TrackPadding.frames(before: 0.1, written: 0, sampleRate: 48_000), 4_800)
        XCTAssertEqual(TrackPadding.frames(before: 0, written: 0, sampleRate: 48_000), 0)
    }

    func testAGapIsFilledAndTimingJitterIsNot() {
        XCTAssertEqual(TrackPadding.frames(before: 14, written: 160_000, sampleRate: 16_000), 64_000)
        XCTAssertEqual(TrackPadding.frames(before: 10.1, written: 160_000, sampleRate: 16_000), 0)
        XCTAssertEqual(TrackPadding.frames(before: 9, written: 160_000, sampleRate: 16_000), 0, "ahead: nothing to add")
        XCTAssertEqual(TrackPadding.frames(before: .nan, written: 0, sampleRate: 16_000), 0)
        XCTAssertEqual(TrackPadding.frames(before: 5, written: 0, sampleRate: 0), 0)
    }

    // MARK: In the files

    private func tempURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("track-\(UUID().uuidString).caf")
        urls.append(url)
        return url
    }

    /// A steady level, one second of it unless told otherwise.
    private func second(rate: Double, channels: AVAudioChannelCount, seconds: Double = 1) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let frames = Int(rate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(channels) {
            for frame in 0..<frames { data[channel][frame] = 0.25 }
        }
        return buffer
    }

    /// Whether each second of a finished file holds sound, taken at its middle.
    private func sound(in url: URL) throws -> [Bool] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData)
        let rate = Int(file.processingFormat.sampleRate)
        return stride(from: rate / 2, to: Int(buffer.frameLength), by: rate).map { data[0][$0] > 0.1 }
    }

    func testACallTrackThatStartsLateAndDropsOutStaysInStepWithTheMicrophone() throws {
        let timeline = CaptureTimeline()
        let micURL = tempURL()
        let callURL = tempURL()
        let mic = try MicFileWriter(url: micURL, format: second(rate: 16_000, channels: 1).format)
        let call = CallTrackFile(timeline: timeline)
        call.open(at: callURL)

        // The microphone runs for 8 seconds. The call begins 2 seconds in, and is away for 3.
        for t in 0..<8 {
            try mic.write(second(rate: 16_000, channels: 1), at: timeline.offset(of: 100 + Double(t)))
            if t == 2 || t == 6 || t == 7 {
                XCTAssertNil(call.write(try second(rate: 48_000, channels: 2), level: nil, start: 100 + Double(t)))
            }
        }
        mic.close()
        call.close()

        XCTAssertEqual(try sound(in: micURL), Array(repeating: true, count: 8))
        XCTAssertEqual(try sound(in: callURL), [false, false, true, false, false, false, true, true])
    }

    func testAMicrophoneThatWasAwayLeavesAGapOfTheSameLength() throws {
        let url = tempURL()
        let writer = try MicFileWriter(url: url, format: second(rate: 16_000, channels: 1).format)
        try writer.write(second(rate: 16_000, channels: 1), at: 0)
        // Back 3 seconds later, on an input with another sample rate.
        try writer.write(second(rate: 8_000, channels: 1), at: 4)
        writer.close()
        XCTAssertEqual(try sound(in: url), [true, false, false, false, true])
    }

    /// The converter holds up to half a second back at 8 kHz. That is not a gap, and
    /// it is all in the file when the input changes back and when the file is closed.
    func testSoundTheConverterHoldsBackIsNeitherAGapNorLost() throws {
        let url = tempURL()
        let writer = try MicFileWriter(url: url, format: second(rate: 48_000, channels: 1).format)
        try writer.write(second(rate: 48_000, channels: 1), at: 0)
        for tenth in 0..<17 {
            try writer.write(second(rate: 8_000, channels: 1, seconds: 0.1), at: 1 + Double(tenth) / 10)
        }
        try writer.write(second(rate: 48_000, channels: 1), at: 2.7)
        for tenth in 0..<13 {
            try writer.write(second(rate: 8_000, channels: 1, seconds: 0.1), at: 3.7 + Double(tenth) / 10)
        }
        writer.close()

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 5, accuracy: 0.1)
        XCTAssertEqual(try sound(in: url), [true, true, true, true, true])
    }

    func testAPausedSpanIsNotFilledIn() throws {
        let timeline = CaptureTimeline()
        let url = tempURL()
        let call = CallTrackFile(timeline: timeline)
        call.open(at: url)
        call.write(try second(rate: 48_000, channels: 2), level: nil, start: 100)

        timeline.pause(at: 101)
        call.isPaused = true
        call.write(try second(rate: 48_000, channels: 2), level: nil, start: 105)
        call.isPaused = false
        timeline.resume(at: 160)
        call.write(try second(rate: 48_000, channels: 2), level: nil, start: 160)
        call.close()

        XCTAssertEqual(try sound(in: url), [true, true])
    }

    func testAudioAfterTheTrackIsClosedIsDropped() throws {
        let url = tempURL()
        let call = CallTrackFile()
        call.open(at: url)
        call.write(try second(rate: 48_000, channels: 2), level: nil, start: 100)
        call.close()
        XCTAssertNil(call.write(try second(rate: 48_000, channels: 2), level: 0.5, start: 101))
        XCTAssertEqual(try sound(in: url), [true])
        XCTAssertEqual(call.writtenLevel.latest(maxAge: 60), 0)
    }

    // MARK: Keeping the file readable

    func testTheHeaderIsUpdatedAboutOnceASecondAndCatchesUpAfterAPause() {
        var schedule = HeaderFlushSchedule()
        XCTAssertFalse(schedule.isDue(at: 0), "nothing written yet")
        schedule.wroteAudio()
        XCTAssertTrue(schedule.isDue(at: 10), "the first audio at once")
        schedule.wroteAudio()
        XCTAssertFalse(schedule.isDue(at: 10.5))
        XCTAssertTrue(schedule.isDue(at: 11), "asked again while paused, with nothing new written")
        XCTAssertFalse(schedule.isDue(at: 20), "up to date")
    }

    func testARecordingThatIsNeverClosedCanBeRead() throws {
        let url = tempURL()
        let writer = try MicFileWriter(url: url, format: second(rate: 16_000, channels: 1).format)
        try writer.write(second(rate: 16_000, channels: 1), at: 0)
        try writer.write(second(rate: 16_000, channels: 1), at: 3)
        writer.flushHeader()
        // What a crash would leave behind.
        let left = tempURL()
        try FileManager.default.copyItem(at: url, to: left)
        XCTAssertGreaterThan(try AVAudioFile(forReading: left).length, 0)
        writer.close()
    }
}
