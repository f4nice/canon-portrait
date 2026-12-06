import CryptoKit
import Security
import Foundation

struct StyleEngineInfo: Decodable, Identifiable, Sendable {
    let id: String
    let available: Bool
    let reason: String?
    let revision: String?
}

struct StyleServiceCapabilities: Decodable, Sendable {
    let service: String
    let `protocol`: Int
    let engines: [StyleEngineInfo]
}

struct ModelStyleRanking: Decodable, Identifiable, Sendable {
    let id: String
    let label: String
    let prompt: String
    let score: Double
}

struct ModelStyleOperation: Decodable, Sendable {
    let name: String
    let value: Double
    let detail: String
}

struct ModelStyleResult: Decodable, Identifiable, Sendable {
    let engine: String
    let status: String
    let notes: [String]
    let operations: [ModelStyleOperation]
    let rankings: [ModelStyleRanking]
    let imageBase64: String?
    let elapsedMS: Int?
    var id: String { engine }

    enum CodingKeys: String, CodingKey {
        case engine, status, notes, operations, rankings
        case imageBase64 = "image_base64"
        case elapsedMS = "elapsed_ms"
    }
}

struct ModelStyleResponse: Decodable, Sendable {
    let requestID: String
    let imageSHA256: String
    let results: [ModelStyleResult]
    let notes: [String]
    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case imageSHA256 = "image_sha256"
        case results, notes
    }
}

enum StyleServiceError: LocalizedError {
    case invalidAddress, redirect, unauthorized, overloaded, invalidResponse, tooLarge, server(Int)
    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "设备的风格服务配置无效，请通过测试 Mac 重新配对。"
        case .redirect: return "服务返回了重定向，请填写最终服务地址后重试。"
        case .unauthorized: return "服务访问令牌无效或尚未设置。"
        case .overloaded: return "服务正在处理另一张照片，请稍后重试。"
        case .invalidResponse: return "服务返回内容不匹配，已保留当前照片。"
        case .tooLarge: return "服务返回的图片数据过大。"
        case .server(let code): return "服务暂时无法处理（HTTP \(code)），原片已保留。"
        }
    }
}

private final class StyleTransportDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let host: String
    let port: Int
    let certificate: Data
    private let lock = NSLock()
    private var trustStage = "before-challenge"

    private func setStage(_ stage: String) {
        lock.lock()
        defer { lock.unlock() }
        trustStage = stage
    }

    func diagnostic(for error: Error) -> NSError {
        let failure = error as NSError
        lock.lock()
        defer { lock.unlock() }
        return NSError(domain: failure.domain, code: failure.code, userInfo: [
            NSLocalizedDescriptionKey: failure.localizedDescription, "styleTrustStage": trustStage
        ])
    }

    init(root: URL, certificate: Data) {
        host = root.host ?? ""
        port = root.port ?? 443
        self.certificate = certificate
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        setStage("endpoint")
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.caseInsensitiveCompare(host) == .orderedSame, space.port == port,
              let trust = space.serverTrust, let anchor = SecCertificateCreateWithData(nil, certificate as CFData) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        setStage("configure-anchor")
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            setStage("evaluation-" + String(error.map { CFErrorGetCode($0) } ?? 0))
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        setStage("leaf-pin")
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first, SecCertificateCopyData(leaf) as Data == certificate else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        setStage("verified")
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct StyleServiceClient: Sendable {
    let root: URL
    private let profile: StyleDeviceProfile

    init(profile: StyleDeviceProfile) throws {
        guard let root = profile.root else { throw StyleServiceError.invalidAddress }
        self.root = root
        self.profile = profile
    }

    func capabilities() async throws -> StyleServiceCapabilities {
        let data = try await send(path: "v1/capabilities", body: nil)
        let result = try JSONDecoder().decode(StyleServiceCapabilities.self, from: data)
        guard result.service == "yi-photography-style", result.protocol == 1,
              result.engines.count == 3, Set(result.engines.map(\.id)) == Set(["irodori", "cliptone", "siglip"]) else {
            throw StyleServiceError.invalidResponse
        }
        return result
    }

    func process(image: Data, reference: Data?, requestID: String, preset: String,
                 instruction: String, englishPrompt: String, strength: Double) async throws -> ModelStyleResponse {
        struct Input: Encodable {
            let request_id: String
            let image_base64: String
            let reference_base64: String?
            let preset: String
            let instruction: String
            let english_prompt: String
            let strength: Double
        }
        let input = Input(request_id: requestID, image_base64: image.base64EncodedString(),
                          reference_base64: reference?.base64EncodedString(), preset: preset,
                          instruction: String(instruction.prefix(600)), english_prompt: String(englishPrompt.prefix(240)), strength: strength)
        let data = try await send(path: "v1/process", body: JSONEncoder().encode(input))
        let response = try JSONDecoder().decode(ModelStyleResponse.self, from: data)
        let digest = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        guard response.requestID == requestID, response.imageSHA256 == digest,
              response.results.count == 3,
              Set(response.results.map(\.engine)).count == response.results.count,
              response.results.allSatisfy({ result in
                  ["irodori", "cliptone", "siglip"].contains(result.engine) &&
                  ["ready", "unavailable", "failed"].contains(result.status) &&
                  result.rankings.count <= 12 && result.rankings.allSatisfy { $0.score.isFinite } &&
                  result.operations.count <= 40 && result.operations.allSatisfy { $0.value.isFinite }
              }) else { throw StyleServiceError.invalidResponse }
        return response
    }

    private func send(path: String, body: Data?) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 240
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let transport = StyleTransportDelegate(root: root, certificate: profile.certificate)
        let session = URLSession(configuration: configuration, delegate: transport, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: root.appendingPathComponent(path))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Bearer \(profile.token)", forHTTPHeaderField: "Authorization")
        // Read the stream with a hard response cap rather than buffering arbitrary bytes.
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw transport.diagnostic(for: error)
        }
        guard let http = response as? HTTPURLResponse else { throw StyleServiceError.invalidResponse }
        switch http.statusCode {
        case 200: break
        case 300...399: throw StyleServiceError.redirect
        case 401, 403: throw StyleServiceError.unauthorized
        case 429: throw StyleServiceError.overloaded
        default: throw StyleServiceError.server(http.statusCode)
        }
        let limit = 20 * 1024 * 1024
        if response.expectedContentLength > limit { throw StyleServiceError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            if data.count >= limit { throw StyleServiceError.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }
}
