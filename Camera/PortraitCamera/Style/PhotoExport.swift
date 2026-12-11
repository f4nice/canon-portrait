import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PhotoExportError: LocalizedError {
    case noSelection, invalidImage, wrongDimensions, permission, originalPending, cameraNeeded, cameraBusy

    var errorDescription: String? {
        switch self {
        case .originalPending: return "原图还在相机里，需要先下载。"
        case .cameraNeeded: return "原图还在相机里。请保持相机 Wi-Fi 连接后再保存或分享。"
        case .cameraBusy: return "正在处理另一张照片，请稍后再保存或分享。"
        case .noSelection: return "所选效果尚未就绪，请稍后再试。"
        case .invalidImage: return "无法读取照片尺寸或生成完整的成片。"
        case .wrongDimensions: return "导出尺寸与原图不符，请重试。"
        case .permission: return "请在系统设置中允许「人像」添加照片，再点保存。"
        }
    }
}

struct ExportedPhoto: Identifiable {
    let url: URL
    let width: Int
    let height: Int
    var id: URL { url }
    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

struct PhotoExport: Sendable {
    enum Look: Sendable {
        case original
        case local(StylePreset, LuminanceStats?)
        case server(id: String, preset: StylePreset, proxy: Data, client: StyleServiceClient)
    }

    let original: Data
    let situation: String
    let look: Look

    var cameraFilename: String? = nil

    private func outputURL(in directory: URL, label: String, extension ext: String) -> URL {
        let stem = cameraFilename.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? ""
        let safeStem = stem.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(80)
        let name = safeStem.isEmpty ? label : "\(safeStem)-\(label)"
        return directory.appendingPathComponent(name).appendingPathExtension(ext)
    }

    private struct ImageInfo {
        let width: Int
        let height: Int
        let type: UTType

        init(_ source: CGImageSource?) throws {
            guard let source, let identifier = CGImageSourceGetType(source),
                  let type = UTType(identifier as String),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, w > 0,
                  let h = props[kCGImagePropertyPixelHeight] as? Int, h > 0 else { throw PhotoExportError.invalidImage }
            let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
            (width, height) = (5...8).contains(orientation) ? (h, w) : (w, h)
            self.type = type
        }
    }

    private static let directoryPrefix = "YiPhoto-"

    /// Run once on cold launch, before any new share or render can own a directory.
    static func removeAbandonedFiles() {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? manager.contentsOfDirectory(at: manager.temporaryDirectory,
                                                             includingPropertiesForKeys: Array(keys)) else { return }
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix(directoryPrefix),
                  UUID(uuidString: String(name.dropFirst(directoryPrefix.count))) != nil,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            try? manager.removeItem(at: url)
        }
    }

    func prepare() async throws -> ExportedPhoto {
        try Task.checkCancellation()
        let input = try ImageInfo(CGImageSourceCreateWithData(original as CFData, nil))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(Self.directoryPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        do {
            let url: URL
            switch look {
            case .original:
                guard let ext = input.type.preferredFilenameExtension else { throw PhotoExportError.invalidImage }
                url = outputURL(in: dir, label: "原图", extension: ext)
                try original.write(to: url)
            case .local(let preset, let stats):
                url = outputURL(in: dir, label: preset.title, extension: "jpg")
                try StyleRenderer.writeFullSize(original, preset: preset, stats: stats, situation: situation, to: url)
            case .server(let id, let preset, let proxy, let client):
                let source = dir.appendingPathComponent("source.jpg")
                defer { try? FileManager.default.removeItem(at: source) }
                try StyleRenderer.writeFullSize(original, preset: nil, stats: nil, situation: "", to: source)
                try Task.checkCancellation()
                let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
                let output = try await client.export(photo: bytes, conditioningJPEG: proxy, engine: id,
                                                     preset: preset, instruction: situation)
                url = outputURL(in: dir, label: id == "cliptone" ? "CLIPtone" : "Irodori", extension: "jpg")
                try output.write(to: url)
            }
            try Task.checkCancellation()
            let out = try ImageInfo(CGImageSourceCreateWithURL(url as CFURL, nil))
            guard out.width == input.width, out.height == input.height else { throw PhotoExportError.wrongDimensions }
            switch look {
            case .original: break
            case .local, .server:
                guard out.type == .jpeg else { throw PhotoExportError.invalidImage }
            }
            return ExportedPhoto(url: url, width: out.width, height: out.height)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }
}
