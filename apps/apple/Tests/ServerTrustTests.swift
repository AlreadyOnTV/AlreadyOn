#if targetEnvironment(simulator)
import CryptoKit
import Foundation
import Security
import XCTest
@testable import AlreadyOnCore

final class ServerTrustTests: XCTestCase {
    private let hostname = "media.test"
    private let alias = "alias.test"

    func testSystemTrustRejectsPrivateCAUntilTheInstanceIsApproved() throws {
        let address = try ServerAddress(hostname)
        let system = ServerTransportDelegate(address: address)
        let approved = ServerTransportDelegate(address: address, trust: try pin("generated"))

        XCTAssertFalse(system.accepts(try challenge("leaf", issuer: "generated"), host: hostname))
        XCTAssertTrue(approved.accepts(try challenge("leaf", issuer: "generated"), host: hostname))
    }

    func testSavedPinAcceptsRenewedLeafAndRequiresApprovalForReplacementCA() throws {
        let address = try ServerAddress(hostname)
        let saved = ServerTransportDelegate(address: address, trust: try pin("generated"))
        let replacement = ServerTransportDelegate(address: address, trust: try pin("rotated"))

        XCTAssertTrue(saved.accepts(try challenge("renewed", issuer: "generated"), host: hostname))
        XCTAssertFalse(saved.accepts(try challenge("rotatedLeaf", issuer: "rotated"), host: hostname))
        XCTAssertTrue(replacement.accepts(try challenge("rotatedLeaf", issuer: "rotated"), host: hostname))
        XCTAssertFalse(replacement.accepts(try challenge("leaf", issuer: "generated"), host: hostname))
    }

    func testGeneratedPinAllowsTheConfiguredAliasOnly() throws {
        let address = try ServerAddress(alias)
        let delegate = ServerTransportDelegate(address: address, trust: try pin("generated"))

        XCTAssertTrue(delegate.accepts(try challenge("leaf", issuer: "generated"), host: alias))
        XCTAssertFalse(delegate.accepts(try challenge("leaf", issuer: "generated"), host: hostname))
    }

    func testCustomPinRequiresTheCertificateHostname() throws {
        let approved = try pin("custom")
        let named = ServerTransportDelegate(address: try ServerAddress(hostname), trust: approved)
        let aliased = ServerTransportDelegate(address: try ServerAddress(alias), trust: approved)

        XCTAssertTrue(named.accepts(try challenge("customLeaf", issuer: "custom"), host: hostname))
        XCTAssertFalse(aliased.accepts(try challenge("customLeaf", issuer: "custom"), host: alias))
    }

    func testOfferRejectsFingerprintForADifferentCA() throws {
        let otherFingerprint = try pin("rotated").fingerprint
        XCTAssertThrowsError(try pin("generated", fingerprint: otherFingerprint)) { error in
            guard let failure = error as? ServerConnectionError, case .invalidCertificate = failure else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testSavedTrustRequiresBothFieldsAndNormalizesFingerprint() throws {
        let ca = try pin("generated")
        XCTAssertNil(try ServerTrust.saved(certificatePEM: nil, fingerprint: nil))
        XCTAssertThrowsError(try ServerTrust.saved(certificatePEM: nil, fingerprint: ca.fingerprint))
        XCTAssertThrowsError(try ServerTrust.saved(certificatePEM: ca.certificatePEM, fingerprint: nil))
        let saved = try ServerTrust.saved(certificatePEM: ca.certificatePEM, fingerprint: ca.fingerprint.uppercased())
        XCTAssertEqual(saved?.fingerprint, ca.fingerprint)
    }

    func testBundleRejectsUnrelatedTextAndMalformedBlocks() throws {
        let ca = try pin("generated")
        let other = try pin("custom")
        let chain = other.certificatePEM + "\n" + ca.certificatePEM
        XCTAssertNoThrow(try ServerTrust(certificatePEM: chain, fingerprint: ca.fingerprint))
        for extra in ["unexpected text", "-----BEGIN CERTIFICATE-----broken-----END CERTIFICATE-----"] {
            XCTAssertThrowsError(try ServerTrust(certificatePEM: chain + extra, fingerprint: ca.fingerprint))
        }
    }

    func testExpiredLeafIsRejectedEvenWithAnApprovedCA() throws {
        let trust = try challenge("leaf", issuer: "generated")
        let afterExpiry = Date().addingTimeInterval(60 * 86_400)
        XCTAssertEqual(SecTrustSetVerifyDate(trust, afterExpiry as CFDate), errSecSuccess)
        let approved = try pin("generated")
        XCTAssertFalse(approved.accepts(trust, host: hostname))
    }

    private func pin(_ name: String, fingerprint: String? = nil) throws -> ServerTrust {
        let data = try certificateData(name)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let pem = """
            -----BEGIN CERTIFICATE-----
            \(data.base64EncodedString(options: .lineLength64Characters))
            -----END CERTIFICATE-----
            """
        return try ServerTrust(certificatePEM: pem, fingerprint: fingerprint ?? digest)
    }

    private func challenge(_ leaf: String, issuer: String) throws -> SecTrust {
        let certificates = try [leaf, issuer].map { name in
            let data = try certificateData(name)
            return try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData), "Invalid \(name).der")
        }
        var challenge: SecTrust?
        let status = SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &challenge)
        XCTAssertEqual(status, errSecSuccess)
        let trust = try XCTUnwrap(challenge)
        XCTAssertEqual(SecTrustSetNetworkFetchAllowed(trust, false), errSecSuccess)
        return trust
    }

    private func certificateData(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "der"), "Missing \(name).der")
        return try Data(contentsOf: url)
    }
}
#endif
