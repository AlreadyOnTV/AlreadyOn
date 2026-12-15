import XCTest
@testable import AlreadyOnCore

final class SubtitlePreferenceTests: XCTestCase {
    private let captions: [[String: Any]] = [
        ["index": -1, "language": "eng", "forced": true],
        ["index": -2, "language": "en", "sdh": true],
        ["index": -3, "language": "EN_us"],
        ["index": 4, "language": "en"],
        ["index": 5, "language": "spa"]
    ]

    func testOtherAudioUsesSelectedTrackAndProfileDefaults() throws {
        let preference = try profile(["subtitleMode": "other_audio"])
        for language in ["en", "eng", " EN-us "] {
            XCTAssertNil(try stream(audio: language).preferredSubtitle(for: preference), language)
        }
        for language in ["ja", "jpn", "es-MX"] {
            XCTAssertEqual(try stream(audio: language).preferredSubtitle(for: preference), -3, language)
        }
        // A different track may use the preferred language, but only the active track matters.
        XCTAssertNil(try stream(audio: "jpn", selected: 2).preferredSubtitle(for: preference))
    }

    func testBibliographicAndRegionalAliasesUseThePreferredCaptionLanguage() throws {
        let preference = try profile(["subtitleMode": "other_audio", "audioLanguage": "fr", "subtitleLanguage": "es"])
        for language in ["fr", "fre", "fra", "FRE_ca"] {
            XCTAssertNil(try stream(audio: language).preferredSubtitle(for: preference), language)
        }
        XCTAssertEqual(try stream(audio: "eng").preferredSubtitle(for: preference), 5)
    }

    func testMissingOrUnknownActiveAudioLeavesOtherAudioCaptionsOff() throws {
        let preference = try profile(["subtitleMode": "other_audio"])
        for language in [nil, "", "  ", "UND", "und-US"] as [String?] {
            XCTAssertNil(try stream(audio: language).preferredSubtitle(for: preference))
        }
        for index in [nil, -1, 99] as [Int?] {
            XCTAssertNil(try stream(audio: "jpn", selected: index).preferredSubtitle(for: preference))
        }
    }

    func testFullCaptionsWinOverSDHAndForcedTracksInSourceOrder() throws {
        let preference = try profile(["subtitleMode": "always", "subtitlesEnabled": false])
        XCTAssertEqual(try stream().preferredSubtitle(for: preference), -3)
        XCTAssertEqual(try stream(subtitles: Array(captions.prefix(2))).preferredSubtitle(for: preference), -2)
        XCTAssertEqual(try stream(subtitles: Array(captions.prefix(1))).preferredSubtitle(for: preference), -1)
        let otherLanguage = try XCTUnwrap(captions.last)
        XCTAssertNil(try stream(subtitles: [otherLanguage]).preferredSubtitle(for: preference))
        XCTAssertNil(try stream(subtitles: []).preferredSubtitle(for: preference))
    }

    func testLegacyFlagsAndExplicitModes() throws {
        let tuned = try stream()
        XCTAssertNil(tuned.preferredSubtitle(for: try profile([:])))
        XCTAssertNil(tuned.preferredSubtitle(for: try profile(["subtitlesEnabled": false])))
        XCTAssertEqual(tuned.preferredSubtitle(for: try profile(["subtitlesEnabled": true])), -3)
        XCTAssertEqual(tuned.preferredSubtitle(for: try profile(["subtitleMode": NSNull(), "subtitlesEnabled": true])), -3)
        XCTAssertEqual(tuned.preferredSubtitle(for: try profile(["subtitleMode": "", "subtitlesEnabled": true])), -3)
        XCTAssertNil(tuned.preferredSubtitle(for: try profile(["subtitleMode": "off", "subtitlesEnabled": true])))
        XCTAssertNil(tuned.preferredSubtitle(for: try profile(["subtitleMode": "other_audio", "subtitlesEnabled": true])))
    }

    func testRetuningKeepsManualChoicesOnlyForTheMatchingFile() throws {
        let profile = try profile(["subtitleMode": "always"])
        let original = try stream()
        let other = try stream(file: 124)
        var choices = TrackSelection()
        choices.chooseAudio(1, file: 123)
        choices.chooseSubtitle(5, file: 123)
        XCTAssertEqual(choices.reconcile(original, profile: profile), 5)
        XCTAssertEqual(choices.audio?.index, 1)
        choices.chooseSubtitle(nil, file: 123)
        XCTAssertNil(choices.reconcile(original, profile: profile))
        XCTAssertEqual(choices.reconcile(other, profile: profile), -3)
        XCTAssertNil(choices.audio)
        XCTAssertEqual(choices.reconcile(original, profile: profile), -3)
    }

    func testChangedAudioOrMissingSubtitleRestoresProfileSelection() throws {
        let profile = try profile(["subtitleMode": "other_audio"])
        var choices = TrackSelection()
        choices.chooseSubtitle(5, file: 123)
        choices.chooseAudio(2, file: 123)
        XCTAssertNil(try choices.reconcile(stream(selected: 2), profile: profile))
        choices.chooseSubtitle(5, file: 123)
        let updated = try stream(audio: "jpn", subtitles: Array(captions.dropLast()))
        XCTAssertEqual(choices.reconcile(updated, profile: profile), -3)
    }

    private func profile(_ preferences: [String: Any]) throws -> Profile {
        var fields: [String: Any] = ["id": 1, "name": "Viewer", "audienceTier": "adult", "hasPin": false]
        fields.merge(preferences) { _, preference in preference }
        return try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func stream(
        audio: String? = nil, selected: Int? = 1, subtitles: [[String: Any]]? = nil, file: Int64 = 123
    ) throws -> TunedStream {
        var plan: [String: Any] = ["mode": "direct"]
        if let selected { plan["audioTrackIndex"] = selected }
        var track: [String: Any] = ["index": 1, "codec": "aac"]
        if let audio { track["language"] = audio }
        let fields: [String: Any] = [
            "url": "https://tv.local/media/101/source?token=scoped",
            "ready": true, "plan": plan, "mediaFileId": file,
            "serverTime": "2026-12-13T12:01:00Z", "entryStartsAt": "2026-12-13T12:00:00Z",
            "entryEndsAt": "2026-12-13T12:02:00Z", "sourceOffsetSeconds": 0,
            "presentationDelaySeconds": 8, "streamOffsetSeconds": 0,
            "audioTracks": [track, ["index": 2, "codec": "aac", "language": "eng", "default": true]],
            "subtitles": subtitles ?? captions
        ]
        return try JSONDecoder().decode(TunedStream.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}
