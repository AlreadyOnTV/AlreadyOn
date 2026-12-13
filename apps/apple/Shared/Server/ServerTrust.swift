import CryptoKit
import Foundation
import Security

// The trust endpoint publishes certificate material only. Compare the displayed
// fingerprint with the server's fingerprint before approving first-use trust.
public struct ServerTrust: Sendable {
    public let fingerprint: String
    public let certificatePEM: String
    private let anchor: Data

    public init(certificatePEM: String, fingerprint: String) throws {
        let expression = #/-----BEGIN CERTIFICATE-----([\s\S]+?)-----END CERTIFICATE-----/#
        let certificates = certificatePEM.matches(of: expression).compactMap { match in
            Data(base64Encoded: String(match.output.1.filter { !$0.isWhitespace }))
        }
        guard !certificates.isEmpty, certificates.count <= 8,
              certificates.allSatisfy({ SecCertificateCreateWithData(nil, $0 as CFData) != nil }),
              let anchor = certificates.first(where: { Self.digest($0) == fingerprint.lowercased() }) else {
            throw ServerConnectionError.invalidCertificate
        }
        self.certificatePEM = certificatePEM
        self.fingerprint = fingerprint.lowercased()
        self.anchor = anchor
    }

    func accepts(_ trust: SecTrust, host: String) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, anchor as CFData) else { return false }
        let subject = SecCertificateCopySubjectSummary(certificate).map { $0 as String }
        // Generated instance certificates can omit a LAN alias. Requiring
        // the accepted instance CA authenticates that origin after approval.
        let generated = subject?.hasPrefix("AlreadyOn private CA ") == true
        let policy = SecPolicyCreateSSL(true, generated ? nil : host as CFString)
        guard SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetPolicies(trust, policy) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    private static func digest(_ certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }
}

struct OfferedTrust: Decodable {
    let certificate: String
    let fingerprint: String
}

final class ServerTransportDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let address: ServerAddress
    let trust: ServerTrust?
    let bootstrap: Bool

    init(address: ServerAddress, trust: ServerTrust? = nil, bootstrap: Bool = false) {
        self.address = address
        self.trust = trust
        self.bootstrap = bootstrap
    }

    func accepts(_ challenge: SecTrust, host: String) -> Bool {
        guard ServerAddress.normalizedHost(host) == address.host else { return false }
        if let trust { return trust.accepts(challenge, host: host) }

        guard SecTrustSetPolicies(challenge, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess else {
            return false
        }
        return SecTrustEvaluateWithError(challenge, nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = space.serverTrust,
              ServerAddress.normalizedHost(space.host) == address.host,
              space.port == address.port else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if bootstrap || (trust != nil && accepts(serverTrust, host: space.host)) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else if trust == nil {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
