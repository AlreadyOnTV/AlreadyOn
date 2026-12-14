#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

// Use separate synthetic credentials to catch a management cookie being
// substituted for a media lease, including on negative sidecar track IDs.
final class MediaScopeTests: XCTestCase {
    private let lease = "viewer_-lease"

    func testMediaTransportRejectsInvalidPathsAndMissingOrAmbiguousTokens() async throws {
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true)) { _ in
            XCTFail("Invalid request reached the transport")
            throw ServerConnectionError.invalidResponse
        }
        for path in ["101/source", "101/source?token=", "101/source?token=x&token=y",
                     "101/subtitles/-3?token=x#fragment", "101/not-media?token=x",
                     "101/%2e%2e/source?token=x", "101/segment-000000001.ts?token=x&extra=1"] {
            let url = try XCTUnwrap(URL(string: "\(client.origin.absoluteString)/media/\(path)"))
            do {
                _ = try await client.mediaData(url)
                XCTFail("Invalid media scope accepted")
            } catch ServerConnectionError.invalidAddress {}
        }
    }

    private func stream(_ mode: String, _ url: String) throws -> TunedStream {
        try ServerClient.decode(TunedStream.self, data: Data("""
        {"url":"\(url)","plan":{"mode":"\(mode)"},"ready":true,"mediaFileId":1,
         "serverTime":"2026-01-01T00:00:10Z","entryStartsAt":"2026-01-01T00:00:00Z",
         "entryEndsAt":"2026-01-01T00:15:00Z","sourceOffsetSeconds":0,
         "streamOffsetSeconds":0,"presentationDelaySeconds":8}
        """.utf8))
    }

    func testOnlyTheNegotiatedResourceMatchesTheChannelLease() throws {
        for host in ["media.test", "[fd00::1]:19900"] {
            let origin = try ServerAddress(host).origin
            let source = "\(origin.absoluteString)/media/101/source?token=\(lease)"
            let playlist = "\(origin.absoluteString)/media/101/index.m3u8?token=\(lease)"
            for mode in ["direct", "remux", "transcode"] {
                let expected = mode == "direct" ? source : playlist
                let other = mode == "direct" ? playlist : source
                let tuned = try stream(mode, expected)
                let url = try tuned.mediaURL(origin: origin, channel: 101, token: lease)
                XCTAssertEqual(url.absoluteString, expected)
                XCTAssertThrowsError(try tuned.mediaURL(origin: origin, channel: 102, token: lease))
                XCTAssertThrowsError(try tuned.mediaURL(origin: origin, channel: 101, token: "other"))
                let mismatched = try stream(mode, other)
                XCTAssertThrowsError(try mismatched.mediaURL(origin: origin, channel: 101, token: lease))
            }
        }
    }

    func testRejectsAmbiguousOrOffOriginMediaBeforePlayback() throws {
        let origin = try ServerAddress("media.test:19900").origin
        let base = origin.absoluteString
        for (mode, resource) in [("direct", "source"), ("remux", "index.m3u8")] {
            let path = "/media/101/\(resource)"
            let query = "?token=\(lease)"
            let invalid = [
                "http://media.test:19900" + path + query,
                "https://media.test" + path + query,
                "https://media.test:19901" + path + query,
                "https://user:pass@media.test:19900" + path + query,
                "https://other.test:19900" + path + query,
                base + "/media/%31%30%31/\(resource)" + query,
                base + "/media/101%2F\(resource)" + query,
                base + path + query + "#fragment",
                base + path + query + "&token=\(lease)",
                base + path + query + "&extra=1",
                base + path + "?%74oken=\(lease)",
                base + path + "?token=%76iewer_-lease",
                base + path + "?token=viewer%26other",
                base + path
            ]
            for value in invalid {
                let tuned = try stream(mode, value)
                XCTAssertThrowsError(try tuned.mediaURL(origin: origin, channel: 101, token: lease), value)
            }
            let empty = try stream(mode, base + path + "?token=")
            XCTAssertThrowsError(try empty.mediaURL(origin: origin, channel: 101, token: ""))
        }
    }

    func testByteRangeRequestForwardsOnlyMediaHeaders() async throws {
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true), syntheticSend: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "fixture")
            XCTAssertFalse(request.httpShouldHandleCookies)
            for name in ["Cookie", "Authorization", "Origin", "X-Account"] {
                XCTAssertNil(request.value(forHTTPHeaderField: name))
            }
            let url = try XCTUnwrap(request.url)
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: nil))
            return (Data([1, 2]), reply)
        })
        let url = try XCTUnwrap(URL(string: "\(client.origin.absoluteString)/media/101/source?token=\(lease)"))
        let (bytes, response) = try await client.mediaData(url, headers: [
            "Range": "bytes=0-1", "If-Range": "fixture", "COOKIE": "private",
            "Authorization": "Bearer fixture", "Origin": client.origin.absoluteString, "X-Account": "fixture"
        ])
        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(bytes, Data([1, 2]))
    }

    func testSidecarUsesOnlyItsPlaybackLeaseEvenWhenSignedIn() async throws {
        let origin = SyntheticHousehold.origin
        let login = try XCTUnwrap(HTTPURLResponse(
            url: origin.appendingPathComponent("api/auth/tv-login"), statusCode: 200, httpVersion: nil,
            headerFields: ["Set-Cookie": SyntheticHousehold.savedCookie + "; Path=/; Secure; HttpOnly"]
        ))
        let cookie = try XCTUnwrap(SessionCookie(response: login, origin: origin))
        let store = SessionStore(synthetic: true)
        try await store.write(cookie, origin: origin, replacing: nil)
        let expected = "\(origin.absoluteString)/media/101/subtitles/-3?token=\(lease)"
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, expected)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"cues":[{"s":0,"e":1,"t":"Sidecar"}]}"#.utf8), response)
        })
        let cues = try await CaptionSource(client: client, channel: 101, token: lease).load(-3)
        XCTAssertEqual(cues.text(at: 0.5), "Sidecar")
        let retained = try await store.read(origin)
        XCTAssertEqual(retained, cookie)
    }
}
#endif
