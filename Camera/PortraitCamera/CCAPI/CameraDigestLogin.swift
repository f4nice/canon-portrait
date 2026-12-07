#if canImport(Security)
import CryptoKit
import Foundation
import Security

/// Credentials for one camera origin and one independently verified issuing CA.
struct CameraDigestLogin: Codable {
    let origin: URL
    let certificateSHA256: String
    let username: String
    let password: String

    func credential(for space: URLProtectionSpace, failures: Int) -> URLCredential? {
        guard failures == 0, !space.isProxy(), space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest,
              space.protocol?.lowercased() == "https", origin.scheme == "https",
              origin.host?.lowercased() == space.host.lowercased(), (origin.port ?? 443) == space.port else { return nil }
        return URLCredential(user: username, password: password, persistence: .none)
    }

    static func save(username: String, password: String, for profile: CameraTrustProfile) throws {
        let (key, digest) = try keychainEntry(for: profile)
        let login = Self(origin: profile.origin, certificateSHA256: digest, username: username, password: password)
        let bytes = try JSONEncoder().encode(login)
        guard !username.isEmpty, !password.isEmpty, bytes.count <= 8192 else { throw CCAPIError.unauthorized }
        let stage = try stagingFile()
        if FileManager.default.fileExists(atPath: stage.path) {
            try FileManager.default.removeItem(at: stage)
        }
        try store(bytes, key: key)
    }

    private static func keychainEntry(for profile: CameraTrustProfile) throws -> (key: [String: Any], digest: String) {
        guard let host = profile.origin.host?.lowercased() else { throw CCAPIError.invalidAddress }
        let digest = SHA256.hash(data: profile.certificate).map { String(format: "%02x", $0) }.joined()
        let account = "\(host):\(profile.origin.port ?? 443)/\(digest)"
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "com.f4nice.canonportrait.camera-digest",
                                  kSecAttrAccount as String: account]
        return (key, digest)
    }

    private static func stagingFile() throws -> URL {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
        return caches.appendingPathComponent("camera-login.json")
    }

    private static func store(_ bytes: Data, key: [String: Any]) throws {
        let fields: [String: Any] = [kSecValueData as String: bytes,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(fields) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CCAPIError.unauthorized }
    }

    static func load(for profile: CameraTrustProfile) throws -> Self? {
        let (key, digest) = try keychainEntry(for: profile)
        let host = profile.origin.host?.lowercased()
        func decode(_ bytes: Data) throws -> Self {
            guard bytes.count <= 8192, let login = try? JSONDecoder().decode(Self.self, from: bytes),
                  login.origin.scheme == "https", login.origin.host?.lowercased() == host,
                  (login.origin.port ?? 443) == (profile.origin.port ?? 443),
                  login.origin.user == nil, login.origin.password == nil,
                  login.origin.path.isEmpty || login.origin.path == "/",
                  login.origin.query == nil, login.origin.fragment == nil,
                  login.certificateSHA256.lowercased() == digest,
                  !login.username.isEmpty, !login.password.isEmpty else { throw CCAPIError.unauthorized }
            return login
        }
        let stage = try stagingFile()
        if FileManager.default.fileExists(atPath: stage.path) {
            let size = try stage.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...8192).contains(size) else { throw CCAPIError.unauthorized }
            let bytes = try Data(contentsOf: stage)
            let login = try decode(bytes)
            try store(bytes, key: key)
            try FileManager.default.removeItem(at: stage)
            return login
        }
        var query = key
        query[kSecReturnData as String] = true
        var stored: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &stored)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = stored as? Data else { throw CCAPIError.unauthorized }
        return try decode(bytes)
    }

    /// True only for this login's own HTTPS origin. Manual Digest headers go nowhere else.
    func covers(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && origin.scheme == "https" && url.user == nil
            && origin.host?.lowercased() == url.host?.lowercased() && (origin.port ?? 443) == (url.port ?? 443)
    }
}

/// One Digest challenge from `WWW-Authenticate` (RFC 7616). URLSession answers MD5 challenges itself;
/// this type lets the client answer the SHA-256 family when the system never raises the challenge.
struct CameraDigestChallenge: Equatable {
    var realm: String
    var nonce: String
    var opaque: String?
    var algorithm: String
    var qop: String?
    var userhash = false

    /// Parameters of every challenge in the header, scheme under the "scheme" key, all keys lowercased.
    static func challenges(in header: String) -> [[String: String]] {
        var result: [[String: String]] = []
        let text = Array(header)
        var index = 0
        func skipSeparators() { while index < text.count, text[index] == " " || text[index] == "\t" || text[index] == "," { index += 1 } }
        func token() -> String {
            let start = index
            while index < text.count, !" \t,=\"".contains(text[index]) { index += 1 }
            return String(text[start..<index])
        }
        while index < text.count {
            skipSeparators()
            let word = token()
            if word.isEmpty { index += 1; continue }
            var lookahead = index
            while lookahead < text.count, text[lookahead] == " " || text[lookahead] == "\t" { lookahead += 1 }
            guard lookahead < text.count, text[lookahead] == "=" else {
                result.append(["scheme": word.lowercased()])
                continue
            }
            index = lookahead + 1
            while index < text.count, text[index] == " " || text[index] == "\t" { index += 1 }
            var value = ""
            if index < text.count, text[index] == "\"" {
                index += 1
                while index < text.count, text[index] != "\"" {
                    if text[index] == "\\", index + 1 < text.count { index += 1 }
                    value.append(text[index])
                    index += 1
                }
                index += 1
            } else {
                value = token()
            }
            if !result.isEmpty { result[result.count - 1][word.lowercased()] = value }
        }
        return result
    }

    /// The strongest Digest challenge this client can answer with `qop=auth` or no qop.
    static func strongest(in header: String) -> CameraDigestChallenge? {
        let supported = ["SHA-256", "SHA-256-SESS", "MD5", "MD5-SESS"]
        let candidates: [CameraDigestChallenge] = challenges(in: header).compactMap { fields in
            guard fields["scheme"] == "digest", let realm = fields["realm"],
                  let nonce = fields["nonce"], !nonce.isEmpty else { return nil }
            let algorithm = (fields["algorithm"] ?? "MD5").uppercased()
            guard supported.contains(algorithm) else { return nil }
            let offered = fields["qop"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if let offered, !offered.contains("auth") { return nil }
            if algorithm.hasSuffix("-SESS"), offered == nil { return nil }
            return CameraDigestChallenge(realm: realm, nonce: nonce, opaque: fields["opaque"], algorithm: algorithm,
                                         qop: offered == nil ? nil : "auth",
                                         userhash: fields["userhash"]?.lowercased() == "true")
        }
        return candidates.min { supported.firstIndex(of: $0.algorithm)! < supported.firstIndex(of: $1.algorithm)! }
    }

    var usesMD5: Bool { algorithm.hasPrefix("MD5") }

    private func hash(_ text: String) -> String {
        let bytes = Data(text.utf8)
        if usesMD5 { return Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// `uri` is the request target exactly as sent: percent-encoded path plus query.
    func authorization(username: String, password: String, method: String, uri: String,
                       cnonce: String, count: Int) -> String {
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var secret = hash("\(username):\(realm):\(password)")
        if algorithm.hasSuffix("-SESS") { secret = hash("\(secret):\(nonce):\(cnonce)") }
        let target = hash("\(method):\(uri)")
        let nc = String(format: "%08x", count)
        let response = qop == nil ? hash("\(secret):\(nonce):\(target)")
                                  : hash("\(secret):\(nonce):\(nc):\(cnonce):auth:\(target)")
        var fields = ["username=" + quoted(userhash ? hash("\(username):\(realm)") : username),
                      "realm=" + quoted(realm), "nonce=" + quoted(nonce), "uri=" + quoted(uri),
                      "algorithm=" + (algorithm.hasSuffix("-SESS") ? String(algorithm.dropLast(5)) + "-sess" : algorithm),
                      "response=" + quoted(response)]
        if qop != nil { fields += ["qop=auth", "nc=" + nc, "cnonce=" + quoted(cnonce)] }
        if let opaque { fields.append("opaque=" + quoted(opaque)) }
        if userhash { fields.append("userhash=true") }
        return "Digest " + fields.joined(separator: ", ")
    }

    static func requestTarget(of url: URL) -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url.path }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        return parts.percentEncodedQuery.map { path + "?" + $0 } ?? path
    }

    static func clientNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }
}
#endif
