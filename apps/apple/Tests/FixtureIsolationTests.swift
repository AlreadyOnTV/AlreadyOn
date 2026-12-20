#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

final class FixtureIsolationTests: XCTestCase {
    func testFixtureInterceptsUnknownRoutesAndRejectsOtherOrigins() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyntheticHousehold.self]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: SyntheticHousehold.origin.appendingPathComponent("api/unknown"))
        request.setValue("alreadyon_0123456789abcdef0123456789abcdef=fixture-session", forHTTPHeaderField: "Cookie")
        let (_, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)

        for address in ["https://other.alreadyon.test", "https://fixture.alreadyon.test:8443"] {
            let url = try XCTUnwrap(URL(string: address + "/api/tv/server"))
            XCTAssertTrue(SyntheticHousehold.canInit(with: URLRequest(url: url)))
            do {
                _ = try await session.data(from: url)
                XCTFail("Unexpected response from a nonfixture origin")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotConnectToHost)
            }
        }
    }

    func testSyntheticSessionStaysInMemory() async throws {
        let origin = SyntheticHousehold.origin
        let store = SessionStore(synthetic: true)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: origin, statusCode: 200, httpVersion: nil,
            headerFields: ["Set-Cookie": "alreadyon_0123456789abcdef0123456789abcdef=fixture-session; Path=/; Secure; HttpOnly"]
        ))
        let cookie = try XCTUnwrap(SessionCookie(response: response, origin: origin))

        try await store.write(cookie, origin: origin, replacing: nil)
        let saved = try await store.read(origin)
        XCTAssertEqual(saved, cookie)

        let otherStore = SessionStore(synthetic: true)
        let otherCookie = try await otherStore.read(origin)
        XCTAssertNil(otherCookie)

        let otherOrigin = try XCTUnwrap(URL(string: "https://other.alreadyon.test"))
        await assertOriginRejected { try await store.read(otherOrigin) }
        await assertOriginRejected { try await store.write(cookie, origin: otherOrigin, replacing: nil) }
        await assertOriginRejected { try await store.clear(otherOrigin, matching: cookie) }
        await assertOriginRejected { try await store.clear(otherOrigin) }
        let retained = try await store.read(origin)
        XCTAssertEqual(retained, cookie)

        try await store.clear(origin, matching: cookie)
        let cleared = try await store.read(origin)
        XCTAssertNil(cleared)
    }

    func testSyntheticMediaRequiresFixtureOriginAndLocalResource() throws {
        let media = try XCTUnwrap(URL(string: "https://fixture.alreadyon.test/media/101/source?token=fixture-token"))
        let otherPort = try XCTUnwrap(URL(string: "https://fixture.alreadyon.test:8443/media/101/source?token=fixture-token"))
        let remoteResource = try XCTUnwrap(URL(string: "https://other.alreadyon.test/household.mp4"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let localResource = directory.appendingPathComponent("household.mp4")
        try Data().write(to: localResource)

        XCTAssertThrowsError(try SyntheticHousehold.mediaURL(for: media, resource: nil))
        XCTAssertThrowsError(try SyntheticHousehold.mediaURL(for: media, resource: remoteResource))
        XCTAssertThrowsError(try SyntheticHousehold.mediaURL(for: otherPort, resource: localResource))
        XCTAssertEqual(try SyntheticHousehold.mediaURL(for: media, resource: localResource), localResource)
    }

    private func assertOriginRejected<T>(
        _ operation: () async throws -> T, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected an invalid fixture origin to be rejected", file: file, line: line)
        } catch ServerConnectionError.invalidAddress {
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }
}
#endif
