import Foundation
import Security

@main
struct CameraTrustCheck {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func certificate(_ name: String) throws -> Data {
            try Data(contentsOf: directory.appendingPathComponent(name + ".der"))
        }
        let host = "192.0.2.44"
        let origin = URL(string: "https://" + host)!
        let root = try certificate("root")
        let leaf = try certificate("leaf")
        func check(_ presented: Data, anchor: Data, expectedHost: String = "192.0.2.44",
                   port: Int = 443, verifyDate: Date? = nil) -> Bool {
            let cert = SecCertificateCreateWithData(nil, presented as CFData)!
            var candidate: SecTrust?
            precondition(SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &candidate) == errSecSuccess)
            let trust = candidate!
            if let verifyDate { precondition(SecTrustSetVerifyDate(trust, verifyDate as CFDate) == errSecSuccess) }
            let profile = CameraTrustProfile(origin: origin, certificate: anchor)
            return profile.accepts(trust, host: expectedHost, port: port)
        }
        precondition(check(leaf, anchor: root))
        precondition(!check(leaf, anchor: root, port: 8443))
        precondition(!check(leaf, anchor: root, expectedHost: "192.0.2.45"))
        let wrongName = try certificate("wrong-name")
        precondition(!check(wrongName, anchor: root))
        let unrelated = try certificate("other")
        precondition(!check(leaf, anchor: unrelated))
        precondition(!check(leaf, anchor: leaf))
        precondition(!check(leaf, anchor: root, verifyDate: Date().addingTimeInterval(7 * 86400)))
        print("Camera HTTPS: scoped origin, signature chain, IP SAN and expiry verified")
    }
}
