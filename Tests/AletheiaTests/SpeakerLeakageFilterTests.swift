import XCTest
@testable import Aletheia

final class SpeakerLeakageFilterTests: XCTestCase {
    /// Spoken at an ordinary pace (0.4 s a word), like a real segment.
    private func mic(_ text: String, at start: TimeInterval) -> TranscribedLine {
        line("Therapist", text, from: start, to: start + 0.4 * Double(SpeakerLeakageFilter.words(in: text).count))
    }

    private func call(_ text: String, at start: TimeInterval) -> TranscribedLine {
        line("Call audio", text, from: start, to: start + 0.4 * Double(SpeakerLeakageFilter.words(in: text).count))
    }

    private func line(_ source: String, _ text: String, from start: TimeInterval, to end: TimeInterval) -> TranscribedLine {
        TranscribedLine(source: source, startTime: start, endTime: end, text: text)
    }

    private let spoken = "So I have been feeling really overwhelmed at work lately."

    func testEchoOfCallLineIsDropped() {
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [mic("so I have been feeling really overwhelmed at work lately", at: 10.4)],
            call: [call(spoken, at: 10)]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testPartialEchoContainedInCallLineIsDropped() {
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [mic("feeling really overwhelmed at work", at: 11)],
            call: [call(spoken, at: 10)]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testPunctuationCaseAndApostrophesAreIgnored() {
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [mic("I dont know what to do.", at: 5)],
            call: [call("I DON'T know, what to do!", at: 5)]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testTherapistReflectionWithNewWordsIsKept() {
        // 7 of 11 words overlap in order (0.64), under the 0.8 threshold.
        let line = mic("It sounds like you have been feeling really overwhelmed at work", at: 11)
        let result = SpeakerLeakageFilter.dropLeakedLines(mic: [line], call: [call(spoken, at: 10)])
        XCTAssertEqual(result, [line])
    }

    func testUnrelatedTherapistSpeechIsKept() {
        let line = mic("Let's talk about how you have been sleeping this month", at: 10)
        let result = SpeakerLeakageFilter.dropLeakedLines(mic: [line], call: [call(spoken, at: 10)])
        XCTAssertEqual(result, [line])
    }

    func testShortLinesAreKeptEvenWhenIdentical() {
        let yes = mic("Yes, okay.", at: 10)
        let hmm = mic("Mm-hm, I see", at: 12)
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [yes, hmm],
            call: [call("Yes, okay.", at: 10), call("Mm-hm, I see", at: 12)]
        )
        XCTAssertEqual(result, [yes, hmm])
    }

    func testMinWordsIsConfigurable() {
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [mic("Yes, okay.", at: 10)],
            call: [call("Yes, okay.", at: 10)],
            minWords: 2
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testSameWordsFarApartInTimeAreKept() {
        let line = mic("so I have been feeling really overwhelmed at work lately", at: 40)
        let result = SpeakerLeakageFilter.dropLeakedLines(mic: [line], call: [call(spoken, at: 10)])
        XCTAssertEqual(result, [line])
    }

    /// The call recording starts a moment after the mic's, so an echo can be
    /// stamped later than its source.
    func testEchoOnTracksThatStartedApartIsDropped() {
        for offset in [0.0, 0.4, 0.8] {
            let echo = mic("so I have been feeling really overwhelmed at work lately", at: 10 + offset)
            XCTAssertTrue(SpeakerLeakageFilter.removeLeakage(mic: [echo], call: [call(spoken, at: 10)]).isEmpty, "\(offset) s apart")
        }
    }

    // MARK: - Taking turns with the same words

    func testTheTherapistRepeatingTheClientBackIsKept() {
        let turns: [(client: TranscribedLine, therapist: TranscribedLine)] = [
            (line("Call audio", "He said it was my fault.", from: 10, to: 12),
             line("You", "He said it was your fault?", from: 12.8, to: 14.5)),
            (line("Call audio", "I don't want to be here anymore.", from: 10, to: 12.5),
             line("You", "You don't want to be here anymore?", from: 13.2, to: 15)),
            // Answered at once, so the two segments touch.
            (line("Call audio", "I don't want to be here anymore.", from: 10, to: 12.9),
             line("You", "You don't want to be here anymore?", from: 12.7, to: 15)),
        ]
        for turn in turns {
            XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [turn.therapist], call: [turn.client]), [turn.therapist])
        }
    }

    func testTheClientRepeatingTheTherapistKeepsBoth() {
        let turns: [(therapist: TranscribedLine, client: TranscribedLine)] = [
            (line("You", "Do you feel safe at home?", from: 20, to: 22),
             line("Call audio", "Do I feel safe at home? No.", from: 22.6, to: 24)),
            (line("You", "I am safe right now.", from: 40, to: 42),
             line("Call audio", "I am safe right now.", from: 42.5, to: 44)),
        ]
        for turn in turns {
            XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [turn.therapist], call: [turn.client]), [turn.therapist])
        }
    }

    func testNoCallLinesLeavesMicUntouched() {
        let lines = [mic("so I have been feeling really overwhelmed at work lately", at: 10)]
        XCTAssertEqual(SpeakerLeakageFilter.dropLeakedLines(mic: lines, call: []), lines)
    }

    func testEmptyMicYieldsEmpty() {
        XCTAssertTrue(SpeakerLeakageFilter.dropLeakedLines(mic: [], call: [call(spoken, at: 1)]).isEmpty)
    }

    func testOrderIsPreservedAndOnlyEchoesAreRemoved() {
        let first = mic("Thanks for coming in today, how has the week been", at: 2)
        let echo = mic("so I have been feeling really overwhelmed at work lately", at: 10.2)
        let last = mic("That sounds exhausting, tell me more about the deadlines", at: 20)
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [first, echo, last],
            call: [call(spoken, at: 10)]
        )
        XCTAssertEqual(result, [first, last])
    }

    func testEchoSpanningTwoCallLinesIsDropped() {
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [mic("so I have been feeling really overwhelmed at work lately and I cannot sleep", at: 10)],
            call: [
                call("So I have been feeling really overwhelmed", at: 9.8),
                call("at work lately and I cannot sleep.", at: 12.8),
            ]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testWordsNormalisation() {
        XCTAssertEqual(SpeakerLeakageFilter.words(in: "Don't STOP -- really?"), ["dont", "stop", "really"])
        XCTAssertEqual(SpeakerLeakageFilter.words(in: "  ... "), [])
    }

    /// A real speaker-bleed recording: one voice on the call track, echoed
    /// into the mic. The tracks are cut at different points and differ in a
    /// few words ("ECMA 335" / "ECMA335", "12" / "12th", an extra "Well").
    func testRealSpeakerBleedIsDroppedAndTherapistSpeechOverItIsKept() {
        let callLines = [
            line("Call audio", "binaries you can get your hands on. We're talking stripped-elf, PE and mako executables, JVM bytecode with obfuscated constant pools,", from: 15, to: 22),
            line("Call audio", "ECMA335-compliant .NET assemblies, bare-metal firmware with architecture-specific instruction", from: 22, to: 28),
            line("Call audio", "sets, and even OCI container layers entangled in declarative infrastructure manifests.", from: 28, to: 33),
            line("Call audio", "It is October 12th, 2026, and you're watching The Code Report.", from: 45, to: 48),
            line("Call audio", "So is it really true that one person plus Claude made the entire Adobe suite obsolete", from: 48, to: 53),
            line("Call audio", "overnight? On the surface, yes, as you can see on the website, you can download a Rust-based version", from: 53, to: 58),
        ]
        let therapist = line("You", "Sorry to interrupt, can you tell me more about that", from: 25, to: 27)
        let result = SpeakerLeakageFilter.dropLeakedLines(
            mic: [
                line("You", "PE and Mako executables, JVM bytecode with obfuscated constant pools, ECMA 335 compliant", from: 18, to: 24),
                line("You", ".NET assemblies, bare metal firmware with architecture-specific instruction sets,", from: 24, to: 28),
                therapist,
                line("You", "and even OCI container layers entangled in declarative infrastructure manifests.", from: 28, to: 33),
                line("You", "It is October 12, 2026, and you're watching the code report. So is it really true that", from: 44, to: 50),
                line("You", "one person plus Claude made the entire Adobe suite obsolete overnight? Well, on the surface,", from: 50, to: 55),
            ],
            call: callLines
        )
        XCTAssertEqual(result, [therapist])
    }

    // MARK: - Echoes inside mixed lines

    func testEchoInsideAMixedLineIsCutAndTheTherapistsWordsKept() {
        let mixed = line("You", "Take your time. So I have been feeling really overwhelmed at work lately", from: 9, to: 14)
        let result = SpeakerLeakageFilter.removeLeakage(mic: [mixed], call: [line("Call audio", spoken, from: 10, to: 14)])
        XCTAssertEqual(result.map(\.text), ["Take your time."])
    }

    func testEchoInTheMiddleOfAMixedLineIsCut() {
        let mixed = line("You", "Mm, so I have been feeling really overwhelmed at work lately, okay, go on.", from: 9, to: 15)
        let result = SpeakerLeakageFilter.removeLeakage(mic: [mixed], call: [line("Call audio", spoken, from: 10, to: 14)])
        XCTAssertEqual(result.map(\.text), ["Mm, okay, go on."])
    }

    /// Whisper can put the echo and the therapist's reply to it in one segment.
    func testAReflectionRightAfterTheEchoInOneLineIsKept() {
        let mixed = line("You", "I don't want to be here anymore. You don't want to be here anymore?", from: 10, to: 15.5)
        let call = line("Call audio", "I don't want to be here anymore.", from: 10, to: 12.5)
        XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [mixed], call: [call]).map(\.text), ["You don't want to be here anymore?"])
    }

    func testOneDifferingWordDoesNotBreakAnEchoedRun() {
        let mixed = line("You", "Right, take a breath. It is October 12, 2026 and the deadline moved", from: 0, to: 6)
        let call = line("Call audio", "It is October 12th, 2026 and the deadline moved", from: 2, to: 6)
        XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [mixed], call: [call]).map(\.text), ["Right, take a breath."])
    }

    func testTwoDifferingWordsBreakARun() {
        // Four shared words, but two words differ among them: not an echoed run.
        let mine = line("You", "please sit down here with me", from: 0, to: 4)
        let call = line("Call audio", "please sit up here beside me", from: 0, to: 4)
        XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [mine], call: [call]), [mine])
    }

    func testAFourWordLineIsNeverRemovedWhole() {
        let mine = line("You", "how did that feel", from: 10, to: 12)
        let call = line("Call audio", "and how did that feel for you", from: 10, to: 13)
        XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [mine], call: [call]), [mine])
    }

    func testReflectionAfterTheClientStopsIsKept() {
        // The therapist repeats the client back once the client has stopped,
        // so the two lines don't overlap in time.
        let reflection = line("You", "Feeling really overwhelmed at work lately, tell me more", from: 14.5, to: 18)
        let result = SpeakerLeakageFilter.removeLeakage(mic: [reflection], call: [line("Call audio", spoken, from: 10, to: 14)])
        XCTAssertEqual(result, [reflection])
    }

    func testShortSharedPhraseIsKept() {
        let mine = line("You", "I see, and how did that feel for you", from: 10, to: 13)
        let call = line("Call audio", "and how did my manager react", from: 10, to: 13)
        XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [mine], call: [call]), [mine])
    }

    func testSameRunFarApartWithinOneLongSegmentIsKept() {
        // Overlapping segments, but the shared words sit at opposite ends.
        let mine = line("You", "so I have been feeling really overwhelmed at work lately " + String(repeating: "and then some more words ", count: 8), from: 0, to: 30)
        let call = line("Call audio", String(repeating: "something else entirely here ", count: 10) + spoken, from: 0, to: 30)
        XCTAssertEqual(SpeakerLeakageFilter.removeLeakage(mic: [mine], call: [call]), [mine])
    }

    func testRemoveLeakageDropsWholeEchoesAndLeavesCallUntouched() {
        let echo = line("You", "so I have been feeling really overwhelmed at work lately", from: 10.3, to: 14)
        let mine = line("You", "Let's talk about how you have been sleeping this month", from: 20, to: 24)
        let result = SpeakerLeakageFilter.removeLeakage(mic: [echo, mine], call: [line("Call audio", spoken, from: 10, to: 14)])
        XCTAssertEqual(result, [mine])
    }
}
