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

    private(set) var originalImage: UIImage?
    private(set) var styledImages: [StylePreset: UIImage] = [:]
    private(set) var selectedPreset: StylePreset = .optimized
    var showingOriginal = false
    private(set) var resultMessage: String?
    private(set) var isRendering = false

    var situationDraft = ""
    var goalDraft: PhotoStyleGoal = .automatic
    private(set) var styleGoal: PhotoStyleGoal = .automatic
    private(set) var appliedSituation = ""
    private(set) var isApplyingContext = false
    private var originalData: Data?
    private var resultStats: LuminanceStats?
    private var previewStats: LuminanceStats?

    var hasContextChanges: Bool {
        goalDraft != styleGoal || situationDraft.trimmingCharacters(in: .whitespacesAndNewlines) != appliedSituation
    }

    var resultStyleAnalysis: PhotoStyleAnalysis {
        StyleContext.analyze(stats: resultStats, goal: styleGoal, situation: appliedSituation)
    }

    var previewStyleAnalysis: PhotoStyleAnalysis {
        StyleContext.analyze(stats: previewStats, goal: styleGoal, situation: appliedSituation).forLiveView
    }

    var resultSuggestion: ExposureSuggestion? {
        resultStats.map { StyleContext.captureSuggestion(from: $0, goal: styleGoal, situation: appliedSituation) }
    }

    var resultBins: [Int] { resultStats?.bins ?? [] }

    private var client: CCAPIClient?
    private var liveViewTask: Task<Void, Never>?
    private var liveViewStopTask: Task<Void, Never>?
    private var liveGeneration = 0
    private var recentLiveViewFrame: RecentLiveViewFrame?
    private var connectionID = UUID()
    private var photoWorkflow = PhotoWorkflowState()
    private var shootVisible = false

    var isCapturing: Bool { photoWorkflow.operation == .capturing }

    var isProcessingPhoto: Bool { photoWorkflow.isBusy || isRendering }

    var isConnected: Bool {
        client != nil && phase == .connected
    }

    func useCommonAddress() {
        addressText = CameraAddress.commonExample
    }

    func connect() async {
        guard phase != .connecting, !isCapturing else { return }
        stopLiveView()
        connectionID = UUID()
        clearLiveViewAnalysis()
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
        connectionID = UUID()
        let previous = client
        client = nil
        phase = .disconnected
        connectionDetail = "已断开。"
        device = CCAPIDevice()
        settings = CameraSettings()
        clearLiveViewAnalysis()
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
        guard !isProcessingPhoto else { return }
        guard let client, isConnected else {
            shootMessage = "还没有连接相机。可以先从相册导入一张照片，查看闪光建议和自动风格。"
            return
        }
        guard photoWorkflow.begin(.capturing) else { return }
        let captureConnectionID = connectionID
        shootMessage = "正在分析画面并拍摄…"
        liveViewTask?.cancel()
        liveViewTask = nil
        liveGeneration += 1
        defer {
            photoWorkflow.finish()
            if shootVisible && tab == .shoot {
                startLiveViewIfPossible()
            }
        }

        await client.waitUntilIdle()
        await client.stopLiveView()
        guard captureConnectionID == connectionID, isConnected else { return }
        // Refresh the actual camera compensation before adding a relative adjustment.
        let currentSettings = await client.currentSettings()
        guard captureConnectionID == connectionID, isConnected else { return }
        settings = currentSettings
        var captureSuggestion: ExposureSuggestion?
        if let frame = recentLiveViewFrame,
           let jpeg = frame.jpegIfFresh(for: captureConnectionID, at: Date()),
           let stats = await Self.sample(jpeg),
           frame.jpegIfFresh(for: captureConnectionID, at: Date()) != nil,
           captureConnectionID == connectionID {
            captureSuggestion = StyleContext.captureSuggestion(from: stats, goal: styleGoal, situation: appliedSituation)
            suggestion = captureSuggestion
            analysisBins = stats.bins
        }

        let notes = await applySuggestion(using: client, suggestion: captureSuggestion, connectionID: captureConnectionID)
        guard captureConnectionID == connectionID, isConnected else { return }
        do {
            let jpeg = try await client.captureJPEG()
            guard captureConnectionID == connectionID, isConnected else { return }
            var lines = ["已拍摄并下载 JPEG，按目标生成了成片预览。"]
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
        guard !isProcessingPhoto else { return }
        guard photoWorkflow.begin(.importing) else { return }
        stopLiveView()
        defer {
            photoWorkflow.finish()
            if shootVisible && tab == .shoot {
                startLiveViewIfPossible()
            }
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                resultMessage = "没有读到这张照片。"
                tab = .results
                return
            }
            await present(data: data, note: "已从相册导入，按目标生成了成片预览。原片分析不会写入相机设置。")
        } catch {
            resultMessage = "导入照片失败。"
            tab = .results
        }
    }

    func select(preset: StylePreset) {
        guard !isProcessingPhoto else { return }
        selectedPreset = preset
        showingOriginal = false
    }

    func applyStyleContext() async {
        guard !isProcessingPhoto else { return }
        let newGoal = goalDraft
        let newSituation = String(situationDraft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        isApplyingContext = true
        isRendering = true
        stopLiveView()
        defer {
            isApplyingContext = false
            isRendering = false
            if shootVisible && tab == .shoot { startLiveViewIfPossible() }
        }
        if let data = originalData {
            let stats = resultStats
            let rendered = await Task.detached(priority: .userInitiated) {
                StyleRenderer.renderAll(imageData: data, stats: stats, situation: newSituation)
            }.value
            let images = rendered.compactMapValues { UIImage(data: $0) }
            guard images[newGoal.preset] != nil else {
                resultMessage = "目标风格没有生成，已保留上一份成片。请重试或换一张照片。"
                return
            }
            styledImages = images
            selectedPreset = newGoal.preset
            showingOriginal = false
            resultMessage = "已按「\(newGoal.title)」和情况说明从原片重新生成预览。"
        }
        styleGoal = newGoal
        appliedSituation = newSituation
        situationDraft = newSituation
        // Keep source-specific analysis: clearing a live frame must not clear the last photo.
        suggestion = previewStats.map { StyleContext.captureSuggestion(from: $0, goal: newGoal, situation: newSituation) }
    }

    func resetStyleContext() async {
        guard !isProcessingPhoto else { return }
        goalDraft = .automatic
        situationDraft = ""
        await applyStyleContext()
    }

    var displayedResult: UIImage? {
        if showingOriginal { return originalImage }
        return styledImages[selectedPreset] ?? originalImage
    }

    private func applySuggestion(using client: CCAPIClient, suggestion: ExposureSuggestion?, connectionID: UUID) async -> [String] {
        guard connectionID == self.connectionID, isConnected else { return [] }
        guard let suggestion else {
            return ["没有取到取景画面，已按相机当前设置拍摄。"]
        }
        var notes: [String] = []
        if let exposure = settings.exposure {
            if let value = ExposureHeuristics.exposureValueToApply(
                current: exposure.value,
                deltaStops: suggestion.exposureDeltaStops,
                ability: exposure.ability
            ) {
                do {
                    let updated = try await client.writeSetting(exposure, value: value)
                    guard connectionID == self.connectionID, isConnected else { return notes }
                    settings.exposure = updated
                    notes.append("已把曝光补偿设为 \(updated.value)。")
                } catch {
                    notes.append("曝光补偿没有写入。\(message(from: error))")
                }
            } else if abs(suggestion.exposureDeltaStops) >= 0.3 {
                notes.append("建议调整曝光，但相机当前可选值里没有更合适的补偿，已保持 \(exposure.value)。")
            }
        } else if abs(suggestion.exposureDeltaStops) >= 0.3 {
            notes.append("相机没有返回曝光补偿，只保留建议。")
        }

        guard connectionID == self.connectionID, isConnected else { return notes }
        if let whiteBalance = settings.whiteBalance,
           let value = ExposureHeuristics.whiteBalanceToApply(
            current: whiteBalance.value,
            candidates: suggestion.whiteBalanceCandidates,
            ability: whiteBalance.ability
           ) {
            do {
                let updated = try await client.writeSetting(whiteBalance, value: value)
                guard connectionID == self.connectionID, isConnected else { return notes }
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
        defer { isRendering = false }
        let stats = await Self.sample(data)
        let renderSituation = appliedSituation
        let renderGoal = styleGoal
        let rendered = await Task.detached(priority: .userInitiated) {
            StyleRenderer.renderAll(imageData: data, stats: stats, situation: renderSituation)
        }.value
        var images: [StylePreset: UIImage] = [:]
        for (preset, jpeg) in rendered {
            if let styled = UIImage(data: jpeg) {
                images[preset] = styled
            }
        }
        // The operation gate prevents another import/capture from overtaking this
        // work. Publish all photo state together after its asynchronous work ends.
        originalImage = image
        originalData = data
        resultStats = stats
        styledImages = images
        showingOriginal = false
        selectedPreset = renderGoal.preset
        var text = note
        if images[renderGoal.preset] == nil {
            text += "\n目标风格没有生成，先显示原图。"
            showingOriginal = true
        }
        resultMessage = text
        tab = .results
    }

    private func startLiveViewIfPossible() {
        guard isConnected, shootVisible, !isProcessingPhoto, liveViewTask == nil else { return }
        liveGeneration += 1
        let generation = liveGeneration
        let liveConnectionID = connectionID
        let pendingStop = liveViewStopTask
        liveViewTask = Task { [weak self] in
            guard let self else { return }
            await pendingStop?.value
            guard !Task.isCancelled else { return }
            await self.runLiveView(connectionID: liveConnectionID)
            if self.liveGeneration == generation {
                self.liveViewTask = nil
            }
        }
    }

    private func stopLiveView() {
        liveGeneration += 1
        liveViewTask?.cancel()
        liveViewTask = nil
        recentLiveViewFrame = nil
        previewStats = nil
        suggestion = nil
        analysisBins = []
        guard let client else { return }
        let pendingStop = liveViewStopTask
        liveViewStopTask = Task {
            await pendingStop?.value
            await client.stopLiveView()
        }
    }

    private func clearLiveViewAnalysis() {
        previewStats = nil
        recentLiveViewFrame = nil
        liveViewImage = nil
        liveViewMessage = nil
        suggestion = nil
        analysisBins = []
    }

    private func runLiveView(connectionID: UUID) async {
        guard connectionID == self.connectionID else { return }
        guard let client else { return }
        do {
            try await client.startLiveView()
            guard connectionID == self.connectionID, !Task.isCancelled else { return }
            liveViewMessage = nil
        } catch CCAPIError.cancelled {
            return
        } catch {
            guard connectionID == self.connectionID, !Task.isCancelled else { return }
            liveViewMessage = message(from: error)
        }
        while !Task.isCancelled && shootVisible && !isProcessingPhoto && isConnected && connectionID == self.connectionID {
            do {
                let data = try await client.liveViewFrame()
                if Task.isCancelled || connectionID != self.connectionID || isProcessingPhoto { break }
                recentLiveViewFrame = RecentLiveViewFrame(jpeg: data, connectionID: connectionID, receivedAt: Date())
                if let image = UIImage(data: data) {
                    liveViewImage = image
                    liveViewMessage = nil
                }
                if let stats = await Self.sample(data) {
                    guard connectionID == self.connectionID, !Task.isCancelled, !isProcessingPhoto else { break }
                    previewStats = stats
                    suggestion = StyleContext.captureSuggestion(from: stats, goal: styleGoal, situation: appliedSituation)
                    analysisBins = stats.bins
                }
            } catch CCAPIError.cancelled {
                break
            } catch {
                if Task.isCancelled || connectionID != self.connectionID { break }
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
