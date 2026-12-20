import Foundation
import XCTest
@testable import AlreadyOnCore

// The native session belongs to one HTTPS origin, including its port. Logout must clear it even when the original cookie expires in year 9999.
final class SessionCookieTests: XCTestCase {
    private let cookieName = "alreadyon_0123456789abcdef0123456789abcdef"
    private let token = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdef"
    private let flags = "Path=/; HttpOnly; Secure; SameSite=Lax"
    private let nativeExpiry = "Fri, 31 Dec 9999 23:59:59 GMT"

    func testNativeCookieUsesTheGoExpiryAndOriginPort() throws {
        let cookie = try XCTUnwrap(parse(
            "\(cookieName)=\(token); Path=/; Expires=\(nativeExpiry); HttpOnly; Secure; SameSite=Lax",
            responseURL: "https://MEDIA.test:19900/api/auth/tv-login"
        ))
        XCTAssertEqual(cookie.headerValue, "\(cookieName)=\(token)")
        XCTAssertEqual(cookie.expires, Date(timeIntervalSince1970: 253_402_300_799))
        XCTAssertFalse(cookie.isExpired)
    }

    func testOnlyTheResponseOriginCanIssueCookies() throws {
        for url in [
            "http://media.test:19900/api/auth/tv-login",
            "https://other.test:19900/api/auth/tv-login",
            "https://media.test:19901/api/auth/tv-login",
            "https://media.test/api/auth/tv-login",
            "https://viewer@media.test:19900/api/auth/tv-login"
        ] {
            XCTAssertNil(try parse("\(cookieName)=\(token); \(flags)", responseURL: url), url)
        }
    }

    func testMissingInvalidAndCombinedCookiesAreIgnored() throws {
        XCTAssertNil(try parse(nil))
        for header in [
            "alreadyon_fixture=\(token); \(flags)",
            "alreadyon_0123456789abcdef0123456789abcdeg=\(token); \(flags)",
            "\(cookieName)=bad value; \(flags)",
            "\(cookieName)=; \(flags)",
            "\(cookieName)=\(token); Secure; HttpOnly",
            "\(cookieName)=\(token); Path=/api; Secure; HttpOnly",
            "\(cookieName)=\(token); Path=/; HttpOnly",
            "\(cookieName)=\(token); Path=/; Secure",
            "\(cookieName)=\(token); Path=/; Secure=false; HttpOnly",
            "\(cookieName)=\(token); \(flags); Domain=media.test",
            "\(cookieName)=\(token); \(flags); Path=/api",
            "\(cookieName)=\(token); \(flags); Expires=invalid",
            "\(cookieName)=\(token); \(flags); Max-Age=invalid",
            "\(cookieName)=\(token); \(flags), other=value"
        ] {
            XCTAssertNil(try parse(header), header)
        }
    }

    func testExpiredCookiesAndGoLogoutCanClearSession() throws {
        let expired = try XCTUnwrap(parse("\(cookieName)=\(token); \(flags); Expires=Thu, 01 Jan 1970 00:00:00 GMT"))
        XCTAssertTrue(expired.isExpired)

        let deletion = try XCTUnwrap(parse(
            "\(cookieName)=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax",
            responseURL: "https://media.test:19900/api/auth/logout", status: 204
        ))
        XCTAssertEqual(deletion.name, cookieName)
        XCTAssertTrue(deletion.value.isEmpty)
        XCTAssertTrue(deletion.isExpired)

        let maxAgeWins = try XCTUnwrap(parse("\(cookieName)=; \(flags); Expires=\(nativeExpiry); Max-Age=0"))
        XCTAssertTrue(maxAgeWins.isExpired)

        let renewed = try XCTUnwrap(parse(
            "\(cookieName)=\(token); \(flags); Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=3600"
        ))
        XCTAssertFalse(renewed.isExpired)
        XCTAssertNotNil(renewed.expires)
    }

    private func parse(
        _ header: String?, responseURL: String = "https://media.test:19900/api/auth/tv-login", status: Int = 200
    ) throws -> SessionCookie? {
        let origin = try ServerAddress("media.test:19900").origin
        let response = try XCTUnwrap(HTTPURLResponse(
            url: XCTUnwrap(URL(string: responseURL)), statusCode: status, httpVersion: nil,
            headerFields: header.map { ["Set-Cookie": $0] }
        ))
        return SessionCookie(response: response, origin: origin)
    }
}
