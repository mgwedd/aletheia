import XCTest
@testable import Aletheia

/// A reply's characters survive being split across tokens.
final class UTF8AccumulatorTests: XCTestCase {
    func testCharactersFedOneByteAtATimeComeOutWhole() {
        for sample in ["é", "😀", "語", "She said “ça va” 😀 and 語.", "plain"] {
            var text = UTF8Accumulator()
            for byte in Array(sample.utf8) {
                text.append([byte])
                XCTAssertFalse(text.text.contains("\u{FFFD}"), "\(sample) showed a broken character part-way")
                XCTAssertTrue(sample.hasPrefix(text.text), "\(sample) read \"\(text.text)\" part-way")
            }
            XCTAssertEqual(text.text, sample)
        }
    }

    func testTextIsShownAsSoonAsItIsWhole() {
        var text = UTF8Accumulator()
        text.append(Array("ab".utf8) + [0xC3])
        XCTAssertEqual(text.text, "ab")
        text.append([0xA9])
        XCTAssertEqual(text.text, "abé")
    }

    func testBytesThatAreNoCharacterDoNotHoldUpTheRest() {
        var text = UTF8Accumulator()
        text.append([0xFF])
        text.append(Array("ok".utf8))
        XCTAssertEqual(text.text, "\u{FFFD}ok")
        // A lead byte followed by a plain letter never gets its rest.
        var cut = UTF8Accumulator()
        cut.append([0xE8])
        cut.append(Array("a".utf8))
        XCTAssertEqual(cut.text, "\u{FFFD}a")
    }
}
