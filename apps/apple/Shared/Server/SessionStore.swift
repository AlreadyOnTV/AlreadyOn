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
        guard let header = response.value(forHTTPHeaderField: "Set-Cookie"),
              !header.split(separator: ";").dropFirst().contains(where: { attribute in
                  let name = attribute.split(separator: "=", maxSplits: 1).first ?? ""
                  return name.trimmingCharacters(in: .whitespaces).lowercased() == "domain"
              }),
              let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: origin).first,
              cookie.name.hasPrefix("alreadyon_"), cookie.path == "/", cookie.isSecure, cookie.isHTTPOnly,
              ServerAddress.normalizedHost(cookie.domain) == origin.host.map(ServerAddress.normalizedHost) else { return nil }
        name = cookie.name
        value = cookie.value
        expires = cookie.expiresDate
    }
}

actor SessionStore {
    static let shared = SessionStore()
    private let service = "org.alreadyontv.account-session"
    #if targetEnvironment(simulator)
    private let synthetic: Bool
    private var fixtureCookie: SessionCookie?

    init(synthetic: Bool = false) {
        self.synthetic = synthetic || SyntheticHousehold.enabled
    }

    // Fixture mode isolates the entire store from the simulator's Keychain.
    private func requireFixtureOrigin(_ origin: URL) throws {
        guard origin == SyntheticHousehold.origin else { throw ServerConnectionError.invalidAddress }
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

    func write(_ cookie: SessionCookie, origin: URL, replacing previous: SessionCookie?) throws {
        guard try read(origin) == previous else { return }
        if cookie.isExpired || cookie.value.isEmpty {
            try clear(origin)
            return
        }
        #if targetEnvironment(simulator)
        if synthetic {
            fixtureCookie = cookie
            return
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
    }

    func clear(_ origin: URL, matching cookie: SessionCookie) throws {
        if try read(origin) == cookie { try clear(origin) }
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
