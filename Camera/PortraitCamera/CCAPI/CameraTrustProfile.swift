#if canImport(Security)
import Foundation
import Security
import CryptoKit

struct CameraPeerPin: Equatable {
    let origin: URL
    let fingerprint: String

    static func sha256(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    var displayFingerprint: String {
        stride(from: 0, to: fingerprint.utf8.count, by: 2).map {
            String(fingerprint.dropFirst($0).prefix(2)).uppercased()
        }.joined(separator: ":")
    }

    private var key: String {
        "camera.confirmedLeaf.https/" + (origin.host?.lowercased() ?? "") + "/" + String(origin.port ?? 443)
    }

    func check(in defaults: UserDefaults) throws {
        guard let saved = defaults.string(forKey: key) else { throw CameraPairingFailure.confirmation(self) }
        guard saved == fingerprint else { throw CameraPairingFailure.changed }
    }

    /// True when a different leaf was confirmed earlier for this origin.
    func replacesConfirmedLeaf(in defaults: UserDefaults) -> Bool {
        defaults.string(forKey: key).map { $0 != fingerprint } ?? false
    }

    /// Records a leaf the camera reissued under its paired CA. Call only after the chain was verified.
    func recordReissued(in defaults: UserDefaults) {
        defaults.set(fingerprint, forKey: key)
    }

    /// Whether the leaf's subjectAltName extension has an iPAddress or dNSName entry equal to `host`.
    /// Walks the GeneralNames sequence entry by entry; bytes inside other entries never match.
    static func leaf(_ der: Data, names host: String) -> Bool {
        let bytes = [UInt8](der)
        // Reads one DER element at `index` and returns its tag and the range of its value.
        func element(_ index: Int, limit: Int) -> (tag: UInt8, value: Range<Int>)? {
            guard index + 2 <= limit else { return nil }
            var length = Int(bytes[index + 1])
            var start = index + 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard (1...2).contains(count), start + count <= limit else { return nil }
                length = bytes[start..<start + count].reduce(0) { $0 << 8 | Int($1) }
                start += count
            }
            guard start + length <= limit else { return nil }
            return (bytes[index], start..<start + length)
        }
        guard let oid = bytes.firstRange(of: [0x06, 0x03, 0x55, 0x1D, 0x11]) else { return false }
        var index = oid.upperBound
        if let flag = element(index, limit: bytes.count), flag.tag == 0x01 { index = flag.value.upperBound } // critical
        guard let wrapper = element(index, limit: bytes.count), wrapper.tag == 0x04,
              let names = element(wrapper.value.lowerBound, limit: wrapper.value.upperBound), names.tag == 0x30,
              names.value.upperBound == wrapper.value.upperBound else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        let tag: UInt8
        let wanted: [UInt8]
        if inet_pton(AF_INET, host, &v4) == 1 {
            (tag, wanted) = (0x87, withUnsafeBytes(of: v4) { Array($0) })
        } else if inet_pton(AF_INET6, host, &v6) == 1 {
            (tag, wanted) = (0x87, withUnsafeBytes(of: v6) { Array($0) })
        } else {
            (tag, wanted) = (0x82, Array(host.lowercased().utf8))
        }
        guard !wanted.isEmpty else { return false }
        index = names.value.lowerBound
        while index < names.value.upperBound {
            guard let entry = element(index, limit: names.value.upperBound) else { return false }
            if entry.tag == tag {
                let value = Array(bytes[entry.value])
                if tag == 0x87 ? value == wanted : String(decoding: value, as: UTF8.self).lowercased().utf8.elementsEqual(wanted) {
                    return true
                }
            }
            index = entry.value.upperBound
        }
        return false
    }

    @MainActor func confirm(in defaults: UserDefaults) throws {
        if let saved = defaults.string(forKey: key), saved != fingerprint { throw CameraPairingFailure.changed }
        defaults.set(fingerprint, forKey: key)
    }
}

enum CameraPairingFailure: LocalizedError {
    case confirmation(CameraPeerPin)
    case changed
    case unverified
    case leafNotEnrolled

    var errorDescription: String? {
        switch self {
        case .confirmation: return "请核对这台相机的 SHA-256 指纹，确认后继续连接。"
        case .changed: return "相机证书指纹已改变。请重新核对并配对这台机身。"
        case .unverified: return "机身证书无法通过验证。请核对机身日期和 HTTPS 配对资料。"
        case .leafNotEnrolled: return "机身证书没有声明服务器用途，而配对资料里没有这张证书的已验证指纹。请用配对工具重新配对这台机身。"
        }
    }
}

/// A public CA provisioned over the paired Mac connection into this app's sandbox.
struct CameraTrustProfile: Decodable {
    let origin: URL
    let certificate: Data
    // Independently verified against the paired camera CA and IP SAN by the pairing tool.
    var verifiedLeafSHA256: String? = nil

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

    func verify(_ trust: SecTrust, host: String, port: Int, defaults: UserDefaults = .standard,
                sslError: (Int) -> Void = { _ in }, leafReissued: () -> Void = {}) throws {
        guard matches(host: host, port: port),
              let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              let presented = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            throw CameraPairingFailure.unverified
        }
        let leaf = SecCertificateCopyData(presented) as Data
        let pin = CameraPeerPin(origin: origin, fingerprint: CameraPeerPin.sha256(leaf))
        // The camera reissues its leaf under the same paired CA (seen twice on the R5 Mark II),
        // so a different leaf is judged by its chain and address below, not rejected outright.
        let enrolled = verifiedLeafSHA256?.lowercased() == pin.fingerprint

        var error: CFError?
        if !SecTrustEvaluateWithError(trust, &error) {
            guard let error else { throw CameraPairingFailure.unverified }
            let code = CFErrorGetCode(error)
            sslError(code)
            let missingUsage = CFErrorGetDomain(error) as String == NSOSStatusErrorDomain
                && code == Int(errSecInvalidExtendedKeyUsage)
            // Still rejected. Say that the pairing lacks the leaf, instead of a general certificate error.
            if missingUsage, verifiedLeafSHA256 == nil { throw CameraPairingFailure.leafNotEnrolled }
            // Canon TLS leaves can omit serverAuth. Limit this path to a pairing whose tool enrolled
            // such a leaf, on its paired origin, with a valid chain to the paired CA: either that
            // exact leaf, or a reissued one whose subjectAltName names the paired address.
            guard missingUsage,
                  enrolled || CameraPeerPin.leaf(leaf, names: host),
                  SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else { throw CameraPairingFailure.unverified }
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count >= 2, let last = chain.last,
              SecCertificateCopyData(last) as Data == certificate else { throw CameraPairingFailure.unverified }
        if !enrolled && verifiedLeafSHA256 != nil || pin.replacesConfirmedLeaf(in: defaults) { leafReissued() }
        if pin.replacesConfirmedLeaf(in: defaults) { pin.recordReissued(in: defaults) }
        try pin.check(in: defaults)
    }
}
#endif
