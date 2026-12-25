import AppKit
import XCTest

extension Copy {
    static let consentSheetTitle = "Record consent"
    static let consentConfirmation = "I obtained consent from everyone in this session to record it and to process the recording with AI."
    static let consentStartRecording = "Start recording"
    static let consentChooseAudio = "Choose Audio File…"
    static let consentRecordSession = "Record Session"
    static let consentImportAudio = "Import Audio…"
    static let consentApplyToPatients = "Apply to Patients…"
    static let consentSelectAll = "Select All"
    static let consentEverySession = "Every session"
    static let consentFileName = "consent.json"
}

/// The consent sheet on screen.
struct ConsentSheetOnScreen {
    let driver: AppDriver
    let confirmTitle: String

    /// The title is a header, which macOS may not report as a plain static
    /// text, and its words may sit in its value rather than its label.
    var title: XCUIElement {
        driver.app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", Copy.consentSheetTitle, Copy.consentSheetTitle))
            .firstMatch
    }
    var confirmation: XCUIElement { driver.app.checkBoxes[Copy.consentConfirmation].firstMatch }
    var confirmButton: XCUIElement { driver.button(confirmTitle) }
}

/// The Apply to Patients… sheet on screen.
struct ApplyToPatientsOnScreen {
    let driver: AppDriver
    var applyButton: XCUIElement { driver.button("Apply") }
}

extension Given {
    /// Jane Doe and Adam Lee, each with one session, on a licensed app with
    /// FileVault on. Without a license the app refuses before asking for consent.
    func janeAndAdamWithASessionEach() {
        app.seed {
            $0.license = "test"   // a test license, so Import Audio… is offered too
            $0.fileVault = "on"
            $0.patients = [.init(name: "Jane Doe", sessions: 1), .init(name: "Adam Lee", sessions: 1)]
        }
    }
}

extension When {
    /// Puts the patient's newest session on screen (the scenario's `open`).
    /// Finding rows in the sidebar is not what these checks are about.
    func openFirstSession(of name: String) {
        app.seed { $0.open = name }
        app.ensureLaunched()
        XCTAssertTrue(app.exists(app.button(Copy.consentRecordSession)), "\(name)'s session is not on screen")
    }

    func pressRecordSession() -> ConsentSheetOnScreen {
        app.tap(Copy.consentRecordSession)
        return ConsentSheetOnScreen(driver: app, confirmTitle: Copy.consentStartRecording)
    }

    func pressImportAudio() -> ConsentSheetOnScreen {
        app.tap(Copy.consentImportAudio)
        return ConsentSheetOnScreen(driver: app, confirmTitle: Copy.consentChooseAudio)
    }

    func tickConfirmation(on sheet: ConsentSheetOnScreen) {
        XCTAssertTrue(app.exists(sheet.confirmation), "no confirmation checkbox")
        sheet.confirmation.click()
    }

    func cancel(_ sheet: ConsentSheetOnScreen) { app.tap("Cancel") }

    func openApplyToPatients() -> ApplyToPatientsOnScreen {
        app.ensureLaunched()
        app.app.typeKey(",", modifierFlags: .command)
        app.tap(Copy.consentApplyToPatients)
        return ApplyToPatientsOnScreen(driver: app)
    }

    func applyEverySessionToAll(on sheet: ApplyToPatientsOnScreen) {
        let selectAll = app.app.checkBoxes[Copy.consentSelectAll].firstMatch
        XCTAssertTrue(app.exists(selectAll), "no Select All toggle")
        selectAll.click()
        let every = app.app.radioButtons[Copy.consentEverySession].firstMatch
        if app.exists(every) { every.click() } else { app.tap(Copy.consentEverySession) }
        app.tap("Apply")
    }
}

extension Then where Subject == ConsentSheetOnScreen {
    func isShown() {
        expect(subject.driver.exists(subject.title), "no \(Copy.consentSheetTitle) sheet")
        expect(subject.driver.exists(subject.confirmButton), "no \(subject.confirmTitle) button")
    }

    func confirmIsEnabled(_ enabled: Bool) {
        expect(subject.driver.becomesEnabled(subject.confirmButton, enabled),
               "\(subject.confirmTitle) is \(enabled ? "disabled" : "enabled")")
    }

    func isClosed() { expect(subject.driver.gone(subject.title), "the sheet is still open") }
}

extension Then where Subject == ApplyToPatientsOnScreen {
    func applyIsEnabled(_ enabled: Bool) {
        expect(subject.driver.becomesEnabled(subject.applyButton, enabled), "Apply is \(enabled ? "disabled" : "enabled")")
    }
}

extension Then where Subject == ProbeSnapshot {
    func holdsNoConsent() {
        expect(!subject.files.contains { $0.hasSuffix(Copy.consentFileName) }, "a consent record was saved")
    }

    func everyPatientHasPolicy(_ policy: String) {
        for patient in subject.patients {
            expectEqual(patient.consentPolicy, policy, "\(patient.name)'s consent policy")
        }
    }
}

extension Copy {
    static let consentLinePrefix = "Consent:"
}

/// The consent line in the session header.
struct ConsentLineOnScreen {
    let driver: AppDriver

    var line: XCUIElement {
        driver.app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@",
                                                   Copy.consentLinePrefix, Copy.consentLinePrefix)).firstMatch
    }
}

extension Given {
    /// Jane Doe with one session and a recorded consent for it.
    func janeWithConsentRecorded() {
        app.seed {
            $0.license = "test"
            $0.fileVault = "on"
            $0.patients = [.init(name: "Jane Doe", sessions: 1, consentRecorded: true)]
            $0.open = "Jane Doe"
        }
    }
}

extension When {
    /// Reads the line with the window as wide as the screen, so a later
    /// narrowing within the window's minimum width has room to wrap it.
    func readConsentLine() -> ConsentLineOnScreen {
        app.ensureLaunched()
        widenWindowToTheScreen()
        narrowTheSidebar()
        narrowTheSessionList()
        let line = ConsentLineOnScreen(driver: app)
        XCTAssertTrue(app.exists(line.line), "no consent line in the session header")
        // Measured once the drags above have finished moving it.
        var last = line.line.frame
        app.settles {
            let now = line.line.frame
            defer { last = now }
            return now == last
        }
        return line
    }

    /// Stretches the window across the screen: left edge to the screen's left,
    /// then right edge to its right.
    private func widenWindowToTheScreen() {
        guard let screen = NSScreen.main?.frame else { return }
        let window = app.app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        left.click(forDuration: 0.1, thenDragTo: left.withOffset(CGVector(dx: screen.minX - window.frame.minX, dy: 0)))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
        right.click(forDuration: 0.1, thenDragTo: right.withOffset(CGVector(dx: screen.maxX - 1 - window.frame.maxX, dy: 0)))
    }

    /// The sidebar opens wider than its narrowest; a short drag left (well short
    /// of hiding it) springs it back to the narrowest, leaving the page more room.
    private func narrowTheSidebar() {
        let edge = app.element(id: "sidebar-divider")
        guard app.exists(edge) else { return }
        let start = edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -100, dy: 0)))
    }

    /// The patient page opens split evenly; dragging its divider all the way
    /// left gives the session header the most room the window allows.
    private func narrowTheSessionList() {
        let divider = app.element(id: "patient-page-divider")
        guard app.exists(divider) else { return }
        let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -3000, dy: 0)))
    }

    /// Makes the window `width` points wide, by dragging its right edge.
    func narrowWindow(to width: CGFloat) {
        let window = app.app.windows.firstMatch
        let isNarrow = { window.frame.width <= width + 20 }
        // On a slow Mac the press can land before the window's thin edge takes it, and nothing moves.
        for _ in 0..<3 where !isNarrow() {
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            let target = edge.withOffset(CGVector(dx: -(window.frame.width - width), dy: 0))
            edge.click(forDuration: 0.1, thenDragTo: target)
            app.settles(within: 5, isNarrow)
        }
        XCTAssertTrue(isNarrow(), "the window is still \(window.frame.width) wide")
    }
}

extension Then where Subject == ConsentLineOnScreen {
    func wrapsOnto(moreLinesThan wideHeight: CGFloat) {
        // The window goes on resizing for a moment after the drag.
        subject.driver.settles { subject.line.frame.height > wideHeight * 1.5 }
        let frame = subject.line.frame
        expect(frame.height > wideHeight * 1.5, "the consent line is still \(frame.height) high (was \(wideHeight)); it should wrap")
        let window = subject.driver.app.windows.firstMatch.frame
        expect(frame.maxX <= window.maxX + 1, "the consent line runs past the window: \(frame) vs \(window)")
    }
}
