#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

// Exercise the Go track metadata and source-time cue wire formats without a
// live session. Both target simulators use the same synthetic media endpoint.
final class SubtitleTrackTests: XCTestCase {
    func testLabelsDistinguishEmbeddedVariantsAndNegativeSidecars() throws {
        let tracks = try JSONDecoder().decode([PlaybackSubtitle].self, from: Data("""
        [{"index":4,"codec":"ass","language":"eng","title":"Dialogue"},
         {"index":5,"codec":"ass","language":"eng","forced":true},
         {"index":6,"codec":"subrip","language":"eng","sdh":true},
         {"index":-12345,"language":"en","codec":"subrip","title":"External SRT (SDH)","sdh":true},
         {"index":7,"language":" "}]
        """.utf8))
        XCTAssertEqual(tracks.map(\.id), [4, 5, 6, -12345, 7])
        XCTAssertEqual(tracks.map(\.label), [
            "eng · Dialogue · ASS", "eng · Forced · ASS", "eng · SDH · SUBRIP",
            "en · External SRT (SDH)", "Track 7"
        ])
    }

    func testOverlappingDialogueSurvivesShortCuesAndSeeking() throws {
        let cues = try JSONDecoder().decode(SubtitleCues.self, from: Data("""
        {"cues":[{"s":5,"e":6,"t":"A"},{"s":2,"e":8,"t":"Long"},
                 {"s":5,"e":7,"t":"B"},{"s":4,"e":3,"t":"Invalid"},
                 {"s":5,"e":6,"t":""}]}
        """.utf8))
        XCTAssertEqual(cues.text(at: 1.99), "")
        XCTAssertEqual(cues.text(at: 5), "Long\nA\nB")
        XCTAssertEqual(cues.text(at: 6), "Long\nB")
        XCTAssertEqual(cues.text(at: 7), "Long")
        XCTAssertEqual(cues.text(at: 8), "")
        XCTAssertEqual(cues.text(at: 2), "Long")
        XCTAssertEqual(cues.text(at: .infinity), "")
    }

    func testPendingEmbeddedTrackPollsWithOriginalLeaseUntilReady() async throws {
        let api = SubtitleAPI()
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true)) {
            try await api.respond($0)
        }
        let source = CaptionSource(client: client, channel: 102, token: "lease-102")
        let start = ContinuousClock.now
        let cues = try await source.load(7)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(cues.text(at: 2.5), "Embedded")
        let requests = await api.count
        XCTAssertEqual(requests, 2)
    }

    func testCancelledTrackDiscardsLateCues() async throws {
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true)) { request in
            let url = try XCTUnwrap(request.url)
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            // Simulate a track switch while the final response is in flight.
            withUnsafeCurrentTask { $0?.cancel() }
            return (Data(#"{"cues":[{"s":0,"e":10,"t":"Stale"}]}"#.utf8), reply)
        }
        let source = CaptionSource(client: client, channel: 102, token: "lease-102")
        let result = Task { try await source.load(-9) }
        do {
            _ = try await result.value
            XCTFail("Cancelled track supplied cues")
        } catch is CancellationError { }
    }

    func testExtractionFailureAndExcessiveDelayDoNotPollAgain() async throws {
        for code in [401, 404, 500, 202] {
            let client = ServerClient(syntheticStore: SessionStore(synthetic: true)) { request in
                let url = try XCTUnwrap(request.url)
                let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                                           headerFields: ["Retry-After": "3600"]))
                return (Data(), reply)
            }
            let source = CaptionSource(client: client, channel: 102, token: "lease-102")
            do {
                _ = try await source.load(-99)
                XCTFail("Unexpected cues for HTTP \(code)")
            } catch PlaybackProblem.timeout {
                XCTAssertEqual(code, 202)
            } catch PlaybackProblem.invalidMedia {
                XCTAssertNotEqual(code, 202)
            }
        }
    }
}

private actor SubtitleAPI {
    private(set) var count = 0

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        count += 1
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.path, "/media/102/subtitles/7")
        XCTAssertEqual(url.query, "token=lease-102")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: count == 1 ? 202 : 200,
                                                  httpVersion: nil, headerFields: ["Retry-After": "1"]))
        let body = count == 1 ? #"{"error":"preparing"}"# : #"{"cues":[{"s":2,"e":3,"t":"Embedded"}]}"#
        return (Data(body.utf8), reply)
    }
}
#endif
