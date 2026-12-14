// Check the relay limits upstream reads without truncating the range advertised to AVPlayer.
import XCTest
@testable import AlreadyOnCore

final class MediaRangeTests: XCTestCase {
    func testWholeFileAndOpenSeekBoundOnlyTheFirstRead() throws {
        let whole = try MediaRange(header: nil)
        XCTAssertEqual(whole.firstRequest, "bytes=0-1048575")
        let small = try whole.resolve(contentRange: "bytes 0-9/10", count: 10)
        XCTAssertEqual(small.start, 0)
        XCTAssertEqual(small.end, 9)
        XCTAssertEqual(small.total, 10)
        XCTAssertEqual(small.firstEnd, 9)

        let seek = try MediaRange(header: "bytes=42-")
        XCTAssertEqual(seek.firstRequest, "bytes=42-1048617")
        let large = try seek.resolve(contentRange: "bytes 42-1048617/9000000", count: 1_048_576)
        XCTAssertEqual(large.start, 42)
        XCTAssertEqual(large.firstEnd, 1_048_617)
        XCTAssertEqual(large.end, 8_999_999)
        XCTAssertEqual(large.total, 9_000_000)
    }

    func testProbeBoundedSeekAndSuffix() throws {
        let probe = try MediaRange(header: "Bytes=0-1")
        XCTAssertEqual(probe.firstRequest, "bytes=0-1")
        XCTAssertEqual(try probe.resolve(contentRange: "bytes 0-1/50", count: 2).end, 1)
        let seek = try MediaRange(header: "bytes=17-9000000")
        XCTAssertEqual(seek.firstRequest, "bytes=17-1048592")
        XCTAssertEqual(try seek.resolve(contentRange: "bytes 17-1048592/10000000", count: 1_048_576).end, 9_000_000)
        let tail = try MediaRange(header: "bytes=-8")
        XCTAssertEqual(tail.firstRequest, "bytes=-8")
        XCTAssertEqual(try tail.resolve(contentRange: "bytes 42-49/50", count: 8).start, 42)
        XCTAssertEqual(try tail.resolve(contentRange: "bytes 0-3/4", count: 4).start, 0)
    }

    func testLargeSeekClampsAtEOFWithoutOverflow() throws {
        let seek = try MediaRange(header: "bytes=9223372036854775805-9223372036854775807")
        XCTAssertEqual(seek.firstRequest, "bytes=9223372036854775805-9223372036854775807")
        let range = try seek.resolve(contentRange: "bytes 9223372036854775805-9223372036854775806/9223372036854775807", count: 2)
        XCTAssertEqual(range.end, Int64.max - 1)
        XCTAssertEqual(range.firstEnd, range.end)
    }

    func testInvalidRequests() {
        for header in ["", "items=1-2", "bytes=", "bytes=-", "bytes=-0", "bytes=-1048577",
                       "bytes=3-2", "bytes=0-1,2-3", "bytes=+1-2", "bytes=0-1\r\n", "bytes=1--2",
                       "bytes=9223372036854775807-", "bytes=0-9223372036854775808",
                       "bytes=" + String(repeating: "0", count: 256) + "-1"] {
            XCTAssertThrowsError(try MediaRange(header: header), header)
        }
    }

    func testRejectsMalformedMismatchedOrTruncatedResponses() throws {
        let request = try MediaRange(header: "bytes=3-5")
        for response in ["", "bytes */8", "bytes 3-5/*", "bytes 3-5/0", "bytes 3-5/3", "bytes 3-5/5",
                         "bytes 2-4/8", "bytes 3-4/8", "bytes 3-6/8", "bytes +3-5/8", "items 3-5/8",
                         "bytes 3-5/8/9", "bytes 3-5/9223372036854775808", "bytes 3-5/8\r\n"] {
            XCTAssertThrowsError(try request.resolve(contentRange: response, count: 3), response)
        }
        for count in [0, 2, 4, Int.max] {
            XCTAssertThrowsError(try request.resolve(contentRange: "bytes 3-5/8", count: count))
        }
        XCTAssertThrowsError(try request.resolve(contentRange: "bytes 3-4/8", count: 2))
    }
}
