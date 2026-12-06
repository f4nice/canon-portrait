import Foundation
import ImageIO
import Observation
import Security
import UIKit

@MainActor @Observable
final class ModelStudio {
    var addressDraft = UserDefaults.standard.string(forKey: "style.service.address") ?? "" {
        didSet { if oldValue != addressDraft { configurationChanged() } }
    }
    var tokenDraft = "" {
        didSet { if oldValue != tokenDraft { configurationChanged() } }
    }
    var englishPrompt = "" {
        didSet { if oldValue != englishPrompt { resetForSourceChange() } }
    }
    var strength = 0.7 {
        didSet { if oldValue != strength { resetForSourceChange() } }
    }
    var allowsSending = false
    private(set) var capabilities: [StyleEngineInfo] = []
    private(set) var results: [ModelStyleResult] = []
    private(set) var images: [String: UIImage] = [:]
    private(set) var referenceImage: UIImage?
    private(set) var selectedEngine: String?
    private(set) var isProcessing = false
    private(set) var isChecking = false
    private(set) var message: String?
    @ObservationIgnored private var originalIdentity: ObjectIdentifier?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var revision = UUID()

    init() { tokenDraft = Self.readToken() }

    private func configurationChanged() {
        allowsSending = false
        capabilities = []
        resetForSourceChange()
    }

    func saveConfiguration() throws {
        _ = try StyleServiceClient(address: addressDraft, token: tokenDraft)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "com.f4nice.canonportrait.style-service",
                                    kSecAttrAccount as String: "default"]
        let token = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = Data(token.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StyleServiceError.unauthorized }
        UserDefaults.standard.set(addressDraft.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "style.service.address")
        capabilities = []
        resetForSourceChange()
    }

    func checkConnection() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            let client = try StyleServiceClient(address: addressDraft, token: tokenDraft)
            let result = try await client.capabilities()
            capabilities = result.engines
            let ready = result.engines.filter(\.available).count
            message = "已连接，\(ready)/3 项能力就绪。"
        } catch {
            capabilities = []
            message = error.localizedDescription
        }
    }

    func startProcessing(image: UIImage, goal: PhotoStyleGoal, instruction: String) {
        cancelPending()
        guard allowsSending else {
            message = "请先确认将当前照片预览发送到你配置的服务。"
            return
        }
        do {
            let client = try StyleServiceClient(address: addressDraft, token: tokenDraft)
            guard let data = Self.previewJPEG(image) else { throw StyleServiceError.invalidResponse }
            let reference = referenceImage.flatMap(Self.previewJPEG)
            let current = UUID()
            revision = current
            originalIdentity = ObjectIdentifier(image)
            isProcessing = true
            message = "正在生成模型预览与风格匹配…"
            let requestID = current.uuidString
            let english = englishPrompt
            let amount = strength
            job = Task {
                defer { if revision == current { isProcessing = false; job = nil } }
                do {
                    let response = try await client.process(image: data, reference: reference, requestID: requestID,
                                                            preset: goal.preset.rawValue, instruction: instruction,
                                                            englishPrompt: english, strength: amount)
                    try Task.checkCancellation()
                    guard revision == current else { return }
                    var rendered: [String: UIImage] = [:]
                    for result in response.results where result.status == "ready" {
                        if let encoded = result.imageBase64 {
                            guard encoded.utf8.count < 12 * 1024 * 1024,
                                  let bytes = Data(base64Encoded: encoded),
                                  let image = Self.thumbnail(bytes, maxPixel: 2000) else {
                                throw StyleServiceError.invalidResponse
                            }
                            rendered[result.engine] = image
                        }
                    }
                    results = response.results
                    images = rendered
                    selectedEngine = rendered["cliptone"] != nil ? "cliptone" : (rendered["irodori"] != nil ? "irodori" : nil)
                    let count = response.results.filter { $0.status == "ready" }.count
                    message = "已完成 \(count)/3 项能力。原片保留，可切换比较。"
                } catch is CancellationError {
                    if revision == current { message = "已取消，保留原片与上一份预览。" }
                } catch {
                    if revision == current { message = error.localizedDescription }
                }
            }
        } catch { message = error.localizedDescription }
    }

    func cancelPending() {
        revision = UUID()
        job?.cancel()
        job = nil
        isProcessing = false
    }

    func resetForSourceChange() {
        cancelPending()
        originalIdentity = nil
        results = []
        images = [:]
        selectedEngine = nil
        message = nil
    }

    func select(_ engine: String?) { selectedEngine = engine }

    func output(for original: UIImage?) -> UIImage? {
        guard isCurrent(original), let selectedEngine else { return nil }
        return images[selectedEngine]
    }

    func isCurrent(_ original: UIImage?) -> Bool {
        guard let original else { return false }
        return originalIdentity == ObjectIdentifier(original)
    }

    func setReference(data: Data?) {
        resetForSourceChange()
        guard let data else { referenceImage = nil; return }
        guard data.count < 24 * 1024 * 1024, let image = Self.thumbnail(data, maxPixel: 2000) else {
            message = "参考图无法读取或过大，请换一张照片。"
            return
        }
        referenceImage = image
    }

    private static func previewJPEG(_ image: UIImage) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, 1280 / max(size.width, size.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let targetSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let output = renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale)))
        }
        return output.jpegData(compressionQuality: 0.9)
    }

    private static func thumbnail(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Double(width) * Double(height) <= 100_000_000 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                     kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    private static func readToken() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "com.f4nice.canonportrait.style-service",
                                    kSecAttrAccount as String: "default",
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
