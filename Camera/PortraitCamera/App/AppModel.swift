import Observation
import PhotosUI
import SwiftUI
import UIKit

enum AppTab: Hashable {
    case connect
    case shoot
    case results
}

@MainActor
@Observable
final class AppModel {
    var tab: AppTab = .connect
    var addressText: String = CameraAddress.commonExample

    private(set) var phase: ConnectionPhase = .disconnected
    private(set) var device = CCAPIDevice()
    private(set) var settings = CameraSettings()
    private(set) var connectionDetail: String?

    private(set) var liveViewImage: UIImage?
    private(set) var liveViewMessage: String?
    private(set) var suggestion: ExposureSuggestion?
    private(set) var analysisBins: [Int] = []
    private(set) var shootMessage: String?
    private(set) var isCapturing = false

    private(set) var originalImage: UIImage?
    private(set) var styledImages: [StylePreset: UIImage] = [:]
    private(set) var selectedPreset: StylePreset = .optimized
    var showingOriginal = false
    private(set) var resultMessage: String?
    private(set) var isRendering = false

    private var client: CCAPIClient?
    private var liveViewTask: Task<Void, Never>?
    private var liveGeneration = 0
    private var lastLiveViewJPEG: Data?
    private var shootVisible = false

    var isConnected: Bool {
        client != nil && phase == .connected
    }

    func useCommonAddress() {
        addressText = CameraAddress.commonExample
    }

    func connect() async {
        guard phase != .connecting else { return }
        stopLiveView()
        let previous = client
        client = nil
        phase = .connecting
        connectionDetail = "正在连接…"
        settings = CameraSettings()
        device = CCAPIDevice()
        await previous?.shutdown()

        do {
            let root = try CameraAddress.rootURL(from: addressText)
            let connected = try await CCAPIClient.connect(root: root)
            client = connected
            device = await connected.device()
            settings = await connected.currentSettings()
            phase = .connected
            addressText = CameraAddress.displayString(for: root)
            if settings.aperture == nil && settings.shutter == nil && settings.iso == nil
                && settings.exposure == nil && settings.whiteBalance == nil {
                connectionDetail = "已连接，但没有读到曝光设置。仍可以尝试拍摄。"
            } else {
                connectionDetail = "已连接。可以到「拍摄」页一键拍照。"
            }
            if shootVisible {
                startLiveViewIfPossible()
            }
        } catch {
            client = nil
            phase = .failed
            connectionDetail = message(from: error)
        }
    }

    func disconnect() {
        stopLiveView()
        let previous = client
        client = nil
        phase = .disconnected
        connectionDetail = "已断开。"
        device = CCAPIDevice()
        settings = CameraSettings()
        liveViewImage = nil
        liveViewMessage = nil
        lastLiveViewJPEG = nil
        Task { await previous?.shutdown() }
    }

    func shootScreenDidAppear() {
        shootVisible = true
        startLiveViewIfPossible()
    }

    func shootScreenDidDisappear() {
        shootVisible = false
        if !isCapturing {
            stopLiveView()
        }
    }

    func capture() async {
        guard !isCapturing else { return }
        guard let client, isConnected else {
            shootMessage = "还没有连接相机。可以先从相册导入一张照片，查看闪光建议和自动风格。"
            return
        }
        isCapturing = true
        shootMessage = "正在分析画面并拍摄…"
        liveViewTask?.cancel()
        liveViewTask = nil
        liveGeneration += 1
        defer {
            isCapturing = false
            if shootVisible && tab == .shoot {
                startLiveViewIfPossible()
            }
        }

        await client.waitUntilIdle()
        await client.stopLiveView()
        if let frame = lastLiveViewJPEG, let stats = await Self.sample(frame) {
            suggestion = ExposureHeuristics.suggest(from: stats)
            analysisBins = stats.bins
        }

        let notes = await applySuggestion(using: client)
        do {
            let jpeg = try await client.captureJPEG()
            var lines = ["已拍摄并下载 JPEG，同时生成了自动优化图。"]
            lines.append(contentsOf: notes)
            shootMessage = nil
            await present(data: jpeg, note: lines.joined(separator: "\n"))
        } catch let error as CCAPIError where error == .noJPEG {
            shootMessage = "快门已经按下。" + error.userMessage
        } catch CCAPIError.cancelled {
            shootMessage = nil
        } catch {
            shootMessage = message(from: error)
        }
    }

    func importItem(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                resultMessage = "没有读到这张照片。"
                tab = .results
                return
            }
            await present(data: data, note: "已从相册导入。没有连接相机也会自动生成优化图和临时风格。")
        } catch {
            resultMessage = "导入照片失败。"
            tab = .results
        }
    }

    func select(preset: StylePreset) {
        selectedPreset = preset
        showingOriginal = false
    }

    var displayedResult: UIImage? {
        if showingOriginal { return originalImage }
        return styledImages[selectedPreset] ?? originalImage
    }

    private func applySuggestion(using client: CCAPIClient) async -> [String] {
        guard let suggestion else {
            return ["没有取到取景画面，已按相机当前设置拍摄。"]
        }
        var notes: [String] = []
        if let exposure = settings.exposure {
            if let value = ExposureHeuristics.exposureValueToApply(
                current: exposure.value,
                targetStops: suggestion.compensationStops,
                ability: exposure.ability
            ) {
                do {
                    let updated = try await client.writeSetting(exposure, value: value)
                    settings.exposure = updated
                    notes.append("已把曝光补偿设为 \(updated.value)。")
                } catch {
                    notes.append("曝光补偿没有写入。\(message(from: error))")
                }
            } else if let currentStops = ExposureHeuristics.parseExposureStops(exposure.value),
                      abs(suggestion.compensationStops - currentStops) >= 0.3 {
                notes.append("建议调整曝光，但相机当前可选值里没有更合适的补偿，已保持 \(exposure.value)。")
            }
        } else if abs(suggestion.compensationStops) >= 0.3 {
            notes.append("相机没有返回曝光补偿，只保留建议。")
        }

        if let whiteBalance = settings.whiteBalance,
           let value = ExposureHeuristics.whiteBalanceToApply(
            current: whiteBalance.value,
            candidates: suggestion.whiteBalanceCandidates,
            ability: whiteBalance.ability
           ) {
            do {
                let updated = try await client.writeSetting(whiteBalance, value: value)
                settings.whiteBalance = updated
                notes.append("已把白平衡设为 \(CCAPIText.whiteBalance(updated.value))。")
            } catch {
                notes.append("白平衡没有写入。\(message(from: error))")
            }
        }
        return notes
    }

    private func present(data: Data, note: String) async {
        guard let image = UIImage(data: data) else {
            resultMessage = "照片数据无法打开。"
            tab = .results
            return
        }
        isRendering = true
        originalImage = image
        showingOriginal = false
        selectedPreset = .optimized
        let stats = await Self.sample(data)
        if let stats {
            suggestion = ExposureHeuristics.suggest(from: stats)
            analysisBins = stats.bins
        }
        let rendered = await Task.detached(priority: .userInitiated) {
            StyleRenderer.renderAll(imageData: data, stats: stats)
        }.value
        var images: [StylePreset: UIImage] = [:]
        for (preset, jpeg) in rendered {
            if let styled = UIImage(data: jpeg) {
                images[preset] = styled
            }
        }
        styledImages = images
        var text = note
        if images.isEmpty {
            text += "\n风格没有生成，先显示原图。"
        }
        resultMessage = text
        isRendering = false
        tab = .results
    }

    private func startLiveViewIfPossible() {
        guard isConnected, shootVisible, !isCapturing, liveViewTask == nil else { return }
        liveGeneration += 1
        let generation = liveGeneration
        liveViewTask = Task { [weak self] in
            guard let self else { return }
            await self.runLiveView()
            if self.liveGeneration == generation {
                self.liveViewTask = nil
            }
        }
    }

    private func stopLiveView() {
        liveGeneration += 1
        liveViewTask?.cancel()
        liveViewTask = nil
        guard let client else { return }
        Task { await client.stopLiveView() }
    }

    private func runLiveView() async {
        guard let client else { return }
        do {
            try await client.startLiveView()
            liveViewMessage = nil
        } catch CCAPIError.cancelled {
            return
        } catch {
            liveViewMessage = message(from: error)
        }
        while !Task.isCancelled && shootVisible && !isCapturing && isConnected {
            do {
                let data = try await client.liveViewFrame()
                if Task.isCancelled { break }
                lastLiveViewJPEG = data
                if let image = UIImage(data: data) {
                    liveViewImage = image
                    liveViewMessage = nil
                }
                if let stats = await Self.sample(data) {
                    suggestion = ExposureHeuristics.suggest(from: stats)
                    analysisBins = stats.bins
                }
            } catch CCAPIError.cancelled {
                break
            } catch {
                if Task.isCancelled { break }
                liveViewMessage = message(from: error)
                try? await Task.sleep(for: .milliseconds(800))
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private nonisolated static func sample(_ data: Data) async -> LuminanceStats? {
        await Task.detached(priority: .userInitiated) {
            ImageSampler.stats(from: data)
        }.value
    }

    private func message(from error: Error) -> String {
        if let ccapi = error as? CCAPIError {
            return ccapi.userMessage
        }
        return "操作没有完成。"
    }
}

enum ConnectionPhase: Equatable {
    case disconnected
    case connecting
    case connected
    case failed
}
