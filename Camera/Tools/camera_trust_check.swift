import Foundation
import Security

@main
struct CameraTrustCheck {
    @MainActor static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func certificate(_ name: String) throws -> Data {
            try Data(contentsOf: directory.appendingPathComponent(name + ".der"))
        }
        let host = "192.0.2.44"
        let origin = URL(string: "https://" + host)!
        let root = try certificate("root")
        let leaf = try certificate("leaf")
        let suite = "camera.fixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func verify(_ presented: Data, anchor: Data, expectedHost: String = "192.0.2.44",
                    port: Int = 443, verifyDate: Date? = nil, verifiedLeaf: String? = nil) throws {
            let cert = SecCertificateCreateWithData(nil, presented as CFData)!
            var candidate: SecTrust?
            precondition(SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &candidate) == errSecSuccess)
            let trust = candidate!
            if let verifyDate { precondition(SecTrustSetVerifyDate(trust, verifyDate as CFDate) == errSecSuccess) }
            let profile = CameraTrustProfile(origin: origin, certificate: anchor, verifiedLeafSHA256: verifiedLeaf)
            try profile.verify(trust, host: expectedHost, port: port, defaults: defaults)
        }
        func confirmFirst(_ presented: Data, verifiedLeaf: String? = nil) throws {
            do {
                try verify(presented, anchor: root, verifiedLeaf: verifiedLeaf)
                preconditionFailure("First connection requires explicit confirmation")
            } catch CameraPairingFailure.confirmation(let pin) {
                precondition(pin.fingerprint == CameraPeerPin.sha256(presented))
                try pin.confirm(in: defaults)
            }
            try verify(presented, anchor: root, verifiedLeaf: verifiedLeaf)
        }
        try confirmFirst(leaf)
        precondition((try? verify(leaf, anchor: root, port: 8443)) == nil)
        precondition((try? verify(leaf, anchor: root, expectedHost: "192.0.2.45")) == nil)
        let wrongName = try certificate("wrong-name")
        let unrelated = try certificate("other")
        precondition((try? verify(leaf, anchor: unrelated)) == nil)
        precondition((try? verify(leaf, anchor: leaf)) == nil)
        precondition((try? verify(leaf, anchor: root, verifyDate: Date().addingTimeInterval(7 * 86400))) == nil)
        let canonLike = try certificate("no-eku")
        let canonPin = CameraPeerPin.sha256(canonLike)
        // A leaf the camera reissued under its paired CA replaces the confirmed one, enrolled or not.
        try verify(canonLike, anchor: root, verifiedLeaf: canonPin)
        try verify(canonLike, anchor: root, verifiedLeaf: canonPin)
        try verify(leaf, anchor: root, verifiedLeaf: canonPin)
        try verify(canonLike, anchor: root, verifiedLeaf: CameraPeerPin.sha256(leaf))
        // Reissue never widens trust: another CA, address or validity period still fails.
        let wrongNameNoEKU = try certificate("wrong-name-no-eku")
        precondition((try? verify(canonLike, anchor: unrelated, verifiedLeaf: CameraPeerPin.sha256(leaf))) == nil)
        precondition((try? verify(wrongNameNoEKU, anchor: root, verifiedLeaf: canonPin)) == nil)
        precondition((try? verify(wrongName, anchor: root, verifiedLeaf: canonPin)) == nil)
        precondition((try? verify(canonLike, anchor: root, verifyDate: Date().addingTimeInterval(7 * 86400),
                                  verifiedLeaf: CameraPeerPin.sha256(leaf))) == nil)
        precondition(CameraPeerPin.leaf(canonLike, names: host) && !CameraPeerPin.leaf(canonLike, names: "192.0.2.45"))
        precondition(!CameraPeerPin.leaf(root, names: host))
        // Only a parsed iPAddress entry counts: the same bytes inside a DNS name or URI entry do not.
        let decoy = try certificate("decoy-no-eku")
        precondition(!CameraPeerPin.leaf(decoy, names: host) && CameraPeerPin.leaf(decoy, names: "192.0.2.45"))
        precondition((try? verify(decoy, anchor: root, verifiedLeaf: canonPin)) == nil)
        defaults.removePersistentDomain(forName: suite)
        do {
            try verify(wrongName, anchor: root)
            preconditionFailure("Wrong SAN must fail before enrollment")
        } catch CameraPairingFailure.unverified { }
        do {
            try verify(canonLike, anchor: root)
            preconditionFailure("A leaf without serverAuth needs a verified fingerprint in the pairing")
        } catch CameraPairingFailure.leafNotEnrolled { }
        try confirmFirst(canonLike, verifiedLeaf: canonPin)
        precondition((try? verify(canonLike, anchor: unrelated, verifiedLeaf: canonPin)) == nil)
        precondition((try? verify(canonLike, anchor: root, verifyDate: Date().addingTimeInterval(7 * 86400),
                                  verifiedLeaf: canonPin)) == nil)
        let login = CameraDigestLogin(origin: origin, certificateSHA256: "test-only",
                                      username: "fixture", password: "fixture")
        func space(_ method: String, _ scheme: String = "https", _ name: String = "192.0.2.44",
                   _ port: Int = 443) -> URLProtectionSpace {
            URLProtectionSpace(host: name, port: port, protocol: scheme, realm: "CameraControlApi",
                               authenticationMethod: method)
        }
        let digest = NSURLAuthenticationMethodHTTPDigest
        precondition(login.credential(for: space(digest), failures: 0)?.persistence == URLCredential.Persistence.none)
        precondition(login.credential(for: space(digest), failures: 0)?.user == "fixture")
        precondition(login.credential(for: space(digest), failures: 1) == nil)
        precondition(login.credential(for: space(NSURLAuthenticationMethodHTTPBasic), failures: 0) == nil)
        precondition(login.credential(for: space(digest, "http"), failures: 0) == nil)
        precondition(login.credential(for: space(digest, "https", "192.0.2.45"), failures: 0) == nil)
        precondition(login.credential(for: space(digest, "https", host, 8443), failures: 0) == nil)
        let proxy = URLProtectionSpace(proxyHost: host, port: 443, type: NSURLProtectionSpaceHTTPSProxy,
                                       realm: "CameraControlApi", authenticationMethod: digest)
        precondition(login.credential(for: proxy, failures: 0) == nil)
        let header = #"Basic realm="private", Digest realm="camera,name", nonce="private-nonce", opaque="private-opaque", algorithm=SHA-256, qop="auth, auth-int", stale=true, userhash=false"#
        let challenges = CameraAuthChallengeDiagnostic.summaries(in: header)
        precondition(challenges.compactMap { $0["scheme"] as? String } == ["basic", "digest"])
        precondition(challenges[1]["algorithm"] as? String == "SHA-256")
        precondition(challenges[1]["qop"] as? [String] == ["auth", "auth-int"])
        precondition(challenges[1]["stale"] as? Bool == true && challenges[1]["userhash"] as? Bool == false)
        precondition(challenges[1]["noncePresent"] as? Bool == true && challenges[1]["opaquePresent"] as? Bool == true)
        precondition(challenges[0]["realm"] == nil && challenges[1]["realm"] == nil &&
                     challenges[1]["opaque"] == nil && challenges[1]["nonce"] == nil)
        let unknown = CameraAuthChallengeDiagnostic.summaries(in: #"Digest algorithm="private-data", qop="private-option""#)
        precondition(unknown.first?["algorithm"] as? String == "other" && unknown.first?["qop"] as? [String] == ["other"])
        let legacy = CameraAuthChallengeDiagnostic.summaries(in: #"Digest realm="fixture", nonce="fixture""#)
        precondition(legacy.first?["algorithm"] as? String == "MD5 (default)")
        print("Camera HTTPS: scoped origin, signature chain, IP SAN and expiry verified")
    }
}
