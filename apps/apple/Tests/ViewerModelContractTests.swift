import Foundation
import XCTest
@testable import AlreadyOnCore

// Use server-shaped JSON so a change to Swift property names cannot silently change both the fixture and the decoder.
final class ViewerModelContractTests: XCTestCase {
    func testPairingDiscoveryDecodesServerProtocolAndAvailability() throws {
        for enabled in [true, false] {
            let server = try ServerClient.decode(PairingServer.self, data: Data("""
            {"name":"Household TV","service":"alreadyon","pairingEnabled":\(enabled),"protocol":1}
            """.utf8))

            XCTAssertEqual(server.name, "Household TV")
            XCTAssertEqual(server.service, "alreadyon")
            XCTAssertEqual(server.protocolVersion, 1)
            XCTAssertEqual(server.pairingEnabled, enabled)
        }
    }

    func testAuthStatusDecodesSignedInSignedOutAndSetupResponses() throws {
        let signedIn = try ServerClient.decode(AuthStatus.self, data: Data("""
        {"setupRequired":false,"authenticated":true,"username":"household","role":"viewer",
         "mustChangePassword":false,"passwordLocked":true}
        """.utf8))
        XCTAssertFalse(signedIn.setupRequired)
        XCTAssertTrue(signedIn.authenticated)
        XCTAssertEqual(signedIn.username, "household")
        XCTAssertEqual(signedIn.mustChangePassword, false)

        for setupRequired in [true, false] {
            let signedOut = try ServerClient.decode(AuthStatus.self, data: Data("""
            {"setupRequired":\(setupRequired),"authenticated":false,"mustChangePassword":false,"passwordLocked":false}
            """.utf8))
            XCTAssertEqual(signedOut.setupRequired, setupRequired)
            XCTAssertFalse(signedOut.authenticated)
            XCTAssertNil(signedOut.username)
        }

        let passwordChange = try ServerClient.decode(AuthStatus.self, data: Data("""
        {"setupRequired":false,"authenticated":true,"username":"owner","role":"owner",
         "mustChangePassword":true,"passwordLocked":false}
        """.utf8))
        XCTAssertEqual(passwordChange.mustChangePassword, true)
    }

    func testProfilesDecodeNullablePreferencesAnd64BitIDs() throws {
        let profiles = try ServerClient.decode([Profile].self, data: Data("""
        [
          {"id":4294967297,"name":"Teen","role":"viewer","audienceTier":"teen","hasPin":true,
           "icon":"/profile-icons/teen.png","fontLevel":1,"brightnessLevel":2,"guideTimeFormat":"24h",
           "subtitleMode":"other_audio","subtitlesEnabled":false,"audioLanguage":"fr",
           "subtitleLanguage":"en","lastWatchedChannelId":4294967298},
          {"id":2,"name":"Kids","role":"viewer","audienceTier":"young_child","hasPin":false,
           "icon":null,"fontLevel":null,"brightnessLevel":null,"guideTimeFormat":null,"subtitleMode":null,
           "subtitlesEnabled":null,"audioLanguage":null,"subtitleLanguage":null,"lastWatchedChannelId":null}
        ]
        """.utf8))

        XCTAssertEqual(profiles.map(\.id), [4_294_967_297, 2])
        let teen = try XCTUnwrap(profiles.first)
        XCTAssertEqual(teen.name, "Teen")
        XCTAssertEqual(teen.guideAudienceTier, "teen")
        XCTAssertTrue(teen.hasPin)
        XCTAssertEqual(teen.icon, "/profile-icons/teen.png")
        XCTAssertEqual(teen.guideTimeFormat, "24h")
        XCTAssertEqual(teen.subtitleMode, "other_audio")
        XCTAssertEqual(teen.subtitlesEnabled, false)
        XCTAssertEqual(teen.audioLanguage, "fr")
        XCTAssertEqual(teen.subtitleLanguage, "en")
        XCTAssertEqual(teen.lastWatchedChannelId, 4_294_967_298)

        let kids = try XCTUnwrap(profiles.last)
        XCTAssertEqual(kids.guideAudienceTier, "young_child")
        XCTAssertFalse(kids.hasPin)
        XCTAssertNil(kids.icon)
        XCTAssertNil(kids.guideTimeFormat)
        XCTAssertNil(kids.subtitleMode)
        XCTAssertNil(kids.subtitlesEnabled)
        XCTAssertNil(kids.audioLanguage)
        XCTAssertNil(kids.subtitleLanguage)
        XCTAssertNil(kids.lastWatchedChannelId)
    }

    func testGuideDecodesScheduleHistoryAndEmptyChannels() throws {
        let channels = try ServerClient.decode([GuideChannel].self, data: Data("""
        [
          {"channelId":4294967298,"number":101,"name":"Household Shows","audienceTier":"young_child",
           "programs":[{"mediaFileId":4294967299,"kind":"program","title":"First Light","seriesTitle":"The Workshop",
                        "seasonNumber":2,"episodeNumber":3,"mediaType":"episode","overview":"The crew sets up.",
                        "contentRating":"TV-G","airDate":"2024-12-01","sourceOffsetSeconds":90.25,
                        "startsAt":"2026-01-01T00:00:00Z","endsAt":"2026-01-01T00:15:00Z"}],
           "previousPrograms":[{"mediaFileId":7,"kind":"commercial","title":"Intermission",
                                "startsAt":"2025-12-31T23:59:30Z","endsAt":"2026-01-01T00:00:00Z"}]},
          {"channelId":3,"number":102,"name":"Empty Channel","programs":[]}
        ]
        """.utf8))

        XCTAssertEqual(channels.map(\.id), [4_294_967_298, 3])
        XCTAssertEqual(channels.map(\.number), [101, 102])
        let channel = try XCTUnwrap(channels.first)
        XCTAssertEqual(channel.name, "Household Shows")
        let airing = try XCTUnwrap(channel.airings.first)
        let startsAt = Date(timeIntervalSince1970: 1_767_225_600)
        XCTAssertEqual(airing.startsAt, startsAt)
        XCTAssertEqual(airing.endsAt, startsAt.addingTimeInterval(900))
        XCTAssertEqual(airing.mediaFileId, 4_294_967_299)
        XCTAssertEqual(airing.kind, "program")
        XCTAssertEqual(airing.title, "First Light")
        XCTAssertEqual(airing.displayTitle, "The Workshop")
        XCTAssertEqual(airing.seasonNumber, 2)
        XCTAssertEqual(airing.episodeNumber, 3)
        XCTAssertEqual(airing.overview, "The crew sets up.")
        XCTAssertEqual(airing.contentRating, "TV-G")
        let previous = try XCTUnwrap(channel.previousAirings?.first)
        XCTAssertEqual(previous.kind, "commercial")
        XCTAssertEqual(previous.endsAt, airing.startsAt)
        XCTAssertEqual(previous.displayTitle, "Intermission")
        XCTAssertNil(previous.overview)

        let empty = try XCTUnwrap(channels.last)
        XCTAssertTrue(empty.airings.isEmpty)
        XCTAssertNil(empty.previousAirings)
    }

    func testGuideDatesAcceptFractionalSecondsAndRFC3339Offsets() throws {
        let airing = try ServerClient.decode(GuideAiring.self, data: Data("""
        {"mediaFileId":1,"kind":"program","title":"Workshop",
         "startsAt":"2025-12-31T19:00:00.250-05:00","endsAt":"2026-01-01T00:01:00Z"}
        """.utf8))

        XCTAssertEqual(airing.startsAt, Date(timeIntervalSince1970: 1_767_225_600.25))
        XCTAssertEqual(airing.endsAt.timeIntervalSince(airing.startsAt), 59.75)
    }

    func testMalformedResponsesReportInvalidResponse() {
        assertInvalidResponse(PairingServer.self, """
        {"name":"Household TV","service":"alreadyon","pairingEnabled":true}
        """)
        assertInvalidResponse(AuthStatus.self, #"{"setupRequired":false,"authenticated":"true"}"#)
        assertInvalidResponse([Profile].self, #"[{"id":1,"name":"Kids","audienceTier":"young_child","hasPin":null}]"#)
        assertInvalidResponse([GuideChannel].self, #"[{"channelId":1,"number":101,"name":"Empty","programs":null}]"#)
        assertInvalidResponse(GuideAiring.self, """
        {"mediaFileId":1,"kind":"program","title":"Workshop",
         "startsAt":"2026-01-01","endsAt":"2026-01-01T00:01:00Z"}
        """)
        assertInvalidResponse(AuthStatus.self, "{")
    }

    private func assertInvalidResponse<Response: Decodable>(
        _ response: Response.Type, _ json: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try ServerClient.decode(response, data: Data(json.utf8)), file: file, line: line) { error in
            guard case ServerConnectionError.invalidResponse = error else {
                XCTFail("Expected invalidResponse but received \(error)", file: file, line: line)
                return
            }
        }
    }
}
