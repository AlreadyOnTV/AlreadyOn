#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

final class SessionLifecycleTests: XCTestCase {
    private let origin = SyntheticHousehold.origin
    private let cookieName = "alreadyon_0123456789abcdef0123456789abcdef"
    private let nativeExpiry = "Fri, 31 Dec 9999 23:59:59 GMT"

    func testPersistedCookieRoundTripPreservesExpiryAndCredentials() async throws {
        let store = SessionStore(synthetic: true)
        let issued = try cookie("persisted", expiry: nativeExpiry)
        let restored = try persisted(issued)
        XCTAssertEqual(restored, issued)
        XCTAssertFalse(restored.isExpired)
        XCTAssertEqual(restored.expires, Date(timeIntervalSince1970: 253_402_300_799))

        try await store.write(restored, origin: origin, replacing: nil)
        let saved = try await store.read(origin)
        XCTAssertEqual(saved?.headerValue, "\(cookieName)=persisted")
    }

    func testPersistedExpiredCookieIsUnavailable() async throws {
        let store = SessionStore(synthetic: true)
        let issued = try cookie("expired", expiry: "Thu, 01 Jan 1970 00:00:00 GMT")
        let restored = try persisted(issued)
        XCTAssertEqual(restored, issued)
        XCTAssertTrue(restored.isExpired)

        try await store.write(restored, origin: origin, replacing: nil)
        let saved = try await store.read(origin)
        XCTAssertNil(saved)
    }

    func testConditionalClearPreservesNewerCookieAndClearsMatchingCookie() async throws {
        let store = SessionStore(synthetic: true)
        let first = try cookie("first")
        let latest = try cookie("latest")
        try await store.write(first, origin: origin, replacing: nil)
        try await store.write(latest, origin: origin, replacing: first)

        try await store.clear(origin, matching: first)
        let retained = try await store.read(origin)
        XCTAssertEqual(retained, latest)

        try await store.clear(origin, matching: latest)
        let cleared = try await store.read(origin)
        XCTAssertNil(cleared)
    }

    func testOfflineLogoutClearsLocalSessionBeforeRequest() async throws {
        let origin = self.origin
        let store = SessionStore(synthetic: true)
        let current = try cookie("current")
        try await store.write(current, origin: origin, replacing: nil)
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            XCTAssertEqual(request.url?.path, "/api/auth/logout")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), origin.absoluteString)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), current.headerValue)
            let saved = try await store.read(origin)
            XCTAssertNil(saved)
            throw URLError(.notConnectedToInternet)
        })

        do {
            try await client.signOut()
            XCTFail("Expected the offline logout error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        let cleared = try await store.read(origin)
        XCTAssertNil(cleared)
        try await client.signOut()
    }

    func testLogoutReplyPreservesSignInThatCompletedAfterRequest() async throws {
        let origin = self.origin
        let store = SessionStore(synthetic: true)
        let current = try cookie("current")
        let next = try cookie("next")
        try await store.write(current, origin: origin, replacing: nil)
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), current.headerValue)
            try await store.write(next, origin: origin, replacing: nil)
            return (Data(), try Self.response(request, status: 204, headers: [
                "Set-Cookie": "\(current.name)=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax"
            ]))
        })

        try await client.signOut()
        let saved = try await store.read(origin)
        XCTAssertEqual(saved, next)
    }

    func testSignedOutStatusClearsOnlyTheRequestedSession() async throws {
        let origin = self.origin
        let current = try cookie("current")
        let next = try cookie("next")
        for replaceBeforeReply in [false, true] {
            let store = SessionStore(synthetic: true)
            try await store.write(current, origin: origin, replacing: nil)
            let client = ServerClient(syntheticStore: store, syntheticSend: { request in
                XCTAssertEqual(request.url?.path, "/api/auth/status")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), current.headerValue)
                if replaceBeforeReply { try await store.write(next, origin: origin, replacing: current) }
                let body = Data(#"{"authenticated":false,"setupRequired":false}"#.utf8)
                return (body, try Self.response(request, status: 200))
            })

            let status = try await client.authStatus()
            XCTAssertFalse(status.authenticated)
            let saved = try await store.read(origin)
            XCTAssertEqual(saved, replaceBeforeReply ? next : nil)
        }
    }

    func testStaleAuthenticatedStatusCannotRestoreClearedCookie() async throws {
        let origin = self.origin
        let nativeExpiry = self.nativeExpiry
        let store = SessionStore(synthetic: true)
        let current = try cookie("current")
        try await store.write(current, origin: origin, replacing: nil)
        let client = ServerClient(syntheticStore: store, syntheticSend: { request in
            try await store.clear(origin)
            let body = Data(#"{"authenticated":true,"setupRequired":false,"username":"viewer"}"#.utf8)
            return (body, try Self.response(request, status: 200, headers: [
                "Set-Cookie": "\(current.headerValue); Path=/; Expires=\(nativeExpiry); HttpOnly; Secure; SameSite=Lax"
            ]))
        })

        do {
            _ = try await client.authStatus()
            XCTFail("Stale authentication status was accepted")
        } catch ServerConnectionError.sessionUnavailable {}
        let saved = try await store.read(origin)
        XCTAssertNil(saved)
    }

    func testBearerChallengeClearsOnlyTheRequestedSession() async throws {
        let origin = self.origin
        let current = try cookie("current")
        let next = try cookie("next")
        for replaceBeforeReply in [false, true] {
            let store = SessionStore(synthetic: true)
            try await store.write(current, origin: origin, replacing: nil)
            let client = ServerClient(syntheticStore: store, syntheticSend: { request in
                XCTAssertEqual(request.url?.path, "/api/profiles")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), current.headerValue)
                if replaceBeforeReply { try await store.write(next, origin: origin, replacing: current) }
                return (Data(), try Self.response(request, status: 401, headers: ["WWW-Authenticate": "Bearer"]))
            })

            do {
                _ = try await client.profiles()
                XCTFail("Bearer challenge was accepted")
            } catch let error as ServerError {
                XCTAssertFalse(replaceBeforeReply)
                XCTAssertTrue(error.isSessionExpired)
            } catch is CancellationError {
                XCTAssertTrue(replaceBeforeReply)
            }
            let saved = try await store.read(origin)
            XCTAssertEqual(saved, replaceBeforeReply ? next : nil)
        }
    }

    private static func response(_ request: URLRequest, status: Int,
                                 headers: [String: String] = [:]) throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                     httpVersion: nil, headerFields: headers))
    }

    private func cookie(_ value: String, expiry: String? = nil) throws -> SessionCookie {
        let expiryAttribute = expiry.map { "; Expires=\($0)" } ?? ""
        let response = try XCTUnwrap(HTTPURLResponse(
            url: origin.appendingPathComponent("api/auth/tv-login"), statusCode: 200, httpVersion: nil,
            headerFields: ["Set-Cookie": "\(cookieName)=\(value); Path=/; Secure; HttpOnly\(expiryAttribute)"]
        ))
        return try XCTUnwrap(SessionCookie(response: response, origin: origin))
    }

    private func persisted(_ cookie: SessionCookie) throws -> SessionCookie {
        try JSONDecoder().decode(SessionCookie.self, from: JSONEncoder().encode(cookie))
    }
}
#endif
