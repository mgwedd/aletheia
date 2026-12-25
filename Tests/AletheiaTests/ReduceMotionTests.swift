import SwiftUI
import XCTest
@testable import Aletheia

/// With Reduce Motion, panes change at once instead of sliding.
final class ReduceMotionTests: XCTestCase {
    func testAMovementIsDroppedOnlyWithReduceMotion() {
        XCTAssertNil(QuietUI.motion(.snappy, reduceMotion: true))
        XCTAssertEqual(QuietUI.motion(.snappy, reduceMotion: false), Animation.snappy)
    }

    /// Every `withAnimation` that moves something asks first. The two others are
    /// the mic's pulse, which has its own check, and the divider lighting up,
    /// which only fades.
    func testEveryAnimatedMoveAsksFirst() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/Views")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
        var unasked: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            where line.contains("withAnimation(") {
                if line.contains("QuietUI.motion(") || line.contains("reduceMotion ? nil") { continue }
                if line.contains("lit = active") || line.contains("pulse = true") { continue }
                unasked.append("\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(unasked, [], "use QuietUI.motion so Reduce Motion is followed")
    }
}
