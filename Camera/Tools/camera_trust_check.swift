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
        // RFC 2617 section 3.5 worked example, then the same challenge reused with the next count.
        let digestSuite = "camera-trust-check-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: digestSuite)!
        defer { store.removePersistentDomain(forName: digestSuite) }
        let mufasa = CameraDigestLogin(origin: origin, certificateSHA256: "test-only",
                                       username: "Mufasa", password: "Circle Of Life")
        let rfc = CameraDigestSession(login: mufasa, defaults: store)
        precondition(rfc.authorization(method: "GET", target: "/dir/index.html") == nil)
        let offered = #"Basic realm="x", Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#
        guard let parsed = CameraDigestSession.challenge(in: offered) else { preconditionFailure("challenge") }
        precondition(parsed.qop && !parsed.stale && parsed.algorithm == nil)
        precondition(rfc.adopt(parsed) == nil)
        let one = rfc.authorization(method: "GET", target: "/dir/index.html", cnonce: "0a4f113b")
        precondition(one?.count == 1 && one?.header.contains(#"response="6629fae49393a05397450978507c4ef1""#) == true)
        precondition(one?.header.contains("nc=00000001") == true && one?.header.contains(#"uri="/dir/index.html""#) == true)
        let two = rfc.authorization(method: "GET", target: "/dir/index.html", cnonce: "0a4f113b")
        precondition(two?.count == 2 && two?.header.contains("nc=00000002") == true)
        precondition(two?.header.contains("6629fae49393a05397450978507c4ef1") == false)
        var renewed = parsed
        renewed.nonce = "other"
        precondition(rfc.differs(from: parsed) == false && rfc.differs(from: renewed) == true)
        // Two refusals on one nonce hold the next session back while the camera still offers that nonce;
        // a new nonce, as after a power cycle, starts clean, and an accepted answer clears the record.
        do {
            let heldSuite = "camera-trust-check-held-\(UUID().uuidString)"
            let held = UserDefaults(suiteName: heldSuite)!
            defer { held.removePersistentDomain(forName: heldSuite) }
            let first = CameraDigestSession(login: mufasa, defaults: held)
            first.adopt(parsed)
            precondition(first.authorization(method: "GET", target: "/a") != nil)
            first.refused()
            precondition(!first.rejected)
            first.refused()
            precondition(first.rejected)
            let second = CameraDigestSession(login: mufasa, defaults: held)
            second.adopt(parsed)
            precondition(second.heldBack && second.authorization(method: "GET", target: "/a") == nil)
            let third = CameraDigestSession(login: mufasa, defaults: held)
            third.adopt(renewed)
            precondition(!third.heldBack && third.authorization(method: "GET", target: "/a")?.count == 1)
            third.refused()
            third.accepted(count: 1)
            let fourth = CameraDigestSession(login: mufasa, defaults: held)
            fourth.adopt(parsed)
            precondition(!fourth.heldBack)
        }
        // The same nonce again keeps counting, in this session and in the next one.
        precondition(rfc.adopt(parsed) == false)
        precondition(rfc.authorization(method: "GET", target: "/", cnonce: "0a4f113b")?.count == 3)
        let later = CameraDigestSession(login: mufasa, defaults: store)
        precondition(later.adopt(parsed) == nil && later.resumed)
        precondition(later.authorization(method: "GET", target: "/")?.count == 20)
        later.skipAhead(64)
        precondition(later.authorization(method: "GET", target: "/")?.count == 85)
        let fresh = CameraDigestSession(login: mufasa, defaults: store)
        precondition(fresh.adopt(renewed) == nil && !fresh.resumed)
        precondition(fresh.authorization(method: "GET", target: "/")?.count == 1)
        precondition(CameraDigestSession.challenge(in: #"Digest realm="r", nonce="n", qop="auth-int""#) == nil)
        precondition(CameraDigestSession.challenge(in: #"Digest realm="r", nonce="n", algorithm=MD5-sess"#) == nil)
        precondition(CameraDigestSession.challenge(in: #"Digest realm="r", nonce="n", stale=TRUE"#)?.stale == true)
        precondition(CameraDigestSession.target(of: URL(string: "https://192.0.2.44/ccapi/ver100/a?b=c%20d")!) == "/ccapi/ver100/a?b=c%20d")
        rfc.refused(); rfc.accepted(); rfc.refused()
        precondition(!rfc.rejected && rfc.authorization(method: "GET", target: "/") != nil)
        rfc.refused()
        precondition(rfc.rejected)
        rfc.reject()
        precondition(rfc.rejected && rfc.authorization(method: "GET", target: "/") == nil)
        print("Camera HTTPS: scoped origin, signature chain, IP SAN and expiry verified")
    }
}
