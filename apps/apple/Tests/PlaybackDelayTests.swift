import XCTest
@testable import AlreadyOnCore

// Run the wire response through the same parser as the management client.
final class PlaybackDelayTests: XCTestCase {
    func testRetryHintsAndBudget() throws {
        func delay(_ hint: String, failures: Int = 0) throws -> Duration? {
            let url = try XCTUnwrap(URL(string: "https://fixture.alreadyon.test/api/playback/sessions"))
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil,
                                                      headerFields: ["Retry-After": hint]))
            let error = ServerClient.failure(reply, path: url.path, data: Data())
            return PlaybackRecovery.delay(for: error, failures: failures)
        }
        XCTAssertEqual(try delay("0"), .seconds(1))
        XCTAssertEqual(try delay("2", failures: 4), .seconds(2))
        XCTAssertNil(try delay("2", failures: 5))
        XCTAssertNil(try delay("3600"))
        for bad in ["inf", "NaN", "-1", "1e200"] {
            XCTAssertEqual(try delay(bad), .seconds(5))
        }
    }

    func testStalledItemRecoversOnlyAfterSustainedLackOfProgress() throws {
        let start = ContinuousClock.now
        var progress = PlaybackProgress(now: start)
        try progress.observe(5, now: start)
        try progress.observe(5, now: start + .seconds(10))
        XCTAssertFalse(progress.advancing)
        try progress.observe(5.25, now: start + .seconds(11))
        XCTAssertTrue(progress.advancing)
        try progress.observe(.nan, now: start + .seconds(22))
        try progress.observe(5.2, now: start + .seconds(25))
        XCTAssertThrowsError(try progress.observe(5.2, now: start + .seconds(26))) { error in
            XCTAssertEqual(PlaybackRecovery.delay(for: error, failures: 0), .seconds(5))
        }
    }

    func testCapacityRefusalRetriesOnlyWithinItsWindow() throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.alreadyon.test/api/channels/101/tune"))
        let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil,
                                                  headerFields: ["Retry-After": "1"]))
        let error = ServerClient.failure(reply, path: url.path, data: Data(#"{"code":"stream_capacity"}"#.utf8))
        XCTAssertEqual(error.localizedDescription, "Server is at capacity")
        // The ordinary five-failure budget does not shorten the capacity window.
        XCTAssertEqual(PlaybackRecovery.delay(for: error, failures: 8, capacityElapsed: .seconds(9)), .seconds(1))
        XCTAssertNil(PlaybackRecovery.delay(for: error, failures: 0, capacityElapsed: .seconds(10)))
    }

    func testMakingRoomWaitsLongerThanAFullServer() throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.alreadyon.test/api/channels/101/tune"))
        let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil,
                                                  headerFields: ["Retry-After": "2"]))
        let error = ServerClient.failure(reply, path: url.path,
                                         data: Data(#"{"code":"stream_capacity","makingRoom":true}"#.utf8))
        XCTAssertTrue(PlaybackRecovery.isMakingRoom(error))
        XCTAssertEqual(PlaybackRecovery.delay(for: error, failures: 0, capacityElapsed: .seconds(30),
                                              capacityWindow: PlaybackRecovery.makingRoomRetryWindow), .seconds(2))
        XCTAssertNil(PlaybackRecovery.delay(for: error, failures: 0, capacityElapsed: .seconds(40),
                                            capacityWindow: PlaybackRecovery.makingRoomRetryWindow))
        let full = ServerClient.failure(reply, path: url.path, data: Data(#"{"code":"stream_capacity"}"#.utf8))
        XCTAssertFalse(PlaybackRecovery.isMakingRoom(full))
    }

    func testSharedStreamsFollowTheServerCeiling() {
        XCTAssertEqual(PlaybackRecovery.sharedTarget(ceiling: 720, output: 1080, restore: 0), 720)
        XCTAssertNil(PlaybackRecovery.sharedTarget(ceiling: 720, output: 720, restore: 0))
        XCTAssertNil(PlaybackRecovery.sharedTarget(ceiling: 0, output: 720, restore: 0))
        XCTAssertEqual(PlaybackRecovery.sharedTarget(ceiling: 0, output: 720, restore: 2160), 2160)
        XCTAssertEqual(PlaybackRecovery.sharedTarget(ceiling: 1080, output: 720, restore: 2160), 1080)
        XCTAssertNil(PlaybackRecovery.sharedTarget(ceiling: 720, output: 720, restore: 2160))
        // Each raised ceiling is tried once; a new ceiling or its removal is tried again.
        XCTAssertNil(PlaybackRecovery.sharedTarget(ceiling: 720, output: 360, restore: 2160, raisedFor: 720))
        XCTAssertEqual(PlaybackRecovery.sharedTarget(ceiling: 1080, output: 360, restore: 2160, raisedFor: 720), 1080)
        XCTAssertEqual(PlaybackRecovery.sharedTarget(ceiling: 0, output: 360, restore: 2160, raisedFor: 720), 2160)
    }

    func testTemporaryFailuresAndRejectedMedia() {
        XCTAssertEqual(PlaybackRecovery.delay(for: URLError(.timedOut), failures: 0), .seconds(5))
        XCTAssertEqual(PlaybackRecovery.delay(for: PlaybackProblem.player, failures: 0), .seconds(5))
        XCTAssertNil(PlaybackRecovery.delay(for: PlaybackProblem.invalidMedia, failures: 0))
        XCTAssertNil(PlaybackRecovery.delay(for: ServerConnectionError.invalidCertificate, failures: 0))
    }
}
