import XCTest
@testable import AlreadyOnCore

// The same contract suite runs against both Apple platforms in Release mode.
final class ViewerTests: XCTestCase {
    func testServerOrigins() throws {
        XCTAssertEqual(try ServerAddress("192.168.50.5:19900").port, 19900)
        XCTAssertEqual(try ServerAddress("[fd01::ab]:19900").host, "fd01::ab")
        XCTAssertEqual(try ServerAddress("Media.local").origin.absoluteString, "https://media.local")
        for input in ["http://host", "user:pin@host", "host/path", "host:0", "host:65536", "host?key=1"] {
            XCTAssertThrowsError(try ServerAddress(input), input)
        }
    }

    private func stream(_ mode: String = "direct", _ address: String = "https://tv.local/media/101/source?token=scoped") throws -> TunedStream {
        let data = Data("""
        {"url":"\(address)","ready":true,"plan":{"mode":"\(mode)"},"mediaFileId":123,
         "serverTime":"2026-12-13T12:01:00.500Z","entryStartsAt":"2026-12-13T12:00:00Z",
         "entryEndsAt":"2026-12-13T12:02:00Z","sourceOffsetSeconds":20,"presentationDelaySeconds":8,
         "streamOffsetSeconds":60,"hlsOrigin":"2026-12-13T12:00:40Z"}
        """.utf8)
        return try JSONDecoder().decode(TunedStream.self, from: data)
    }

    func testTimelineUsesServerClockAndSourceCuts() throws {
        let direct = try stream().timeline()
        XCTAssertEqual(direct.offset, 72.5)
        XCTAssertNil(direct.date)
        XCTAssertEqual(direct.remaining, 67.5)
        let hls = try stream("transcode").timeline()
        XCTAssertEqual(hls.offset, 12.5)
        XCTAssertEqual(hls.date, try TunedStream.date("2026-12-13T12:00:52.500Z"))
    }

    func testCaptionBoundaryAndSeekingBackwards() throws {
        let cues = try JSONDecoder().decode(SubtitleCues.self, from: Data("""
        {"cues":[{"s":2,"e":4,"t":"First"},{"s":5,"e":7,"t":"Second"}]}
        """.utf8))
        XCTAssertEqual(cues.text(at: 5), "Second")
        XCTAssertEqual(cues.text(at: 4), "")
        XCTAssertEqual(cues.text(at: 2), "First")
        XCTAssertEqual(cues.text(at: .nan), "")
    }

    func testScopedMediaOnly() throws {
        let origin = try ServerAddress("tv.local").origin
        _ = try stream().mediaURL(origin: origin, channel: 101, token: "scoped")
        for endpoint in ["other.local/media/101/source", "tv.local:8443/media/101/source",
                         "tv.local/media/102/source", "user@tv.local/media/101/source", "tv.local/api/guide"] {
            let tuned = try stream("direct", "https://\(endpoint)?token=scoped")
            XCTAssertThrowsError(try tuned.mediaURL(origin: origin, channel: 101, token: "scoped"))
        }
        XCTAssertThrowsError(try stream().mediaURL(origin: origin, channel: 101, token: "wrong"))
    }

    func testOnlySecureInstanceCookieCanBeStored() throws {
        let url = try ServerAddress("tv.local").origin
        for (flags, accepted) in [("Secure; HttpOnly", true), ("Secure", false),
                                  ("HttpOnly", false), ("Secure; HttpOnly; Domain=tv.local", false)] {
            let headers = ["Set-Cookie": "alreadyon_0123456789abcdef0123456789abcdef=opaque; Path=/; \(flags)"]
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers))
            XCTAssertEqual(SessionCookie(response: response, origin: url) != nil, accepted)
        }
    }
}
