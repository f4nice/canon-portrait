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
        do {
            try verify(canonLike, anchor: root, verifiedLeaf: canonPin)
            preconditionFailure("A changed confirmed leaf must be rejected")
        } catch CameraPairingFailure.changed { }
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
        // RFC 7616 section 3.9.1 vectors.
        let offered = "Digest realm=\"http-auth@example.org\", qop=\"auth, auth-int\", algorithm=SHA-256, "
            + "nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", opaque=\"FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS\", "
            + "Digest realm=\"http-auth@example.org\", qop=\"auth, auth-int\", algorithm=MD5, "
            + "nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", opaque=\"FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS\""
        precondition(CameraDigestChallenge.challenges(in: offered).map { $0["algorithm"] } == ["SHA-256", "MD5"])
        let strongest = CameraDigestChallenge.strongest(in: offered)!
        precondition(strongest.algorithm == "SHA-256" && strongest.qop == "auth")
        func answer(_ challenge: CameraDigestChallenge) -> String {
            challenge.authorization(username: "Mufasa", password: "Circle of Life", method: "GET", uri: "/dir/index.html",
                                    cnonce: "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ", count: 1)
        }
        precondition(answer(strongest).contains("response=\"753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1\""))
        precondition(answer(strongest).contains("nc=00000001") && answer(strongest).contains("algorithm=SHA-256,"))
        var legacy = strongest
        legacy.algorithm = "MD5"
        precondition(answer(legacy).contains("response=\"8ca523f5e9506fed4657c9700eebdbec\""))
        precondition(CameraDigestChallenge.strongest(in: "Basic realm=\"x\"") == nil)
        precondition(CameraDigestChallenge.strongest(in: "Digest realm=\"x\", nonce=\"n\", qop=\"auth-int\"") == nil)
        precondition(CameraDigestChallenge.strongest(in: "Digest realm=\"x\", nonce=\"n\", algorithm=SHA-512-256") == nil)
        precondition(CameraDigestChallenge.strongest(in: "Digest realm=\"a \\\"b\\\"\", nonce=\"n\"")?.realm == "a \"b\"")
        precondition(CameraDigestChallenge.requestTarget(of: URL(string: "https://192.0.2.44/ccapi/ver100/event/polling?continue=off")!)
                     == "/ccapi/ver100/event/polling?continue=off")
        precondition(login.covers(URL(string: "https://192.0.2.44/ccapi")!))
        precondition(!login.covers(URL(string: "http://192.0.2.44/ccapi")!))
        precondition(!login.covers(URL(string: "https://192.0.2.45/ccapi")!))
        precondition(!login.covers(URL(string: "https://192.0.2.44:8443/ccapi")!))
        print("Camera HTTPS: scoped origin, signature chain, IP SAN and expiry verified")
    }
}
