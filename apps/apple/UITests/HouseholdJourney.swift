import XCTest

// The simulator seeds form values. All navigation and network operations still
// go through the viewer and the embedded, simulator-only URLProtocol fixture.
final class HouseholdJourney: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = ["-SyntheticHousehold"]
        if name.contains("Capacity") { app.launchArguments.append("-SyntheticCapacity") }
        if name.contains("CertificateFailure") { app.launchArguments.append("-SyntheticCertificateFailure") }
        if name.contains("SavedSession") { app.launchArguments.append("-SyntheticSavedSession") }
        if name.contains("LockedSavedSession") { app.launchArguments.append("-SyntheticLockedSession") }
        if name.contains("RevokedSavedSession") { app.launchArguments.append("-SyntheticRevokedSession") }
        if name.contains("PlaybackRevocation") { app.launchArguments.append("-SyntheticPlaybackRevocation") }
        app.launch()
    }

    private func find(_ id: String) -> XCUIElement {
        let element = app.descendants(matching: .any)[id]
        XCTAssertTrue(element.waitForExistence(timeout: 15), "Expected \(id)")
        return element
    }

    #if os(tvOS)
    private func waitForFocus(_ id: String) {
        let element = find(id)
        let focused = NSPredicate(format: "hasFocus == true")
        let ready = XCTNSPredicateExpectation(predicate: focused, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed, "Focus should reach \(id)")
    }
    #endif

    private func activate(_ id: String) {
        #if os(tvOS)
        waitForFocus(id)
        XCUIRemote.shared.press(.select)
        #else
        find(id).tap()
        #endif
    }

    private func signIn() {
        activate("connectServer")
        #if os(tvOS)
        // The fixture supplies credentials, but the remote follows the real form.
        waitForFocus("username")
        XCUIRemote.shared.press(.down)
        waitForFocus("tvPIN")
        XCUIRemote.shared.press(.down)
        #endif
        activate("signIn")
    }

    func testRevokedSavedSessionRequiresSignIn() {
        _ = find("signIn")
        XCTAssertFalse(app.buttons["profile-1"].exists)
        XCTAssertFalse(app.buttons["channel-101"].exists)
    }

    func testLockedSavedSessionStopsAtProfilesAndAllowsSignOut() {
        _ = find("profile-2")
        XCTAssertFalse(app.buttons["channel-101"].exists)
        #if os(tvOS)
        waitForFocus("profile-1")
        XCUIRemote.shared.press(.down)
        waitForFocus("profile-2")
        XCUIRemote.shared.press(.down)
        #endif
        activate("signOut")
        _ = find("signIn")
        XCTAssertFalse(app.buttons["profile-2"].exists)
    }

    func testSavedSessionRestoresGuideUntilPlaybackRevocation() {
        _ = find("playbackReady")
        _ = find("signIn")
        _ = find("viewerError")
        XCTAssertFalse(app.buttons["channel-101"].exists)
        XCTAssertFalse(app.buttons["retryPlayback"].exists)
    }

    func testCertificateFailureReturnsToServerWithoutApprovingTrust() {
        signIn()
        _ = find("connectServer")
        _ = find("viewerError")
        XCTAssertFalse(app.buttons["acceptServerTrust"].exists)
    }

    func testWatchHouseholdChannel() {
        signIn()
        activate("profile-1")
        _ = find("channel-101")
        _ = find("playbackReady")
        #if os(iOS)
        activate("channel-102")
        _ = find("closePlayer")
        activate("closePlayer")
        _ = find("channel-102")
        #else
        // The initial focus can also land on a header control during layout.
        for _ in 0..<2 {
            if app.buttons["channel-101"].hasFocus { break }
            guard app.buttons["changeProfile"].hasFocus || app.buttons["openPlayer"].hasFocus else { break }
            XCUIRemote.shared.press(.down)
        }
        activate("channel-101")
        _ = find("closePlayer")
        XCUIRemote.shared.press(.menu)
        waitForFocus("channel-101")
        XCUIRemote.shared.press(.down)
        activate("channel-102")
        _ = find("closePlayer")
        #endif
    }

    #if os(iOS)
    func testCapacityRetryKeepsSession() {
        signIn()
        activate("profile-1")
        activate("retryPlayback")
        _ = find("playbackReady")
    }

    func testLockedProfile() {
        signIn()
        activate("profile-2")
        _ = find("profilePIN")
        activate("unlockProfile")
        _ = find("channel-101")
    }
    #endif
}
