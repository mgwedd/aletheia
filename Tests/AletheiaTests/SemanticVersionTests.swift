import XCTest
@testable import Aletheia

final class SemanticVersionTests: XCTestCase {
    func testParsesFullAndPartialVersions() {
        XCTAssertEqual(SemanticVersion("1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("2.0"), SemanticVersion(major: 2, minor: 0, patch: 0))
        XCTAssertEqual(SemanticVersion("3"), SemanticVersion(major: 3, minor: 0, patch: 0))
    }

    func testIgnoresPreReleaseAndBuildMetadata() {
        XCTAssertEqual(SemanticVersion("1.4.0-beta.1"), SemanticVersion(major: 1, minor: 4, patch: 0))
        XCTAssertEqual(SemanticVersion("1.4.0+build7"), SemanticVersion(major: 1, minor: 4, patch: 0))
    }

    func testRejectsNonNumeric() {
        XCTAssertNil(SemanticVersion("not-a-version"))
        XCTAssertNil(SemanticVersion("1.x.0"))
    }

    /// macOS 26 can report 16 to an app built with an earlier SDK; read as 16, it
    /// would be too old for every release that needs macOS 26.
    func testMacOS26IsRecognizedWhenItReports16() {
        func read(_ major: Int, _ minor: Int) -> SemanticVersion {
            .macOS(reported: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        XCTAssertEqual(read(16, 0), SemanticVersion("26.0"))
        XCTAssertEqual(read(15, 6), SemanticVersion("15.6"))
        XCTAssertEqual(read(26, 1), SemanticVersion("26.1"))
    }

    func testOrdering() {
        XCTAssertLessThan(SemanticVersion("1.0.0")!, SemanticVersion("1.0.1")!)
        XCTAssertLessThan(SemanticVersion("1.0.9")!, SemanticVersion("1.1.0")!)
        XCTAssertLessThan(SemanticVersion("1.9.9")!, SemanticVersion("2.0.0")!)
        XCTAssertGreaterThan(SemanticVersion("2.0.0")!, SemanticVersion("1.99.99")!)
        XCTAssertEqual(SemanticVersion("1.2.3")!, SemanticVersion("1.2.3")!)
    }
}
