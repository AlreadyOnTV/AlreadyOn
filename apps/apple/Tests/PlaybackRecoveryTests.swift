#if targetEnvironment(simulator)
import AVFoundation
import XCTest
@testable import AlreadyOnCore

// Exercise real grants, tune requests and cleanup without creating media.
// The fixture enforces a single active token even across manual retries.
final class PlaybackRecoveryTests: XCTestCase {
    @MainActor
    func testSustainedCapacityShowsServerAtCapacityAndStopsRetrying() async throws {
        let api = RecoveryAPI(Array(repeating: .busy, count: 4) + [.accountLimit])
        let start = ContinuousClock.now
        let controller = try tune(api, capacityWindow: .milliseconds(2500))
        defer { controller.stop() }
        let message = try await failure(controller)
        XCTAssertEqual(message, "Server is at capacity")
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(2))
        let automatic = await api.heights
        XCTAssertEqual(automatic, Array(repeating: 0, count: 4))
        XCTAssertNil(controller.player.currentItem)
        // A full server stays idle until the viewer retries.
        try await Task.sleep(for: .milliseconds(1500))
        let idle = await api.heights
        XCTAssertEqual(idle.count, 4)
        XCTAssertEqual(controller.state, .failed(message))

        controller.retry()
        let next = try await failure(controller)
        XCTAssertTrue(next.lowercased().contains("account"))
        let releases = await api.released
        XCTAssertEqual(releases, Array(1...5))
    }

    @MainActor
    func testQualityChangeCancelsPendingRetryAndAutoRestoresStartupCeiling() async throws {
        let api = RecoveryAPI([.busy, .unsustainable, .unmeasured])
        let controller = try tune(api)
        defer { controller.stop() }
        let limit = ContinuousClock.now + .seconds(10)
        while await api.heights.isEmpty && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(controller.state, .tuning)
        controller.selectQuality(360)
        let manual = try await failure(controller)
        XCTAssertEqual(controller.maxHeight, 360)
        controller.selectQuality(2160)
        controller.selectQuality(360)
        XCTAssertEqual(controller.maxHeight, 360)
        XCTAssertEqual(controller.state, .failed(manual))
        controller.selectQuality(0)
        let automatic = try await failure(controller)
        XCTAssertNotEqual(manual, automatic)
        XCTAssertEqual(controller.maxHeight, 0)
        // Allow the original busy delay to elapse. It cannot create a fourth grant.
        try await Task.sleep(for: .milliseconds(1100))
        let heights = await api.heights
        let released = await api.released
        XCTAssertEqual(heights, [0, 360, 0])
        XCTAssertEqual(released, [1, 2, 3])
        XCTAssertEqual(controller.state, .failed(automatic))
    }

    @MainActor
    func testDeniedGrantIsNeverReleasedAndExpiredTokenDoesNotSignOut() async throws {
        let api = RecoveryAPI([.noGrant, .expired, .accountLimit])
        let controller = try tune(api)
        defer { controller.stop() }
        controller.onSessionExpired = { _ in XCTFail("Only the playback token expired") }
        _ = try await failure(controller)
        let heights = await api.heights
        let released = await api.released
        XCTAssertEqual(heights, [0, 0])
        XCTAssertEqual(released, [2, 3])
    }

    @MainActor
    private func tune(_ api: RecoveryAPI, capacityWindow: Duration = PlaybackRecovery.capacityRetryWindow) throws -> PlaybackController {
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true)) {
            try await api.respond($0)
        }
        let channel = try ServerClient.decode(GuideChannel.self, data: Data(
            #"{"channelId":101,"number":101,"name":"Test","programs":[]}"#.utf8
        ))
        let profile = try ServerClient.decode(Profile.self, data: Data(
            #"{"id":1,"name":"Test","audienceTier":"adult","hasPin":false}"#.utf8
        ))
        let controller = PlaybackController()
        controller.capacityRetryWindow = capacityWindow
        controller.tune(channel: channel, profile: profile, client: client)
        return controller
    }

    @MainActor
    private func failure(_ controller: PlaybackController) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if case let .failed(message) = controller.state {
                XCTAssertFalse(message.contains("fixture detail"))
                return message
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Playback never reached a terminal failure, last state was \(controller.state)")
        throw URLError(.timedOut)
    }
}

private actor RecoveryAPI {
    enum Outcome {
        case noGrant, busy, accountLimit, expired, unsustainable, unmeasured
    }

    private let outcomes: [Outcome]
    private var attempt = 0
    private var active: String?
    private(set) var heights: [Int] = []
    private(set) var released: [Int] = []

    init(_ outcomes: [Outcome]) { self.outcomes = outcomes }

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let data = try XCTUnwrap(request.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        func reply(_ status: Int, _ json: String, wait: Bool = false) throws -> (Data, HTTPURLResponse) {
            let headers = wait ? ["Retry-After": "1"] : [:]
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            return (Data(json.utf8), response)
        }

        if request.httpMethod == "POST", url.path == "/api/playback/sessions" {
            XCTAssertNil(active, "Grant requested before cleanup")
            XCTAssertEqual(fields["channelId"] as? Int, 101)
            guard attempt < outcomes.count else {
                XCTFail("Unexpected extra playback grant")
                throw ServerConnectionError.invalidResponse
            }
            attempt += 1
            if outcomes[attempt - 1] == .noGrant {
                return try reply(503, #"{"error":"playback session capacity reached"}"#, wait: true)
            }
            active = "lease-\(attempt)"
            return try reply(201, #"{"token":"lease-\#(attempt)"}"#)
        }

        let token = try XCTUnwrap(active)
        XCTAssertEqual(fields["token"] as? String, token)
        let outcome = outcomes[attempt - 1]
        if request.httpMethod == "DELETE" {
            XCTAssertEqual(url.path, "/api/playback/sessions")
            XCTAssertEqual(fields["channelId"] as? Int, 101)
            released.append(attempt)
            active = nil
            // The server revokes account-limit and expired tokens before cleanup.
            if outcome == .accountLimit || outcome == .expired {
                return try reply(401, #"{"code":"playback_session_invalid"}"#)
            }
            return try reply(204, "")
        }

        XCTAssertEqual(url.path, "/api/channels/101/tune")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(fields["forceEncode"] as? Bool, false)
        let height = try XCTUnwrap(fields["maxHeight"] as? Int)
        heights.append(height)
        let report = try XCTUnwrap(fields["capabilities"] as? [String: Any])
        if height == 0 {
            #if os(tvOS)
            XCTAssertEqual(report["autoMaxHeight"] as? Int, 720)
            #else
            XCTAssertEqual(report["autoMaxHeight"] as? Int, 480)
            #endif
        } else {
            XCTAssertNil(report["autoMaxHeight"])
        }

        switch outcome {
        case .busy: return try reply(503, #"{"code":"stream_capacity"}"#, wait: true)
        case .accountLimit: return try reply(429, #"{"code":"stream_limit"}"#)
        case .expired: return try reply(401, #"{"code":"playback_session_invalid"}"#, wait: true)
        case .unsustainable:
            return try reply(422, #"{"code":"server_capacity_unsustainable","error":"fixture detail"}"#)
        case .unmeasured:
            return try reply(422, #"{"code":"server_capacity_measurement_unavailable","error":"fixture detail"}"#)
        case .noGrant: throw ServerConnectionError.invalidResponse
        }
    }
}
#endif
