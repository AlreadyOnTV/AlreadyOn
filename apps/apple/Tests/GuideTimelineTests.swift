import Foundation
import XCTest
@testable import AlreadyOnCore

// Assert real-time geometry independently of formatting and SwiftUI scrolling.
final class GuideTimelineTests: XCTestCase {
    func testSegmentsClipAtBoundsAndKeepUnequalWidthsAndGaps() throws {
        let start = try TunedStream.date("2026-05-01T20:00:00Z")
        let timeline = GuideTimeline(start: start, duration: 3600)
        let channel = try ServerClient.decode(GuideChannel.self, data: Data(
            """
            {"channelId":101,"number":101,"name":"Local","programs":[
                {"mediaFileId":1,"kind":"program","title":"First","startsAt":"2026-05-01T19:45:00Z","endsAt":"2026-05-01T20:15:00Z"},
                {"mediaFileId":2,"kind":"program","title":"Second","startsAt":"2026-05-01T20:35:00Z","endsAt":"2026-05-01T21:15:00Z"}
            ]}
            """.utf8
        ))
        let segments = timeline.segments(for: channel)
        XCTAssertEqual(segments.map(\.offset), [0, 2100])
        XCTAssertEqual(segments.map(\.duration), [900, 1500])
        XCTAssertEqual(timeline.offset(of: start.addingTimeInterval(480)), 480)
    }

    func testRepeatedHourKeepsTwoDistinctRulerTicks() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let live = try TunedStream.date("2026-11-01T06:08:15Z")
        XCTAssertEqual(GuideTimeline.alignedStart(at: live, in: zone),
                       try TunedStream.date("2026-11-01T06:00:00Z"))
        let start = try TunedStream.date("2026-11-01T05:15:00Z")
        let timeline = GuideTimeline(start: start, duration: 5400)
        XCTAssertEqual(timeline.ticks(in: zone).map { timeline.offset(of: $0) }, [900, 2700, 4500])
    }
}
