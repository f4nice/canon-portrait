import CryptoKit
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
        case .invalidAddress: return "填写服务地址。外网使用 HTTPS；HTTP 仅支持本机或受信局域网地址，不能包含账号、密码或查询参数。"
        case .redirect: return "服务返回了重定向，请填写最终服务地址后重试。"
        case .unauthorized: return "服务访问令牌无效或尚未设置。"
        case .overloaded: return "服务正在处理另一张照片，请稍后重试。"
        case .invalidResponse: return "服务返回内容不匹配，已保留当前照片。"
        case .tooLarge: return "服务返回的图片数据过大。"
        case .server(let code): return "服务暂时无法处理（HTTP \(code)），原片已保留。"
        }
    }
}

private final class StyleRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct StyleServiceClient: Sendable {
    let root: URL
    let token: String

    init(address: String, token: String) throws {
        guard let components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let url = components.url else { throw StyleServiceError.invalidAddress }
        if scheme == "http", !Self.isLocal(host) { throw StyleServiceError.invalidAddress }
        root = url
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.token.contains("\r"), !self.token.contains("\n") else { throw StyleServiceError.unauthorized }
    }

    private static func isLocal(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") { return true }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        return octets[0] == 10 || octets[0] == 127 ||
            (octets[0] == 192 && octets[1] == 168) ||
            (octets[0] == 172 && (16...31).contains(octets[1]))
    }

    func capabilities() async throws -> StyleServiceCapabilities {
        let data = try await send(path: "v1/capabilities", body: nil)
        let result = try JSONDecoder().decode(StyleServiceCapabilities.self, from: data)
        guard result.service == "yi-photography-style", result.protocol == 1,
              Set(result.engines.map(\.id)).isSubset(of: Set(["irodori", "cliptone", "siglip"])) else {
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
              response.results.count <= 3,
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
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: StyleRedirectBlocker(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: root.appendingPathComponent(path))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        // Read the stream with a hard response cap rather than buffering arbitrary bytes.
        let (bytes, response) = try await session.bytes(for: request)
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
