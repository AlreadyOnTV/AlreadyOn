#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

final class AccountRequestTests: XCTestCase {
    func testAccountEntryUsesASCIIDigitsAndAccountPINLength() {
        XCTAssertTrue(ServerClient.validTVLogin(username: "viewer", pin: "001234"))
        XCTAssertTrue(ServerClient.validTVLogin(username: "viewer", pin: "123456789012"))
        XCTAssertFalse(ServerClient.validTVLogin(username: "  ", pin: "123456"))
        for pin in ["", "1234", "12345", "1234567890123", "12345a", "１２３４５６", " 123456"] {
            XCTAssertFalse(ServerClient.validTVLogin(username: "viewer", pin: pin))
        }
        XCTAssertEqual(ServerClient.normalizedTVPIN("00-12 34"), "001234")
        XCTAssertEqual(ServerClient.normalizedTVPIN("1234567890123"), "123456789012")
        XCTAssertEqual(ServerClient.normalizedTVPIN("１２٣٤56"), "56")
    }

    private let cookieName = "alreadyon_0123456789abcdef0123456789abcdef"

    private func response(_ origin: URL, token: String?) throws -> HTTPURLResponse {
        var headers = [String: String]()
        if let token {
            headers["Set-Cookie"] = "\(cookieName)=\(token); Path=/; Secure; HttpOnly; SameSite=Lax"
        }
        return try XCTUnwrap(HTTPURLResponse(url: origin.appendingPathComponent("api/auth/tv-login"),
                                           statusCode: 200, httpVersion: nil, headerFields: headers))
    }

    func testWritesUseExactOriginAndLoginOmitsOldCredentials() throws {
        for origin in ["https://fixture.alreadyon.test", "https://fixture.alreadyon.test:19900", "https://[fd00::1]:19900"] {
            let client = ServerClient(address: try ServerAddress(origin))
            let cookie = try XCTUnwrap(SessionCookie(response: response(client.origin, token: "old"), origin: client.origin))
            for (path, method) in [("/api/auth/tv-login", "POST"), ("/api/profiles/2/verify-pin", "POST"),
                                   ("/api/playback/sessions", "DELETE"), ("/api/auth/logout", "POST")] {
                let request = try client.apiRequest(path: path, method: method, accountCookie: cookie)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), origin)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"),
                               path == "/api/auth/tv-login" ? nil : cookie.headerValue)
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertFalse(request.httpShouldHandleCookies)
            }
            let read = try client.apiRequest(path: "/api/profiles", method: "GET", accountCookie: cookie)
            XCTAssertNil(read.value(forHTTPHeaderField: "Origin"))
            XCTAssertEqual(read.value(forHTTPHeaderField: "Cookie"), cookie.headerValue)
        }
    }

    func testLoginRequiresValidStatusAndItsOwnCookieBeforeReplacingSession() async throws {
        let client = ServerClient(address: SyntheticHousehold.address)
        let store = SessionStore(synthetic: true)
        let origin = client.origin
        let old = try XCTUnwrap(SessionCookie(response: response(origin, token: "old"), origin: origin))
        try await store.write(old, origin: origin, replacing: nil)
        let signedIn = Data(#"{"authenticated":true,"setupRequired":false,"username":"viewer"}"#.utf8)
        let signedOut = Data(#"{"authenticated":false,"setupRequired":false}"#.utf8)
        let fresh = try response(origin, token: "fresh")
        for (body, reply) in [(signedIn, try response(origin, token: nil)), (signedOut, fresh), (Data(), fresh)] {
            do {
                _ = try await client.acceptLogin(body, response: reply, replacing: old, store: store)
                XCTFail("Invalid login response accepted")
            } catch ServerConnectionError.sessionUnavailable {
                XCTAssertNotEqual(body, Data())
            } catch ServerConnectionError.invalidResponse {
                XCTAssertTrue(body.isEmpty)
            }
            let retained = try await store.read(origin)
            XCTAssertEqual(retained, old)
        }
        let status = try await client.acceptLogin(signedIn, response: fresh, replacing: old, store: store)
        XCTAssertTrue(status.authenticated)
        let saved = try await store.read(origin)
        XCTAssertEqual(saved?.value, "fresh")
        do {
            _ = try await client.acceptLogin(signedIn, response: response(origin, token: "late"),
                                             replacing: old, store: store)
            XCTFail("Late response replaced a newer session")
        } catch ServerConnectionError.sessionUnavailable {}
        let current = try await store.read(origin)
        XCTAssertEqual(current, saved)
    }

    func testProfilePINFailureAndAccountRevocationAreDistinct() throws {
        let url = SyntheticHousehold.origin.appendingPathComponent("api/profiles/2/verify-pin")
        for challenged in [false, true] {
            let headers = challenged ? ["WWW-Authenticate": "Bearer"] : [:]
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: headers))
            let error = ServerClient.failure(reply, path: url.path, data: Data())
            XCTAssertEqual(error.isSessionExpired, challenged)
        }
    }
}
#endif
