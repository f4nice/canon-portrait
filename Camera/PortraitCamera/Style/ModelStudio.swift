import Foundation
import Observation
import UIKit

struct ShotPreviewTiming {
    let id = UUID()
    let notice: ContinuousClock.Instant
    let appTap: ContinuousClock.Instant?
    let downloaded: ContinuousClock.Instant
    var sent: ContinuousClock.Instant?
    var returned: ContinuousClock.Instant?
    var localFrame: ContinuousClock.Instant?
    var serverFrame: ContinuousClock.Instant?
    var firstDisplayedEngine: String?
    var exposureMark: ContinuousClock.Instant?

    static func seconds(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
        let value = start.duration(to: end).components
        return Double(value.seconds) + Double(value.attoseconds) / 1e18
    }
}

@MainActor @Observable
final class ModelStudio {
    private var profile: StyleDeviceProfile?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var probe: Task<Void, Never>?
    private(set) var chartSession: UUID?
    private(set) var chartMessage: String?
    private(set) var timing: ShotPreviewTiming?
    private(set) var localPreview: UIImage?
    private(set) var images: [String: UIImage] = [:]
    private(set) var results: [ModelStyleResult] = []
    private struct ReceivedPhoto {
        var original: Data
        var originalPending: Bool
        let proxy: Data
        let filename: String
        let preset: StylePreset
        let instruction: String
    }

    private var receivedPhoto: ReceivedPhoto?
    /// An original that arrived before its reduced copy finished becoming a preview.
    @ObservationIgnored private var pendingOriginal: (filename: String, jpeg: Data)?
    private var hasExplicitSelection = false
    private(set) var selectedEngine: String?
    private(set) var message: String?
    private(set) var connectionMessage = "尚未连接风格服务器"
    private(set) var busy = false
    private(set) var isChecking = false
    var isPaired: Bool { profile != nil }
    var enabled = (UserDefaults.standard.object(forKey: "style.camera.follow") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "style.camera.follow")
            if !enabled { cancelChart(); reset() }
        }
    }

    init() {
        do {
            profile = try StyleDeviceProfile.load()
            connectionMessage = profile == nil ? "等待测试 Mac 配对" : "设备已配对"
        } catch { connectionMessage = "读取配对配置失败，请重新打开 App 或重新配对。" }
    }

    var displayed: UIImage? {
        if let selectedEngine, let image = images[selectedEngine] { return image }
        return localPreview
    }

    func serviceClient() throws -> StyleServiceClient {
        guard let profile else { throw StyleServiceError.invalidAddress }
        return try StyleServiceClient(profile: profile)
    }

    func select(_ id: String?) {
        if let id {
            guard images[id] != nil else { return }
        } else {
            guard localPreview != nil else { return }
        }
        selectedEngine = id
        hasExplicitSelection = true
    }


    func photoExport() throws -> PhotoExport {
        guard let photo = receivedPhoto, localPreview != nil else { throw PhotoExportError.noSelection }
        guard !photo.originalPending else { throw PhotoExportError.originalPending }
        let look: PhotoExport.Look
        if let engine = selectedEngine {
            guard images[engine] != nil else { throw PhotoExportError.noSelection }
            look = .server(id: engine, preset: photo.preset, proxy: photo.proxy, client: try serviceClient())
        } else {
            look = .original
        }
        return PhotoExport(original: photo.original, situation: photo.instruction, look: look, cameraFilename: photo.filename)
    }

    private func record(_ name: String, _ fields: [String: Any]) {
        guard let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        var payload = fields
        payload["timestamp"] = ISO8601DateFormatter().string(from: Date())
        payload["build"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: cache.appendingPathComponent(name), options: .atomic)
    }

    func checkConnection() {
        guard let profile, !isChecking else { return }
        isChecking = true
        probe = Task {
            defer { isChecking = false; probe = nil }
            do {
                let capabilities = try await StyleServiceClient(profile: profile).capabilities()
                record("style-connection.json", ["connected": true, "engines": capabilities.engines.map { ["id": $0.id, "available": $0.available] }])
                connectionMessage = "服务器已连接 · \(capabilities.engines.filter(\.available).count)/3 个引擎就绪"
            } catch {
                let failure = error as NSError
                record("style-connection.json", ["connected": false, "errorCode": failure.code, "domain": failure.domain])
                connectionMessage = "风格服务器连接失败：\(error.localizedDescription)"
            }
        }
    }

    func armChart() {
        reset()
        chartSession = UUID()
    }

    func cancelChart() { chartSession = nil; chartMessage = nil }

    func reset() {
        chartMessage = nil
        job?.cancel()
        job = nil
        timing = nil
        receivedPhoto = nil
        pendingOriginal = nil
        hasExplicitSelection = false
        images = [:]
        selectedEngine = nil
        localPreview = nil
        results = []
        message = nil
        busy = false
    }

    /// The full-size file for a photo first shown from the camera's reduced copy.
    func attachOriginal(_ jpeg: Data, filename: String) {
        guard receivedPhoto?.filename == filename, receivedPhoto?.originalPending == true else {
            pendingOriginal = (filename, jpeg)
            return
        }
        receivedPhoto?.original = jpeg
        receivedPhoto?.originalPending = false
    }

    func receive(_ jpeg: Data, filename: String, originalPending: Bool = false, notice: ContinuousClock.Instant, appTap: ContinuousClock.Instant?,
                 downloaded: ContinuousClock.Instant, goal: PhotoStyleGoal, instruction: String) {
        reset()
        let serverProfile = enabled ? profile : nil
        let chart = chartSession
        chartSession = nil
        let shot = ShotPreviewTiming(notice: notice, appTap: appTap, downloaded: downloaded)
        timing = shot
        busy = true
        message = "正在制作手机预览…"
        FollowShotReceipt.note("studio-received", ["bytes": jpeg.count, "serverEnabled": serverProfile != nil])
        job = Task {
            defer { if timing?.id == shot.id { busy = false; job = nil } }
            do {
                let bytes = try await StylePreviewJPEG.make(jpeg)
                try Task.checkCancellation()
                guard timing?.id == shot.id else { return }
                guard let preview = UIImage(data: bytes) else { throw StyleServiceError.invalidResponse }
                FollowShotReceipt.note("studio-preview-made", ["bytes": bytes.count])
                receivedPhoto = ReceivedPhoto(original: jpeg, originalPending: originalPending, proxy: bytes,
                                              filename: filename, preset: goal.preset, instruction: instruction)
                if let waiting = pendingOriginal, waiting.filename == filename { attachOriginal(waiting.jpeg, filename: filename) }
                pendingOriginal = nil
                localPreview = preview
                guard let profile = serverProfile else { message = nil; return }
                if let chart {
                    Task {
                        let mark = await Task.detached(priority: .utility) { ExposureTimingTarget.read(bytes, for: chart) }.value
                        guard timing?.id == shot.id else { return }
                        if let mark, mark <= shot.notice {
                            timing?.exposureMark = mark
                            writeTimings()
                        } else { chartMessage = "未读到本次计时靶，可重新开始并让方码更大、更清晰。" }
                    }
                }
                message = "已收到相机照片，正在生成服务器预览…"
                let client = try StyleServiceClient(profile: profile)
                timing?.sent = .now
                let response = try await client.process(image: bytes, reference: nil, requestID: shot.id.uuidString,
                                                        preset: goal.preset.rawValue, instruction: instruction,
                                                        englishPrompt: "", strength: 0.7)
                try Task.checkCancellation()
                guard timing?.id == shot.id else { return }
                timing?.returned = .now
                let previews = try response.decodedPreviews()
                FollowShotReceipt.note("studio-server-returned", ["previews": previews.count])
                results = response.results
                images = previews
                if !hasExplicitSelection {
                    selectedEngine = ["cliptone", "irodori"].first { previews[$0] != nil }
                }
                let count = results.filter { $0.status == "ready" }.count
                message = "本张照片 · \(count)/3 个引擎完成"
            } catch {
                FollowShotReceipt.note("studio-failed", ["error": String(describing: type(of: error)),
                                                         "detail": StyleFailure.detail(error),
                                                         "secondsSinceSent": timing?.sent.map { ShotPreviewTiming.seconds($0, .now) } ?? -1,
                                                         "cancelled": Task.isCancelled, "current": timing?.id == shot.id])
                if timing?.id == shot.id && !Task.isCancelled {
                    message = "服务器预览未完成：\(error.localizedDescription)"
                }
            }
        }
    }

    func displayedFrame(id: UUID, server: Bool, at tick: ContinuousClock.Instant) {
        FollowShotReceipt.note("frame-reported", ["server": server, "current": timing?.id == id])
        guard timing?.id == id else { return }
        if server {
            guard selectedEngine != nil, timing?.serverFrame == nil else { return }
            timing?.firstDisplayedEngine = selectedEngine
            timing?.serverFrame = tick
        } else {
            guard localPreview != nil, selectedEngine == nil, timing?.localFrame == nil, timing?.serverFrame == nil else { return }
            timing?.localFrame = tick
        }
        writeTimings()
    }

    private func writeTimings() {
        if let t = timing {
            var fields: [String: Any] = ["sample": t.id.uuidString, "origin": "jpeg-notice",
                                         "downloadSeconds": ShotPreviewTiming.seconds(t.notice, t.downloaded)]
            if let local = t.localFrame { fields["localFrameSeconds"] = ShotPreviewTiming.seconds(t.notice, local) }
            if let end = t.serverFrame {
                fields["serverFrameSeconds"] = ShotPreviewTiming.seconds(t.notice, end)
                fields["displayedEngine"] = t.firstDisplayedEngine
                fields["engines"] = results.map { ["id": $0.engine, "status": $0.status] }
                if let tap = t.appTap { fields["appTapWindowSeconds"] = ShotPreviewTiming.seconds(tap, end) }
            }
            if let mark = t.exposureMark {
                if let local = t.localFrame { fields["chartToLocalSeconds"] = ShotPreviewTiming.seconds(mark, local) }
                if let end = t.serverFrame { fields["chartToStyleSeconds"] = ShotPreviewTiming.seconds(mark, end) }
            }
            if let sent = t.sent, let returned = t.returned { fields["serverRoundTripSeconds"] = ShotPreviewTiming.seconds(sent, returned) }
            record("style-last-shot.json", fields)
        }
    }
}
