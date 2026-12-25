import XCTest

extension Copy {
    static let noSessionsYet = "No Sessions Yet"
    static let selectASession = "Select a Session"
    static let newSession = "New session"
}

/// A patient's page as it sits on screen.
struct PatientPageOnScreen {
    let driver: AppDriver
    var list: XCUIElement { driver.element(id: "patient-session-list-column") }
    var sessionPane: XCUIElement { driver.element(id: "patient-session-pane") }
    var divider: XCUIElement { driver.element(id: "patient-page-divider") }
    var closeSession: XCUIElement { driver.element(id: "session-close") }
    var firstSessionRow: XCUIElement { driver.element(id: "session-row") }
    var window: XCUIElement { driver.app.windows.firstMatch }

    /// How wide the list shows on screen: up to where the session starts
    /// when one is open. The column's accessibility frame can lag behind a
    /// narrowing, so the session pane's leading edge marks where it ends.
    var listWidth: CGFloat {
        let column = list.frame
        guard sessionPane.exists else { return column.width }
        return min(column.maxX, sessionPane.frame.minX) - column.minX
    }

    /// Both frames, for a failure message.
    var layout: String { "list \(list.frame), session \(sessionPane.exists ? "\(sessionPane.frame)" : "none")" }
}

/// The session list's width before and after its divider was dragged.
struct ColumnDragOnScreen {
    let before: CGFloat
    let after: CGFloat
    let page: PatientPageOnScreen
}

/// How many sessions the patient has on disk.
struct SavedSessionsOnScreen {
    let count: Int
}

extension Given {
    func patient(named name: String, sessions: Int) {
        app.seed {
            $0.license = "test"
            $0.fileVault = "on"
            $0.patients = [.init(name: name, sessions: sessions)]
        }
    }
}

extension When {
    /// Puts the patient's page on screen (the scenario's `open`).
    func showPatientPage(of name: String) -> PatientPageOnScreen {
        app.seed { $0.open = name }
        app.ensureLaunched()
        hideSidebar()
        let page = PatientPageOnScreen(driver: app)
        XCTAssertTrue(app.exists(page.list), "\(name)'s page is not on screen")
        return page
    }

    /// Hides the patients sidebar (View > Hide Sidebar, ⌃⌘S), so a small
    /// screen still leaves the page room to drag its divider.
    func hideSidebar() {
        let sidebar = app.element(id: "sidebar-settings")
        app.app.typeKey("s", modifierFlags: [.control, .command])
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false OR isHittable == false"), object: sidebar)
        guard XCTWaiter().wait(for: [gone], timeout: AppDriver.timeout) == .completed else {
            return app.fail("the patients sidebar did not hide")
        }
    }

    /// Double-clicks **New session** and reads the patient once a session is saved.
    func doubleClickNewSession(on page: PatientPageOnScreen) -> SavedSessionsOnScreen {
        let button = app.button(Copy.newSession)
        XCTAssertTrue(app.exists(button), "no \(Copy.newSession) button")
        button.doubleClick()
        XCTAssertTrue(app.exists(page.sessionPane), "the new session did not open")
        let saved = app.waitForProbe { ($0.patients.first?.sessions ?? 0) > 0 }
        return SavedSessionsOnScreen(count: saved.patients.first?.sessions ?? 0)
    }

    /// Clicks **Close Session** on the open session.
    func closeTheSession(on page: PatientPageOnScreen) {
        app.click(page.closeSession, "Close Session button")
        XCTAssertTrue(app.gone(page.sessionPane), "the session pane stayed after Close Session")
    }

    /// Clicks the newest session in the list.
    func openTheFirstSession(on page: PatientPageOnScreen) {
        app.click(page.firstSessionRow, "session in the list")
        XCTAssertTrue(app.exists(page.sessionPane), "the session did not open")
        // The pane exists as soon as it starts sliding in; wait for the list
        // to finish narrowing before anything measures it.
        let narrowed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in page.listWidth <= 370 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [narrowed], timeout: AppDriver.timeout), .completed,
                       "the list did not narrow beside the open session: \(page.layout)")
    }

    /// Clicks a tab of a session opened from the list, where the tab is drawn.
    /// An ordinary click first asks accessibility what is at that point, and the
    /// list column's frame there can still be its full width (see `listWidth`),
    /// so the tab is reported as covered though nothing is over it on screen.
    func clickTab(_ title: String, on page: PatientPageOnScreen) {
        let tab = app.button(title)
        guard app.exists(tab) else { return XCTFail("the open session has no \"\(title)\" tab") }
        let shown = app.settles { !tab.frame.isEmpty && page.sessionPane.frame.contains(tab.frame) }
        XCTAssertTrue(shown, "the \"\(title)\" tab \(tab.frame) is outside the session: \(page.layout)")
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    }

    /// Drags the divider between the session list and the session by `points`.
    func dragColumnDivider(on page: PatientPageOnScreen, by points: CGFloat) -> ColumnDragOnScreen {
        XCTAssertTrue(app.exists(page.divider), "no divider between the session list and the session")
        let before = page.listWidth
        let start = page.divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: points, dy: 0)))
        // A drag under the narrowest springs back once let go.
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        return ColumnDragOnScreen(before: before, after: page.listWidth, page: page)
    }
}

extension Then where Subject == SavedSessionsOnScreen {
    func madeOneSession() { expect(subject.count == 1, "the double click made \(subject.count) sessions") }
}

extension Then where Subject == PatientPageOnScreen {
    func saysNoSessionsYet() {
        expect(subject.driver.exists(subject.driver.text(containing: Copy.noSessionsYet)),
               "the list does not say \"\(Copy.noSessionsYet)\"")
    }

    /// The list is a compact column (about 300 to 360 points) and the
    /// session takes the rest of the page.
    func givesTheSessionMostOfThePage() {
        expect(subject.driver.exists(subject.sessionPane), "no session pane beside the list")
        let page = subject
        subject.driver.settles { (290...370).contains(page.listWidth) }
        let list = subject.listWidth
        let session = subject.sessionPane.frame.width
        expect(list >= 290 && list <= 370, "the list opens \(list) wide: \(subject.layout)")
        expect(session > list, "the session opens \(session) wide beside a list \(list) wide")
    }

    /// With no session open, the list takes the whole page.
    func fillsThePageWithTheList() {
        let column = subject.list, frame = subject.window
        subject.driver.settles { column.frame.width >= 0.9 * frame.frame.width }
        let list = subject.list.frame.width
        let window = subject.window.frame.width
        expect(list >= 0.9 * window, "the list is \(list) wide in a window \(window) wide")
    }

    /// The divider's grab area is wide enough to catch with the mouse.
    func dividerIsEasyToGrab() {
        expect(subject.divider.frame.width >= 12, "the divider's grab area is \(subject.divider.frame.width) wide")
    }

    func showsNoEmptySessionPane() {
        expect(!subject.sessionPane.exists, "a session pane sits beside the list with no session open")
        expect(!subject.driver.text(containing: Copy.selectASession).exists,
               "\"\(Copy.selectASession)\" is shown with no session open")
    }
}

extension Then where Subject == ColumnDragOnScreen {
    func widenedTheList() {
        expect(subject.after > subject.before + 40, "the list went from \(subject.before) to \(subject.after) wide")
    }

    func narrowedTheList() {
        expect(subject.after < subject.before - 40, "the list went from \(subject.before) to \(subject.after) wide")
    }

    func leftBothSidesUsable() {
        expect(subject.after >= 300, "the list narrowed to \(subject.after)")
        expect(subject.page.sessionPane.frame.width >= 360,
               "the session narrowed to \(subject.page.sessionPane.frame.width)")
    }
}
