import Foundation
import Security

// Store only the exact-origin, Secure, HttpOnly AlreadyOn account cookie.
struct SessionCookie: Codable, Equatable, Sendable {
    let name: String
    let value: String
    let expires: Date?

    var isExpired: Bool { expires.map { $0 <= Date() } ?? false }
    var headerValue: String { "\(name)=\(value)" }

    init?(response: HTTPURLResponse, origin: URL) {
        guard let address = try? ServerAddress(origin.absoluteString), let url = response.url, address.contains(url),
              let header = response.value(forHTTPHeaderField: "Set-Cookie"),
              header.utf8.allSatisfy({ $0 == 9 || (0x20...0x7E).contains($0) }) else { return nil }

        let fields = header.split(separator: ";")
        guard let first = fields.first else { return nil }
        let pair = first.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let prefix = "alreadyon_"
        guard pair.count == 2, pair[0].hasPrefix(prefix) else { return nil }
        let suffix = pair[0].dropFirst(prefix.count).utf8
        guard suffix.count == 32, suffix.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              pair[1].utf8.allSatisfy(Self.isCookieOctet) else { return nil }

        var attributes = Set<String>()
        var absoluteExpiry: Date?
        var maxAge: Int?
        for field in fields.dropFirst() {
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let attribute = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
            guard !key.isEmpty, !key.contains(","), attributes.insert(key).inserted else { return nil }
            switch key {
            case "path":
                guard attribute == "/" else { return nil }
            case "secure", "httponly":
                guard attribute == nil else { return nil }
            case "domain":
                return nil
            case "max-age":
                guard let attribute, !attribute.hasPrefix("+"), let seconds = Int(attribute) else { return nil }
                maxAge = seconds
            case "expires":
                guard let attribute, let date = Self.httpDate(attribute) else { return nil }
                absoluteExpiry = date
            default:
                // An Expires date can contain a comma. Combined Set-Cookie header values are ambiguous.
                guard attribute?.contains(",") != true else { return nil }
            }
        }
        guard attributes.isSuperset(of: ["path", "secure", "httponly"]) else { return nil }

        let now = Date()
        let deadline = maxAge.map { now.addingTimeInterval(TimeInterval(max(0, $0))) } ?? absoluteExpiry
        // A blank value can only represent explicit deletion.
        guard !pair[1].isEmpty || deadline.map({ $0 <= now }) == true else { return nil }
        name = String(pair[0])
        value = String(pair[1])
        expires = deadline
    }

    private static func isCookieOctet(_ byte: UInt8) -> Bool {
        // RFC 6265 excludes whitespace, quotes, commas, semicolons and backslashes.
        switch byte {
        case 0x21, 0x23...0x2B, 0x2D...0x3A, 0x3C...0x5B, 0x5D...0x7E: true
        default: false
        }
    }

    private static func httpDate(_ value: String) -> Date? {
        // Go emits IMF-fixdate, including year 9999 for durable native sessions.
        guard value.utf8.count == 29, value.hasSuffix(" GMT") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }
}

actor SessionStore {
    static let shared = SessionStore()
    private let service = "org.alreadyontv.account-session"
    #if targetEnvironment(simulator)
    nonisolated let synthetic: Bool
    nonisolated let fixtureOrigin: URL
    private var fixtureCookie: SessionCookie?

    init(synthetic: Bool = false, fixtureAddress: ServerAddress = SyntheticHousehold.address) {
        precondition(fixtureAddress == SyntheticHousehold.address || (synthetic && fixtureAddress.host == "127.0.0.1"))
        self.synthetic = synthetic || SyntheticHousehold.enabled
        self.fixtureOrigin = fixtureAddress.origin
    }

    // Fixture mode isolates the entire store from the simulator's Keychain.
    private func requireFixtureOrigin(_ origin: URL) throws {
        guard origin == fixtureOrigin else { throw ServerConnectionError.invalidAddress }
    }
    #endif

    func read(_ origin: URL) throws -> SessionCookie? {
        #if targetEnvironment(simulator)
        if synthetic {
            try requireFixtureOrigin(origin)
            if let cookie = fixtureCookie, cookie.isExpired || cookie.value.isEmpty { fixtureCookie = nil }
            return fixtureCookie
        }
        #endif
        var query = lookup(origin)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw ServerConnectionError.storageFailure }
        guard let cookie = try? JSONDecoder().decode(SessionCookie.self, from: data),
              !cookie.isExpired, !cookie.value.isEmpty else {
            try clear(origin)
            return nil
        }
        return cookie
    }

    @discardableResult
    func write(_ cookie: SessionCookie, origin: URL, replacing previous: SessionCookie?) throws -> Bool {
        guard try read(origin) == previous else { return false }
        if cookie.isExpired || cookie.value.isEmpty {
            try clear(origin)
            return false
        }
        #if targetEnvironment(simulator)
        if synthetic {
            fixtureCookie = cookie
            return true
        }
        #endif
        let attributes = lookup(origin)
        let data = try JSONEncoder().encode(cookie)
        let changes = [kSecValueData as String: data]
        let status = SecItemUpdate(attributes as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = attributes
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ServerConnectionError.storageFailure }
        } else if status != errSecSuccess {
            throw ServerConnectionError.storageFailure
        }
        return true
    }

    // False means a different session is already active for this origin.
    @discardableResult
    func clear(_ origin: URL, matching cookie: SessionCookie) throws -> Bool {
        guard let current = try read(origin) else { return true }
        guard current == cookie else { return false }
        try clear(origin)
        return true
    }

    func take(_ origin: URL) throws -> SessionCookie? {
        guard let cookie = try read(origin) else { return nil }
        try clear(origin)
        return cookie
    }

    func clear(_ origin: URL) throws {
        #if targetEnvironment(simulator)
        if synthetic {
            try requireFixtureOrigin(origin)
            fixtureCookie = nil
            return
        }
        #endif
        let status = SecItemDelete(lookup(origin) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ServerConnectionError.storageFailure }
    }

    private func lookup(_ origin: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: origin.absoluteString]
    }
}
