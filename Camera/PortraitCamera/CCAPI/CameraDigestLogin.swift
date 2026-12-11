#if canImport(Security)
import CryptoKit
import Foundation
import Security

enum CameraLoginStep: String, Codable {
    case pairing, stagingLocation, stagingMetadata, stagingRead, stagingDecode, stagingRemove
    case keychainUpdate, keychainAdd, keychainRead, keychainVerify, keychainDecode
}

enum CameraLoginFailure: LocalizedError {
    case invalidInput
    case invalidData(CameraLoginStep)
    case fileAccess(CameraLoginStep, Int)
    case keychain(CameraLoginStep, OSStatus)
    case readbackMismatch

    var errorDescription: String? {
        switch self {
        case .invalidInput:
            return "机身账号资料为空或超过大小限制。"
        case .invalidData:
            return "本机的机身账号资料无效，或与当前相机配对不一致。请重新录入。"
        case .fileAccess(let step, _):
            return step == .stagingRemove
                ? "账号已保存在钥匙串，但本机临时文件未能清理。请重试。"
                : "无法读取本机的机身账号导入文件。"
        case .keychain(_, let status):
            if status == errSecInteractionNotAllowed {
                return "iPhone 钥匙串当前不可用。请解锁手机后再试。"
            }
            return "无法读取或保存 iPhone 钥匙串里的机身账号（错误 \(status)）。"
        case .readbackMismatch:
            return "无法验证本机钥匙串中的机身账号已正确保存。"
        }
    }
}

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

    // The camera connection and the login sheet can both access the same staging file.
    private static let storageLock = NSLock()
    private typealias Record = (CameraLoginStep, Int) -> Void

    static func save(username: String, password: String, for profile: CameraTrustProfile) throws {
        try storageLock.withLock {
            let (key, digest) = try keychainEntry(for: profile)
            let login = Self(origin: profile.origin, certificateSHA256: digest, username: username, password: password)
            let bytes = try JSONEncoder().encode(login)
            guard !username.isEmpty, !password.isEmpty, bytes.count <= 8192 else {
                throw CameraLoginFailure.invalidInput
            }
            try store(bytes, key: key, record: { _, _ in })
            try removeStagingFile(at: stagingFile(), record: { _, _ in })
        }
    }

    private static func keychainEntry(for profile: CameraTrustProfile) throws -> (key: [String: Any], digest: String) {
        guard let host = profile.origin.host?.lowercased() else { throw CCAPIError.invalidAddress }
        let digest = CameraPeerPin.sha256(profile.certificate)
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

    private static func removeStagingFile(at file: URL, record: Record) throws {
        do {
            try FileManager.default.removeItem(at: file)
            record(.stagingRemove, 0)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        } catch {
            let code = (error as NSError).code
            record(.stagingRemove, code)
            throw CameraLoginFailure.fileAccess(.stagingRemove, code)
        }
    }

    private static func store(_ bytes: Data, key: [String: Any], record: Record) throws {
        let fields: [String: Any] = [kSecValueData as String: bytes,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let updated = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
        record(.keychainUpdate, Int(updated))
        if updated == errSecItemNotFound {
            let added = SecItemAdd(key.merging(fields) { _, new in new } as CFDictionary, nil)
            record(.keychainAdd, Int(added))
            guard added == errSecSuccess else { throw CameraLoginFailure.keychain(.keychainAdd, added) }
        } else if updated != errSecSuccess {
            throw CameraLoginFailure.keychain(.keychainUpdate, updated)
        }

        guard try keychainData(key, step: .keychainVerify, record: record) == bytes else {
            throw CameraLoginFailure.readbackMismatch
        }
    }

    private static func keychainData(_ key: [String: Any], step: CameraLoginStep, record: Record) throws -> Data? {
        var query = key
        query[kSecReturnData as String] = true
        var stored: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &stored)
        record(step, Int(status))
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CameraLoginFailure.keychain(step, status) }
        guard let bytes = stored as? Data else { throw CameraLoginFailure.invalidData(step) }
        return bytes
    }

    static func load(for profile: CameraTrustProfile, flowSequence: Int? = nil) throws -> Self? {
        #if DEBUG
        return try inspect(mode: "connection", flowSequence: flowSequence) { record in try load(for: profile, record: record) }
        #else
        return try load(for: profile, record: { _, _ in })
        #endif
    }

    private static func load(for profile: CameraTrustProfile, record: Record) throws -> Self? {
        try storageLock.withLock {
            let (key, digest) = try keychainEntry(for: profile)
            if let stage = try readStagedLogin(record: record) {
                let login = try decode(stage.data, for: profile, digest: digest, step: .stagingDecode, record: record)
                try store(stage.data, key: key, record: record)
                try removeStagingFile(at: stage.url, record: record)
                return login
            }
            guard let bytes = try keychainData(key, step: .keychainRead, record: record) else { return nil }
            return try decode(bytes, for: profile, digest: digest, step: .keychainDecode, record: record)
        }
    }

    private static func readStagedLogin(record: Record) throws -> (url: URL, data: Data)? {
        let stage: URL
        do {
            stage = try stagingFile()
            record(.stagingLocation, 0)
        } catch {
            let code = (error as NSError).code
            record(.stagingLocation, code)
            throw CameraLoginFailure.fileAccess(.stagingLocation, code)
        }
        let attributes: URLResourceValues
        do {
            attributes = try stage.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            record(.stagingMetadata, 0)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            record(.stagingMetadata, error.code.rawValue)
            return nil
        } catch {
            let code = (error as NSError).code
            record(.stagingMetadata, code)
            throw CameraLoginFailure.fileAccess(.stagingMetadata, code)
        }
        guard attributes.isRegularFile == true, (1...8192).contains(attributes.fileSize ?? 0) else {
            throw CameraLoginFailure.invalidData(.stagingMetadata)
        }
        do {
            let bytes = try Data(contentsOf: stage)
            record(.stagingRead, 0)
            return (stage, bytes)
        } catch {
            let code = (error as NSError).code
            record(.stagingRead, code)
            throw CameraLoginFailure.fileAccess(.stagingRead, code)
        }
    }

    private static func decode(_ bytes: Data, for profile: CameraTrustProfile, digest: String,
                               step: CameraLoginStep, record: Record) throws -> Self {
        guard bytes.count <= 8192, let login = try? JSONDecoder().decode(Self.self, from: bytes),
              login.origin.scheme == "https", let host = login.origin.host,
              profile.matches(host: host, port: login.origin.port ?? 443),
              login.origin.user == nil, login.origin.password == nil,
              login.origin.path.isEmpty || login.origin.path == "/",
              login.origin.query == nil, login.origin.fragment == nil,
              login.certificateSHA256.lowercased() == digest,
              !login.username.isEmpty, !login.password.isEmpty else {
            throw CameraLoginFailure.invalidData(step)
        }
        record(step, 0)
        return login
    }

    #if DEBUG
    static let localCheckArgument = "--camera-login-local-check"

    /// Exercises the real import and readback without constructing a camera request.
    static func checkLocally() -> String {
        do {
            let login = try inspect(mode: "local") { record in
                guard let profile = try CameraTrustProfile.load() else {
                    throw CameraLoginFailure.invalidData(.pairing)
                }
                record(.pairing, 0)
                return try load(for: profile, record: record)
            }
            return login == nil ? "本机没有保存机身账号。" : "机身账号已从本机钥匙串核验。"
        } catch {
            return (error as? CameraLoginFailure)?.localizedDescription ?? "无法读取本机相机配对资料。"
        }
    }

    private struct CheckReceipt: Encodable {
        struct Event: Encodable {
            let step: CameraLoginStep
            let code: Int
        }

        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let timestamp = Date().timeIntervalSince1970
        let mode: String
        let flowSequence: Int?
        var events: [Event] = []
        var result = "failed"
        var failedStep: CameraLoginStep?
    }

    static func recordSkippedLogin(flowSequence: Int?) {
        var receipt = CheckReceipt(mode: "connection", flowSequence: flowSequence)
        receipt.result = "skipped"
        write(receipt)
    }

    private static func write(_ receipt: CheckReceipt) {
        if let caches = try? stagingFile().deletingLastPathComponent(),
           let bytes = try? JSONEncoder().encode(receipt) {
            try? bytes.write(to: caches.appendingPathComponent("camera-login-check.json"), options: .atomic)
        }
    }

    private static func inspect(mode: String, flowSequence: Int? = nil, body: (Record) throws -> Self?) throws -> Self? {
        var receipt = CheckReceipt(mode: mode, flowSequence: flowSequence)
        defer { write(receipt) }

        do {
            let login = try body { step, code in
                receipt.events.append(.init(step: step, code: code))
                NSLog("CCAPI login %@ %@ %@", mode, step.rawValue, String(code))
            }
            receipt.result = login == nil ? "missing" : "ready"
            return login
        } catch let error as CameraLoginFailure {
            switch error {
            case .invalidInput: break
            case .invalidData(let step), .fileAccess(let step, _), .keychain(let step, _):
                receipt.failedStep = step
            case .readbackMismatch: receipt.failedStep = .keychainVerify
            }
            throw error
        }
    }
    #endif
}

enum CameraAuthChallengeDiagnostic {
    /// Redact all server-supplied authentication values except known protocol choices.
    static func summaries(in header: String) -> [[String: Any]] {
        let knownSchemes = ["basic", "digest", "bearer", "negotiate", "ntlm"]
        let knownAlgorithms = ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS", "SHA-512-256", "SHA-512-256-SESS"]
        guard header.utf8.count <= 8192 else { return [] }
        return challenges(in: header).prefix(16).map { parameters in
            let scheme = parameters["scheme"] ?? ""
            guard scheme == "digest" else {
                return ["scheme": knownSchemes.contains(scheme) ? scheme : "other"]
            }
            let offeredAlgorithm = parameters["algorithm"]?.uppercased()
            let algorithm = offeredAlgorithm.map { knownAlgorithms.contains($0) ? $0 : "other" } ?? "MD5 (default)"
            let qop = parameters["qop"]?.split(separator: ",").map {
                let choice = $0.trimmingCharacters(in: .whitespaces).lowercased()
                return ["auth", "auth-int"].contains(choice) ? choice : "other"
            } ?? []
            var summary: [String: Any] = [
                "scheme": scheme, "algorithm": algorithm, "qop": qop,
                "realmPresent": parameters["realm"] != nil, "noncePresent": parameters["nonce"] != nil,
                "opaquePresent": parameters["opaque"] != nil
            ]
            for name in ["stale", "userhash"] {
                switch parameters[name]?.lowercased() {
                case "true": summary[name] = true
                case "false": summary[name] = false
                default: break
                }
            }
            return summary
        }
    }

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
}

/// Digest answers for one camera session.
///
/// The camera accepts the first answer after a challenge and rejects later answers that start over with a
/// fresh challenge. So the nonce of the first accepted challenge is kept and every later request is
/// answered up front with the next count, the way browsers do. A refused answer is repeated once with the
/// next count, as Canon's own sample client does; two refusals in a row end answering for the session,
/// because the camera refuses all requests after three.
final class CameraDigestSession: @unchecked Sendable {
    struct Challenge: Equatable {
        var realm: String
        var nonce: String
        var opaque: String?
        var algorithm: String?
        var qop: Bool
        var stale: Bool
    }

    private let login: CameraDigestLogin
    private let lock = NSLock()
    private var challenge: Challenge?
    private var count = 0
    private var stopped = false

    private let defaults: UserDefaults?
    private static let countKey = "camera.digest.lastCount"
    private static let refusalKey = "camera.digest.refusals"

    /// The camera keeps one nonce across connections for a while and refuses a count it has already seen.
    /// The last count is therefore remembered with a hash of its nonce, and picked up again when the camera
    /// offers that nonce to a later session.
    init(login: CameraDigestLogin, defaults: UserDefaults? = .standard) {
        self.login = login
        self.defaults = defaults
    }

    private static func mark(_ challenge: Challenge) -> String {
        SHA256.hash(data: Data((challenge.realm + "\n" + challenge.nonce).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Moves the count forward after the camera refused a count for a nonce it still holds.
    func skipAhead(_ steps: Int) { lock.withLock { count += steps } }
    /// Whether the count for the adopted challenge was continued from an earlier session.
    private(set) var resumed = false

    private var refusals = 0

    var rejected: Bool { lock.withLock { stopped } }
    func reject() { lock.withLock { stopped = true; challenge = nil } }
    /// One refused answer. A second refusal in a row ends answering, below the camera's limit of three.
    /// The camera counts refusals across connections, so the number is kept with the nonce it belongs to.
    func refused() {
        lock.withLock {
            refusals += 1
            if let challenge {
                defaults?.set(["nonce": Self.mark(challenge), "count": refusals], forKey: Self.refusalKey)
            }
            if refusals >= 2 { stopped = true; challenge = nil }
        }
    }
    func accepted(count: Int = 0) {
        lock.withLock {
            if refusals > 0 { defaults?.removeObject(forKey: Self.refusalKey) }
            refusals = 0
            newestAccepted = max(newestAccepted, count)
        }
    }
    /// True when this session will not answer because an earlier one was refused twice on the nonce the
    /// camera is still offering. Turning the camera off and on gives a new nonce.
    private(set) var heldBack = false
    /// Whether the camera has already accepted a later count than this one: the sign of answers arriving out of order.
    func behindAccepted(_ count: Int) -> Bool { lock.withLock { count < newestAccepted } }
    private var newestAccepted = 0
    /// Requests carrying this session's answers go out one at a time, so their counts reach the camera in order.
    let gate = CameraRequestGate()

    /// The first Digest challenge this client can answer: MD5 or SHA-256, with `qop=auth` or none.
    static func challenge(in header: String) -> Challenge? {
        for parameters in CameraAuthChallengeDiagnostic.challenges(in: header) where parameters["scheme"] == "digest" {
            guard let realm = parameters["realm"], let nonce = parameters["nonce"], !nonce.isEmpty else { continue }
            let algorithm = parameters["algorithm"]
            guard ["MD5", "SHA-256"].contains(algorithm?.uppercased() ?? "MD5") else { continue }
            let choices = parameters["qop"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard choices == nil || choices?.contains("auth") == true else { continue }
            return Challenge(realm: realm, nonce: nonce, opaque: parameters["opaque"], algorithm: algorithm,
                             qop: choices != nil, stale: parameters["stale"]?.lowercased() == "true")
        }
        return nil
    }

    /// Whether a challenge carries a different nonce from the one in use, nil when none is in use.
    func differs(from next: Challenge) -> Bool? { lock.withLock { challenge.map { $0.nonce != next.nonce } } }

    /// Starts answering from this challenge. Returns whether its nonce differs from the one in use, nil for the first.
    @discardableResult
    func adopt(_ next: Challenge) -> Bool? {
        lock.withLock {
            let changed = challenge.map { $0.nonce != next.nonce }
            if changed != false {
                let saved = defaults?.dictionary(forKey: Self.countKey)
                let known = saved?["nonce"] as? String == Self.mark(next)
                // Requests of the earlier session may have been in flight after the last save.
                count = known ? (saved?["count"] as? Int ?? 0) + 16 : 0
                resumed = known
                let earlier = defaults?.dictionary(forKey: Self.refusalKey)
                if earlier?["nonce"] as? String == Self.mark(next) {
                    refusals = earlier?["count"] as? Int ?? 0
                    if refusals >= 2 { stopped = true; heldBack = true; challenge = nil; return changed }
                } else if challenge == nil {
                    refusals = 0
                }
            }
            challenge = next
            return changed
        }
    }

    /// The Authorization value for one request and its count, or nil before the first challenge and after a rejection.
    func authorization(method: String, target: String, cnonce: String? = nil) -> (header: String, count: Int)? {
        let state: (Challenge, Int)? = lock.withLock {
            guard !stopped, let challenge else { return nil }
            count += 1
            defaults?.set(["nonce": Self.mark(challenge), "count": count], forKey: Self.countKey)
            return (challenge, count)
        }
        guard let (challenge, count) = state else { return nil }
        let sha256 = challenge.algorithm?.uppercased() == "SHA-256"
        func hash(_ text: String) -> String {
            let bytes = Data(text.utf8)
            let digest: [UInt8] = sha256 ? Array(SHA256.hash(data: bytes)) : Array(Insecure.MD5.hash(data: bytes))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let first = hash("\(login.username):\(challenge.realm):\(login.password)")
        let second = hash("\(method):\(target)")
        var fields = ["username=" + quoted(login.username), "realm=" + quoted(challenge.realm),
                      "nonce=" + quoted(challenge.nonce), "uri=" + quoted(target)]
        if let algorithm = challenge.algorithm { fields.append("algorithm=" + algorithm) }
        if challenge.qop {
            let counter = String(format: "%08x", count)
            let client = cnonce ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            fields.append("response=" + quoted(hash("\(first):\(challenge.nonce):\(counter):\(client):auth:\(second)")))
            fields += ["qop=auth", "nc=" + counter, "cnonce=" + quoted(client)]
        } else {
            fields.append("response=" + quoted(hash("\(first):\(challenge.nonce):\(second)")))
        }
        if let opaque = challenge.opaque { fields.append("opaque=" + quoted(opaque)) }
        return ("Digest " + fields.joined(separator: ", "), count)
    }

    /// The request target as it appears on the request line.
    static func target(of url: URL) -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url.path }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        return parts.percentEncodedQuery.map { path + "?" + $0 } ?? path
    }
}
#endif

/// A first-come, first-served gate for async callers. `leave()` hands the gate straight to the longest waiter.
final class CameraRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let free: Bool = lock.withLock {
                if held { waiters.append(continuation); return false }
                held = true
                return true
            }
            if free { continuation.resume() }
        }
    }

    func leave() {
        let next: CheckedContinuation<Void, Never>? = lock.withLock {
            if waiters.isEmpty { held = false; return nil }
            return waiters.removeFirst()
        }
        next?.resume()
    }
}
