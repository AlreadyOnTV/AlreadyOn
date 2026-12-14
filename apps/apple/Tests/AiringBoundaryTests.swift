#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

// A server may finish assembling a tune response after a short commercial
// has ended. No expired entry should reach AVPlayer or consume a retry delay.
final class AiringBoundaryTests: XCTestCase {
    @MainActor
    func testExpiredAndPreparingEntriesReleaseBeforeNextTune() async throws {
        let api = BoundaryAPI()
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true)) {
            try await api.respond($0)
        }
        let channel = try ServerClient.decode(GuideChannel.self, data: Data(
            #"{"channelId":101,"number":101,"name":"Local","programs":[]}"#.utf8
        ))
        let profile = try ServerClient.decode(Profile.self, data: Data(
            #"{"id":1,"name":"Family","audienceTier":"adult","hasPin":false}"#.utf8
        ))
        let controller = PlaybackController()
        defer { controller.stop() }
        controller.tune(channel: channel, profile: profile, client: client)
        let limit = ContinuousClock.now + .seconds(10)
        while controller.state == .tuning && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(25))
        }
        // End with a definitive 404 to terminate the loop without playing
        // media. The first DELETE simulates a lost response after release.
        guard case .failed = controller.state else {
            return XCTFail("Unexpected boundary state: \(controller.state)")
        }
        let events = await api.events
        XCTAssertEqual(events, ["grant-1", "tune-1", "delete-1", "delete-1",
                                "grant-2", "tune-2", "delete-2",
                                "grant-3", "tune-3", "delete-3"])
        XCTAssertNil(controller.player.currentItem)
    }
}

private actor BoundaryAPI {
    private(set) var events: [String] = []
    private var grants = 0
    private var lostReply = false

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let payload = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        var code = 200
        var json = "{}"
        switch (request.httpMethod, url.path) {
        case ("POST", "/api/playback/sessions"):
            grants += 1
            events.append("grant-\(grants)")
            XCTAssertEqual(body["channelId"] as? Int, 101)
            json = #"{"token":"lease-\#(grants)"}"#
        case ("POST", "/api/channels/101/tune"):
            events.append("tune-\(grants)")
            XCTAssertEqual(body["token"] as? String, "lease-\(grants)")
            XCTAssertEqual(body["forceEncode"] as? Bool, false)
            if grants > 2 {
                code = 404
            } else {
                // At 00:00:18 server time the presented instant is 00:00:10.
                // First entry is done. Second expires before the first poll.
                let end = grants == 1 ? "10" : "10.150"
                json = """
                {"ready":\(grants == 1),"plan":{"mode":"remux"},"mediaFileId":\(grants),
                 "url":"https://fixture.alreadyon.test/media/101/index.m3u8?token=lease-\(grants)",
                 "serverTime":"2026-01-01T00:00:18Z","presentationDelaySeconds":8,
                 "entryStartsAt":"2026-01-01T00:00:0\(grants)Z","entryEndsAt":"2026-01-01T00:00:\(end)Z",
                 "sourceOffsetSeconds":0,"streamOffsetSeconds":0}
                """
            }
        case ("DELETE", "/api/playback/sessions"):
            events.append("delete-\(grants)")
            XCTAssertEqual(body["token"] as? String, "lease-\(grants)")
            XCTAssertEqual(body["channelId"] as? Int, 101)
            if !lostReply {
                lostReply = true
                throw URLError(.networkConnectionLost)
            }
            code = 204
        default:
            XCTFail("Unexpected request for an expired airing")
            throw ServerConnectionError.invalidResponse
        }
        let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
        return (Data(json.utf8), reply)
    }
}
#endif
