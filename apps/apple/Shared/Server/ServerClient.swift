import Foundation
import Security

// Keep raw response bodies and credential-bearing request addresses out of user-facing errors.
public struct ServerError: LocalizedError, Sendable {
    public let status: Int
    public let code: String?
    public let retryAfter: TimeInterval?
    public let isSessionExpired: Bool
    public let message: String

    public var errorDescription: String? { message }
}

public final class ServerClient: Sendable {
    public let address: ServerAddress
    public var origin: URL { address.origin }
    private let transport: ServerTransportDelegate
    private let session: URLSession

    #if targetEnvironment(simulator)
    /// The viewer, API, session store and player share one process-wide fixture mode.
    public static let syntheticAddress: ServerAddress? = SyntheticHousehold.enabled ? SyntheticHousehold.address : nil
    #endif

    public init(address: ServerAddress, trust: ServerTrust? = nil) {
        self.address = address
        let transport = ServerTransportDelegate(address: address, trust: trust)
        self.transport = transport
        self.session = Self.makeSession(delegate: transport)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private static func makeSession(delegate: ServerTransportDelegate) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        #if targetEnvironment(simulator)
        if SyntheticHousehold.enabled { configuration.protocolClasses = [SyntheticHousehold.self] }
        #endif
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// Called only by a same-origin URLSession or media transport.
    public func accepts(_ trust: SecTrust, host: String) -> Bool {
        transport.accepts(trust, host: host)
    }

    /// A separate, credentialless TLS session may only read the LAN bootstrap
    /// endpoint. The caller verifies the offered CA on a new TLS connection.
    public static func offerTrust(at address: ServerAddress) async throws -> ServerTrust {
        let delegate = ServerTransportDelegate(address: address, bootstrap: true)
        let session = makeSession(delegate: delegate)
        defer { session.invalidateAndCancel() }
        let url = address.origin.appendingPathComponent("api/tv/trust")
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse,
              response.url.map(address.contains) == true else { throw ServerConnectionError.invalidResponse }
        if response.statusCode == 403 { throw ServerConnectionError.pairingUnavailable }
        guard response.statusCode == 200 else { throw ServerConnectionError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw ServerConnectionError.invalidResponse }
            data.append(byte)
        }
        let offered = try decode(OfferedTrust.self, data: data)
        return try ServerTrust(certificatePEM: offered.certificate, fingerprint: offered.fingerprint)
    }

    public func hasSession() async throws -> Bool {
        try await SessionStore.shared.read(origin) != nil
    }

    public func clearSession() async throws {
        try await SessionStore.shared.clear(origin)
    }

    public func authStatus() async throws -> AuthStatus {
        let previous = try await SessionStore.shared.read(origin)
        let (data, response) = try await exchange(path: "/api/auth/status", cookie: previous)
        let status = try Self.decode(AuthStatus.self, data: data)
        if status.authenticated, let previous, let refresh = SessionCookie(response: response, origin: origin),
           refresh.name == previous.name, !refresh.isExpired, !refresh.value.isEmpty {
            try await SessionStore.shared.write(refresh, origin: origin, replacing: previous)
        }
        return status
    }

    public func pairingServer() async throws -> PairingServer {
        let info = try await request(PairingServer.self, path: "/api/tv/server", useSession: false, timeout: 8)
        guard info.service == "alreadyon", info.protocolVersion == 1 else { throw ServerConnectionError.invalidResponse }
        return info
    }

    public func signIn(username: String, pin: String) async throws -> AuthStatus {
        let previous = try await SessionStore.shared.read(origin)
        let (data, response) = try await exchange(path: "/api/auth/tv-login", method: "POST",
                                                  body: TVLogin(username: username, pin: pin), cookie: nil)
        return try await acceptLogin(data, response: response, replacing: previous, store: .shared)
    }

    // The PIN request carries no old credentials. Only its own response can
    // establish a session, and a concurrent account change must win.
    func acceptLogin(_ data: Data, response: HTTPURLResponse, replacing previous: SessionCookie?,
                     store: SessionStore) async throws -> AuthStatus {
        let status = try Self.decode(AuthStatus.self, data: data)
        guard status.authenticated, !status.setupRequired,
              let cookie = SessionCookie(response: response, origin: origin),
              !cookie.isExpired, !cookie.value.isEmpty else { throw ServerConnectionError.sessionUnavailable }
        try await store.write(cookie, origin: origin, replacing: previous)
        guard try await store.read(origin) == cookie else { throw ServerConnectionError.sessionUnavailable }
        return status
    }

    public func signOut() async throws {
        do {
            _ = try await requestData(path: "/api/auth/logout", method: "POST", timeout: 5)
        } catch {
            try await clearSession()
            throw error
        }
        try await clearSession()
    }

    public func profiles() async throws -> [Profile] {
        try await request([Profile].self, path: "/api/profiles")
    }

    public func unlock(_ profile: Profile, pin: String) async throws -> Bool {
        try await request(PINResult.self, path: "/api/profiles/\(profile.id)/verify-pin", method: "POST", body: PIN(pin: pin)).valid
    }

    public func guide(for profile: Profile) async throws -> [GuideChannel] {
        try await request(
            [GuideChannel].self,
            path: "/api/guide",
            query: [URLQueryItem(name: "hours", value: "6"), URLQueryItem(name: "audienceTier", value: profile.guideAudienceTier)]
        ).sorted { $0.number < $1.number }
    }

    public func request<Response: Decodable>(
        _ response: Response.Type,
        path: String,
        method: String = "GET",
        body: (any Encodable)? = nil,
        query: [URLQueryItem] = [],
        useSession: Bool = true,
        timeout: TimeInterval? = nil
    ) async throws -> Response {
        let data = try await requestData(path: path, method: method, body: body, query: query, useSession: useSession, timeout: timeout)
        return try Self.decode(response, data: data)
    }

    public func requestData(
        path: String,
        method: String = "GET",
        body: (any Encodable)? = nil,
        query: [URLQueryItem] = [],
        useSession: Bool = true,
        timeout: TimeInterval? = nil
    ) async throws -> Data {
        let cookie = useSession ? try await SessionStore.shared.read(origin) : nil
        let (data, _) = try await exchange(path: path, method: method, body: body, query: query,
                                           cookie: cookie, timeout: timeout)
        return data
    }

    func apiRequest(path: String, method: String, body: (any Encodable)? = nil,
                    query: [URLQueryItem] = [], accountCookie: SessionCookie?, timeout: TimeInterval? = nil) throws -> URLRequest {
        guard path.hasPrefix("/api/") || path == "/healthz",
              let url = makeURL(path: path, query: query), address.contains(url)
        else { throw ServerConnectionError.invalidAddress }

        var request = URLRequest(url: url, timeoutInterval: timeout ?? 15)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if !["GET", "HEAD", "OPTIONS"].contains(method) {
            request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        }
        if let accountCookie, path != "/api/auth/tv-login" {
            request.setValue(accountCookie.headerValue, forHTTPHeaderField: "Cookie")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return request
    }

    private func exchange(path: String, method: String = "GET", body: (any Encodable)? = nil,
                          query: [URLQueryItem] = [], cookie accountCookie: SessionCookie?,
                          timeout: TimeInterval? = nil) async throws -> (Data, HTTPURLResponse) {
        let request = try apiRequest(path: path, method: method, body: body, query: query,
                                     accountCookie: accountCookie, timeout: timeout)
        let (data, response) = try await send(request)
        if !(200..<300).contains(response.statusCode) {
            let error = Self.failure(response, path: path, data: data)
            if error.isSessionExpired, let accountCookie {
                try await SessionStore.shared.clear(origin, matching: accountCookie)
            }
            throw error
        }
        guard data.count <= 8 * 1024 * 1024 else { throw ServerConnectionError.invalidResponse }
        return (data, response)
    }

    /// Scoped media requests share HTTPS verification and redirect restrictions
    /// with the API transport. Account credentials stay in the API client.
    public func mediaData(_ url: URL, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        guard address.contains(url), url.path.hasPrefix("/media/"), url.fragment == nil else {
            throw ServerConnectionError.invalidAddress
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        for (name, value) in headers where ["range", "accept", "if-range"].contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return try await send(request)
    }

    private func makeURL(path: String, query: [URLQueryItem]) -> URL? {
        var components = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        components?.path = path
        if !query.isEmpty { components?.queryItems = query }
        return components?.url
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse,
                  response.url.map(address.contains) == true else { throw ServerConnectionError.invalidResponse }
            return (data, response)
        } catch let error as URLError where transport.trust != nil && !Task.isCancelled &&
            [.cancelled, .userCancelledAuthentication].contains(error.code) {
            throw ServerConnectionError.invalidCertificate
        }
    }

    static func decode<Response: Decodable>(_ response: Response.Type, data: Data) throws -> Response {
        let decoder = JSONDecoder()
        let dateWithFractions = ISO8601DateFormatter()
        dateWithFractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = ISO8601DateFormatter()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            guard let parsed = dateWithFractions.date(from: value) ?? date.date(from: value) else {
                throw ServerConnectionError.invalidResponse
            }
            return parsed
        }
        do {
            return try decoder.decode(response, from: data)
        } catch {
            throw ServerConnectionError.invalidResponse
        }
    }

    static func failure(_ response: HTTPURLResponse, path: String, data: Data) -> ServerError {
        let status = response.statusCode
        let code = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.code
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        let expires = status == 401 && response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() == "bearer"
        let message: String
        switch (status, code) {
        case (_, "server_starting"): message = "The server is starting. Try again shortly."
        case (_, "stream_limit"): message = "All streams for this account are in use."
        case (_, "source_missing"), (_, "source_unavailable"): message = "This program’s source is unavailable."
        case (_, "playback_session_invalid"): message = "This playback session has ended. Try tuning again."
        case (_, "password_change_required"): message = "Change your password in the server’s web interface before signing in."
        case (401, _) where expires: message = "Your session expired. Sign in again."
        case (401, _) where path == "/api/auth/tv-login": message = "Username or TV PIN was not accepted."
        case (401, _) where path.hasSuffix("/verify-pin"): message = "Profile PIN was not accepted."
        case (403, _) where ["/api/tv/server", "/api/auth/tv-login"].contains(path):
            message = "TV pairing requires access from a local network approved by the server owner."
        case (404, _): message = "This profile or channel is unavailable."
        case (422, _): message = "This program cannot play on this device."
        case (429, _): message = "Too many attempts. Wait a moment and try again."
        case (503, _): message = "The server is temporarily unavailable."
        default: message = "Server request failed (\(status))."
        }
        return ServerError(status: status, code: code, retryAfter: retryAfter, isSessionExpired: expires, message: message)
    }

    private static var userAgent: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1"
        #if os(tvOS)
        return "AlreadyOn-Apple/\(version) (Apple TV; tvOS)"
        #else
        return "AlreadyOn-Apple/\(version) (iPhone; iOS)"
        #endif
    }
}

private struct TVLogin: Encodable { let username: String; let pin: String }
private struct PIN: Encodable { let pin: String }
private struct PINResult: Decodable { let valid: Bool }
private struct ErrorBody: Decodable { let code: String? }
