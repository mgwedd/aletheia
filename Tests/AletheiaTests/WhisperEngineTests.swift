import XCTest
import WhisperEngine
@testable import Aletheia

/// The whisper.cpp wrapper.
final class WhisperEngineTests: XCTestCase {
    func testLinksTheCurrentWhisperCpp() {
        XCTAssertTrue(WhisperEngine.version.hasPrefix("1.9"), WhisperEngine.version)
    }

    func testSegmentTimesAreHundredthsOfASecond() {
        XCTAssertEqual(WhisperEngine.seconds(fromCentiseconds: 0), 0)
        XCTAssertEqual(WhisperEngine.seconds(fromCentiseconds: 150), 1.5)
        XCTAssertEqual(WhisperEngine.seconds(fromCentiseconds: 360_000), 3600)
    }

    func testThreadsLeaveRoomAndAreCapped() {
        XCTAssertEqual(WhisperEngine.recommendedThreads(activeCores: 1), 1)
        XCTAssertEqual(WhisperEngine.recommendedThreads(activeCores: 4), 2)
        XCTAssertEqual(WhisperEngine.recommendedThreads(activeCores: 8), 6)
        XCTAssertEqual(WhisperEngine.recommendedThreads(activeCores: 14), 8)
    }

    func testMissingModelIsAnErrorNotACrash() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-model-\(UUID()).bin")
        XCTAssertThrowsError(try WhisperEngine(modelPath: missing)) {
            XCTAssertEqual($0 as? WhisperEngineError, .modelLoadFailed)
        }
    }

    func testAFileThatIsNotAModelIsAnErrorNotACrash() throws {
        let junk = FileManager.default.temporaryDirectory.appendingPathComponent("junk-\(UUID()).bin")
        try Data(repeating: 7, count: 4096).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }
        // CPU only: this must fail at model load, so there is no reason to pay for
        // a Metal shader compile (unmeasured on CI; see issue #350).
        XCTAssertThrowsError(try WhisperEngine(modelPath: junk, useGPU: false)) {
            XCTAssertEqual($0 as? WhisperEngineError, .modelLoadFailed)
        }
    }

    // MARK: Voice detection (bundled, so it runs everywhere)

    /// A spoken "ah": a 200 Hz voice through the resonances of a vowel, with a
    /// second of near-silence on each side.
    private func vowel(milliseconds: Int) -> [Float] {
        let rate = 16_000.0
        let count = milliseconds * 16
        var voice = [Double](repeating: 0, count: count)
        for index in stride(from: 0, to: count, by: 80) { voice[index] = 1 }
        let resonances: [(frequency: Double, bandwidth: Double)] = [(700, 80), (1200, 90), (2600, 120)]
        for resonance in resonances {
            let radius = exp(-Double.pi * resonance.bandwidth / rate)
            let angle = 2 * Double.pi * resonance.frequency / rate
            let feedback = 2 * radius * cos(angle)
            var last = 0.0, beforeLast = 0.0
            for index in 0..<count {
                let value = voice[index] + feedback * last - radius * radius * beforeLast
                beforeLast = last
                last = value
                voice[index] = value
            }
        }
        let peak = voice.map { abs($0) }.max() ?? 1
        var samples = [Float](repeating: 0, count: 3 * 16_000)
        for index in 0..<count { samples[16_000 + index] = Float(0.3 * voice[index] / peak) }
        return samples
    }

    func testAOneWordAnswerIsHeard() throws {
        let heard = try WhisperEngine.speechStretches(in: vowel(milliseconds: 200))
        XCTAssertEqual(heard.count, 1)
        let answer = try XCTUnwrap(heard.first)
        XCTAssertLessThan(answer.start, 0.9, "with room before the word")
        XCTAssertGreaterThan(answer.end, 1.3, "with room after the word")
    }

    func testSilenceTonesAndClicksAreNotSpeech() throws {
        var clicks = [Float](repeating: 0, count: 3 * 16_000)
        for start in stride(from: 4_000, to: clicks.count - 200, by: 5_000) {
            for index in 0..<200 {
                let level: Float = 0.3 * exp(-Float(index) / 40)
                clicks[start + index] = index % 2 == 0 ? level : -level
            }
        }
        let silence = [Float](repeating: 0, count: 16_000)
        for (name, samples) in [("silence", silence), ("tone", Array(tone.prefix(16_000))), ("clicks", clicks)] {
            XCTAssertEqual(try WhisperEngine.speechStretches(in: samples).count, 0, name)
        }
    }

    // MARK: Times beside a removed silence

    /// The client speaks, is silent for a minute, and speaks again.
    private let turns: [WhisperEngine.SpeechStretch] = [(start: 17.98, end: 20.74), (start: 80.66, end: 82.15)]

    private func aligned(from start: TimeInterval, to end: TimeInterval) -> [TimeInterval] {
        let segment = WhisperSegment(start: start, end: end, text: "No.")
        return WhisperEngine.aligned([segment], to: turns).flatMap { [$0.start, $0.end] }
    }

    func testAReplyAfterASilenceStartsWhereItIsSpoken() {
        // Whisper's start 0.04 s early lands mid-silence, 0.1 s early at its
        // beginning, and a little earlier still in the turn before it.
        for early in [56.69, 20.75, 20.74, 20.5] {
            XCTAssertEqual(aligned(from: early, to: 82.15), [80.66, 82.15], "started at \(early)")
        }
        // A one-word answer: little of it lies past the silence.
        for early in [20.74, 20.7] {
            XCTAssertEqual(aligned(from: early, to: 80.9), [80.66, 80.9], "a short answer started at \(early)")
        }
    }

    func testALineBeforeASilenceEndsWhereItIsSpoken() {
        for late in [56.69, 80.66, 80.9] {
            XCTAssertEqual(aligned(from: 17.98, to: late), [17.98, 20.74], "ended at \(late)")
        }
        XCTAssertEqual(aligned(from: 20.5, to: 20.8), [20.5, 20.74], "a last short word stays with its turn")
    }

    func testTimesInsideSpeechAreLeftAlone() {
        XCTAssertEqual(aligned(from: 18, to: 20.3), [18, 20.3])
        XCTAssertEqual(aligned(from: 81, to: 82), [81, 82])
        XCTAssertEqual(aligned(from: 18, to: 82), [18, 82], "one line that holds both turns keeps its span")
        let line = WhisperSegment(start: 1.9, end: 4, text: "No.")
        XCTAssertEqual(WhisperEngine.aligned([line], to: []), [line])
        XCTAssertEqual(WhisperEngine.aligned([line], to: [(start: 0, end: 2), (start: 2.2, end: 4)]), [line], "a short pause")
    }

    func testAnAnswerIsPrintedAfterItsQuestion() {
        let client = WhisperEngine.aligned([
            WhisperSegment(start: 17.98, end: 20.74, text: "I've been sleeping badly since the move."),
            WhisperSegment(start: 20.74, end: 82.15, text: "No, not for a long time."),
        ], to: turns)
        let question = TranscribedLine(source: "You", startTime: 21.5, endTime: 32, text: "Have you felt this way before?")
        let lines = client.map { TranscribedLine(source: "Call audio", startTime: $0.start, endTime: $0.end, text: $0.text) }
        XCTAssertEqual(WhisperTranscriber.assemble([question] + lines), """
        [00:17] Call audio: I've been sleeping badly since the move.
        [00:21] You: Have you felt this way before?
        [01:20] Call audio: No, not for a long time.
        """)
    }

    // MARK: With a real model (skipped where none is downloaded, e.g. CI)

    private func downloadedModel() throws -> URL {
        let model = AppSettings.shared.whisperModelPath
        try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path), "No speech model downloaded on this Mac")
        return model
    }

    /// Five seconds of a 440 Hz tone at 16 kHz: real work for the model, no speech.
    private var tone: [Float] {
        (0..<(16_000 * 5)).map { 0.2 * sin(2 * .pi * 440 * Float($0) / 16_000) }
    }

    func testTranscribesWithTheDownloadedModel() throws {
        let engine = try WhisperEngine(modelPath: try downloadedModel())
        var lastProgress = 0.0
        let segments = try engine.transcribe(samples: tone, onProgress: { lastProgress = max(lastProgress, $0) })
        XCTAssertLessThanOrEqual(lastProgress, 1)
        // A pure tone isn't speech: VAD drops it, so nothing is decoded and
        // nothing can be hallucinated.
        XCTAssertEqual(segments, [])
    }

    func testAbortStopsAndReturnsNothing() throws {
        let engine = try WhisperEngine(modelPath: try downloadedModel())
        XCTAssertThrowsError(try engine.transcribe(samples: tone, shouldAbort: { true })) {
            XCTAssertEqual($0 as? WhisperEngineError, .aborted)
        }
    }

    func testCancellingTheTaskThrowsCancellation() async throws {
        let model = try downloadedModel()
        let samples = tone
        let task = Task { try await WhisperTranscriber.segments(for: samples, modelPath: model, onProgress: { _ in }) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled transcription returned text")
        } catch is CancellationError {
        }
    }
}
