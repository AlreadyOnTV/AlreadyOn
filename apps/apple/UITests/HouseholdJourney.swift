import XCTest

// The simulator seeds form values. All navigation and network operations still
// go through the viewer and the embedded, simulator-only URLProtocol fixture.
final class HouseholdJourney: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = ["-SyntheticHousehold"]
        if name.contains("Capacity") { app.launchArguments.append("-SyntheticCapacity") }
        app.launch()
    }

    private func find(_ id: String) -> XCUIElement {
        let element = app.descendants(matching: .any)[id]
        XCTAssertTrue(element.waitForExistence(timeout: 15), "Expected \(id)")
        return element
    }

    private func activate(_ id: String) {
        let element = find(id)
        #if os(tvOS)
        let remote = XCUIRemote.shared
        let focused = NSPredicate(format: "hasFocus == true")
        let ready = XCTNSPredicateExpectation(predicate: focused, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed, "Focus should reach \(id)")
        remote.press(.select)
        #else
        element.tap()
        #endif
    }

    func testWatchHouseholdChannel() {
        activate("connectServer")
        activate("signIn")
        activate("profile-1")
        _ = find("channel-101")
        _ = find("playbackReady")
        #if os(iOS)
        activate("channel-102")
        _ = find("closePlayer")
        activate("closePlayer")
        _ = find("channel-102")
        #else
        activate("channel-101")
        _ = find("closePlayer")
        XCUIRemote.shared.press(.menu)
        _ = find("channel-101")
        XCUIRemote.shared.press(.down)
        activate("channel-102")
        _ = find("closePlayer")
        #endif
    }

    #if os(iOS)
    func testCapacityRetryKeepsSession() {
        activate("connectServer")
        activate("signIn")
        activate("profile-1")
        activate("retryPlayback")
        _ = find("playbackReady")
    }

    func testLockedProfile() {
        activate("connectServer")
        activate("signIn")
        activate("profile-2")
        _ = find("profilePIN")
        activate("unlockProfile")
        _ = find("channel-101")
    }
    #endif
}
