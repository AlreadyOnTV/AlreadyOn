import Foundation
import XCTest
@testable import AlreadyOnCore

final class ChannelNavigationTests: XCTestCase {
    private let midnight = Date(timeIntervalSince1970: 1_767_225_600)

    // The displayed order deliberately differs from channel IDs and numbers.
    private func lineup() throws -> [GuideChannel] {
        try ServerClient.decode([GuideChannel].self, data: Data("""
        [
          {"channelId":9,"number":105,"name":"News","programs":[
            {"mediaFileId":1,"kind":"program","title":"Headlines",
             "startsAt":"2026-01-01T00:00:00Z","endsAt":"2026-01-01T00:02:00Z"}]},
          {"channelId":8,"number":104,"name":"Empty","programs":[]},
          {"channelId":2,"number":101,"name":"History","programs":[],"previousPrograms":[
            {"mediaFileId":2,"kind":"program","title":"Past",
             "startsAt":"2026-01-01T00:00:00Z","endsAt":"2026-01-01T00:01:00Z"}]},
          {"channelId":6,"number":102,"name":"Events","programs":[
            {"mediaFileId":3,"kind":"program","title":"Live",
             "startsAt":"2026-01-01T00:00:30Z","endsAt":"2026-01-01T00:01:00Z"}]},
          {"channelId":1,"number":103,"name":"Concerts","programs":[
            {"mediaFileId":4,"kind":"program","title":"Encore",
             "startsAt":"2026-01-01T00:00:30Z","endsAt":"2026-01-01T00:02:00Z"}]}
        ]
        """.utf8))
    }

    func testStepsAndWrapsThroughLiveRowsInBothDirections() throws {
        let rows = try lineup()
        let now = midnight.addingTimeInterval(30)
        for (from, to) in [(9, 6), (6, 1), (1, 9)] as [(Int64, Int64)] {
            XCTAssertEqual(rows.playableChannel(from: from, step: 1, at: now)?.id, to)
            XCTAssertEqual(rows.playableChannel(from: to, step: -1, at: now)?.id, from)
        }
    }

    func testExactStartAndEndDetermineWhichRowsArePlayable() throws {
        let rows = try lineup()
        let start = midnight.addingTimeInterval(30)
        let end = midnight.addingTimeInterval(60)
        XCTAssertEqual(rows.playableChannel(from: 9, step: 1, at: start.addingTimeInterval(-0.01))?.id, 9)
        XCTAssertEqual(rows.playableChannel(from: 9, step: 1, at: start)?.id, 6)
        XCTAssertEqual(rows.playableChannel(from: 9, step: 1, at: end)?.id, 1)
        XCTAssertEqual(rows.playableChannel(from: 6, step: -1, at: end)?.id, 9)
    }

    func testRestorationUsesLiveIDAcrossReorderingAndProfileFiltering() throws {
        let rows = try lineup()
        let now = midnight.addingTimeInterval(30)
        let reordered = Array(rows.reversed())
        XCTAssertEqual(reordered.playableChannel(from: 6, step: 0, at: now)?.id, 6)
        XCTAssertEqual(rows.filter { $0.id != 6 }.playableChannel(from: 6, step: 0, at: now)?.id, 9)
        XCTAssertEqual(rows.playableChannel(from: 6, step: 0, at: midnight)?.id, 9)
        XCTAssertNil(rows.playableChannel(from: 6, step: 0, at: midnight.addingTimeInterval(120)))
    }

    func testMissingStaleAndEmptySelections() throws {
        let rows = try lineup()
        for step in [-1, 1] {
            for selection in [nil, 999, 8] as [Int64?] {
                XCTAssertEqual(rows.playableChannel(from: selection, step: step, at: midnight.addingTimeInterval(30))?.id, 9)
            }
            XCTAssertEqual(rows.playableChannel(from: 9, step: step, at: midnight)?.id, 9)
            XCTAssertNil(rows.playableChannel(from: 9, step: step, at: midnight.addingTimeInterval(120)))
            XCTAssertNil([GuideChannel]().playableChannel(from: nil, step: step, at: midnight))
        }
    }
}
