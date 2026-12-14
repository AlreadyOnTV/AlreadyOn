import Darwin
import Foundation

// Normalize user input once so the same HTTPS scheme, hostname and port scope credentials and trust.
public struct ServerAddress: Equatable, Sendable {
    public let origin: URL
    public let host: String
    public let port: Int

    public init(_ input: String) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0.isNewline }),
              !text.contains("\\"), !text.contains("%") else { throw ServerConnectionError.invalidAddress }

        let candidate: String
        if text.contains("://") {
            candidate = text
        } else if Self.isIPv6(text) {
            candidate = "https://[\(text)]"
        } else {
            candidate = "https://\(text)"
        }
        guard let parts = URLComponents(string: candidate),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              let parsedHost = parts.host else { throw ServerConnectionError.invalidAddress }

        let host = Self.normalizedHost(parsedHost)
        guard Self.validHost(host), let originRange = candidate.range(of: "://"),
              let enteredAuthority = candidate[originRange.upperBound...].split(separator: "/").first
        else { throw ServerConnectionError.invalidAddress }
        let portSuffixStart: Substring.Index?
        if enteredAuthority.hasPrefix("[") {
            guard let end = enteredAuthority.firstIndex(of: "]") else { throw ServerConnectionError.invalidAddress }
            let suffix = enteredAuthority.suffix(from: enteredAuthority.index(after: end))
            guard suffix.isEmpty || suffix.hasPrefix(":") else { throw ServerConnectionError.invalidAddress }
            portSuffixStart = suffix.firstIndex(of: ":")
        } else {
            portSuffixStart = enteredAuthority.firstIndex(of: ":")
        }
        let port: Int
        if let start = portSuffixStart {
            let digits = enteredAuthority.suffix(from: enteredAuthority.index(after: start))
            guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsedPort = Int(digits), (1...65_535).contains(parsedPort)
            else { throw ServerConnectionError.invalidAddress }
            port = parsedPort
        } else {
            port = 443
        }

        let authority = Self.isIPv6(host) ? "[\(host)]" : host
        let portSuffix = port == 443 ? "" : ":\(port)"
        guard let origin = URL(string: "https://\(authority)\(portSuffix)") else {
            throw ServerConnectionError.invalidAddress
        }
        self.host = host
        self.port = port
        self.origin = origin
    }

    public func contains(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil &&
            url.host.map(Self.normalizedHost) == host && (url.port ?? 443) == port
    }

    static func normalizedHost(_ host: String) -> String {
        host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    private static func validHost(_ host: String) -> Bool {
        if isIPv6(host) { return true }
        let dnsName = host.hasSuffix(".") ? String(host.dropLast()) : host
        return !dnsName.isEmpty && dnsName.utf8.count <= 253 && dnsName.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    private static func isIPv6(_ host: String) -> Bool {
        var address = in6_addr()
        return host.withCString { inet_pton(AF_INET6, $0, &address) == 1 }
    }
}

public enum ServerConnectionError: LocalizedError, Sendable {
    case invalidAddress, invalidResponse, invalidCertificate, pairingUnavailable, accountSetupRequired, sessionUnavailable, storageFailure

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter an HTTPS hostname or IP address and optional port."
        case .invalidResponse: "The server returned an unexpected response."
        case .invalidCertificate: "The server could not be verified. Check its HTTPS certificate and address."
        case .pairingUnavailable: "Set a TV PIN in the server’s web settings. This device must be on a network approved for TV pairing by the server owner."
        case .accountSetupRequired: "Set up the owner account in the server’s web interface first."
        case .sessionUnavailable: "The server did not issue a session. Try signing in again."
        case .storageFailure: "The session could not be saved to this device’s Keychain."
        }
    }

    public static func isCertificateFailure(_ error: Error) -> Bool {
        if let failure = error as? Self, case .invalidCertificate = failure { return true }
        guard let error = error as? URLError else { return false }
        return [.serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code)
    }
}
