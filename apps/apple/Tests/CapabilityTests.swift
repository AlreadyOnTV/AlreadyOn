import Foundation
import XCTest
@testable import AlreadyOnCore

final class CapabilityTests: XCTestCase {
    func testSimulatorReportsAVCAndNativeHLS() {
        let caps = ViewerCapabilities()
        XCTAssertTrue(caps.isUsable)
        XCTAssertTrue(caps.hls)
    }

    func testLevel31FallbackLimitsManualOptions() throws {
        let caps = ViewerCapabilities { $0.contains("avc1.4D401F") }
        let main = try XCTUnwrap(caps.video.first)
        XCTAssertEqual(main.profile, "Main")
        XCTAssertEqual(main.level, 31)
        XCTAssertEqual(main.width, 1280)
        XCTAssertEqual(main.height, 720)
        XCTAssertEqual(caps.qualityHeights.last, 720)
    }

    func testCacheExpiresAfterOneDayAndRetriesUnusableResults() {
        let start = ContinuousClock.now
        var cache = CapabilityCache(now: start) { _ in true }
        cache.refreshIfNeeded(now: start + .seconds(86_399)) { _ in
            XCTFail("Reprobed a current report")
            return false
        }
        XCTAssertTrue(cache.snapshot.isUsable)
        cache.refreshIfNeeded(now: start + .seconds(86_400)) { _ in false }
        XCTAssertFalse(cache.snapshot.isUsable)
        cache.refreshIfNeeded(now: start + .seconds(86_401)) { _ in true }
        XCTAssertTrue(cache.snapshot.isUsable)
    }

    func testPlanMustMatchTheNegotiatedTransport() throws {
        let directOnly = ViewerCapabilities { $0.hasPrefix("video/mp4") }
        let full = ViewerCapabilities { _ in true }
        for mode in ["direct", "remux", "transcode"] {
            let plan = try ServerClient.decode(TunedStream.Plan.self, data: Data(#"{"mode":"\#(mode)"}"#.utf8))
            XCTAssertEqual(plan.supported(by: directOnly), mode == "direct")
            XCTAssertTrue(plan.supported(by: full))
        }
        XCTAssertThrowsError(try ServerClient.decode(TunedStream.Plan.self, data: Data(#"{"mode":"unknown"}"#.utf8)))
    }

    func testOnlySupportedAVCAndAACPairsAreReported() {
        let cases = [("640029", "High"), ("4D4029", "Main"),
                     ("42E029", "Constrained Baseline"), ("420029", "Baseline")]
        for (code, profile) in cases {
            let caps = ViewerCapabilities(probe: { mime in
                mime.hasPrefix("video/mp4") && mime.contains("avc1.\(code)") && mime.contains("mp4a.40.2")
            })
            XCTAssertTrue(caps.isUsable, profile)
            XCTAssertEqual(caps.video.map(\.profile), [profile])
        }
    }

    func testHLSRequiresAPlaylistProbeSeparatelyFromDirectMP4() throws {
        for playlist in ["", "application/vnd.apple.mpegurl", "application/x-mpegurl"] {
            let caps = ViewerCapabilities(probe: { mime in
                mime.hasPrefix("video/mp4") || (!playlist.isEmpty && mime.hasPrefix(playlist))
            })
            XCTAssertTrue(caps.isUsable)
            let body = try tune(caps)
            let report = try XCTUnwrap(body["capabilities"] as? [String: Any])
            XCTAssertEqual(report["containers"] as? [String], ["mp4"])
            XCTAssertEqual(report["hls"] as? Bool, !playlist.isEmpty)
            let audio = try XCTUnwrap(report["audio"] as? [[String: Any]])
            XCTAssertEqual(audio.first?["hls"] as? Bool, !playlist.isEmpty)
        }
    }

    func testNoPlayablePairLeavesViewerUnusable() {
        let caps = ViewerCapabilities(probe: { _ in false })
        XCTAssertFalse(caps.isUsable)
        XCTAssertTrue(caps.video.isEmpty)

        let playlistOnly = ViewerCapabilities(probe: { $0.hasPrefix("application/") })
        XCTAssertFalse(playlistOnly.isUsable)
    }

    func testAutoTuneMatchesServerPlannerFixture() throws {
        let caps = ViewerCapabilities(probe: { _ in true })
        let body = try tune(caps)
        XCTAssertEqual(body["maxHeight"] as? Int, 0)
        XCTAssertEqual(body["forceEncode"] as? Bool, false)
        XCTAssertNil(body["audioTrackIndex"])
        XCTAssertNil(body["audioMediaFileId"])
        var report = try XCTUnwrap(body["capabilities"] as? [String: Any])
        #if os(tvOS)
        XCTAssertEqual(report["clientKind"] as? String, "tv")
        XCTAssertEqual(report["autoMaxHeight"] as? Int, 720)
        XCTAssertEqual(caps.qualityHeights, [0, 360, 480, 720, 1080])
        #else
        XCTAssertEqual(report["clientKind"] as? String, "phone")
        XCTAssertEqual(report["autoMaxHeight"] as? Int, 480)
        XCTAssertEqual(caps.qualityHeights, [0, 240, 360, 480, 720, 1080])
        #endif

        // Both platforms share the Go planner's test vector apart from device
        // class and starting height. Compare JSON objects, ignoring key order.
        report["clientKind"] = "tv"
        report["autoMaxHeight"] = 720
        let bundle = Bundle(for: CapabilityTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "apple-capabilities", withExtension: "json"))
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let expected = try XCTUnwrap(fixture as? NSDictionary)
        XCTAssertEqual(report as NSDictionary, expected)
    }

    func testManualRecoveryKeepsTrackAndDoesNotChangeNextAutoTune() throws {
        let caps = ViewerCapabilities(probe: { _ in true })
        let body = try tune(caps, height: 1080, forceEncode: true, track: 0, file: 4_294_967_298)
        XCTAssertEqual(body["token"] as? String, "fixture-token")
        XCTAssertEqual(body["profileId"] as? Int64, 4_294_967_297)
        XCTAssertEqual(body["audioLanguage"] as? String, "es")
        XCTAssertEqual(body["audioTrackIndex"] as? Int, 0)
        XCTAssertEqual(body["audioMediaFileId"] as? Int64, 4_294_967_298)
        XCTAssertEqual(body["maxHeight"] as? Int, 1080)
        XCTAssertEqual(body["forceEncode"] as? Bool, true)
        let manual = try XCTUnwrap(body["capabilities"] as? [String: Any])
        XCTAssertNil(manual["autoMaxHeight"])

        let next = try tune(caps)
        var automatic = try XCTUnwrap(next["capabilities"] as? [String: Any])
        XCTAssertEqual(automatic.removeValue(forKey: "autoMaxHeight") as? Int, caps.autoMaxHeight)
        XCTAssertEqual(manual as NSDictionary, automatic as NSDictionary)
    }

    private func tune(_ capabilities: ViewerCapabilities, height: Int = 0, forceEncode: Bool = false,
                      track: Int? = nil, file: Int64? = nil) throws -> [String: Any] {
        let request = TuneRequest(token: "fixture-token", profileId: 4_294_967_297, audioLanguage: "es",
                                  maxHeight: height, audioTrackIndex: track, audioMediaFileId: file,
                                  forceEncode: forceEncode, capabilities: capabilities)
        let data = try JSONEncoder().encode(request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
