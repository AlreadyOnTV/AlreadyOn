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

    func testProfilePatchOmitsUntouchedFieldsAndExplicitlyClearsAnIcon() async throws {
        let (store, cookie) = try await signedInStore()
        var patch = ProfilePreferencesPatch()
        XCTAssertTrue(patch.isEmpty)
        patch.icon = .clear
        patch.audioLanguage = "es"
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            XCTAssertEqual(request.url?.path, "/api/profiles/2")
            XCTAssertEqual(request.httpMethod, "PATCH")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), SyntheticHousehold.origin.absoluteString)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), cookie.headerValue)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["icon", "audioLanguage"])
            XCTAssertTrue(body["icon"] is NSNull)
            XCTAssertEqual(body["audioLanguage"] as? String, "es")
            let profile = Data(#"{"id":2,"name":"Guest","role":"viewer","audienceTier":"teen","hasPin":false,"audioLanguage":"es","icon":null}"#.utf8)
            return (profile, try Self.response(request, status: 200))
        })
        let saved = try await client.updateProfile(2, patch: patch)
        XCTAssertNil(saved.icon)
        XCTAssertEqual(saved.role, "viewer")
        XCTAssertEqual(saved.preferredAudioLanguage, "es")
    }

    func testProfilePINWriteReadsBackUsingTheSameAccount() async throws {
        let (store, cookie) = try await signedInStore()
        for pin in ["0123", nil] {
            let client = ServerClient(syntheticStore: store, syntheticSend: { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), cookie.headerValue)
                if request.httpMethod == "GET" {
                    XCTAssertEqual(request.url?.path, "/api/profiles/2")
                    let body = Data("""
                    {"id":2,"name":"Guest","audienceTier":"teen","hasPin":\(pin != nil)}
                    """.utf8)
                    return (body, try Self.response(request, status: 200))
                }
                XCTAssertEqual(request.url?.path, "/api/profiles/2/pin")
                XCTAssertEqual(request.httpMethod, pin == nil ? "DELETE" : "PUT")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), SyntheticHousehold.origin.absoluteString)
                if let pin {
                    let payload = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
                    XCTAssertEqual(payload, ["pin": pin])
                } else {
                    XCTAssertNil(request.httpBody)
                }
                return (Data(), try Self.response(request, status: 204))
            })
            let updated = try await client.updateProfilePIN(2, pin: pin)
            XCTAssertEqual(updated.hasPin, pin != nil)
        }
    }

    func testAvatarRequestsStayOnTheAccountOrigin() async throws {
        let (store, cookie) = try await signedInStore()
        let path = "/profile-icons/2-1770000000000000000.png"
        let icon = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x01])
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), cookie.headerValue)
            switch request.httpMethod {
            case "GET":
                XCTAssertEqual(request.url?.path, path)
                XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
                return (icon, try Self.response(request, status: 200))
            case "POST":
                XCTAssertEqual(request.url?.path, "/api/profiles/2/icon")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), SyntheticHousehold.origin.absoluteString)
                XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertNotNil(body.range(of: Data("name=\"file\"; filename=\"avatar.png\"".utf8)))
                XCTAssertNotNil(body.range(of: icon))
                let response = Data("""
                {"id":2,"name":"Guest","audienceTier":"teen","hasPin":false,"icon":"\(path)"}
                """.utf8)
                return (response, try Self.response(request, status: 200))
            default:
                throw ServerConnectionError.invalidResponse
            }
        })
        let updated = try await client.uploadProfileIcon(2, data: icon)
        XCTAssertEqual(updated.icon, path)
        let fetched = try await client.profileIconData(path)
        XCTAssertEqual(fetched, icon)
        for invalid in ["https://example.invalid\(path)", "\(path)?ignored=1", "/profile-icons/../2.png"] {
            do {
                _ = try await client.profileIconData(invalid)
                XCTFail("Accepted an avatar outside the uploaded icon route")
            } catch ServerConnectionError.invalidAddress {}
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
