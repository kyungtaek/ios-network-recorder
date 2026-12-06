import XCTest

@MainActor
final class E2ERecordingTest: XCTestCase {
    private let app = XCUIApplication()
    private let requests = [
        "GET /users/me · 200", "GET /users/me · 401", "GET /items · 200",
        "POST /items · 201", "GET /orders · 200", "GET /orders · 500"
    ]

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testMemoryRecordingAndSharing() {
        app.launch()
        let previousID = record(mode: "Memory")
        openShareSheet()
        app.terminate()
        app.launch()
        XCTAssertFalse(app.staticTexts[previousID].waitForExistence(timeout: 2))
    }

    func testHARFileSurvivesRelaunchBeforeSharing() {
        app.launch()
        let id = record(mode: "HAR file")
        app.terminate()
        app.launch()
        let restoredID = app.staticTexts["sessionID"]
        XCTAssertTrue(restoredID.waitForExistence(timeout: 5))
        XCTAssertEqual(restoredID.label, id)
        assertRecordedRequests()
        print("ARCHIVED_SESSION_ID=\(id)")
        openShareSheet()
    }

    private func record(mode: String) -> String {
        app.segmentedControls.buttons[mode].tap()
        let sessionID = app.staticTexts["sessionID"]
        let previousID = sessionID.exists ? sessionID.label : ""
        app.buttons["Record 6 requests"].tap()
        let completed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label != %@", previousID),
            object: sessionID
        )
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 20), .completed, app.debugDescription)
        assertRecordedRequests()
        return sessionID.label
    }

    private func assertRecordedRequests() {
        for (index, request) in requests.enumerated() {
            XCTAssertEqual(app.staticTexts["entry-\(index)"].label, request)
        }
        XCTAssertFalse(app.staticTexts["entry-6"].exists)
    }

    private func openShareSheet() {
        app.buttons["Share HAR"].tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 10), app.debugDescription)
    }
}
