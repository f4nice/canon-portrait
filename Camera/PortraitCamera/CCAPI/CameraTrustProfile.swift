#if canImport(Security)
import Foundation
import Security

/// A public CA provisioned over the paired Mac connection into this app's sandbox.
struct CameraTrustProfile: Decodable {
    let origin: URL
    let certificate: Data

    static func load() throws -> CameraTrustProfile? {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: false)
        let file = directory.appendingPathComponent("camera-https.json")
        let bytes: Data
        do {
            bytes = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard bytes.count <= 48 * 1024, let profile = try? JSONDecoder().decode(Self.self, from: bytes),
              profile.origin.scheme?.lowercased() == "https", profile.origin.host?.isEmpty == false,
              profile.origin.user == nil, profile.origin.password == nil,
              profile.origin.path.isEmpty || profile.origin.path == "/",
              profile.origin.query == nil, profile.origin.fragment == nil,
              (1...65535).contains(profile.origin.port ?? 443),
              profile.certificate.count <= 32768,
              SecCertificateCreateWithData(nil, profile.certificate as CFData) != nil else {
            throw CCAPIError.cameraCertificate
        }
        return profile
    }

    func matches(host: String, port: Int) -> Bool {
        origin.host?.lowercased() == host.lowercased() && (origin.port ?? 443) == port
    }

    func accepts(_ trust: SecTrust, host: String, port: Int, rejected: (Int) -> Void = { _ in }) -> Bool {
        guard matches(host: host, port: port),
              let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            if let error { rejected(CFErrorGetCode(error)) }
            return false
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count >= 2, let last = chain.last else { return false }
        return (SecCertificateCopyData(last) as Data) == certificate
    }
}
#endif
