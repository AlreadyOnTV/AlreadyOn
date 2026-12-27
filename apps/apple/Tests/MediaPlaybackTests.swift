#if targetEnvironment(simulator)
import AVFoundation
import Foundation
import XCTest
@testable import AlreadyOnCore

// Only readiness and media use the runner’s loopback server. The controller
// negotiates, polls and releases its lease against an in-memory API.
final class MediaPlaybackTests: XCTestCase {
    private struct Fixture: Decodable {
        let port: UInt16
        let certificatePEM, fingerprint: String
    }

    private func endpoint() throws -> (ServerAddress, ServerTrust) {
        let bundle = Bundle(for: MediaPlaybackTests.self)
        let config = try XCTUnwrap(bundle.url(forResource: "PlaybackFixture", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: config))
        return try (ServerAddress("127.0.0.1:\(fixture.port)"),
                    ServerTrust(certificatePEM: fixture.certificatePEM, fingerprint: fixture.fingerprint))
    }

    @MainActor
    func testDirectMP4SeeksAndAdvances() async throws {
        try await play(.direct)
    }

    @MainActor
    func testRemuxHLSSeeksByProgramDateAndAdvances() async throws {
        try await play(.remux)
    }

    @MainActor
    func testTranscodePlanWaitsForReadyHLS() async throws {
        try await play(.transcode)
    }

    @MainActor
    func testPlayingMP4HandsOffToNextHLSAiring() async throws {
        try await play(.direct, handoff: true)
    }

    @MainActor
    private func play(_ mode: TunedStream.Plan.Mode, handoff: Bool = false) async throws {
        let (address, trust) = try endpoint()
        // A real viewer has already reached this HTTPS origin to sign in.
        // The in-memory management API skips that first simulator handshake.
        let probe = ServerClient(address: address, trust: trust)
        let body = try await probe.requestData(path: "/healthz", useSession: false, timeout: 45)
        XCTAssertTrue(body.isEmpty)
        let api = MediaAPI(mode: mode, address: address, handoff: handoff)
        let store = SessionStore(synthetic: true, fixtureAddress: address)
        let client = ServerClient(syntheticStore: store, fixtureAddress: address, fixtureTrust: trust) {
            try await api.respond($0)
        }
        let channel = try ServerClient.decode(GuideChannel.self, data: Data(
            #"{"channelId":101,"number":101,"name":"Test","programs":[]}"#.utf8
        ))
        let profile = try ServerClient.decode(Profile.self, data: Data(
            #"{"id":1,"name":"Test","audienceTier":"adult","hasPin":false}"#.utf8
        ))
        let suite = "MediaPlaybackQuality-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PlaybackController(defaults: defaults)
        controller.player.isMuted = true
        defer { controller.stop() }
        controller.tune(channel: channel, profile: profile, client: client)
        let deadline = ContinuousClock.now + .seconds(45)
        // Observe readiness independently of the controller. Only preparation
        // before the seek counts toward its target, not buffering afterwards.
        var preparedAt: ContinuousClock.Instant?
        while controller.state == .tuning && ContinuousClock.now < deadline {
            if preparedAt == nil, controller.player.currentItem?.status == .readyToPlay {
                preparedAt = .now
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let playingAt = ContinuousClock.now
        guard controller.state == .playing else {
            return XCTFail("Expected playback for \(mode), got \(controller.state)")
        }
        let item = try XCTUnwrap(controller.player.currentItem)
        let asset = try XCTUnwrap(item.asset as? AVURLAsset)
        let direct = mode == .direct
        XCTAssertEqual(asset.url.scheme, "http")
        XCTAssertEqual(asset.url.host, "127.0.0.1")
        XCTAssertEqual(asset.url.lastPathComponent, direct ? "source.mp4" : "index.m3u8")
        XCTAssertNil(asset.url.query)
        XCTAssertFalse(asset.url.absoluteString.contains(handoff ? "opening" : "fixture"))
        // The live position is 16 - 8 + 2 seconds into the file. The HLS
        // worker started four seconds into it, on a separate muxer clock.
        let origin = try TunedStream.date("2026-01-01T00:00:00Z")
        func position() throws -> Double {
            if direct { return item.currentTime().seconds }
            return try XCTUnwrap(item.currentDate()).timeIntervalSince(origin)
        }
        let first = try position()
        // A fast local asset may become ready and start between samples.
        let ready = await api.readyAt
        let elapsed = try XCTUnwrap(ready).duration(to: preparedAt ?? playingAt).components
        let adjustment = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        XCTAssertEqual(first, (direct ? 10.0 : 6.0) + adjustment, accuracy: 2.5)
        try await Task.sleep(for: .seconds(1))
        XCTAssertGreaterThan(try position(), first + 0.3)
        XCTAssertEqual(item.presentationSize.width, 320, accuracy: 1)
        XCTAssertEqual(item.presentationSize.height, 180, accuracy: 1)
        XCTAssertEqual(controller.qualityHeading, "Quality (Auto 240p)")
        let recorded = QualityPreferences(defaults: defaults).record(for: address.origin)
        // The transcoded fixture represents a downscaled higher-resolution source.
        // Direct/remux fixtures play the original low-resolution source.
        XCTAssertEqual(recorded.learnedHeight, mode == .transcode ? 240 : nil)
        XCTAssertEqual(controller.state, .playing)
        if handoff {
            // No user selection. The next entry must arrive via a new lease
            // once the server's first renewal announces the approaching end.
            let limit = ContinuousClock.now + .seconds(55)
            while ContinuousClock.now < limit {
                if controller.state == .playing, controller.player.currentItem !== item { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let following = try XCTUnwrap(controller.player.currentItem)
            XCTAssertFalse(following === item)
            XCTAssertEqual(controller.state, .playing)
            let next = try XCTUnwrap(following.asset as? AVURLAsset)
            XCTAssertEqual(next.url.lastPathComponent, "index.m3u8")
            XCTAssertEqual(next.url.host, "127.0.0.1")
            XCTAssertNotEqual(next.url.deletingLastPathComponent(), asset.url.deletingLastPathComponent())
            XCTAssertNil(next.url.query)
            let start = try XCTUnwrap(following.currentDate())
            // The timebase may pause for buffering after AVPlayer reports
            // playing. Require observable progress on this same airing.
            let progressLimit = ContinuousClock.now + .seconds(10)
            var advanced = 0.0
            repeat {
                try await Task.sleep(for: .milliseconds(200))
                advanced = try XCTUnwrap(following.currentDate()).timeIntervalSince(start)
            } while advanced <= 0.3 && ContinuousClock.now < progressLimit &&
                controller.player.currentItem === following && following.status != .failed
            XCTAssertTrue(controller.player.currentItem === following)
            XCTAssertEqual(controller.state, .playing)
            XCTAssertGreaterThan(advanced, 0.3)
        }
        controller.stop()
        XCTAssertEqual(controller.qualityHeading, "Quality (Auto)")
        let cleanup = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < cleanup {
            if await api.cleanedUp { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let released = await api.released
        XCTAssertTrue(released)
        let tokens = await api.releasedTokens
        XCTAssertEqual(tokens, handoff ? ["opening", "fixture"] : ["fixture"])
        let reports = await api.activityReports
        XCTAssertEqual(Set(reports.map { $0.token }), Set(tokens))
        XCTAssertEqual(Set(reports.map { $0.viewerID }).count, 1)
        let ended = await api.endedViewers
        XCTAssertEqual(ended, reports.first.map { [$0.viewerID] } ?? [])
        XCTAssertNil(controller.player.currentItem)
    }

    func testHLSRejectsMissingOrUninitializedProgramDate() throws {
        for value in [nil, "0001-01-01T00:00:00Z", "bad-date"] as [String?] {
            let data = MediaAPI.stream(.remux, ready: true, origin: value)
            let stream = try ServerClient.decode(TunedStream.self, data: data)
            XCTAssertThrowsError(try stream.timeline())
        }
    }

    func testPrivateMediaNeedsApprovalBeforeRangeReads() async throws {
        let (address, trust) = try endpoint()
        let url = try XCTUnwrap(URL(string: "\(address.origin.absoluteString)/media/101/source?token=fixture"))
        let system = ServerClient(address: address)
        do {
            _ = try await system.mediaData(url)
            XCTFail("A private fixture authority passed system trust")
        } catch {
            XCTAssertTrue(ServerConnectionError.isCertificateFailure(error), "\(error)")
        }
        let approved = ServerClient(address: address, trust: trust)
        let (bytes, reply) = try await approved.mediaData(url, headers: ["Range": "bytes=0-1"])
        XCTAssertEqual(reply.statusCode, 206)
        XCTAssertEqual(bytes.count, 2)
    }
}

private actor MediaAPI {
    let initialMode: TunedStream.Plan.Mode
    let handoff: Bool
    private var active: String?
    private(set) var releasedTokens = [String]()
    var released: Bool { active == nil && !releasedTokens.isEmpty }
    var cleanedUp: Bool { released && !endedViewers.isEmpty }
    private(set) var readyAt: ContinuousClock.Instant?
    private(set) var activityReports: [(token: String, viewerID: String)] = []
    private(set) var endedViewers: [String] = []

    let address: ServerAddress

    init(mode: TunedStream.Plan.Mode, address: ServerAddress, handoff: Bool) {
        self.initialMode = mode
        self.handoff = handoff
        self.address = address
    }

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if url.path == "/api/playback/activity" {
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            let viewer = try XCTUnwrap(fields["viewerId"] as? String)
            XCTAssertNotNil(UUID(uuidString: viewer))
            if request.httpMethod == "POST" {
                XCTAssertEqual(fields["channelId"] as? Int, 101)
                XCTAssertEqual(fields["profileId"] as? Int, 1)
                XCTAssertEqual(fields["paused"] as? Bool, false)
                activityReports.append((try XCTUnwrap(fields["token"] as? String), viewer))
            } else {
                XCTAssertEqual(request.httpMethod, "DELETE")
                endedViewers.append(viewer)
            }
            return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)))
        }
        let data: Data
        let opening = handoff && releasedTokens.isEmpty
        let following = handoff && !opening
        let mode = following ? .remux : initialMode
        let token = opening ? "opening" : "fixture"
        if request.httpMethod != "POST" || url.path != "/api/playback/sessions" {
            let body = try XCTUnwrap(request.httpBody)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(fields["token"] as? String, token)
            XCTAssertEqual(active, token)
        }
        switch (request.httpMethod, url.path) {
        case ("POST", "/api/playback/sessions"):
            XCTAssertNil(active)
            active = token
            data = Data(#"{"token":"\#(token)"}"#.utf8)
        case ("POST", "/api/channels/101/tune"):
            if mode != .transcode { readyAt = .now }
            data = Self.stream(mode, ready: mode != .transcode, address: address, token: token, following: following)
        case ("POST", "/api/playback/status"):
            if readyAt == nil { readyAt = .now }
            data = Self.stream(mode, ready: true, address: address, token: token, following: following, ending: opening)
        case ("DELETE", "/api/playback/sessions"):
            releasedTokens.append(token)
            active = nil
            data = Data()
        default:
            throw ServerConnectionError.invalidResponse
        }
        let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (data, reply)
    }

    static func stream(_ mode: TunedStream.Plan.Mode, ready: Bool, address: ServerAddress = SyntheticHousehold.address,
                       token: String = "fixture", following: Bool = false, ending: Bool = false,
                       origin: String? = "2026-01-01T00:00:00Z") -> Data {
        let resource = mode == .direct ? "source" : "index.m3u8"
        let date = ready ? origin : nil
        let now = following ? "12:01:01" : ending ? "12:00:50" : "12:00:16"
        let start = following ? "12:00:45" : "12:00:00"
        let end = following ? "12:01:30" : "12:00:45"
        return Data("""
        {"url":"\(address.origin.absoluteString)/media/101/\(resource)?token=\(token)",
         "ready":\(ready),"plan":{"mode":"\(mode.rawValue)"},"mediaFileId":\(following ? 43 : 42),
         "serverTime":"2026-05-01T\(now)Z","entryStartsAt":"2026-05-01T\(start)Z",
         "entryEndsAt":"2026-05-01T\(end)Z","sourceOffsetSeconds":2,"presentationDelaySeconds":8,
         "sourceHeight":\(mode == .transcode ? 1080 : 180),
         "details":{"sourceVideo":{"width":\(mode == .transcode ? 1920 : 320),"height":\(mode == .transcode ? 1080 : 180)}},
         "streamOffsetSeconds":4,"hlsOrigin":\(date.map { "\"\($0)\"" } ?? "null")}
        """.utf8)
    }
}
#endif
