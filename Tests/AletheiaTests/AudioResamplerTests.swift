import AVFoundation
import XCTest
@testable import Aletheia

final class AudioResamplerTests: XCTestCase {
    func testAudioResamplerErrorDescription() {
        XCTAssertNotNil(AudioResamplerError.conversionFailed.errorDescription)
        XCTAssertTrue(AudioResamplerError.conversionFailed.errorDescription?.contains("transcription") == true)
    }

    func testLoadWhisperSamplesWithValidAudioFile() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-\(UUID().uuidString).wav")

        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600) else {
            XCTFail("Failed to create AVAudioPCMBuffer")
            return
        }

        buffer.frameLength = 1600
        if let floatData = buffer.floatChannelData {
            for i in 0..<1600 {
                floatData[0][i] = Float(Float(i) / 1600.0)
            }
        }

        do {
            let audioFile = try AVAudioFile(forWriting: tempURL, settings: format.settings)
            try audioFile.write(from: buffer)
        }

        let samples = try AudioResampler.loadWhisperSamples(from: tempURL)
        XCTAssertGreaterThan(samples.count, 0)
    }

    func testLoadWhisperSamplesWithNonexistentFileThrows() {
        let fakeURL = FileManager.default.temporaryDirectory.appendingPathComponent("nonexistent-\(UUID().uuidString).wav")
        XCTAssertThrowsError(try AudioResampler.loadWhisperSamples(from: fakeURL))
    }

    /// A recording that couldn't be read for lack of memory must not read as an empty one.
    func testARecordingThatCannotBeHeldInMemoryThrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        buffer.frameLength = 1600
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }

        XCTAssertThrowsError(try AudioResampler.loadWhisperSamples(from: url, makeBuffer: { _, _ in nil })) {
            XCTAssertTrue($0 is AudioResamplerError, "got \($0)")
        }
    }

    // MARK: - Windowed silence

    private func sine(seconds: Double, amplitude: Float, rate: Double = 16000) -> [Float] {
        (0..<Int(seconds * rate)).map { amplitude * sin(2 * .pi * 440 * Float($0) / Float(rate)) }
    }

    func testBriefSpeechInALongQuietRecordingIsNotSilent() {
        // Five minutes of nothing with two seconds of quiet speech: the
        // whole-file RMS is below the threshold, but the speech is there.
        var samples = [Float](repeating: 0, count: 5 * 60 * 16000)
        let speech = sine(seconds: 2, amplitude: 0.02)
        samples.replaceSubrange(100_000..<(100_000 + speech.count), with: speech)

        let wholeFile = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
        XCTAssertLessThan(Float(wholeFile), 0.002, "precondition: averaged over the file it looks silent")
        XCTAssertFalse(AudioResampler.isEssentiallySilent(samples))
    }

    func testAllQuietLongRecordingIsStillSilent() {
        let samples = sine(seconds: 120, amplitude: 0.001)
        XCTAssertTrue(AudioResampler.isEssentiallySilent(samples))
    }

    func testLoneClickAtTheEndIsNotSound() {
        var samples = [Float](repeating: 0, count: 3 * 16000 + 5)
        samples[samples.count - 1] = 0.05
        XCTAssertTrue(AudioResampler.isEssentiallySilent(samples))
    }

    func testShortFileIsJudgedWhole() {
        XCTAssertFalse(AudioResampler.isEssentiallySilent(sine(seconds: 0.25, amplitude: 0.02)))
        XCTAssertTrue(AudioResampler.isEssentiallySilent([Float](repeating: 0, count: 4000)))
    }

    // MARK: - Channel selection

    func testLoudestChannelIndexPicksTheHighestAndPrefersTheFirstOnTies() {
        XCTAssertEqual(AudioResampler.loudestChannelIndex(levels: [0, 0.5, 0.2]), 1)
        XCTAssertEqual(AudioResampler.loudestChannelIndex(levels: [0.3, 0.3]), 0)
        XCTAssertEqual(AudioResampler.loudestChannelIndex(levels: [0, 0]), 0)
        XCTAssertEqual(AudioResampler.loudestChannelIndex(levels: []), 0)
    }

    private func writeStereo(left: [Float], right: [Float], rate: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stereo-\(UUID().uuidString).caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)))
        buffer.frameLength = AVAudioFrameCount(left.count)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<left.count {
            data[0][index] = left[index]
            data[1][index] = right[index]
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    func testSpeechOnlyOnTheSecondChannelSurvivesLoading() throws {
        let rate = 48_000.0
        let silent = [Float](repeating: 0, count: Int(rate * 2))
        let speech = sine(seconds: 2, amplitude: 0.3, rate: rate)
        let url = try writeStereo(left: silent, right: speech, rate: rate)
        defer { try? FileManager.default.removeItem(at: url) }

        let samples = try AudioResampler.loadWhisperSamples(from: url)
        XCTAssertEqual(Double(samples.count), 2 * 16000, accuracy: 2000)
        XCTAssertFalse(AudioResampler.isEssentiallySilent(samples))
    }

    func testSpeechOnlyOnTheFirstChannelSurvivesLoading() throws {
        let rate = 44_100.0
        let silent = [Float](repeating: 0, count: Int(rate * 2))
        let speech = sine(seconds: 2, amplitude: 0.3, rate: rate)
        let url = try writeStereo(left: speech, right: silent, rate: rate)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertFalse(AudioResampler.isEssentiallySilent(try AudioResampler.loadWhisperSamples(from: url)))
    }

    /// Writes `samples` as a mono file.
    private func writeMono(_ samples: [Float], rate: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mono-\(UUID().uuidString).caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for index in samples.indices { data[0][index] = samples[index] }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    func testMonoAtTheRightRateIsLeftAlone() throws {
        let sound = sine(seconds: 2, amplitude: 0.3)
        let url = try writeMono(sound, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: url) }

        let samples = try AudioResampler.loadWhisperSamples(from: url)
        XCTAssertEqual(samples.count, sound.count)
        XCTAssertEqual(samples[10_000], sound[10_000], accuracy: 0.0001)
    }

    // MARK: - Reading a piece at a time

    /// Longer than two pieces, on two channels: nothing is lost, repeated or
    /// clicks where one piece ends and the next begins.
    func testALongRecordingComesOutWhole() throws {
        let rate = 48_000.0
        let seconds = 50.0
        let step = 2 * Double.pi * 440 / rate
        let sound = (0..<Int(seconds * rate)).map { Float(0.3 * sin(Double($0) * step)) }
        let silent = [Float](repeating: 0, count: sound.count)
        let url = try writeStereo(left: silent, right: sound, rate: rate)
        defer { try? FileManager.default.removeItem(at: url) }

        let samples = try AudioResampler.loadWhisperSamples(from: url)
        XCTAssertEqual(Double(samples.count) / 16_000, seconds, accuracy: 0.05)

        // The steepest a 440 Hz tone of this level gets from one sample to the next.
        let steepest = Float(0.3 * 2 * Double.pi * 440 / 16_000)
        let middle = samples[1_000..<(samples.count - 1_000)]
        let largestStep = zip(middle, middle.dropFirst()).reduce(Float(0)) { max($0, abs($1.1 - $1.0)) }
        XCTAssertLessThan(largestStep, steepest * 1.1)
        let quietestSecond = stride(from: 16_000, to: samples.count - 32_000, by: 16_000)
            .map { start in samples[start..<(start + 16_000)].reduce(Float(0)) { max($0, abs($1)) } }
            .min() ?? 0
        XCTAssertEqual(quietestSecond, 0.3, accuracy: 0.01)
    }

    /// The room asked for doesn't grow with the length of the recording.
    func testALongRecordingIsReadInPieces() throws {
        let short = try writeMono(sine(seconds: 1, amplitude: 0.1), rate: 16_000)
        let long = try writeMono(sine(seconds: 90, amplitude: 0.1), rate: 16_000)
        defer {
            try? FileManager.default.removeItem(at: short)
            try? FileManager.default.removeItem(at: long)
        }
        var asked: [AVAudioFrameCount] = []
        for url in [short, long] {
            _ = try AudioResampler.loadWhisperSamples(from: url) { format, frames in
                asked.append(frames)
                return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
            }
        }
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(asked.first, asked.last)
        XCTAssertLessThan(try XCTUnwrap(asked.last), 90 * 16_000)
    }

    func testChannelsFarBelowTheLoudestCarryNoSignal() {
        XCTAssertEqual(AudioResampler.channelsWithSignal(loudestSeconds: [100, 1, 0.01, 0]), [0, 1])
        XCTAssertEqual(AudioResampler.channelsWithSignal(loudestSeconds: [0, 0]), [])
        XCTAssertEqual(AudioResampler.channelsWithSignal(loudestSeconds: []), [])
    }

    /// Loudest sample around the middle of each second of the 16 kHz result.
    private func peaks(_ samples: [Float]) -> [Float] {
        stride(from: 4_000, to: samples.count - 8_000, by: 16_000).map { start in
            samples[start..<(start + 8_000)].map { abs($0) }.max() ?? 0
        }
    }

    /// One microphone per person: the therapist on the left for four seconds,
    /// then the client, quieter, on the right for one.
    func testBothPeopleAreHeardWhenEachHasAMicrophone() throws {
        let rate = 48_000.0
        let therapist = sine(seconds: 4, amplitude: 0.3, rate: rate) + [Float](repeating: 0, count: Int(rate))
        let client = [Float](repeating: 0, count: Int(rate * 4)) + sine(seconds: 1, amplitude: 0.06, rate: rate)
        let url = try writeStereo(left: therapist, right: client, rate: rate)
        defer { try? FileManager.default.removeItem(at: url) }

        let heard = peaks(try AudioResampler.loadWhisperSamples(from: url))
        XCTAssertEqual(heard.count, 5)
        XCTAssertEqual(heard.first ?? 0, 0.3, accuracy: 0.05)
        XCTAssertEqual(heard.last ?? 0, 0.06, accuracy: 0.02)
    }

    func testTheSameSoundOnBothChannelsKeepsItsLevel() throws {
        let sound = sine(seconds: 2, amplitude: 0.8, rate: 48_000)
        let url = try writeStereo(left: sound, right: sound, rate: 48_000)
        defer { try? FileManager.default.removeItem(at: url) }

        let heard = peaks(try AudioResampler.loadWhisperSamples(from: url))
        XCTAssertEqual(heard.max() ?? 0, 0.8, accuracy: 0.05)
    }

    func testChannelsInOppositePhaseDoNotCancel() throws {
        let sound = sine(seconds: 2, amplitude: 0.3, rate: 48_000)
        let url = try writeStereo(left: sound, right: sound.map { -$0 }, rate: 48_000)
        defer { try? FileManager.default.removeItem(at: url) }

        let heard = peaks(try AudioResampler.loadWhisperSamples(from: url))
        XCTAssertEqual(heard.max() ?? 0, 0.3, accuracy: 0.05)
    }
}
