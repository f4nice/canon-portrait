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
    /// No connection was made. The text says how it failed, never where to.
    case unreachable(String)
    var errorDescription: String? {
        switch self {
        case .unreachable: return "连不上风格服务器，本张只有手机本地预览。手机连着相机热点时通常到不了测试 Mac。"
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

    func export(photo: Data, conditioningJPEG: Data, engine: String, preset: StylePreset, instruction: String) async throws -> Data {
        struct Plan: Encodable {
            let engine: String
            let preset: String
            let instruction: String
            let strength: Double
            let preview: String
        }
        guard photo.count <= 128 * 1024 * 1024 else { throw StyleServiceError.tooLarge }
        let plan = Plan(engine: engine, preset: preset.rawValue, instruction: String(instruction.prefix(600)),
                        strength: 0.7, preview: conditioningJPEG.base64EncodedString())
        let header = try JSONEncoder().encode(plan)
        guard header.count <= 8 * 1024 * 1024 else { throw StyleServiceError.tooLarge }
        var length = UInt32(header.count).bigEndian
        var wire = withUnsafeBytes(of: &length) { Data($0) }
        wire.reserveCapacity(4 + header.count + photo.count)
        wire.append(header)
        wire.append(photo)
        let connection = try PairedStyleConnection(endpoint: root, peerCertificate: profile.certificate, forExport: true)
        return try await connection.request(url: root.appendingPathComponent("v1/export"), token: profile.token,
                                            body: wire, contentType: "application/octet-stream", accept: "image/jpeg")
    }

    private func send(path: String, body: Data?) async throws -> Data {
        let connection = try PairedStyleConnection(endpoint: root, peerCertificate: profile.certificate)
        return try await connection.request(url: root.appendingPathComponent(path), token: profile.token, body: body)
    }
}
