#if targetEnvironment(simulator)
import Foundation

extension ServerClient {
    /// Simulate a cold launch with a saved credential without accessing Keychain.
    public static func seedSyntheticSession() async throws {
        let origin = SyntheticHousehold.origin
        guard SyntheticHousehold.enabled,
              let reply = HTTPURLResponse(url: origin, statusCode: 200, httpVersion: nil,
                  headerFields: ["Set-Cookie": SyntheticHousehold.savedCookie + "; Path=/; Secure; HttpOnly"]),
              let cookie = SessionCookie(response: reply, origin: origin) else {
            throw ServerConnectionError.invalidResponse
        }
        try await SessionStore.shared.write(cookie, origin: origin, replacing: nil)
    }
}

// Intercept every fixture request, including unknown routes. No test can fall
// through to a real server. The CI video is generated only for simulator jobs.
final class SyntheticHousehold: URLProtocol {
    static let savedCookie = "alreadyon_0123456789abcdef0123456789abcdef=fixture-saved"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var savedSessionValidated = false
    private nonisolated(unsafe) static var guideRequested = false

    // In the access-change journey the owner lowers the tier after the first guide.
    private static func familyTier(requestingGuide: Bool = false) -> String {
        lock.lock()
        defer { lock.unlock() }
        if requestingGuide { guideRequested = true }
        return guideRequested && ProcessInfo.processInfo.arguments.contains("-SyntheticTierChange") ? "teen" : "adult"
    }

    // Reject protected calls made before validation, after revocation or after logout.
    private static func savedSessionAllowed(path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let arguments = ProcessInfo.processInfo.arguments
        if path == "/api/auth/status" {
            validations += 1
            savedSessionValidated = !arguments.contains("-SyntheticRevokedSession")
        } else if path == "/api/playback/status" && arguments.contains("-SyntheticPlaybackRevocation") {
            savedSessionValidated = false
        } else if path == "/api/auth/logout" {
            savedSessionValidated = false
        }
        return savedSessionValidated
    }

    private nonisolated(unsafe) static var capacityPending = ProcessInfo.processInfo.arguments.contains("-SyntheticCapacity")

    private static func consumeCapacityFailure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let pending = capacityPending
        capacityPending = false
        return pending
    }

    private static let rotationJourney = ProcessInfo.processInfo.arguments.contains("-SyntheticRotation")
    private static let resumeJourney = ProcessInfo.processInfo.arguments.contains("-SyntheticResume")
    private nonisolated(unsafe) static var offlineGuide = ProcessInfo.processInfo.arguments.contains("-SyntheticOfflineGuide")

    // Only the first guide request fails. Retry must reuse the signed-in account.
    private static func consumeGuideFailure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let pending = offlineGuide
        offlineGuide = false
        return pending
    }

    private static let settingsJourney = ProcessInfo.processInfo.arguments.contains("-SyntheticSettings")
    private nonisolated(unsafe) static var hasManagedProfile = false
    private nonisolated(unsafe) static var validations = 0
    private nonisolated(unsafe) static var profileCheck = 0
    private nonisolated(unsafe) static var guideCheck = 0
    private nonisolated(unsafe) static var grants = 0
    private nonisolated(unsafe) static var activeLease = false

    // Spare profile for the Settings journey, reset with the fixture process.
    private static func managedProfile(present: Bool? = nil) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        if let present { hasManagedProfile = present }
        guard hasManagedProfile else { return nil }
        return ["id": 3, "name": "Patio", "role": "viewer", "audienceTier": "adult", "hasPin": false]
    }

    // Expose a new title only after a fresh session, profile and guide.
    // Simulate one outage during the first return from the background.
    private static func checkedGuide(profiles: Bool = false) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if profiles { profileCheck = validations }
        else if profileCheck == validations { guideCheck = validations }
        return guideCheck
    }

    private static func lifecycleLease(method: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if method == "DELETE" {
            activeLease = false
            return true
        }
        guard method == "POST", !activeLease else { return false }
        if rotationJourney {
            // Only preview and Rejoin Live may acquire streams.
            guard grants < 2 else { return false }
        } else {
            // Launch, successful retry after the outage, then explicit rejoin.
            let expected = [1, 3, 4]
            guard grants < expected.count, guideCheck == expected[grants] else { return false }
        }
        grants += 1
        activeLease = true
        return true
    }

    private static let longGuide = ProcessInfo.processInfo.arguments.contains("-SyntheticLongGuide")
    private static let trackJourney = ProcessInfo.processInfo.arguments.contains("-SyntheticTracks")
    private nonisolated(unsafe) static var activeAudio = 1

    // Status requests renew the chosen track without resending the tune body.
    private static func trackIndex(tune: [String: Any]?) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if let tune {
            if tune["audioTrackIndex"] == nil && tune["audioMediaFileId"] == nil {
                activeAudio = 1
            } else {
                guard let index = tune["audioTrackIndex"] as? Int, [1, 7].contains(index),
                      tune["audioMediaFileId"] as? Int == 8181 else { return nil }
                activeAudio = index
            }
        }
        return activeAudio
    }

    static let enabled = ProcessInfo.processInfo.arguments.contains("-SyntheticHousehold")
    static let address = try! ServerAddress("fixture.alreadyon.test")
    static let origin = address.origin

    // AVFoundation does not use the API session's URLProtocol. Never let it
    // fall back to a network request when the generated resource is missing.
    static func mediaURL(for url: URL, resource: URL?) throws -> URL {
        guard address.contains(url), let resource, resource.isFileURL,
              resource.host?.isEmpty != false else { throw ServerConnectionError.invalidResponse }
        return resource
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, Self.address.contains(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        var headers = ["Content-Type": "application/json"]
        func send(_ object: Any, status: Int = 200) {
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        // URLSession can move the request body into a stream before invoking
        // the protocol. Validate the real encoded body in either representation.
        func body() -> [String: Any] {
            var payload = request.httpBody ?? Data()
            if payload.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while payload.count < 65_536 {
                    let count = stream.read(&buffer, maxLength: 4096)
                    if count <= 0 { break }
                    payload.append(contentsOf: buffer.prefix(count))
                }
            }
            return (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]
        }
        let cookie = "alreadyon_0123456789abcdef0123456789abcdef=fixture-session"
        let path = url.path
        let supplied = request.value(forHTTPHeaderField: "Cookie")
        let session = supplied == cookie || (supplied == Self.savedCookie && Self.savedSessionAllowed(path: path))
        let sparseGuide = ProcessInfo.processInfo.arguments.contains("-SyntheticSparseGuide")
        let now = Date()
        let format = ISO8601DateFormatter()
        func stamp(_ delta: Double) -> String { format.string(from: now.addingTimeInterval(delta)) }
        if request.httpMethod != "GET", request.value(forHTTPHeaderField: "Origin") != Self.origin.absoluteString {
            return send(["error": "Expected origin"], status: 403)
        }
        switch path {
        case "/api/tv/server":
            return send(["name": "Household", "service": "alreadyon", "protocol": 1, "pairingEnabled": true])
        case "/api/auth/tv-login":
            let login = body()
            guard login["username"] as? String == "viewer", login["pin"] as? String == "123456",
                  supplied == nil else { return send(["error": "Invalid credentials"], status: 401) }
            headers["Set-Cookie"] = cookie + "; Path=/; Expires=Fri, 31 Dec 9999 23:59:59 GMT; HttpOnly; Secure; SameSite=Lax"
            return send(["authenticated": true, "setupRequired": false, "username": "viewer"])
        case "/api/auth/status":
            return send(["authenticated": session, "setupRequired": false, "username": "viewer"])
        case "/media/101/subtitles/-12", "/media/101/subtitles/4":
            // A caption fetch has no management cookie. Only grant this
            // fixture's cues after the file-specific Spanish audio retune.
            guard Self.trackJourney, Self.trackIndex(tune: nil) == 7,
                  request.httpMethod == "GET", url.query == "token=fixture-token",
                  supplied == nil, request.value(forHTTPHeaderField: "Authorization") == nil
            else { return send(["error": "Unexpected subtitle scope"], status: 403) }
            let text = path.hasSuffix("/-12") ? "English sidecar" : "Embedded Spanish"
            return send(["cues": [["s": 0, "e": 180, "t": text]]])
        default: break
        }
        if path == "/api/auth/logout" { return send([String: String](), status: 204) }
        guard session else {
            headers["WWW-Authenticate"] = "Bearer"
            return send(["error": "sign in required"], status: 401)
        }
        switch path {
        case "/api/profiles":
            if request.httpMethod == "POST", Self.settingsJourney {
                let fields = body()
                guard fields["name"] as? String == "Patio", fields["role"] as? String == "viewer",
                      fields["audienceTier"] as? String == "adult",
                      let created = Self.managedProfile(present: true) else {
                    return send(["error": "Unexpected profile details"], status: 400)
                }
                return send(created, status: 201)
            }
            guard request.httpMethod == "GET" else { return send(["error": "Unsupported method"], status: 405) }
            if ProcessInfo.processInfo.arguments.contains("-SyntheticCertificateFailure") {
                client?.urlProtocol(self, didFailWithError: URLError(.serverCertificateUntrusted))
                return
            }
            _ = Self.checkedGuide(profiles: true)
            var family: [String: Any] = ["id": 1, "name": "Family", "role": "admin",
                                         "audienceTier": Self.familyTier(), "hasPin": false]
            if Self.trackJourney {
                family["subtitleMode"] = "other_audio"
                family["subtitleLanguage"] = "en"
            }
            if Self.longGuide { family["lastWatchedChannelId"] = 130 }
            if sparseGuide { family["lastWatchedChannelId"] = 102 }
            var profiles = [family,
                            ["id": 2, "name": "Guest", "role": "viewer", "audienceTier": "teen", "hasPin": true,
                             "guideTimeFormat": "24h", "audioLanguage": "es", "lastWatchedChannelId": 101]]
            if let created = Self.managedProfile() { profiles.append(created) }
            send(profiles)
        case "/api/profiles/3" where Self.settingsJourney && request.httpMethod == "DELETE":
            _ = Self.managedProfile(present: false)
            send([String: String](), status: 204)
        case "/api/profiles/2/verify-pin":
            let valid = body()["pin"] as? String == "1234"
            send(["valid": valid], status: valid ? 200 : 401)
        case "/api/guide":
            let check = Self.checkedGuide()
            if Self.consumeGuideFailure() || (Self.resumeJourney && check == 2) {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            _ = Self.familyTier(requestingGuide: true)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let tier = query?.first { $0.name == "audienceTier" }?.value
            if tier == "adult", ProcessInfo.processInfo.arguments.contains("-SyntheticGuideRollover") {
                // Anchor the transition to guide loading, independent of simulator
                // startup. All three programs arrive in a single response.
                let programs: [[String: Any]] = [
                    ["mediaFileId": 101, "kind": "program", "title": "Sunrise",
                     "startsAt": stamp(-30), "endsAt": stamp(9)],
                    ["mediaFileId": 201, "kind": "program", "title": "Daybreak",
                     "startsAt": stamp(9), "endsAt": stamp(900)],
                    ["mediaFileId": 301, "kind": "program", "title": "Morning news",
                     "startsAt": stamp(900), "endsAt": stamp(1800)]
                ]
                return send([["channelId": 101, "number": 101, "name": "Local", "programs": programs]])
            }
            if sparseGuide {
                guard request.httpMethod == "GET", tier == "adult",
                      query?.first(where: { $0.name == "hours" })?.value == "12"
                else { return send(["error": "Expected a 12-hour family guide"], status: 400) }
                // The remembered channel returns after eight hours. Neither response
                // order nor channel IDs match the order of the displayed numbers.
                let rows: [[String: Any]] = [
                    ["channelId": 103, "number": 203, "name": "Standby", "programs": []],
                    ["channelId": 101, "number": 202, "name": "Live",
                     "programs": [["mediaFileId": 101, "kind": "program", "title": "Live show",
                                   "startsAt": stamp(-30), "endsAt": stamp(1200)]]],
                    ["channelId": 102, "number": 201, "name": "Premieres",
                     "programs": [["mediaFileId": 102, "kind": "program", "title": "First light",
                                   "startsAt": stamp(8 * 3600), "endsAt": stamp(9 * 3600)]]]
                ]
                return send(rows)
            }
            if Self.longGuide && tier == "adult" {
                // The next live row is deliberately beyond the viewport.
                // Make channel IDs distinct from the displayed numbers.
                let rows: [[String: Any]] = (101...160).map { id in
                    let programs: [[String: Any]] = (131...147).contains(id) ? [] : [
                        ["mediaFileId": id, "kind": "program", "title": "Test show \(id)",
                         "startsAt": stamp(-30), "endsAt": stamp(1200)]
                    ]
                    return ["channelId": id, "number": id + 100, "name": "Channel \(id)", "programs": programs]
                }
                return send(rows)
            }
            let visible: [Int]
            switch tier {
            case "adult": visible = [101, 102, 103]
            case "teen": visible = [103]
            case "young_child": visible = []
            default: return send(["error": "Missing profile filter"], status: 400)
            }
            let suffix = Self.resumeJourney && check >= 3 ? (check == 3 ? " resumed" : " paused return") : ""
            let rows: [[String: Any]] = visible.map { channel in
                let title = Self.settingsJourney && check > 1 ? "Reconnected" : "Test show \(channel)"
                return ["channelId": channel, "number": channel, "name": "Channel \(channel)\(suffix)",
                 "programs": [["mediaFileId": channel, "kind": "program", "title": title,
                               "startsAt": stamp(-30), "endsAt": stamp(1200)]]]
            }
            send(rows)
        case "/api/playback/sessions":
            if (Self.rotationJourney || Self.resumeJourney) && !Self.lifecycleLease(method: request.httpMethod) {
                return send(["error": "Unexpected lifecycle lease"], status: 400)
            }
            if request.httpMethod == "DELETE" { send([String: String](), status: 204) }
            else if Self.consumeCapacityFailure() {
                send(["code": "stream_limit"], status: 429)
            } else { send(["token": "fixture-token"]) }
        case "/api/playback/activity":
            let activity = body()
            guard let viewer = activity["viewerId"] as? String, UUID(uuidString: viewer) != nil,
                  request.httpMethod == "DELETE" || activity["token"] as? String == "fixture-token" else {
                return send(["error": "Invalid activity"], status: 400)
            }
            send([String: String](), status: 204)
        case "/api/channels/101/tune", "/api/channels/102/tune", "/api/channels/103/tune", "/api/playback/status",
             "/api/channels/130/tune" where Self.longGuide, "/api/channels/148/tune" where Self.longGuide:
            let tune = body()
            guard tune["token"] as? String == "fixture-token" else {
                return send(["error": "Invalid scope"], status: 401)
            }
            let channel: Int
            if path == "/api/playback/status", let id = tune["channelId"] as? Int {
                channel = id
            } else {
                // Check the actual serialized tune request before handing the
                // simulator its local MP4. A status renewal has no report.
                #if os(tvOS)
                let expectedKind = "tv", start = 720
                #else
                let expectedKind = "phone", start = 480
                #endif
                guard let caps = tune["capabilities"] as? [String: Any],
                      caps["clientKind"] as? String == expectedKind,
                      let height = tune["maxHeight"] as? Int,
                      (caps["autoMaxHeight"] as? Int) == (height == 0 ? start : nil),
                      let videos = caps["video"] as? [[String: Any]], !videos.isEmpty,
                      videos.allSatisfy({ $0["codec"] as? String == "h264" }),
                      let audio = caps["audio"] as? [[String: Any]],
                      audio.first?["codec"] as? String == "aac" else {
                    return send(["error": "Unexpected playback capabilities"], status: 400)
                }
                guard let id = Int(path.split(separator: "/")[2]),
                      let profile = tune["profileId"] as? Int, let language = tune["audioLanguage"] as? String,
                      (profile == 1 && language == "en") || (profile == 2 && language == "es" && id == 103)
                else { return send(["error": "Unexpected profile or audio choice"], status: 400) }
                channel = id
            }
            var stream: [String: Any] = [
                "url": "https://fixture.alreadyon.test/media/\(channel)/source?token=fixture-token",
                "ready": true, "plan": ["mode": "direct"], "serverTime": stamp(0),
                "entryStartsAt": stamp(-9), "entryEndsAt": stamp(8), "mediaFileId": channel,
                "presentationDelaySeconds": 8, "sourceOffsetSeconds": 0, "streamOffsetSeconds": 0,
                "sourceHeight": 180, "details": ["sourceVideo": ["width": 320, "height": 180]]
            ]
            if Self.rotationJourney || Self.resumeJourney || Self.settingsJourney { stream["entryEndsAt"] = stamp(180) }
            if Self.trackJourney {
                guard channel == 101, let index = Self.trackIndex(tune: path == "/api/playback/status" ? nil : tune)
                else { return send(["error": "Unexpected audio track or media file"], status: 400) }
                stream["entryEndsAt"] = stamp(180)
                stream["mediaFileId"] = 8181
                stream["plan"] = ["mode": "direct", "audioTrackIndex": index] as [String: Any]
                stream["audioTracks"] = [
                    ["index": 1, "language": "eng", "codec": "aac"],
                    ["index": 7, "language": "spa", "codec": "aac"]
                ] as [[String: Any]]
                stream["subtitles"] = [
                    ["index": -12, "language": "eng", "title": "Sidecar"],
                    ["index": 4, "language": "spa", "title": "Embedded"]
                ] as [[String: Any]]
            }
            send(stream)
        default: send(["error": "Unknown test endpoint"], status: 404)
        }
    }
}
#endif
