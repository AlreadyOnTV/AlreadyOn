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
    }

    @MainActor
    func testHeadingKeepsManualSelectionAndShowsAutoOutputWhenKnown() {
        XCTAssertEqual(PlaybackController.qualityHeading(selection: 0, currentQuality: nil), "Quality (Auto)")
        XCTAssertEqual(PlaybackController.qualityHeading(selection: 0, currentQuality: "480p"), "Quality (Auto 480p)")
        XCTAssertEqual(PlaybackController.qualityHeading(selection: 720, currentQuality: "480p"), "Quality (720p)")
    }
}
