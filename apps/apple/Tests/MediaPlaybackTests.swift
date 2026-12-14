#if targetEnvironment(simulator)
import AVFoundation
import Foundation
import XCTest
@testable import AlreadyOnCore

// Only media bytes cross the runner's loopback interface. The real controller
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
    private func play(_ mode: TunedStream.Plan.Mode) async throws {
        let (address, trust) = try endpoint()
        let api = MediaAPI(mode: mode, address: address)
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
        let controller = PlaybackController()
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
        XCTAssertFalse(asset.url.absoluteString.contains("fixture"))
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
        XCTAssertEqual(controller.state, .playing)
        controller.stop()
        let cleanup = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < cleanup {
            if await api.released { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let released = await api.released
        XCTAssertTrue(released)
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
    let mode: TunedStream.Plan.Mode
    private(set) var released = false
    private(set) var readyAt: ContinuousClock.Instant?

    let address: ServerAddress

    init(mode: TunedStream.Plan.Mode, address: ServerAddress) {
        self.mode = mode
        self.address = address
    }

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let data: Data
        switch (request.httpMethod, url.path) {
        case ("POST", "/api/playback/sessions"):
            data = Data(#"{"token":"fixture"}"#.utf8)
        case ("POST", "/api/channels/101/tune"):
            if mode != .transcode { readyAt = .now }
            data = Self.stream(mode, ready: mode != .transcode, address: address)
        case ("POST", "/api/playback/status"):
            if readyAt == nil { readyAt = .now }
            data = Self.stream(mode, ready: true, address: address)
        case ("DELETE", "/api/playback/sessions"):
            released = true
            data = Data()
        default:
            throw ServerConnectionError.invalidResponse
        }
        let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (data, reply)
    }

    static func stream(_ mode: TunedStream.Plan.Mode, ready: Bool, address: ServerAddress = SyntheticHousehold.address,
                       origin: String? = "2026-01-01T00:00:00Z") -> Data {
        let resource = mode == .direct ? "source" : "index.m3u8"
        let date = ready ? origin : nil
        return Data("""
        {"url":"\(address.origin.absoluteString)/media/101/\(resource)?token=fixture",
         "ready":\(ready),"plan":{"mode":"\(mode.rawValue)"},"mediaFileId":42,
         "serverTime":"2026-05-01T12:00:16Z","entryStartsAt":"2026-05-01T12:00:00Z",
         "entryEndsAt":"2026-05-01T12:00:45Z","sourceOffsetSeconds":2,"presentationDelaySeconds":8,
         "streamOffsetSeconds":4,"hlsOrigin":\(date.map { "\"\($0)\"" } ?? "null")}
        """.utf8)
    }
}
#endif
