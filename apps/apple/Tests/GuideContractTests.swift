#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

final class GuideContractTests: XCTestCase {
    func testGuideOrdersByChannelNumberAndKeepsSparseRows() async throws {
        let channels = try await guide("""
        [
          {"channelId":1,"number":105,"name":"Later","programs":[
            {"mediaFileId":42,"kind":"program","title":"Matinee",
             "startsAt":"2026-01-01T09:00:00Z","endsAt":"2026-01-01T10:00:00Z"}]},
          {"channelId":9,"number":101,"name":"Community","programs":[]}
        ]
        """)
        XCTAssertEqual(channels.map(\.id), [9, 1])
        let empty = try XCTUnwrap(channels.first)
        XCTAssertTrue(empty.airings.isEmpty)
        XCTAssertNil(empty.audienceTier)
        let later = try XCTUnwrap(channels.last)
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        XCTAssertNil(later.currentAiring(at: now))
        XCTAssertEqual(later.upcomingAirings(after: now).first?.displayTitle, "Matinee")
    }

    func testGuideOrdersHistoryAndScheduleSeparatelyAndPreservesMetadata() async throws {
        // Keep server history separate even when a program resumes after an ad.
        let channels = try await guide("""
        [{"channelId":4,"number":103,"name":"Feature","audienceTier":"teen",
          "previousPrograms":[
            {"mediaFileId":5,"kind":"commercial","title":"Break",
             "startsAt":"2025-12-31T23:59:30Z","endsAt":"2026-01-01T00:00:00Z"},
            {"mediaFileId":7,"kind":"program","title":"Arrival",
             "startsAt":"2025-12-31T23:58:00Z","endsAt":"2025-12-31T23:59:30Z"}],
          "programs":[
            {"mediaFileId":8,"kind":"program","title":"Orchard","seriesTitle":"Collection",
             "mediaType":"movie","year":2024,"airDate":"2024-07-01",
             "startsAt":"2026-01-01T00:30:00Z","endsAt":"2026-01-01T02:00:00Z"},
            {"mediaFileId":7,"kind":"program","title":"Arrival","seriesTitle":"Train Station",
             "mediaType":"episode","sourceOffsetSeconds":90.25,
             "startsAt":"2026-01-01T00:00:00Z","endsAt":"2026-01-01T00:30:00Z"}]}]
        """)
        let channel = try XCTUnwrap(channels.first)
        XCTAssertEqual(channel.audienceTier, "teen")
        let history = try XCTUnwrap(channel.previousAirings)
        XCTAssertNil(channel.currentAiring(at: history[0].startsAt))
        XCTAssertEqual(history.map(\.mediaFileId), [7, 5])
        XCTAssertEqual(channel.airings.map(\.mediaFileId), [7, 8])
        let now = Date(timeIntervalSince1970: 1_767_225_660)
        let episode = try XCTUnwrap(channel.currentAiring(at: now))
        XCTAssertEqual(episode.displayTitle, "Train Station")
        XCTAssertEqual(episode.sourceOffsetSeconds, 90.25)
        let movie = try XCTUnwrap(channel.upcomingAirings(after: now).first)
        XCTAssertEqual(movie.displayTitle, "Orchard")
        XCTAssertEqual(movie.mediaType, "movie")
        XCTAssertEqual(movie.year, 2024)
        XCTAssertEqual(movie.airDate, "2024-07-01")
        XCTAssertNil(movie.sourceOffsetSeconds)
    }

    func testUpNextSkipsBreakAndContinuationButKeepsFreshReplay() async throws {
        let channels = try await guide("""
        [{"channelId":1,"number":101,"name":"One","programs":[
          {"mediaFileId":7,"kind":"program","title":"Arrival",
           "startsAt":"2026-01-01T00:00:00Z","endsAt":"2026-01-01T00:10:00Z"},
          {"mediaFileId":8,"kind":"commercial","title":"Break",
           "startsAt":"2026-01-01T00:10:00Z","endsAt":"2026-01-01T00:11:00Z"},
          {"mediaFileId":7,"kind":"program","title":"Arrival","sourceOffsetSeconds":600,
           "startsAt":"2026-01-01T00:11:00Z","endsAt":"2026-01-01T00:21:00Z"},
          {"mediaFileId":7,"kind":"program","title":"Arrival",
           "startsAt":"2026-01-01T00:21:00Z","endsAt":"2026-01-01T00:41:00Z"}]}]
        """)
        let channel = try XCTUnwrap(channels.first)
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        XCTAssertEqual(channel.currentAiring(at: start.addingTimeInterval(610))?.kind, "commercial")
        XCTAssertEqual(channel.upcomingAirings(after: start).map(\.startsAt), [start.addingTimeInterval(1260)])
    }

    func testDuplicateChannelIdentityRejectsTheLineup() async throws {
        try await reject("""
        [
          {"channelId":1,"number":101,"name":"One","programs":[]},
          {"channelId":1,"number":102,"name":"Two","programs":[]}
        ]
        """)
    }

    func testInvalidProgramRangesRejectTheLineupIncludingHistory() async throws {
        for key in ["programs", "previousPrograms"] {
            for end in ["00:00:00", "00:01:00"] {
                let emptySchedule = key == "previousPrograms" ? #""programs":[],"# : ""
                try await reject("""
                [{"channelId":1,"number":101,"name":"One",\(emptySchedule)"\(key)":[
                  {"mediaFileId":7,"kind":"program","title":"Arrival",
                   "startsAt":"2026-01-01T00:01:00Z","endsAt":"2026-01-01T\(end)Z"}]}]
                """)
            }
        }
    }

    private func reject(_ body: String) async throws {
        do {
            _ = try await guide(body)
            XCTFail("Accepted malformed lineup: \(body)")
        } catch ServerConnectionError.invalidResponse {
            // A malformed guide must never surface as a successful empty schedule.
        }
    }

    private func guide(_ body: String) async throws -> [GuideChannel] {
        let profile = try ServerClient.decode(Profile.self, data: Data(
            #"{"id":3,"name":"Guest","audienceTier":"teen","hasPin":false}"#.utf8
        ))
        let client = ServerClient(syntheticStore: SessionStore(synthetic: true), syntheticSend: { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.path, "/api/guide")
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(body.utf8), response)
        })
        return try await client.guide(for: profile)
    }
}
#endif
