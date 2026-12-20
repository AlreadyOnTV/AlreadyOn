import Foundation
import XCTest
@testable import AlreadyOnCore

// Use fixed instants and explicit zones so both runners exercise the same transitions.
final class GuideClockTests: XCTestCase {
    private func profile(_ format: String) throws -> Profile {
        try ServerClient.decode(Profile.self, data: Data("""
        {"id":1,"name":"Family","hasPin":false,"audienceTier":"adult","guideTimeFormat":"\(format)"}
        """.utf8))
    }

    func testMinuteWakeIsAlignedEvenWithoutPrograms() {
        let midnight = Date(timeIntervalSince1970: 1_767_225_600)
        XCTAssertEqual(GuideClock.nextUpdate(after: midnight.addingTimeInterval(-0.25), channels: []), midnight)
        XCTAssertEqual(GuideClock.nextUpdate(after: midnight, channels: []), midnight.addingTimeInterval(60))
    }

    func testEarliestLiveEndOrSparseStartWinsAcrossChannels() throws {
        let lineup = try ServerClient.decode([GuideChannel].self, data: Data("""
        [
          {"channelId":1,"number":101,"name":"Local","programs":[
            {"mediaFileId":1,"kind":"program","title":"Headlines",
             "startsAt":"2025-12-31T23:30:00Z","endsAt":"2026-01-01T00:00:45Z"}]},
          {"channelId":2,"number":102,"name":"Events","previousPrograms":[
            {"mediaFileId":2,"kind":"program","title":"History",
             "startsAt":"2025-12-31T23:55:00Z","endsAt":"2026-01-01T00:00:05Z"}],
           "programs":[
            {"mediaFileId":3,"kind":"program","title":"Opening",
             "startsAt":"2026-01-01T00:00:10.250Z","endsAt":"2026-01-01T00:00:15Z"}]}
        ]
        """.utf8))
        let midnight = Date(timeIntervalSince1970: 1_767_225_600)
        func wake(_ seconds: Double) -> Double {
            GuideClock.nextUpdate(after: midnight.addingTimeInterval(seconds), channels: lineup)
                .timeIntervalSince(midnight)
        }
        XCTAssertEqual(wake(0), 10.25)
        XCTAssertEqual(wake(10.25), 15)
        XCTAssertEqual(wake(21), 45)
        XCTAssertEqual(wake(45), 60)
    }

    func testMidnightAndNoonInEachClockFormat() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let midnight = Date(timeIntervalSince1970: 1_767_225_600)
        let times = [midnight.addingTimeInterval(-1), midnight, midnight.addingTimeInterval(3_900),
                     midnight.addingTimeInterval(43_200)]
        for (format, expected) in [
            ("12h", ["11:59 PM", "12:00 AM", "1:05 AM", "12:00 PM"]),
            ("12h-padded", ["11:59 PM", "12:00 AM", "01:05 AM", "12:00 PM"]),
            ("24h", ["23:59", "00:00", "01:05", "12:00"])
        ] {
            let viewer = try profile(format)
            XCTAssertEqual(times.map { viewer.guideClockLabel($0, timeZone: utc) }, expected, format)
        }
    }

    func testSpringForwardSkipsTheMissingHour() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let viewer = try profile("24h")
        let jump = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-08T07:00:00Z"))
        XCTAssertEqual(viewer.guideClockLabel(jump.addingTimeInterval(-1), timeZone: zone), "01:59")
        XCTAssertEqual(viewer.guideClockLabel(jump, timeZone: zone), "03:00")
    }

    func testFallBackKeepsBothShowingsInTheRepeatedHour() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let viewer = try profile("12h")
        let channel = try ServerClient.decode(GuideChannel.self, data: Data("""
        {"channelId":1,"number":101,"name":"Family","programs":[
          {"mediaFileId":1,"kind":"program","title":"First",
           "startsAt":"2026-11-01T01:00:00-04:00","endsAt":"2026-11-01T01:00:00-05:00"},
          {"mediaFileId":2,"kind":"program","title":"Second",
           "startsAt":"2026-11-01T06:00:00Z","endsAt":"2026-11-01T07:00:00Z"}]}
        """.utf8))
        let first = try XCTUnwrap(channel.airings.first)
        let second = try XCTUnwrap(channel.airings.last)
        XCTAssertEqual(second.startsAt.timeIntervalSince(first.startsAt), 3_600)
        XCTAssertEqual(viewer.guideClockLabel(first.startsAt, timeZone: zone), "1:00 AM")
        XCTAssertEqual(viewer.guideClockLabel(second.startsAt, timeZone: zone), "1:00 AM")
        XCTAssertEqual(channel.currentAiring(at: first.startsAt)?.title, "First")
        XCTAssertEqual(channel.upcomingAirings(after: first.startsAt).first?.title, "Second")
        XCTAssertEqual(channel.currentAiring(at: first.endsAt)?.title, "Second")
        XCTAssertTrue(channel.upcomingAirings(after: first.endsAt).isEmpty)
    }

    func testFractionalRolloverAtNewYearAndOffAirGap() throws {
        let channel = try ServerClient.decode(GuideChannel.self, data: Data("""
        {"channelId":1,"number":101,"name":"Family","programs":[
          {"mediaFileId":1,"kind":"program","title":"Countdown",
           "startsAt":"2025-12-31T23:59:00Z","endsAt":"2026-01-01T00:00:00.250Z"},
          {"mediaFileId":2,"kind":"program","title":"Fireworks",
           "startsAt":"2025-12-31T19:00:00.250-05:00","endsAt":"2026-01-01T00:01:00Z"},
          {"mediaFileId":3,"kind":"program","title":"Concert",
           "startsAt":"2026-01-01T00:02:00Z","endsAt":"2026-01-01T01:00:00Z"}]}
        """.utf8))
        let midnight = Date(timeIntervalSince1970: 1_767_225_600)
        let handoff = midnight.addingTimeInterval(0.25)
        XCTAssertEqual(channel.currentAiring(at: midnight)?.title, "Countdown")
        XCTAssertEqual(channel.upcomingAirings(after: midnight).first?.title, "Fireworks")
        XCTAssertEqual(channel.currentAiring(at: handoff)?.title, "Fireworks")
        XCTAssertEqual(channel.upcomingAirings(after: handoff).first?.title, "Concert")
        let gap = midnight.addingTimeInterval(60)
        XCTAssertNil(channel.currentAiring(at: gap))
        XCTAssertEqual(channel.upcomingAirings(after: gap).first?.title, "Concert")
        XCTAssertEqual(channel.currentAiring(at: midnight.addingTimeInterval(120))?.title, "Concert")
        XCTAssertNil(channel.currentAiring(at: midnight.addingTimeInterval(3_600)))
    }
}
