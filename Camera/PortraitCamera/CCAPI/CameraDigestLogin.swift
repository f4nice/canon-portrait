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
}
#endif
