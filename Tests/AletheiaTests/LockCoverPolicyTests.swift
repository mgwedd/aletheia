import XCTest
@testable import Aletheia

final class LockCoverPolicyTests: XCTestCase {
    func testNothingCoversAnUnlockedWindow() {
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: true, encryption: .unlocked), [])
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: true, encryption: .disabled), [])
    }

    func testLockedAppIsCovered() {
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: true, hasDataFolder: true, encryption: .unlocked), [.appLock])
    }

    func testEncryptedFolderNeedingAPassphraseIsCovered() {
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: true, encryption: .lockedNeedsPassphrase), [.passphrase])
    }

    func testBothCoversApplyAndTheAppLockComesFirst() {
        XCTAssertEqual(
            LockCoverPolicy.cover(appLocked: true, hasDataFolder: true, encryption: .lockedNeedsPassphrase),
            [.appLock, .passphrase]
        )
        XCTAssertEqual(
            LockCoverPolicy.topCover(appLocked: true, hasDataFolder: true, encryption: .lockedNeedsPassphrase),
            .appLock
        )
        XCTAssertEqual(
            LockCoverPolicy.topCover(appLocked: false, hasDataFolder: true, encryption: .lockedNeedsPassphrase),
            .passphrase
        )
        XCTAssertNil(
            LockCoverPolicy.topCover(appLocked: false, hasDataFolder: true, encryption: .unlocked)
        )
    }

    func testACoveredWindowIsTitledWithTheAppsName() {
        XCTAssertEqual(LockCoverPolicy.windowTitle("Jane Doe", isCovered: true), "Aletheia")
        XCTAssertEqual(LockCoverPolicy.windowTitle(ChatWords.windowTitle(patientName: "Jane Doe"), isCovered: true), "Aletheia")
        XCTAssertEqual(LockCoverPolicy.windowTitle("Jane Doe", isCovered: false), "Jane Doe")
    }

    /// Every title that isn't fixed wording goes through `patientWindowTitle`,
    /// and every kind of cover counts, the passphrase cover included.
    func testEveryWindowTitleFollowsTheCover() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App")
        let app = try String(contentsOf: sources.appendingPathComponent("AletheiaApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains(".environment(\\.isPatientContentCovered, !covers.isEmpty)"))

        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var titles = 0
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "LockDismissal.swift" {
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines) {
                guard let call = line.range(of: ".navigationTitle(") else { continue }
                titles += 1
                let argument = line[call.upperBound...]
                let isFixed = argument.hasPrefix("LockCoverPolicy.appTitle)")
                    || (argument.hasPrefix("\"") && !argument.contains("\\("))
                XCTAssertTrue(isFixed, "\(file.lastPathComponent) sets a title the lock can't replace: \(line)")
            }
        }
        XCTAssertGreaterThan(titles, 0)
    }

    func testNoPassphraseCoverWithoutADataFolder() {
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: false, encryption: .lockedNeedsPassphrase), [])
    }
}

final class PatientChatWindowTests: XCTestCase {
    private let alice = Patient(name: "Alice", slug: "alice")
    private let bob = Patient(name: "Bob", slug: "bob")

    func testFindsThePatientByID() {
        XCTAssertEqual(PatientChatWindow.patient(id: bob.id, in: [alice, bob])?.name, "Bob")
    }

    func testNoIDMeansNoPatient() {
        XCTAssertNil(PatientChatWindow.patient(id: nil, in: [alice, bob]))
    }

    func testADeletedPatientIsNotFound() {
        XCTAssertNil(PatientChatWindow.patient(id: bob.id, in: [alice]))
    }

    func testLookupFollowsEditsToThePatient() {
        var renamed = alice
        renamed.name = "Alice B."
        XCTAssertEqual(PatientChatWindow.patient(id: alice.id, in: [renamed])?.name, "Alice B.")
    }

    func testMissingKeystoreIsCoveredBelowTheAppLock() {
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: true, encryption: .keystoreMissing), [.keystoreMissing])
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: true, hasDataFolder: true, encryption: .keystoreMissing), [.appLock, .keystoreMissing])
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: false, encryption: .keystoreMissing), [])
    }

    func testAFolderBeingConvertedIsCoveredAndTheAppLockSitsOnTop() {
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: false, hasDataFolder: true, encryption: .converting), [.converting])
        XCTAssertEqual(LockCoverPolicy.cover(appLocked: true, hasDataFolder: true, encryption: .converting), [.appLock, .converting])
    }

    func testContentInteractionDisabledWhileLocked() {
        XCTAssertFalse(LockCoverPolicy.contentInteractionEnabled(isLocked: true))
        XCTAssertTrue(LockCoverPolicy.resignsFirstResponder(onLockChangingTo: true))
    }

    func testContentInteractiveWhenUnlocked() {
        XCTAssertTrue(LockCoverPolicy.contentInteractionEnabled(isLocked: false))
        XCTAssertFalse(LockCoverPolicy.resignsFirstResponder(onLockChangingTo: false))
    }

    func testOnlyCommandsThatOpenContentAreDisabledWhileLocked() {
        let disabled = LockCoverPolicy.MenuCommand.allCases.filter { LockCoverPolicy.commandDisabled($0, isLocked: true) }
        XCTAssertEqual(disabled, [.openDoctor])
        for command in LockCoverPolicy.MenuCommand.allCases {
            XCTAssertFalse(LockCoverPolicy.commandDisabled(command, isLocked: false))
        }
    }

    func testLockCoverSiteAppliesThePolicy() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/AletheiaApp.swift"), encoding: .utf8)
        guard let start = source.range(of: "private struct LockCover: ViewModifier") else { return XCTFail("LockCover missing") }
        let body = String(source[start.lowerBound...])
        for needle in [
            "LockCoverPolicy.contentInteractionEnabled(isLocked: appLock.isLocked)",
            ".allowsHitTesting(interactive)", ".disabled(!interactive)",
            // The covers behind the app lock; the conversion's own stays readable.
            ".disabled(!unlocked)", ".accessibilityHidden(!unlocked)",
            // The passphrase and missing-keystore covers hide the page from VoiceOver too.
            ".accessibilityHidden(!covers.isEmpty)",
            "LockCoverPolicy.resignsFirstResponder(", "makeFirstResponder(nil)",
        ] {
            XCTAssertTrue(body.contains(needle), "LockCover must apply: \(needle)")
        }
        XCTAssertTrue(source.contains("LockCoverPolicy.commandDisabled(.openDoctor, isLocked: appLock.isLocked)"))
    }
}
