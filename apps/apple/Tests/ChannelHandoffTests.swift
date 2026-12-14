#if targetEnvironment(simulator)
import AVFoundation
import XCTest
@testable import AlreadyOnCore

// Hold replies at specific points in a single-stream account. A server may
// finish granting or tuning even after the remote has moved to another row.
final class ChannelHandoffTests: XCTestCase {
    @MainActor
    func testRapidSwitchWaitsForLateGrantAndReleaseAndSkipsObsoleteChannel() async throws {
        let api = HandoffAPI(holds: ["grant 101-1", "delete 101-1", "tune 103-2"])
        let viewer = try Viewer(api)
        defer { viewer.controller.stop() }
        try viewer.tune(101)
        try await api.waitFor("grant 101-1")
        try viewer.tune(102)
        await api.resume()
        try await api.waitFor("delete 101-1")
        try viewer.tune(103)
        await api.resume()
        try await api.waitFor("tune 103-2")
        viewer.controller.stop()
        await api.resume()
        try await api.waitFor("released 103-2")
        let events = await api.events
        XCTAssertEqual(events, [
            "grant 101-1", "delete 101-1", "released 101-1",
            "grant 103-2", "tune 103-2", "delete 103-2", "released 103-2"
        ])
        XCTAssertEqual(viewer.controller.state, .idle)
        XCTAssertNil(viewer.controller.player.currentItem)
    }

    @MainActor
    func testLateTuneAndStatusCannotReuseAChannelLeaseAfterSwitchingBack() async throws {
        let api = HandoffAPI(holds: ["tune 101-1", "status 102-2", "tune 101-3"])
        let viewer = try Viewer(api)
        defer { viewer.controller.stop() }
        try viewer.tune(101)
        try await api.waitFor("tune 101-1")
        try viewer.tune(102)
        await api.resume()
        try await api.waitFor("status 102-2")
        try viewer.tune(101)
        await api.resume()
        try await api.waitFor("tune 101-3")
        XCTAssertEqual(viewer.controller.state, .tuning)
        XCTAssertNil(viewer.controller.player.currentItem)
        viewer.controller.stop()
        await api.resume()
        try await api.waitFor("released 101-3")
        let events = await api.events
        XCTAssertEqual(events, [
            "grant 101-1", "tune 101-1", "delete 101-1", "released 101-1",
            "grant 102-2", "tune 102-2", "status 102-2", "delete 102-2", "released 102-2",
            "grant 101-3", "tune 101-3", "delete 101-3", "released 101-3"
        ])
        XCTAssertEqual(viewer.controller.state, .idle)
        XCTAssertNil(viewer.controller.player.currentItem)
    }

    @MainActor
    private struct Viewer {
        let controller = PlaybackController()
        let client: ServerClient
        let profile: Profile

        init(_ api: HandoffAPI) throws {
            client = ServerClient(syntheticStore: SessionStore(synthetic: true)) {
                try await api.respond($0)
            }
            profile = try ServerClient.decode(Profile.self, data: Data(
                #"{"id":1,"name":"Test","audienceTier":"adult","hasPin":false}"#.utf8
            ))
        }

        func tune(_ id: Int) throws {
            let channel = try ServerClient.decode(GuideChannel.self, data: Data("""
            {"channelId":\(id),"number":\(id),"name":"Test","programs":[]}
            """.utf8))
            controller.tune(channel: channel, profile: profile, client: client)
        }
    }
}

private actor HandoffAPI {
    private let holds: Set<String>
    private var held: String?
    private var issued = 0
    private var active: String?
    private(set) var events: [String] = []

    init(holds: Set<String>) { self.holds = holds }

    func waitFor(_ event: String) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while events.last != event {
            guard ContinuousClock.now < deadline else {
                XCTFail("Waiting for \(event), observed \(events)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func resume() { held = nil }

    private func record(_ event: String) async throws {
        events.append(event)
        guard holds.contains(event) else { return }
        XCTAssertNil(held)
        held = event
        // This bounded, independent wait deliberately outlives cancellation
        // of the client request so the old reply really arrives late.
        try await Task {
            let deadline = ContinuousClock.now + .seconds(15)
            while held == event {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }.value
    }

    func respond(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let body = try XCTUnwrap(request.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let data: Data
        if request.httpMethod == "POST", url.path == "/api/playback/sessions" {
            XCTAssertNil(active, "Replacement requested before cleanup finished")
            let channel = try XCTUnwrap(fields["channelId"] as? Int)
            issued += 1
            let lease = "\(channel)-\(issued)"
            active = lease
            try await record("grant \(lease)")
            data = Data(#"{"token":"\#(lease)"}"#.utf8)
        } else {
            let lease = try XCTUnwrap(fields["token"] as? String)
            XCTAssertEqual(lease, active)
            let channel = try XCTUnwrap(lease.split(separator: "-").first.flatMap { Int($0) })
            if request.httpMethod == "DELETE" {
                XCTAssertEqual(url.path, "/api/playback/sessions")
                XCTAssertEqual(fields["channelId"] as? Int, channel)
                try await record("delete \(lease)")
                active = nil
                events.append("released \(lease)")
                data = Data()
            } else {
                XCTAssertEqual(request.httpMethod, "POST")
                let status = url.path == "/api/playback/status"
                if status {
                    XCTAssertEqual(fields["channelId"] as? Int, channel)
                    try await record("status \(lease)")
                } else {
                    XCTAssertEqual(url.path, "/api/channels/\(channel)/tune")
                    try await record("tune \(lease)")
                }
                // A delayed ready response must be discarded. Never supply
                // a reachable media URL if cancellation regresses.
                data = Data("""
                {"url":"","ready":\(status),"plan":{"mode":"transcode"},"mediaFileId":42,
                 "serverTime":"2026-05-01T12:00:16Z","entryStartsAt":"2026-05-01T12:00:00Z",
                 "entryEndsAt":"2026-05-01T12:00:45Z","sourceOffsetSeconds":0,
                 "streamOffsetSeconds":0,"presentationDelaySeconds":8,"hlsOrigin":"2026-05-01T12:00:00Z"}
                """.utf8)
            }
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (data, response)
    }
}
#endif
