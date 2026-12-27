import Foundation
import Security

// Keep raw response bodies and credential-bearing request addresses out of user-facing errors.
public struct ServerError: LocalizedError, Sendable {
    public let status: Int
    public let code: String?
    public let retryAfter: TimeInterval?
    public let isSessionExpired: Bool
    public let message: String
    /// A capacity refusal while the server lowers another viewer to make room.
    public var makingRoom = false

    public var errorDescription: String? { message }
}

public final class ServerClient: Sendable {
    public let address: ServerAddress
    public var origin: URL { address.origin }
    var requiresMediaRelay: Bool { transport.trust != nil }
    private let transport: ServerTransportDelegate
    private let session: URLSession
    private let store: SessionStore

    #if targetEnvironment(simulator)
    /// The viewer, API, session store and player share one process-wide fixture mode.
    public static let syntheticAddress: ServerAddress? = SyntheticHousehold.enabled ? SyntheticHousehold.address : nil
    private let syntheticSend: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))?

    init(syntheticStore: SessionStore, fixtureAddress: ServerAddress = SyntheticHousehold.address,
         fixtureTrust: ServerTrust? = nil,
         syntheticSend: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        precondition(syntheticStore.synthetic && syntheticStore !== SessionStore.shared)
        precondition(syntheticStore.fixtureOrigin == fixtureAddress.origin)
        let transport = ServerTransportDelegate(address: fixtureAddress, trust: fixtureTrust)
        self.address = fixtureAddress
        self.transport = transport
        self.session = Self.makeSession(delegate: transport)
        self.store = syntheticStore
        self.syntheticSend = syntheticSend
    }
    #endif

    public init(address: ServerAddress, trust: ServerTrust? = nil) {
        self.address = address
        self.store = .shared
        let transport = ServerTransportDelegate(address: address, trust: trust)
        self.transport = transport
        self.session = Self.makeSession(delegate: transport)
        #if targetEnvironment(simulator)
        self.syntheticSend = nil
        #endif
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
        try await store.read(origin) != nil
    }

    public func clearSession() async throws {
        try await store.clear(origin)
    }

    public func authStatus() async throws -> AuthStatus {
        let previous = try await store.read(origin)
        let (data, response) = try await exchange(path: "/api/auth/status", cookie: previous)
        let status = try Self.decode(AuthStatus.self, data: data)
        guard status.authenticated else {
            if let previous { try await store.clear(origin, matching: previous) }
            return status
        }
        // A reply can validate only the cookie sent with its request.
        guard let previous else { throw ServerConnectionError.sessionUnavailable }
        let refresh = SessionCookie(response: response, origin: origin)
        let current: Bool
        if let refresh, refresh.name == previous.name, !refresh.isExpired, !refresh.value.isEmpty {
            current = try await store.write(refresh, origin: origin, replacing: previous)
        } else {
            current = try await store.read(origin) == previous
        }
        guard current else { throw ServerConnectionError.sessionUnavailable }
        return status
    }

    public func pairingServer() async throws -> PairingServer {
        let info = try await request(PairingServer.self, path: "/api/tv/server", useSession: false, timeout: 8)
        guard info.service == "alreadyon", info.protocolVersion == 1 else { throw ServerConnectionError.invalidResponse }
        return info
    }

    /// Account TV PINs have a different length from profile PINs.
    public static func validTVLogin(username: String, pin: String) -> Bool {
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (6...12).contains(pin.utf8.count) && pin.utf8.allSatisfy { (48...57).contains($0) }
    }

    public static func normalizedTVPIN(_ value: String) -> String {
        String(decoding: value.utf8.filter { (48...57).contains($0) }.prefix(12), as: UTF8.self)
    }

    public func signIn(username: String, pin: String) async throws -> AuthStatus {
        let previous = try await store.read(origin)
        let (data, response) = try await exchange(path: "/api/auth/tv-login", method: "POST",
                                                  body: TVLogin(username: username, pin: pin), cookie: nil)
        return try await acceptLogin(data, response: response, replacing: previous, store: store)
    }

    // The PIN request carries no old credentials. Only its own response can
    // establish a session, and a concurrent account change must win.
    func acceptLogin(_ data: Data, response: HTTPURLResponse, replacing previous: SessionCookie?,
                     store: SessionStore) async throws -> AuthStatus {
        let status = try Self.decode(AuthStatus.self, data: data)
        guard status.authenticated, !status.setupRequired,
              let cookie = SessionCookie(response: response, origin: origin),
              !cookie.isExpired, !cookie.value.isEmpty else { throw ServerConnectionError.sessionUnavailable }
        guard try await store.write(cookie, origin: origin, replacing: previous) else {
            throw ServerConnectionError.sessionUnavailable
        }
        return status
    }

    public func signOut() async throws {
        // Take the cookie before networking so the response cannot clear a later sign-in.
        guard let cookie = try await store.take(origin) else { return }
        _ = try await exchange(path: "/api/auth/logout", method: "POST", cookie: cookie, timeout: 5)
    }

    public func profiles() async throws -> [Profile] {
        try await request([Profile].self, path: "/api/profiles")
    }

    public func updateProfile(_ profileID: Int64, patch: ProfilePreferencesPatch) async throws -> Profile {
        try await request(Profile.self, path: "/api/profiles/\(profileID)", method: "PATCH", body: patch)
    }

    public func updateProfilePIN(_ profileID: Int64, pin: String?) async throws -> Profile {
        let cookie = try await store.read(origin)
        let path = "/api/profiles/\(profileID)"
        // Use the same account for the mutation and its readback even if the session changes in flight.
        if let pin {
            _ = try await exchange(path: "\(path)/pin", method: "PUT", body: PIN(pin: pin), cookie: cookie)
        } else {
            _ = try await exchange(path: "\(path)/pin", method: "DELETE", cookie: cookie)
        }
        let (data, _) = try await exchange(path: path, cookie: cookie)
        return try Self.decode(Profile.self, data: data)
    }

    public func uploadProfileIcon(_ profileID: Int64, data: Data) async throws -> Profile {
        let pngHeader: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
        guard data.starts(with: pngHeader) else { throw ServerConnectionError.invalidResponse }
        let boundary = "AlreadyOn-\(UUID().uuidString)"
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"avatar.png\"\r\nContent-Type: image/png\r\n\r\n".utf8)
        // The server limits the whole form, including its multipart framing, to one MiB.
        let ending = Data("\r\n--\(boundary)--\r\n".utf8)
        guard data.count <= 1_048_576 - body.count - ending.count else {
            throw ServerConnectionError.invalidResponse
        }
        body.append(data)
        body.append(ending)
        let cookie = try await store.read(origin)
        let path = "/api/profiles/\(profileID)/icon"
        var request = try apiRequest(path: path, method: "POST", accountCookie: cookie)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (response, _) = try await exchange(request, path: path, accountCookie: cookie)
        return try Self.decode(Profile.self, data: response)
    }

    public func profileIconData(_ path: String) async throws -> Data {
        guard Self.isUploadedProfileIcon(path) else { throw ServerConnectionError.invalidAddress }
        let data = try await requestData(path: path, timeout: 8)
        guard !data.isEmpty, data.count <= 1_048_576 else { throw ServerConnectionError.invalidResponse }
        return data
    }

    private static func isUploadedProfileIcon(_ path: String) -> Bool {
        // Accept only a server-generated filename on the connected origin.
        path.wholeMatch(of: #/\/profile-icons\/[1-9][0-9]*-[1-9][0-9]*\.(png|jpg|gif|webp)/#) != nil
    }

    public func unlock(_ profile: Profile, pin: String) async throws -> Bool {
        try await request(PINResult.self, path: "/api/profiles/\(profile.id)/verify-pin", method: "POST", body: PIN(pin: pin)).valid
    }

    public func guide(for profile: Profile) async throws -> [GuideChannel] {
        let lineup = try await request(
            [GuideChannel].self,
            path: "/api/guide",
            query: [URLQueryItem(name: "hours", value: "12"), URLQueryItem(name: "audienceTier", value: profile.guideAudienceTier)]
        )
        // SwiftUI row identity and playback selection both use channelId.
        guard Set(lineup.map(\.id)).count == lineup.count else { throw ServerConnectionError.invalidResponse }
        return lineup.sorted { ($0.number, $0.id) < ($1.number, $1.id) }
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
        let cookie = useSession ? try await store.read(origin) : nil
        let (data, _) = try await exchange(path: path, method: method, body: body, query: query,
                                           cookie: cookie, timeout: timeout)
        return data
    }

    func apiRequest(path: String, method: String, body: (any Encodable)? = nil,
                    query: [URLQueryItem] = [], accountCookie: SessionCookie?, timeout: TimeInterval? = nil) throws -> URLRequest {
        guard path.hasPrefix("/api/") || path == "/healthz" || (method == "GET" && Self.isUploadedProfileIcon(path)),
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
        return try await exchange(request, path: path, accountCookie: accountCookie)
    }

    private func exchange(_ request: URLRequest, path: String,
                          accountCookie: SessionCookie?) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await send(request)
        if !(200..<300).contains(response.statusCode) {
            let error = Self.failure(response, path: path, data: data)
            if error.isSessionExpired, let accountCookie,
               try await store.clear(origin, matching: accountCookie) == false {
                throw CancellationError()
            }
            throw error
        }
        guard data.count <= 8 * 1024 * 1024 else { throw ServerConnectionError.invalidResponse }
        return (data, response)
    }

    /// Scoped media requests share HTTPS verification and redirect restrictions
    /// with the API transport. Account credentials stay in the API client.
    public func mediaData(_ url: URL, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        guard address.contains(url), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.fragment == nil,
              parts.percentEncodedPath.wholeMatch(of: #/\/media\/[1-9][0-9]*\/(source|index\.m3u8|stream-[0-9]\.m3u8|segment-([0-9]-)?[0-9]{9}\.ts|subtitles\/-?[0-9]+)/#) != nil,
              parts.percentEncodedQuery?.wholeMatch(of: #/token=[A-Za-z0-9_-]+/#) != nil else {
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
            let result: (Data, URLResponse)
            #if targetEnvironment(simulator)
            // The ephemeral HTTPS fixture serves real media alongside its in-memory API.
            if let syntheticSend, !(address.host == "127.0.0.1" && request.url?.path.hasPrefix("/media/") == true) {
                let (data, response) = try await syntheticSend(request)
                result = (data, response)
            } else {
                result = try await session.data(for: request)
            }
            #else
            result = try await session.data(for: request)
            #endif
            let (data, response) = result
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
        let body = try? JSONDecoder().decode(ErrorBody.self, from: data)
        let code = body?.code
        // The Go API sends delay seconds. Reject malformed and non-finite
        // values before converting a peer-provided delay into a Duration.
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap { value -> TimeInterval? in
            guard value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = UInt(value) else { return nil }
            return TimeInterval(seconds)
        }
        // Logout carries an already-cleared credential, never the active session.
        let expires = path != "/api/auth/logout" && status == 401 &&
            response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() == "bearer"
        let message: String
        switch (status, code) {
        case (_, "server_starting"): message = "The server is starting. Try again shortly."
        case (_, "stream_limit"): message = "All streams for this account are in use."
        case (503, "stream_capacity"): message = "Server is at capacity"
        case (422, "server_capacity_measurement_unavailable"):
            message = "The server needs a capacity measurement for this conversion. Ask the owner to run the capacity test."
        case (422, "server_capacity_unsustainable"):
            message = "The server cannot sustain this quality. Choose a lower quality in Playback Options."
        case (_, "source_missing"), (_, "source_unavailable"): message = "This program’s source is unavailable."
        case (_, "playback_session_invalid"): message = "This playback session has ended. Try tuning again."
        case (_, "password_change_required"): message = "Change your password in the server’s web interface before signing in."
        case (401, _) where expires: message = "Your session expired. Sign in again."
        case (401, _) where path == "/api/auth/tv-login":
            message = "Check your username and this account’s TV PIN. Complete any required password change on the web."
        case (401, _) where path.hasSuffix("/verify-pin"): message = "Profile PIN was not accepted."
        case (403, _) where ["/api/tv/server", "/api/auth/tv-login"].contains(path):
            message = "TV pairing requires access from a local network approved by the server owner."
        case (404, _): message = "This profile or channel is unavailable."
        case (422, _): message = "This program cannot play on this device."
        case (429, _) where path.hasSuffix("/verify-pin"):
            if let retryAfter, (1...900).contains(retryAfter) {
                message = "Too many incorrect profile PINs. Try again in \(Int(retryAfter)) seconds."
            } else {
                message = "Too many incorrect profile PINs. Wait a moment and try again."
            }
        case (429, _): message = "Too many attempts. Wait a moment and try again."
        case (503, _): message = "The server is temporarily unavailable."
        default: message = "Server request failed (\(status))."
        }
        return ServerError(status: status, code: code, retryAfter: retryAfter, isSessionExpired: expires, message: message,
                           makingRoom: status == 503 && code == "stream_capacity" && body?.makingRoom == true)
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
private struct ErrorBody: Decodable { let code: String?; let makingRoom: Bool? }
