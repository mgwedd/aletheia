import Foundation

/// Joins a reply's pieces into text. A token's bytes can end part-way through a
/// character (an emoji, a rare accented letter, Chinese or Japanese), so bytes
/// are held until the rest of their character has come instead of being shown
/// as "�". A character whose rest never comes is left out.
struct UTF8Accumulator {
    /// Everything written so far, up to the last whole character.
    private(set) var text = ""
    private var held: [UInt8] = []

    mutating func append(_ bytes: [UInt8]) {
        held += bytes
        let whole = held.count - Self.unfinishedBytes(at: held)
        guard whole > 0 else { return }
        text += String(decoding: held[..<whole], as: UTF8.self)
        held.removeFirst(whole)
    }

    /// How many bytes at the end of `bytes` begin a character that isn't all there yet.
    private static func unfinishedBytes(at bytes: [UInt8]) -> Int {
        // A UTF-8 character is at most four bytes, so an unfinished one is at most three.
        for length in 1...3 where length <= bytes.count {
            let byte = bytes[bytes.count - length]
            // A continuation byte: its lead is further back.
            if byte & 0b1100_0000 == 0b1000_0000 { continue }
            let needed: Int
            switch byte {
            case 0xC2...0xDF: needed = 2
            case 0xE0...0xEF: needed = 3
            case 0xF0...0xF4: needed = 4
            default: needed = 1
            }
            return needed > length ? length : 0
        }
        return 0
    }
}
