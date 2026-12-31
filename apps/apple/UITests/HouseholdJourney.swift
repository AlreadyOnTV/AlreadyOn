import XCTest
#if os(tvOS)
import UIKit
#endif

// Most journeys start with seeded form values. Manual journeys enter them
// through the same UI while requests stay in the simulator's URLProtocol.
final class HouseholdJourney: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = ["-SyntheticHousehold"]
        #if os(iOS)
        if name.contains("ManualEntry") { app.launchArguments.append("-SyntheticManualEntry") }
        if name.contains("ManualCredentials") { app.launchArguments.append("-SyntheticManualCredentials") }
        if name.contains("OfflineGuide") {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName",
                                    "UICTContentSizeCategoryAccessibilityL"]
        }
        #elseif os(tvOS)
        if name.contains("WrongAccountPIN") { app.launchArguments.append("-SyntheticWrongAccountPIN") }
        #endif
        // The rotation fixture allows only preview and explicit rejoin leases.
        if name.contains("FullscreenRotation") || name.contains("RemoteFullscreen") {
            app.launchArguments.append("-SyntheticRotation")
        }
        if name.contains("ViewerSettings") { app.launchArguments.append("-SyntheticSettings") }
        if name.contains("BackgroundResumes") { app.launchArguments.append("-SyntheticResume") }
        if name.contains("OfflineGuide") { app.launchArguments.append("-SyntheticOfflineGuide") }
        if name.contains("LongGuide") { app.launchArguments.append("-SyntheticLongGuide") }
        if name.contains("Capacity") { app.launchArguments.append("-SyntheticCapacity") }
        if name.contains("CertificateFailure") { app.launchArguments.append("-SyntheticCertificateFailure") }
        if name.contains("SavedSession") { app.launchArguments.append("-SyntheticSavedSession") }
        if name.contains("LockedSavedSession") {
            app.launchArguments += ["-SyntheticLockedSession", "-SyntheticManualCredentials"]
        }
        if name.contains("RevokedSavedSession") { app.launchArguments.append("-SyntheticRevokedSession") }
        if name.contains("PlaybackRevocation") { app.launchArguments.append("-SyntheticPlaybackRevocation") }
        if name.contains("WrongPIN") { app.launchArguments.append("-SyntheticWrongPIN") }
        if name.contains("TierChange") { app.launchArguments.append("-SyntheticTierChange") }
        if name.contains("SparseGuide") { app.launchArguments.append("-SyntheticSparseGuide") }
        if name.contains("GuideRollover") { app.launchArguments.append("-SyntheticGuideRollover") }
        if name.contains("Tracks") { app.launchArguments.append("-SyntheticTracks") }
        app.launch()
    }

    private func find(_ id: String) -> XCUIElement {
        let element = app.descendants(matching: .any)[id]
        if !element.exists {
            XCTAssertTrue(element.waitForExistence(timeout: 15), "Expected \(id)")
        }
        return element
    }

    #if os(tvOS)
    private let tvPlayerControlOrder = ["playPause", "playbackOptions", "closePlayer"]

    private func waitForFocus(_ id: String) {
        let element = app.descendants(matching: .any)[id]
        if element.exists && element.hasFocus { return }
        let focused = NSPredicate(format: "hasFocus == true")
        let ready = XCTNSPredicateExpectation(predicate: focused, object: element)
        if XCTWaiter.wait(for: [ready], timeout: 5) != .completed {
            let target = app.descendants(matching: .any).matching(focused).firstMatch
            let actual = target.exists ? target.identifier : "none"
            XCTFail("Focus should reach \(id), found \(actual)")
        }
    }

    private func activateTVPlayerControl(_ id: String) {
        let row = tvPlayerControlOrder
        guard let target = row.firstIndex(of: id) else {
            XCTFail("Unknown player control \(id)")
            return
        }
        let remote = XCUIRemote.shared
        // XCTest can bind firstMatch to a particular button, even after a
        // fade removes it. Query fresh controls after each remote command.
        for _ in 0..<16 {
            let targetButton = app.buttons[id]
            if targetButton.exists && targetButton.hasFocus {
                remote.press(.select)
                return
            }
            if app.buttons["showPlayerControls"].exists {
                remote.press(.right)
            } else if let index = row.firstIndex(where: {
                let button = app.buttons[$0]
                return button.exists && button.hasFocus
            }), index != target {
                remote.press(index < target ? .right : .left)
            } else {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        let current = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        let actual = current.exists ? current.identifier : "none"
        XCTFail("Remote could not activate \(id), found \(actual)")
    }

    private func assertNoWhiteOverlay(file: StaticString = #filePath, line: UInt = #line) {
        // The synthetic testsrc2 movie is saturated color bars. A translucent
        // white focus plate raises all three channels across most of the frame.
        let screenshot = XCUIScreen.main.screenshot()
        guard let image = screenshot.image.cgImage,
              let context = CGContext(data: nil, width: 32, height: 18, bitsPerComponent: 8,
                                      bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else {
            XCTFail("Could not sample fullscreen video", file: file, line: line)
            return
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
        let rgb = data.assumingMemoryBound(to: UInt8.self)
        let washedOut = stride(from: 0, to: 32 * 18 * 4, by: 4).filter { offset in
            min(rgb[offset], rgb[offset + 1], rgb[offset + 2]) > 150
        }
        XCTAssertLessThan(washedOut.count, 32 * 18 / 3, "White overlay after controls hid", file: file, line: line)
    }

    private func waitForTVControlsToHide() {
        XCTAssertTrue(app.buttons["showPlayerControls"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["playPause"].waitForNonExistence(timeout: 3))
        waitForFocus("showPlayerControls")
        assertNoWhiteOverlay()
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

    #if os(tvOS)
    func testRemoteReturnsFromSignInToServer() {
        _ = find("onboardingBrand")
        waitForFocus("connectServer")
        XCUIRemote.shared.press(.up)
        waitForFocus("serverAddress")
        XCUIRemote.shared.press(.down)
        activate("connectServer")
        waitForFocus("username")
        XCUIRemote.shared.press(.menu)
        waitForFocus("connectServer")
        XCTAssertEqual(find("serverAddress").value as? String, "fixture.alreadyon.test")
        XCTAssertFalse(app.secureTextFields["tvPIN"].exists)
    }

    func testRemoteWrongAccountPINReturnsFocusToPIN() {
        signIn()
        _ = find("viewerError")
        waitForFocus("tvPIN")
        XCTAssertEqual(find("username").value as? String, "viewer")
        XCTAssertFalse(find("signIn").isEnabled)
        XCTAssertFalse(app.buttons["profile-1"].exists)
    }

    func testRemoteSwitchesProfilesAfterCancellingGuestPIN() {
        signIn()
        activate("profile-1")
        _ = find("playbackReady")
        waitForFocus("channel-101")
        XCUIRemote.shared.press(.menu)
        activate("changeProfile")
        waitForFocus("profile-1")
        XCUIRemote.shared.press(.down)
        activate("profile-2")
        waitForFocus("profilePIN")
        XCUIRemote.shared.press(.menu)
        activate("profile-2")
        waitForFocus("profilePIN")
        XCUIRemote.shared.press(.down)
        activate("unlockProfile")
        waitForFocus("channel-103")
        _ = find("playbackReady")
        XCTAssertFalse(app.buttons["channel-101"].exists)
    }

    func testSavedSessionLongGuideRestoresRemoteFocusAfterChannelChange() {
        waitForFocus("channel-130")
        let clock = find("guideClock")
        let ruler = find("guideTimeline")
        XCTAssertTrue(clock.label.contains(":"))
        XCTAssertGreaterThanOrEqual(ruler.label.filter { $0 == ":" }.count, 4)
        XCTAssertFalse(app.staticTexts["Channel Guide"].exists)
        XCTAssertFalse(app.staticTexts["appBuild"].exists)
        let clockFrame = clock.frame
        let rulerFrame = ruler.frame
        XCTAssertEqual(clockFrame.midY, rulerFrame.midY, accuracy: 4)
        XCTAssertLessThan(clockFrame.maxX, rulerFrame.minX)
        // Browsing past off-air rows must leave the preview selection alone.
        XCUIRemote.shared.press(.down)
        waitForFocus("channel-148")
        XCTAssertFalse(find("channel-148").isSelected)
        XCTAssertEqual(clock.frame.midY, clockFrame.midY, accuracy: 1)
        XCTAssertEqual(ruler.frame, rulerFrame)
        XCUIRemote.shared.press(.up)
        waitForFocus("channel-130")
        XCTAssertTrue(find("channel-130").isSelected)
        activate("channel-130")
        waitForChannel(130)
        // Down steps to the next live channel even if the strip is hidden.
        waitForTVControlsToHide()
        XCUIRemote.shared.press(.down)
        waitForChannel(148)
        activateTVPlayerControl("closePlayer")
        waitForFocus("channel-148")
        XCTAssertTrue(find("channel-148").isSelected)
    }

    func testSavedSessionRemoteFullscreenControls() {
        openFirstChannel()
        waitForChannel(101)
        let remote = XCUIRemote.shared
        waitForTVControlsToHide()
        // The hidden focus target must not cover the entire video surface.
        let reveal = app.buttons["showPlayerControls"].frame
        XCTAssertGreaterThan(reveal.width, 0)
        XCTAssertGreaterThan(reveal.height, 0)
        XCTAssertLessThan(reveal.width, app.frame.width / 2)
        XCTAssertLessThan(reveal.height, app.frame.height / 2)
        remote.press(.right)
        waitForFocus("playPause")
        remote.press(.right)
        waitForFocus("playbackOptions")
        remote.press(.right)
        waitForFocus("closePlayer")
        XCTAssertEqual(app.buttons["closePlayer"].label, "Exit fullscreen")
        // Back first hides the controls. Select on the hidden surface pauses.
        remote.press(.menu)
        waitForTVControlsToHide()
        remote.press(.select)
        XCTAssertEqual(find("playbackPaused").label, "Paused")
        XCTAssertEqual(find("playPause").label, "Rejoin live")
        let stripIDs = tvPlayerControlOrder + ["previousChannel", "nextChannel", "toggleMute", "hidePlayerControls"]
        let controls = app.buttons.matching(NSPredicate(format: "identifier IN %@", argumentArray: [stripIDs]))
        XCTAssertEqual(controls.allElementsBoundByIndex.map(\.identifier), tvPlayerControlOrder)
        let time = find("liveProgramTime")
        XCTAssertTrue(time.label.contains(" / "))
        XCTAssertLessThan(find("playPause").frame.midX, time.frame.midX)
        XCTAssertLessThan(time.frame.midX, find("playbackOptions").frame.midX)
        XCTAssertFalse(find("playbackOptions").isEnabled)
        XCTAssertFalse(app.buttons["showPlayerControls"].waitForExistence(timeout: 4))
        remote.press(.playPause)
        waitForChannel(101)
        openPlaybackOptions()
        activate("playbackQualityHeading")
        waitForFocus("quality-0")
        XCTAssertTrue(find("quality-0").isSelected)
        XCTAssertFalse(app.buttons["playPause"].exists)
        XCTAssertFalse(app.buttons["showPlayerControls"].waitForExistence(timeout: 4))
        waitForFocus("quality-0")
        remote.press(.menu)
        waitForFocus("playbackQualityHeading")
        remote.press(.menu)
        waitForFocus("playbackOptions")
        waitForTVControlsToHide()
        remote.press(.menu)
        waitForFocus("channel-101")
    }

    private func openRemoteSettings() {
        waitForFocus("channel-101")
        XCUIRemote.shared.press(.menu)
        waitForFocus("changeProfile")
        XCUIRemote.shared.press(.right)
        activate("viewerSettings")
        waitForFocus("settingsDone")
    }

    func testSavedSessionRemoteViewerSettingsAndReconnect() {
        _ = find("playbackReady")
        openRemoteSettings()
        XCTAssertTrue(find("appBuild").label.contains("Version"))
        XCTAssertEqual(find("settingsServer").label, "Household")
        XCTAssertEqual(find("settingsOrigin").label, "https://fixture.alreadyon.test")
        XCTAssertEqual(find("settingsProfile").label, "Family")
        let remote = XCUIRemote.shared
        remote.press(.down)
        moveRemoteThroughQualityOptions("settingsQuality")
        activate("settingsQuality-360")
        XCTAssertTrue(find("settingsQuality-360").isSelected)
        remote.press(.menu)
        activate("viewerSettings")
        waitForFocus("settingsDone")
        XCTAssertTrue(find("settingsQuality-360").isSelected)
        remote.press(.up)
        activate("settingsReconnect")
        waitForPlayingTitle("Reconnected")
        openRemoteSettings()
        remote.press(.up)
        waitForFocus("settingsReconnect")
        remote.press(.up)
        activate("settingsSignOut")
        _ = find("signIn")
        XCTAssertFalse(app.buttons["channel-101"].exists)
    }

    func testSavedSessionRemoteOfflineGuideLabelsErrorAndRetries() {
        let banner = find("viewerError")
        XCTAssertTrue(banner.label.localizedCaseInsensitiveContains("server"))
        XCTAssertFalse(banner.label.contains("fixture.alreadyon.test"))
        XCTAssertFalse(app.buttons["signIn"].exists)
        XCTAssertFalse(app.buttons["channel-101"].exists)
        XCTAssertEqual(find("profile-1").label, "Family")
        XCTAssertEqual(find("profile-2").value as? String, "PIN required")
        activate("profile-1")
        _ = find("playbackReady")
        waitForFocus("channel-101")
        let row = find("channel-101")
        XCTAssertTrue(row.isSelected)
        XCTAssertTrue(row.label.contains("Channel 101"))
        XCTAssertTrue(row.label.contains("Test show 101"))
        XCTAssertFalse(banner.exists)
    }
    #endif

    func testRevokedSavedSessionRequiresSignIn() {
        _ = find("signIn")
        XCTAssertFalse(app.buttons["profile-1"].exists)
        XCTAssertFalse(app.buttons["channel-101"].exists)
    }

    func testLockedSavedSessionRequiresNewCredentialsAfterSignOut() {
        _ = find("profile-2")
        XCTAssertFalse(app.buttons["channel-101"].exists)
        #if os(tvOS)
        waitForFocus("profile-1")
        XCUIRemote.shared.press(.down)
        waitForFocus("profile-2")
        XCUIRemote.shared.press(.down)
        #endif
        activate("signOut")
        assertBlankAccountForm()
        XCTAssertFalse(app.buttons["profile-2"].exists)

        // Reselecting the remembered address must not restore the signed-out account.
        #if os(tvOS)
        waitForFocus("username")
        XCUIRemote.shared.press(.menu)
        #else
        activate("changeServer")
        #endif
        XCTAssertEqual(find("serverAddress").value as? String, "fixture.alreadyon.test")
        activate("connectServer")
        assertBlankAccountForm()
        XCTAssertFalse(app.buttons["profile-2"].exists)
        XCTAssertFalse(app.buttons["channel-101"].exists)
    }

    private func assertBlankAccountForm() {
        let username = find("username")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: username)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        let pin = find("tvPIN")
        for (field, placeholder) in [(username, "Username"), (pin, "TV pairing PIN")] {
            let value = field.value as? String ?? ""
            XCTAssertTrue(value.isEmpty || value == placeholder, "Expected empty \(field.identifier)")
        }
        XCTAssertFalse(find("signIn").isEnabled)
    }

    func testSavedSessionRestoresGuideUntilPlaybackRevocation() {
        waitForGuidePlayback()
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

    private func waitForChannel(_ number: Int, file: StaticString = #filePath, line: UInt = #line) {
        let match = NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "playbackReady", "Channel \(number)")
        let ready = app.staticTexts.matching(match).firstMatch
        XCTAssertTrue(ready.exists || ready.waitForExistence(timeout: 20),
                      "Expected playback on channel \(number)", file: file, line: line)
    }

    private func waitForGuidePlayback() {
        #if os(iOS)
        // The collapsed video has no visual title to use as a playback marker.
        let preview = app.buttons["togglePreviewControls"]
        let playing = NSPredicate { object, _ in
            guard let button = object as? XCUIElement else { return false }
            return button.exists && button.value as? String == "Playing"
        }
        let ready = XCTNSPredicateExpectation(predicate: playing, object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed,
                       "Expected live playback in the guide preview")
        #else
        _ = find("playbackReady")
        #endif
    }

    private func openFirstChannel() {
        _ = find("channel-101")
        waitForGuidePlayback()
        #if os(tvOS)
        // The initial focus can also land on a header control during layout.
        for _ in 0..<2 {
            if app.buttons["channel-101"].hasFocus { break }
            guard app.buttons["changeProfile"].hasFocus || app.buttons["openPlayer"].hasFocus else { break }
            XCUIRemote.shared.press(.down)
        }
        activate("channel-101")
        let player = app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR identifier == %@", "playPause", "showPlayerControls")
        ).firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 15))
        #else
        openPhoneFullscreen()
        _ = find("closePlayer")
        #endif
    }

    func testWatchHouseholdChannel() {
        signIn()
        activate("profile-1")
        #if os(iOS)
        _ = find("channel-101")
        waitForGuidePlayback()
        activate("channel-102")
        _ = selectedGuideRow(102)
        XCTAssertFalse(app.buttons["closePlayer"].exists)
        openPhoneFullscreen()
        #else
        openFirstChannel()
        // Wait for the first fullscreen presentation before exiting it.
        waitForChannel(101)
        activateTVPlayerControl("closePlayer")
        waitForFocus("channel-101")
        XCUIRemote.shared.press(.down)
        activate("channel-102")
        #endif
        // The current channel label gets this identifier only after the
        // replacement item starts playing. Check both directions and wrap.
        waitForChannel(102)
        #if os(tvOS)
        XCUIRemote.shared.press(.down)
        waitForChannel(103)
        XCUIRemote.shared.press(.down)
        waitForChannel(101)
        XCUIRemote.shared.press(.up)
        #else
        tapPhonePlayerControl("nextChannel")
        waitForChannel(103)
        tapPhonePlayerControl("nextChannel")
        waitForChannel(101)
        tapPhonePlayerControl("previousChannel")
        #endif
        waitForChannel(103)
        #if os(iOS)
        tapPhonePlayerControl("closePlayer")
        _ = find("channel-103")
        #else
        activateTVPlayerControl("closePlayer")
        waitForFocus("channel-103")
        #endif
    }

    private func openPlaybackOptions() {
        #if os(tvOS)
        activateTVPlayerControl("playbackOptions")
        waitForFocus("playbackQualityHeading")
        #else
        tapPhonePlayerControl("playbackOptions")
        _ = find("playbackQualityHeading")
        #endif
    }

    private func chooseTrack(_ id: String) {
        openPlaybackOptions()
        let target = app.descendants(matching: .any)[id]
        #if os(tvOS)
        let audio = id.hasPrefix("audio-") || id == "profileAudio"
        let remote = XCUIRemote.shared
        remote.press(.down)
        waitForFocus("playbackAudioHeading")
        if !audio { remote.press(.down) }
        activate(audio ? "playbackAudioHeading" : "playbackSubtitleHeading")
        _ = find(id)
        let rows = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ OR identifier == %@",
            audio ? "audio-" : "subtitle-", audio ? "profileAudio" : "subtitlesOff"
        )).allElementsBoundByIndex
        guard let desired = rows.firstIndex(where: { $0.identifier == id }) else {
            XCTFail("Could not find track choice \(id)")
            return
        }
        // Reopening a submenu starts on the current track. Off may be above it.
        let current = rows.firstIndex(where: { $0.isSelected }) ?? rows.startIndex
        waitForFocus(rows[current].identifier)
        let step = current < desired ? 1 : -1
        for index in stride(from: current, to: desired, by: step) {
            remote.press(step == 1 ? .down : .up)
            waitForFocus(rows[index + step].identifier)
        }
        #else
        activate(id.hasPrefix("audio-") || id == "profileAudio" ? "playbackAudioHeading" : "playbackSubtitleHeading")
        for _ in 0..<3 {
            if target.exists && target.isHittable { break }
            app.swipeUp()
        }
        #endif
        activate(id)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)
    }

    @discardableResult
    private func assertDefaultQualityOrder(_ prefix: String) -> [String] {
        let auto = find("\(prefix)-0")
        XCTAssertEqual(auto.label, "Auto")
        XCTAssertTrue(auto.isSelected)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "\(prefix)-"))
            .allElementsBoundByIndex.map(\.identifier)
        // The AVFoundation probe can cap the simulator at 720p or 1080p.
        var heights = [0]
        if rows.contains("\(prefix)-1080") { heights.append(1080) }
        heights += [720, 480, 360]
        #if os(iOS)
        heights.append(240)
        #endif
        let expected = heights.map { "\(prefix)-\($0)" }
        XCTAssertEqual(rows, expected)
        return expected
    }

    #if os(tvOS)
    private func moveRemoteThroughQualityOptions(_ prefix: String) {
        waitForFocus("\(prefix)-0")
        let order = assertDefaultQualityOrder(prefix)
        for id in order.dropFirst() {
            XCUIRemote.shared.press(.down)
            waitForFocus(id)
        }
    }
    #endif

    func testSavedSessionPlaybackQualityHeading() {
        openFirstChannel()
        waitForChannel(101)
        openPlaybackOptions()
        XCTAssertEqual(find("playbackQualityHeading").label, "Quality (Auto 240p)")
        activate("playbackQualityHeading")
        #if os(tvOS)
        let manualChoice = "quality-360"
        moveRemoteThroughQualityOptions("quality")
        #else
        // Check every row in accessibility order, then select the first manual
        // option, which is visible without scrolling the compact popover.
        let manualChoice = assertDefaultQualityOrder("quality")[1]
        #endif
        let option = find(manualChoice)
        let manualLabel = option.label
        activate(manualChoice)
        XCTAssertTrue(option.waitForNonExistence(timeout: 10))
        waitForChannel(101)
        openPlaybackOptions()
        XCTAssertEqual(find("playbackQualityHeading").label, "Quality (\(manualLabel))")
        activate("playbackQualityHeading")
        #if os(tvOS)
        waitForFocus(manualChoice)
        #endif
        XCTAssertTrue(find(manualChoice).isSelected)
    }

    func testSavedSessionTracksFollowAudioAndAllowManualSubtitles() {
        openFirstChannel()
        waitForChannel(101)
        let caption = app.staticTexts["playbackCaption"]
        XCTAssertFalse(caption.exists)
        // The fixture only serves these cues after a Spanish retune for
        // this file. The profile enables English captions for other audio.
        chooseTrack("audio-7")
        waitForChannel(101)
        XCTAssertEqual(find("playbackCaption").label, "English sidecar")
        chooseTrack("subtitle-4")
        let changed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Embedded Spanish"), object: caption)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 15), .completed)
        chooseTrack("subtitlesOff")
        XCTAssertTrue(caption.waitForNonExistence(timeout: 5))
        #if os(iOS)
        // Turning subtitles off leaves the current item playing. Let the
        // old overlay fade and reveal it before reading its channel label.
        waitForPhoneControlsToHide("togglePlayerControls")
        activate("togglePlayerControls")
        #endif
        waitForChannel(101)
    }

    #if os(iOS)
    private func phonePlayerControl(_ id: String, preview: Bool = false) -> XCUIElement {
        let surface = app.buttons[preview ? "togglePreviewControls" : "togglePlayerControls"]
        let control = app.buttons[id]
        // Look up transient controls immediately before acting. XCTest may
        // return from a previous tap after the controls have already faded.
        for _ in 0..<6 {
            if surface.exists && surface.label == "Show controls" { surface.tap() }
            if control.exists && control.isHittable { return control }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return find(id)
    }

    private func openPhoneFullscreen() {
        tapPhonePlayerControl("openPlayer", preview: true)
    }

    private func tapPhonePlayerControl(_ id: String, preview: Bool = false) {
        // If an earlier action left the timed overlay visible, let it finish
        // fading so XCTest has a fresh interval to resolve and tap the button.
        if app.staticTexts["playbackReady"].exists {
            let toggle = preview ? "togglePreviewControls" : "togglePlayerControls"
            // Long guides can spend a full polling interval snapshotting
            // offscreen rows. Dedicated fade checks keep their shorter limit.
            waitForPhoneControlsToHide(toggle, timeout: 15)
        }
        phonePlayerControl(id, preview: preview).tap()
    }

    private func waitForPhoneControlsToHide(_ toggle: String, timeout: TimeInterval = 6) {
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Show controls"),
                                               object: app.buttons[toggle])
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: timeout), .completed,
                       "Expected idle controls to hide for \(toggle)")
    }

    private func tapSchedule(_ number: Int) {
        let track = find("schedule-channel-\(number)")
        let visibleTrack = track.frame.intersection(app.frame)
        XCTAssertFalse(visibleTrack.isEmpty)
        // The schedule extends beyond the screen. Tap its visible part instead of its center.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: visibleTrack.midX - app.frame.minX,
                                   dy: visibleTrack.midY - app.frame.minY)).tap()
    }

    func testSavedSessionScheduleSelectionTunesInGuide() {
        waitForGuidePlayback()
        XCTAssertEqual(find("togglePreviewControls").label, "Show controls")
        tapSchedule(102)
        waitForPlayingTitle("Test show 102")
        _ = selectedGuideRow(102)
        XCTAssertFalse(app.buttons["closePlayer"].exists)
        waitForPhoneControlsToHide("togglePreviewControls")
        XCTAssertTrue(app.buttons["openPlayer"].waitForNonExistence(timeout: 3))

        tapSchedule(103)
        waitForPlayingTitle("Test show 103")
        _ = selectedGuideRow(103)
        XCTAssertFalse(app.buttons["closePlayer"].exists)
    }

    private func selectedGuideRow(_ number: Int, timeout: TimeInterval = 20,
                                  file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let row = app.buttons["channel-\(number)"]
        // Tapping can scroll an offscreen element automatically. Require the
        // selected row to be reachable before any input can move the guide.
        let visible = NSPredicate { object, _ in
            guard let row = object as? XCUIElement else { return false }
            return row.exists && row.isSelected && row.isHittable
        }
        let ready = XCTNSPredicateExpectation(predicate: visible, object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed,
                       "Expected channel \(number) to be selected and hittable without scrolling",
                       file: file, line: line)
        return row
    }

    func testSavedSessionLongGuideRestoresSelectionAfterChannelChange() {
        let preview = app.buttons["togglePreviewControls"]
        // Wait for the guide to mount before asking XCTest to resolve a distant row's hit point.
        XCTAssertTrue(preview.waitForExistence(timeout: 30), "Expected the guide preview on saved-session launch")
        _ = selectedGuideRow(130, timeout: 40)
        openPhoneFullscreen()
        waitForChannel(130)
        tapPhonePlayerControl("nextChannel")
        waitForChannel(148)
        tapPhonePlayerControl("closePlayer")
        XCTAssertTrue(preview.waitForExistence(timeout: 30), "Expected the guide preview after leaving fullscreen")
        _ = selectedGuideRow(148, timeout: 40)
        let previous = app.buttons["channel-130"]
        XCTAssertFalse(previous.exists && previous.isSelected)
    }

    private func rotatePhone(landscape: Bool) {
        XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
        // Check the app's actual layout, since setting the device orientation
        // alone can succeed even if the app stays locked in portrait.
        let rotated = NSPredicate { object, _ in
            guard let app = object as? XCUIApplication else { return false }
            let frame = app.frame
            return landscape ? frame.width > frame.height : frame.height > frame.width
        }
        let ready = XCTNSPredicateExpectation(predicate: rotated, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
    }

    func testSavedSessionFullscreenRotationAndLiveControls() {
        defer { XCUIDevice.shared.orientation = .portrait }
        waitForGuidePlayback()
        XCTAssertEqual(find("togglePreviewControls").label, "Show controls")
        XCTAssertFalse(app.staticTexts["playbackReady"].exists)
        XCTAssertFalse(app.staticTexts["currentProgram"].exists)
        activate("togglePreviewControls")
        XCTAssertEqual(find("playbackReady").label, "Test show 101")
        waitForPhoneControlsToHide("togglePreviewControls")
        XCTAssertTrue(app.staticTexts["playbackReady"].waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["currentProgram"].exists)
        waitForGuidePlayback()
        activate("togglePreviewControls")
        XCTAssertFalse(app.buttons["closePlayer"].exists)
        tapPhonePlayerControl("previewToggleMute", preview: true)
        XCTAssertEqual(phonePlayerControl("previewToggleMute", preview: true).label, "Unmute")
        openPhoneFullscreen()
        waitForChannel(101)
        waitForPhoneControlsToHide("togglePlayerControls")
        rotatePhone(landscape: true)
        XCTAssertEqual(find("togglePlayerControls").label, "Show controls")
        activate("togglePlayerControls")
        waitForChannel(101)

        XCTAssertEqual(phonePlayerControl("toggleMute").label, "Unmute")
        tapPhonePlayerControl("playPause")
        XCTAssertEqual(find("playPause").label, "Rejoin live")
        XCTAssertFalse(find("playbackOptions").isEnabled)
        tapPhonePlayerControl("playPause")
        waitForChannel(101)
        XCTAssertEqual(phonePlayerControl("playPause").label, "Pause")
        XCTAssertEqual(phonePlayerControl("toggleMute").label, "Unmute")
        tapPhonePlayerControl("toggleMute")
        XCTAssertEqual(phonePlayerControl("toggleMute").label, "Mute")
        rotatePhone(landscape: false)
        _ = selectedGuideRow(101)
        rotatePhone(landscape: true)
        waitForChannel(101)
        rotatePhone(landscape: false)
        _ = selectedGuideRow(101)
    }
    #endif

    private func waitForPlayingTitle(_ title: String) {
        let match = NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "playbackReady", title)
        XCTAssertTrue(app.staticTexts.matching(match).firstMatch.waitForExistence(timeout: 25),
                      "Expected active playback after refreshing the guide: \(title)")
    }

    #if os(iOS)
    private func tapSettingsRow(_ id: String) {
        let button = app.buttons[id]
        for _ in 0..<3 {
            if button.exists && button.isHittable { break }
            app.swipeUp()
        }
        activate(id)
    }

    func testSavedSessionViewerSettingsAndReconnect() {
        waitForGuidePlayback()
        activate("profileMenu")
        XCTAssertTrue(find("viewerSettings").label.contains("Settings"))
        activate("viewerSettings")
        activate("settingsProfiles")
        _ = find("addManagedProfile")
        _ = find("managed-profile-1")
        _ = find("managed-profile-2")
        activate("addManagedProfile")
        let name = app.textFields["managedProfileName"]
        XCTAssertTrue(name.waitForExistence(timeout: 15))
        name.tap()
        name.typeText("Patio")
        activate("saveManagedProfile")
        let created = find("managed-profile-3")
        tapSettingsRow("deleteManagedProfile-3")
        app.alerts["Delete Profile"].buttons["Delete"].tap()
        XCTAssertTrue(created.waitForNonExistence(timeout: 15))
        activate("settingsUpdates")
        activate("settingsConnection")
        XCTAssertEqual(find("settingsServer").label, "Household")
        XCTAssertEqual(find("settingsOrigin").label, "https://fixture.alreadyon.test")
        XCTAssertEqual(find("settingsProfile").label, "Family")
        assertDefaultQualityOrder("settingsQuality")
        tapSettingsRow("settingsQuality-360")
        XCTAssertTrue(find("settingsQuality-360").isSelected)
        app.buttons["settingsDone"].tap()
        waitForGuidePlayback()
        activate("profileMenu")
        activate("viewerSettings")
        activate("settingsConnection")
        tapSettingsRow("settingsReconnect")
        // This title is available only after revalidating the saved session.
        waitForGuidePlayback()
        activate("togglePreviewControls")
        waitForPlayingTitle("Reconnected")
        _ = selectedGuideRow(101)
        XCTAssertFalse(app.buttons["signIn"].exists)
        activate("profileMenu")
        activate("viewerSettings")
        activate("settingsConnection")
        tapSettingsRow("settingsSignOut")
        _ = find("signIn")
        XCTAssertFalse(app.buttons["channel-101"].exists)
    }
    #endif

    private func backgroundAndReturn() {
        // Activate the existing process. Relaunching would test cold startup.
        #if os(tvOS)
        XCUIRemote.shared.press(.home)
        #else
        XCUIDevice.shared.press(.home)
        #endif
        let background = NSPredicate { object, _ in
            guard let app = object as? XCUIApplication else { return false }
            return app.state == .runningBackground || app.state == .runningBackgroundSuspended
        }
        let hidden = XCTNSPredicateExpectation(predicate: background, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 15), .completed)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    }

    private func pressPlayPause() {
        #if os(tvOS)
        XCUIRemote.shared.press(.playPause)
        #else
        tapPhonePlayerControl("playPause")
        #endif
    }

    func testSavedSessionBackgroundResumesLiveButKeepsPause() {
        openFirstChannel()
        waitForChannel(101)
        backgroundAndReturn()
        _ = find("retryResume")
        #if os(tvOS)
        XCTAssertEqual(find("resumeError").label, "Couldn’t refresh the guide.")
        XCTAssertEqual(find("retryResume").label, "Try Again")
        #endif
        XCTAssertFalse(app.staticTexts["playbackReady"].exists)
        activate("retryResume")
        waitForPlayingTitle("Channel 101 resumed")
        pressPlayPause()
        XCTAssertEqual(find("playPause").label, "Rejoin live")
        backgroundAndReturn()
        let paused = NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                 "playingChannel", "Channel 101 paused return")
        XCTAssertTrue(app.staticTexts.matching(paused).firstMatch.waitForExistence(timeout: 25))
        XCTAssertEqual(find("playPause").label, "Rejoin live")
        XCTAssertTrue(find("playPause").isEnabled)
        XCTAssertFalse(app.staticTexts["playbackReady"].exists)
        pressPlayPause()
        waitForPlayingTitle("Channel 101 paused return")
        #if os(tvOS)
        activateTVPlayerControl("closePlayer")
        waitForFocus("channel-101")
        #else
        tapPhonePlayerControl("closePlayer")
        _ = selectedGuideRow(101)
        #endif
    }

    #if os(iOS)
    func testSavedSessionOfflineGuideSupportsLargeTextAndRetry() {
        // A failed first guide fetch should keep the account on the picker,
        // with a readable error and a working path back to a live channel.
        let banner = find("viewerError")
        XCTAssertTrue(banner.label.localizedCaseInsensitiveContains("server"))
        XCTAssertFalse(banner.label.contains("fixture.alreadyon.test"))
        XCTAssertFalse(app.buttons["signIn"].exists)
        XCTAssertFalse(app.buttons["channel-101"].exists)
        let family = find("profile-1")
        XCTAssertEqual(family.label, "Family")
        XCTAssertGreaterThanOrEqual(family.frame.height, 44)
        XCTAssertEqual(find("profile-2").value as? String, "PIN required")
        family.tap()
        let row = selectedGuideRow(101)
        XCTAssertTrue(row.label.contains("Channel 101"))
        XCTAssertTrue(row.label.contains("Test show 101"))
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)
        XCTAssertFalse(banner.exists)
        activate("channel-102")
        _ = selectedGuideRow(102)
        waitForGuidePlayback()
        XCTAssertFalse(app.buttons["closePlayer"].exists)
        let pause = phonePlayerControl("previewPlayPause", preview: true)
        XCTAssertEqual(pause.label, "Pause")
        XCTAssertGreaterThanOrEqual(pause.frame.height, 44)
    }

    private func dismissKeypadIfPresent() {
        // Hardware keyboard configurations can omit the software toolbar.
        let done = app.buttons["dismissKeyboard"].firstMatch
        if done.exists && done.isHittable { done.tap() }
    }

    func testManualEntryCorrectsAddressAndReturnsFromSignIn() {
        _ = find("onboardingBrand")
        let address = find("serverAddress")
        let connect = find("connectServer")
        XCTAssertFalse(connect.isEnabled)
        address.tap()
        address.typeText("bad:")
        dismissKeypadIfPresent()
        connect.tap()
        _ = find("viewerError")
        XCTAssertFalse(app.buttons["signIn"].exists)
        activate("clearServerAddress")
        XCTAssertFalse(connect.isEnabled)
        address.tap()
        address.typeText("fixture.alreadyon.test")
        dismissKeypadIfPresent()
        connect.tap()
        _ = find("username")
        XCTAssertFalse(app.descendants(matching: .any)["viewerError"].exists)
        activate("changeServer")
        XCTAssertEqual(find("serverAddress").value as? String, "fixture.alreadyon.test")
        XCTAssertFalse(app.secureTextFields["tvPIN"].exists)
    }

    func testManualCredentialsSwitchIntoLockedProfileAndSignOut() {
        activate("connectServer")
        let username = find("username")
        username.tap()
        username.typeText("viewer")
        let accountPIN = find("tvPIN")
        accountPIN.tap()
        accountPIN.typeText("12345")
        XCTAssertFalse(find("signIn").isEnabled)
        accountPIN.typeText("0")
        XCTAssertTrue(find("signIn").isEnabled)
        XCTAssertFalse(app.descendants(matching: .any)["viewerError"].exists)
        dismissKeypadIfPresent()
        activate("signIn")
        _ = find("viewerError")
        XCTAssertFalse(find("signIn").isEnabled)
        XCTAssertEqual(username.value as? String, "viewer")
        XCTAssertFalse(app.buttons["profile-1"].exists)
        accountPIN.tap()
        accountPIN.typeText("123456")
        XCTAssertTrue(find("signIn").isEnabled)
        XCTAssertFalse(app.buttons["profile-1"].exists)
        dismissKeypadIfPresent()
        activate("signIn")
        activate("profile-1")
        _ = find("channel-101")
        waitForGuidePlayback()
        activate("profileMenu")
        activate("changeProfile")
        activate("profile-2")
        let profilePIN = find("profilePIN")
        XCTAssertFalse(app.buttons["channel-101"].exists)
        profilePIN.tap()
        profilePIN.typeText("123")
        XCTAssertFalse(find("unlockProfile").isEnabled)
        profilePIN.typeText("4")
        dismissKeypadIfPresent()
        activate("unlockProfile")
        // A fresh guide and playback request must use Guest's tier and audio.
        _ = find("channel-103")
        waitForGuidePlayback()
        XCTAssertFalse(app.buttons["channel-101"].exists)
        activate("profileMenu")
        activate("changeProfile")
        activate("signOut")
        XCTAssertFalse(find("signIn").isEnabled)
        XCTAssertFalse(app.buttons["profile-2"].exists)
        XCTAssertFalse(app.buttons["channel-103"].exists)
    }
    #endif

    func testCapacityRetryKeepsSession() {
        signIn()
        activate("profile-1")
        #if os(tvOS)
        XCTAssertEqual(find("playbackError").label, "All streams for this account are in use.")
        XCTAssertEqual(find("retryPlayback").label, "Retry Playback")
        #endif
        activate("retryPlayback")
        waitForGuidePlayback()
        #if os(tvOS)
        waitForFocus("channel-101")
        XCTAssertFalse(app.buttons["retryPlayback"].exists)
        XCTAssertFalse(app.buttons["signIn"].exists)
        #endif
    }

    private func submitGuestPIN() {
        signIn()
        #if os(tvOS)
        waitForFocus("profile-1")
        XCUIRemote.shared.press(.down)
        #endif
        activate("profile-2")
        #if os(tvOS)
        // tvOS can retain the previous row position when the seeded PIN
        // enables Unlock. Verify remote access to the field in either case.
        let field = find("profilePIN")
        for _ in 0..<2 {
            if field.hasFocus { break }
            guard app.buttons["unlockProfile"].hasFocus || app.buttons["cancelProfilePIN"].hasFocus else { break }
            XCUIRemote.shared.press(.up)
        }
        waitForFocus("profilePIN")
        XCUIRemote.shared.press(.down)
        #else
        _ = find("profilePIN")
        #endif
        activate("unlockProfile")
    }

    func testLockedProfileUsesFilteredGuideAndPreferredAudio() {
        submitGuestPIN()
        _ = find("channel-103")
        waitForGuidePlayback()
        // The guest's remembered channel 101 belongs to the adult lineup.
        XCTAssertFalse(app.buttons["channel-101"].exists)
        XCTAssertFalse(app.buttons["channel-102"].exists)
    }

    func testWrongPINStaysOnProfilePrompt() {
        submitGuestPIN()
        _ = find("viewerError")
        _ = find("profilePIN")
        XCTAssertFalse(app.buttons["signIn"].exists)
        XCTAssertFalse(app.buttons["channel-103"].exists)
        #if os(iOS)
        activate("cancelProfilePIN")
        _ = find("profile-1")
        #endif
    }

    func testSavedSessionGuideRolloverUpdatesCurrentAndNext() {
        let row = find("channel-101")
        XCTAssertTrue(row.label.hasSuffix("Sunrise, up next, Daybreak"))
        // The fixture changes programs after nine seconds. Allow for slower
        // accessibility snapshots while checking before the 30-second poll.
        let rollover = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label ENDSWITH %@", "Daybreak, up next, Morning news"),
            object: row
        )
        XCTAssertEqual(XCTWaiter.wait(for: [rollover], timeout: 20), .completed)
        XCTAssertTrue(find("guideClock").label.contains(":"))
        #if os(iOS)
        activate("togglePreviewControls")
        waitForPlayingTitle("Daybreak")
        XCTAssertEqual(find("openPlayer").label, "Fullscreen")
        #else
        XCTAssertEqual(find("playbackReady").label, "Daybreak")
        XCTAssertEqual(find("openPlayer").label, "Open player for Local")
        waitForFocus("channel-101")
        XCUIRemote.shared.press(.right)
        let future = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Morning news"),
                                               object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [future], timeout: 5), .completed)
        XCTAssertEqual(find("guideFocusedProgram").label, "Morning news")
        XCTAssertEqual(find("openPlayer").label, "Open player for Local")
        XCUIRemote.shared.press(.left)
        let live = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Daybreak"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [live], timeout: 5), .completed)
        XCTAssertEqual(find("playbackReady").label, "Daybreak")
        #endif
    }

    func testSavedSessionSparseGuideFallsBackToLiveChannel() {
        #if os(iOS)
        activate("togglePreviewControls")
        #endif
        XCTAssertEqual(find("playbackReady").label, "Live show")
        let remembered = find("channel-102")
        let live = find("channel-101")
        XCTAssertFalse(remembered.isEnabled)
        XCTAssertTrue(remembered.label.contains("Off air"))
        XCTAssertTrue(remembered.label.contains("First light"))
        XCTAssertTrue(live.isEnabled)
        XCTAssertLessThan(remembered.frame.minY, live.frame.minY)
        #if os(iOS)
        // A small phone can defer creating the last row until it scrolls into view.
        if !app.buttons["channel-103"].exists { app.swipeUp() }
        #endif
        let empty = find("channel-103")
        XCTAssertFalse(empty.isEnabled)
        XCTAssertTrue(empty.label.contains("Off air"))
        XCTAssertLessThan(live.frame.minY, empty.frame.minY)
    }

    func testSavedSessionTierChangeStopsTheOldGuide() {
        waitForGuidePlayback()
        // Allow a full 30-second refresh interval on the real guide timer.
        XCTAssertTrue(app.buttons["profile-1"].waitForExistence(timeout: 50))
        _ = find("viewerError")
        XCTAssertFalse(app.buttons["channel-101"].exists)
        #if os(iOS)
        XCTAssertFalse(app.buttons["togglePreviewControls"].exists)
        #endif
        XCTAssertFalse(app.staticTexts["playbackReady"].exists)
    }
}
