import AVFoundation
import XCTest
@testable import AlreadyOnCore

// Exercise decoded video dimensions separately from the selected quality ceiling.
final class PlayerQualityTests: XCTestCase {
    @MainActor
    func testCurrentQualityUsesPresentationDimensionsAndWideFilmRungs() {
        XCTAssertNil(PlaybackController.currentQualityLabel(size: .zero))
        XCTAssertNil(PlaybackController.currentQualityLabel(size: CGSize(width: 640, height: 0)))
        XCTAssertEqual(PlaybackController.currentQualityLabel(size: CGSize(width: 320, height: 180)), "240p")
        XCTAssertEqual(PlaybackController.currentQualityLabel(size: CGSize(width: 640, height: 360)), "360p")
        XCTAssertEqual(PlaybackController.currentQualityLabel(size: CGSize(width: 640, height: 480)), "480p")
        XCTAssertEqual(PlaybackController.currentQualityLabel(size: CGSize(width: 1280, height: 532)), "720p")
        XCTAssertEqual(PlaybackController.currentQualityLabel(size: CGSize(width: 1920, height: 800)), "1080p")
        XCTAssertEqual(PlaybackController.currentQualityLabel(size: CGSize(width: 3840, height: 1600)), "4k")
        XCTAssertEqual(PlaybackController.qualityCeiling(size: CGSize(width: 768, height: 432)), 360)
        XCTAssertEqual(PlaybackController.qualityCeiling(size: CGSize(width: 1280, height: 532)), 720)
    }

    @MainActor
    func testManualChoiceAndLearnedAutoQualityPersistPerOrigin() throws {
        let suite = "QualityPreferences-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try ServerAddress("https://household.test:19900").origin
        let second = try ServerAddress("https://household.test:29900").origin
        var store = QualityPreferences(defaults: defaults)
        store.select(1080, origin: first)
        store.learn(720, requested: 1080, source: 1080, origin: first)
        store.learn(360, requested: 720, source: 360, origin: first)
        store.learn(360, requested: 720, source: nil, origin: first)
        let relaunched = QualityPreferences(defaults: defaults)
        XCTAssertEqual(relaunched.record(for: first).selection, 1080)
        XCTAssertEqual(relaunched.record(for: first).learnedHeight, 720)
        XCTAssertEqual(relaunched.record(for: second).selection, 0)
        XCTAssertNil(relaunched.record(for: second).learnedHeight)
        let controller = PlaybackController(defaults: defaults)
        controller.loadQualityPreferences(origin: first)
        XCTAssertEqual(controller.maxHeight, controller.qualityHeights.last ?? 0)
        controller.selectQuality(360)
        controller.loadQualityPreferences(origin: second)
        XCTAssertEqual(controller.maxHeight, 0)
        controller.loadQualityPreferences(origin: first)
        XCTAssertEqual(controller.maxHeight, 360)
        controller.selectQuality(0)
        let returnedToAuto = QualityPreferences(defaults: defaults)
        XCTAssertEqual(returnedToAuto.record(for: first).selection, 0)
        XCTAssertEqual(returnedToAuto.record(for: first).learnedHeight, 720)
        var current = returnedToAuto
        current.learn(360, requested: 720, source: 1080, origin: second)
        current.learn(480, requested: 720, source: 480, origin: second)
        XCTAssertEqual(current.record(for: second).learnedHeight, 480)
        current.learn(360, requested: 720, source: 360, origin: second)
        XCTAssertEqual(current.record(for: second).learnedHeight, 480)
    }

    func testLearnedAutoStartupIsClampedToDeviceCapabilities() throws {
        let caps = ViewerCapabilities(probe: { mime in !mime.contains("29") })
        XCTAssertEqual(caps.autoStartupHeight(learnedHeight: 1080), 720)
        XCTAssertEqual(caps.manualHeight(selection: 1080), 720)
        XCTAssertEqual(caps.manualHeight(selection: 0), 0)
        XCTAssertEqual(caps.autoStartupHeight(learnedHeight: 480), 480)
        XCTAssertEqual(caps.autoStartupHeight(learnedHeight: nil), caps.autoMaxHeight)
        #if os(tvOS)
        XCTAssertEqual(caps.autoStartupHeight(learnedHeight: 240), 360)
        #else
        XCTAssertEqual(caps.autoStartupHeight(learnedHeight: 240), 240)
        #endif
        let auto = TuneRequest(token: "fixture", profileId: 1, audioLanguage: "en", maxHeight: 0,
                               audioTrackIndex: nil, audioMediaFileId: nil, forceEncode: false,
                               capabilities: caps, learnedHeight: 480)
        XCTAssertEqual(auto.capabilities.autoMaxHeight, 480)
        let manual = TuneRequest(token: "fixture", profileId: 1, audioLanguage: "en", maxHeight: 720,
                                 audioTrackIndex: nil, audioMediaFileId: nil, forceEncode: false,
                                 capabilities: caps, learnedHeight: 480)
        XCTAssertNil(manual.capabilities.autoMaxHeight)
    }

    @MainActor
    func testHeadingKeepsManualSelectionAndShowsAutoOutputWhenKnown() {
        XCTAssertEqual(PlaybackController.qualityHeading(selection: 0, currentQuality: nil), "Quality (Auto)")
        XCTAssertEqual(PlaybackController.qualityHeading(selection: 0, currentQuality: "480p"), "Quality (Auto 480p)")
        XCTAssertEqual(PlaybackController.qualityHeading(selection: 720, currentQuality: "480p"), "Quality (720p)")
    }
}
