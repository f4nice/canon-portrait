import Foundation
import Security

/// Provisioned into this installation's cache by the trusted test Mac.
struct StyleDeviceProfile: Codable, Sendable {
    let address: String
    let certificate: Data
    let token: String

    var root: URL? {
        guard let parts = URLComponents(string: address),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              (32...256).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }),
              certificate.count <= 8192, SecCertificateCreateWithData(nil, certificate as CFData) != nil else { return nil }
        return parts.url
    }

    static func load() throws -> Self? {
        let file = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("style-device.json")
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "com.f4nice.canonportrait.style-device",
                                  kSecAttrAccount as String: "paired-phone"]
        if FileManager.default.fileExists(atPath: file.path) {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...16384).contains(size) else { throw StyleServiceError.invalidAddress }
            let data = try Data(contentsOf: file)
            let profile = try JSONDecoder().decode(Self.self, from: data)
            guard profile.root != nil else { throw StyleServiceError.invalidAddress }
            let fields: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            var status = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
            if status == errSecItemNotFound { status = SecItemAdd(key.merging(fields) { _, value in value } as CFDictionary, nil) }
            guard status == errSecSuccess else { throw StyleServiceError.unauthorized }
            try FileManager.default.removeItem(at: file)
            return profile
        }
        var query = key
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw StyleServiceError.unauthorized }
        let profile = try JSONDecoder().decode(Self.self, from: data)
        guard profile.root != nil else { throw StyleServiceError.invalidAddress }
        return profile
    }
}
