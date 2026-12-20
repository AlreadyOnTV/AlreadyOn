#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

final class ProfileContractTests: XCTestCase {
    func testProfilePINSuccessKeepsAccountSession() async throws {
        let (store, cookie) = try await signedInStore()
        let lockedProfile = try profile(audienceTier: "teen")
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            try Self.assertPINRequest(request, pin: "0123", cookie: cookie)
            return (Data(#"{"valid":true}"#.utf8), try Self.response(request, status: 200))
        })

        let unlocked = try await client.unlock(lockedProfile, pin: "0123")
        XCTAssertTrue(unlocked)
        let saved = try await store.read(client.origin)
        XCTAssertEqual(saved, cookie)
    }

    func testWrongAndRateLimitedProfilePINsKeepAccountSession() async throws {
        let (store, cookie) = try await signedInStore()
        let lockedProfile = try profile(audienceTier: "teen")
        let cases: [(status: Int, pin: String, headers: [String: String], retryAfter: TimeInterval?)] = [
            (401, "9999", [:], nil),
            (429, "0123", ["Retry-After": "5"], 5)
        ]

        for attempt in cases {
            let client = ServerClient(syntheticStore: store, syntheticSend: { request in
                try Self.assertPINRequest(request, pin: attempt.pin, cookie: cookie)
                let response = try Self.response(request, status: attempt.status, headers: attempt.headers)
                return (Data(#"{"valid":false}"#.utf8), response)
            })

            do {
                _ = try await client.unlock(lockedProfile, pin: attempt.pin)
                XCTFail("Expected a profile PIN error for HTTP \(attempt.status)")
            } catch let error as ServerError {
                XCTAssertEqual(error.status, attempt.status)
                XCTAssertEqual(error.retryAfter, attempt.retryAfter)
                XCTAssertFalse(error.isSessionExpired)
            }
            let saved = try await store.read(client.origin)
            XCTAssertEqual(saved, cookie)
        }
    }

    func testGuideSendsTwelveHoursAndExactProfileAudienceTier() async throws {
        let (store, cookie) = try await signedInStore()
        for (tier, expected) in [("adult", "adult"), ("teen", "teen"),
                                 ("young_child", "young_child"), ("future", "young_child")] {
            let selected = try profile(audienceTier: tier)
            let client = ServerClient(syntheticStore: store, syntheticSend: { request in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.path, "/api/guide")
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), cookie.headerValue)
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(items?.sorted { $0.name < $1.name }, [
                    URLQueryItem(name: "audienceTier", value: expected),
                    URLQueryItem(name: "hours", value: "12")
                ], "Guide query for \(tier)")
                return (Data("[]".utf8), try Self.response(request, status: 200))
            })

            let channels = try await client.guide(for: selected)
            XCTAssertTrue(channels.isEmpty)
        }
    }

    func testPreferredAudioLanguageUsesSavedPreferenceOrDefaultsToEnglish() throws {
        let body = Data(#"""
        [
          {"id":1,"name":"Family","audienceTier":"adult","hasPin":false,"audioLanguage":"es"},
          {"id":2,"name":"Guest","audienceTier":"teen","hasPin":true,"audioLanguage":null},
          {"id":3,"name":"Kids","audienceTier":"young_child","hasPin":false}
        ]
        """#.utf8)
        let profiles = try ServerClient.decode([Profile].self, data: body)
        let preferredLanguages: [String] = profiles.map(\.preferredAudioLanguage)
        XCTAssertEqual(preferredLanguages, ["es", "en", "en"])
    }

    func testProfilePINRequiresFourToSixASCIIDigits() {
        for value in ["0123", "01234", "012345"] {
            XCTAssertTrue(Profile.isValidPIN(value), "Expected \(value.debugDescription) to be valid")
        }
        for value in ["", "123", "0123456", " 1234", "1234\n", "12 34", "123a", "１２３４", "١٢٣٤"] {
            XCTAssertFalse(Profile.isValidPIN(value), "Expected \(value.debugDescription) to be invalid")
        }
    }

    func testGuideClockUsesProfileFormatAndRequestedTimeZone() throws {
        let time = Date(timeIntervalSince1970: 13 * 3_600 + 5 * 60)
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let utcMinusSix = try XCTUnwrap(TimeZone(secondsFromGMT: -6 * 3_600))
        let cases: [(format: String?, utcLabel: String, localLabel: String)] = [
            ("24h", "13:05", "07:05"),
            ("12h-padded", "01:05 PM", "07:05 AM"),
            ("12h", "1:05 PM", "7:05 AM"),
            (nil, "1:05 PM", "7:05 AM")
        ]

        for example in cases {
            let selected = try profile(audienceTier: "teen", guideTimeFormat: example.format)
            XCTAssertEqual(selected.guideClockLabel(time, timeZone: utc), example.utcLabel)
            XCTAssertEqual(selected.guideClockLabel(time, timeZone: utcMinusSix), example.localLabel)
        }
    }

    func testContinuingViewingRequiresSameProfileAndRestrictions() throws {
        let selected = try profile(audienceTier: "teen")
        let updatedPreferences = try profile(audienceTier: "teen", guideTimeFormat: "24h", audioLanguage: "es")
        let differentProfile = try profile(audienceTier: "teen", id: 3)
        let unlocked = try profile(audienceTier: "teen", hasPin: false)
        let child = try profile(audienceTier: "young_child")
        let adult = try profile(audienceTier: "adult")
        let unknownTier = try profile(audienceTier: "future")

        XCTAssertTrue(selected.canContinueViewing(as: updatedPreferences))
        XCTAssertFalse(selected.canContinueViewing(as: differentProfile))
        XCTAssertFalse(selected.canContinueViewing(as: unlocked))
        XCTAssertFalse(unlocked.canContinueViewing(as: selected))
        XCTAssertFalse(selected.canContinueViewing(as: child))
        XCTAssertFalse(selected.canContinueViewing(as: adult))
        XCTAssertTrue(child.canContinueViewing(as: unknownTier))
    }

    private func profile(audienceTier: String, id: Int64 = 2, hasPin: Bool = true,
                         guideTimeFormat: String? = nil, audioLanguage: String? = nil) throws -> Profile {
        var fields: [String: Any] = ["id": id, "name": "Guest", "audienceTier": audienceTier, "hasPin": hasPin]
        if let guideTimeFormat { fields["guideTimeFormat"] = guideTimeFormat }
        if let audioLanguage { fields["audioLanguage"] = audioLanguage }
        let body = try JSONSerialization.data(withJSONObject: fields)
        return try ServerClient.decode(Profile.self, data: body)
    }

    private func signedInStore() async throws -> (SessionStore, SessionCookie) {
        let origin = SyntheticHousehold.origin
        let response = try XCTUnwrap(HTTPURLResponse(
            url: origin.appendingPathComponent("api/auth/tv-login"), statusCode: 200, httpVersion: nil,
            headerFields: ["Set-Cookie": "alreadyon_0123456789abcdef0123456789abcdef=fixture; Path=/; Secure; HttpOnly"]
        ))
        let cookie = try XCTUnwrap(SessionCookie(response: response, origin: origin))
        let store = SessionStore(synthetic: true)
        try await store.write(cookie, origin: origin, replacing: nil)
        return (store, cookie)
    }

    private static func assertPINRequest(_ request: URLRequest, pin: String, cookie: SessionCookie) throws {
        XCTAssertEqual(request.url?.path, "/api/profiles/2/verify-pin")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), SyntheticHousehold.origin.absoluteString)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), cookie.headerValue)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["pin": pin])
    }

    private static func response(_ request: URLRequest, status: Int,
                                 headers: [String: String] = [:]) throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                     httpVersion: nil, headerFields: headers))
    }
}
#endif
