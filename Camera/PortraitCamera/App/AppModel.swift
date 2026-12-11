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
    let studio = ModelStudio()
    let browseStyles = BrowsePhotoStyles()
    private(set) var selectedBrowseEngine: String?
    private var pendingAppTap: ContinuousClock.Instant?
    private var timedAppShot: (sequence: UInt64, tap: ContinuousClock.Instant)?
    var tab: AppTab = .connect {
        didSet {
            guard (oldValue == .shoot) != (tab == .shoot) else { return }
            invalidateFollow(reason: tab == .shoot
                ? "进入拍摄模式，重新建立新照片基线。"
                : "浏览模式：停止跟拍和自动调参。返回拍摄模式后只接收新照片。")
            if tab == .shoot { startEventMonitor() }
            else { stopLiveView() }
        }
    }
    private(set) var pendingCameraPin: CameraPeerPin?
    private(set) var cameraLoginOrigin: URL?
    var addressText = CameraAddress.initialAddress(
        saved: UserDefaults.standard.string(forKey: CameraAddress.configuredOriginKey),
        paired: (try? CameraTrustProfile.load())?.origin
    )
    var preferredLink = CameraLink.restored() {
        didSet { preferredLink.persist() }
    }
    private var connectionGate = CameraConnectGate()
    #if DEBUG
    private var activeConnectContext: CameraConnectContext?
    #endif
    private(set) var activeLink: CameraLink?
    private var usb: USBCameraSession?
    private(set) var usbControlChecks = false
    private var usbWantsAdjustment = false
    private(set) var usbControlMessage: String?
    private(set) var usbControlsGranted = false

    var canUseAppShutter: Bool { activeLink == .wifi || (usb?.controls.canCapture == true) }
    var canAdjustCamera: Bool {
        activeLink == .wifi || (usb?.controls.canWrite(.exposure) == true && settings.exposure?.ability.isEmpty == false)
            || (usb?.controls.canWrite(.whiteBalance) == true && settings.whiteBalance?.ability.isEmpty == false)
    }
    var automaticAdjustmentActive: Bool { activeLink == .usb ? usbWantsAdjustment && canAdjustCamera : autoAdjustEnabled }
    private var photoSource: (any CameraPhotoSource)? {
        if let client { return client }
        return usb
    }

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
    /// A camera photo is on screen from its reduced copy while the full-size file is still coming.
    private(set) var cameraOriginalPending = false
    /// Where that full-size file is, until it has been fetched.
    private var deferredOriginal: (locator: String, filename: String, source: String)?
    private var resultStats: LuminanceStats?
    private var previewStats: LuminanceStats?
    private(set) var resultIsCameraPhoto = false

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

    private(set) var followEnabled = true
    private(set) var autoAdjustEnabled = true
    private(set) var followStatus = "连接相机后，前台自动接收新照片。"
    private(set) var eventReady = false
    /// The last event read failed and no later one has succeeded.
    private(set) var followInterrupted = false
    private(set) var pendingPhotoCount = 0
    private(set) var skippedPhotoCount = 0
    private(set) var latestPhotoSource: String?
    private(set) var adjustmentLog: [String] = []
    private var foregroundActive = true
    private var followState = CameraFollowState()
    private var followEpoch = UUID()
    private var eventTask: Task<Void, Never>?
    private var pollTask: (id: UUID, startedAt: Date, task: Task<Void, Error>)?
    private var workerTask: Task<Void, Never>?
    private var workerID: UUID?
    private var appCaptureToken: UUID?
    private var isTriggeringShutter = false
    private var adjustmentRevision: UInt64 = 0
    private var adjustmentInFlight = false
    private var automaticEnabledAt: Date? = Date()

    var isCapturing: Bool { isTriggeringShutter || appCaptureToken != nil }

    var isProcessingPhoto: Bool { photoWorkflow.isBusy || isRendering || isCapturing || workerTask != nil }

    var isConnected: Bool {
        activeLink != nil && phase == .connected
    }

    func useCommonAddress() {
        addressText = CameraAddress.commonExample
    }

    private var connectRefused = false

    func canConnect(_ trigger: CameraConnectTrigger) -> Bool {
        if let reason = connectionGate.connectRejection(at: trigger.uptime, connecting: phase == .connecting,
                                                        capturing: isCapturing) {
            recordRejectedConnection(trigger, reason: reason.rawValue)
            if reason == .afterRefusal {
                connectionDetail = "机身刚拒绝过连接。请等一分钟再连；连续被拒三次后机身会停止应答约一小时。"
            }
            return false
        }
        return true
    }

    func recordRejectedConnection(_ trigger: CameraConnectTrigger, reason: String) {
        #if DEBUG
        CameraConnectJournal.shared.record("ignored", triggerID: trigger.id, connectionID: connectionID,
                                           phase: phase.rawValue, link: preferredLink.rawValue, result: reason)
        #endif
    }

    func connect(trigger: CameraConnectTrigger) async {
        guard canConnect(trigger) else { return }
        connectionGate.begin(at: ProcessInfo.processInfo.systemUptime)
        connectRefused = false
        let preference = preferredLink
        pendingCameraPin = nil
        cameraLoginOrigin = nil
        invalidateFollow(reason: "正在连接，建立新照片基线。")
        followState = CameraFollowState()
        stopLiveView()
        connectionID = UUID()
        let requestedConnectionID = connectionID
        #if DEBUG
        let context = CameraConnectJournal.shared.begin(trigger, connectionID: requestedConnectionID,
                                                        phase: phase.rawValue, link: preference.rawValue)
        activeConnectContext = context
        #else
        let context: CameraConnectContext? = nil
        #endif
        defer {
            let current = requestedConnectionID == connectionID
            if current {
                connectionGate.finish(at: ProcessInfo.processInfo.systemUptime, failed: phase == .failed,
                                      refused: connectRefused)
            }
            #if DEBUG
            if current { activeConnectContext = nil }
            CameraConnectJournal.shared.record("flow-finished", triggerID: nil, context: context,
                                               connectionID: requestedConnectionID, phase: phase.rawValue,
                                               result: current ? phase.rawValue : "superseded")
            #endif
        }
        clearLiveViewAnalysis()
        let previous = client
        client = nil
        usb?.close()
        usb = nil
        activeLink = nil
        usbControlChecks = false
        usbWantsAdjustment = false
        usbControlsGranted = false
        usbControlMessage = nil
        phase = .connecting
        connectionDetail = "正在连接…"
        settings = CameraSettings()
        device = CCAPIDevice()
        await previous?.shutdown()
        guard requestedConnectionID == connectionID, phase == .connecting else { return }

        var usbIssue: String?
        if let discoveryTime = preference.usbDiscoveryTime {
            let candidate = USBCameraSession()
            usb = candidate
            connectionDetail = "正在查找 USB 佳能相机…"
            #if DEBUG
            CameraConnectJournal.shared.record("usb-start", triggerID: nil, context: context)
            #endif
            do {
                try await candidate.open(discoveryTime: discoveryTime) { authorization in
                    #if DEBUG
                    CameraConnectJournal.shared.record("usb-authorization", triggerID: nil, context: context,
                                                       authorization: authorization)
                    #endif
                }
                #if DEBUG
                CameraConnectJournal.shared.record("usb-result", triggerID: nil, context: context, result: "opened")
                #endif
                guard requestedConnectionID == connectionID, phase == .connecting else { candidate.close(); return }
                candidate.onRemoval = { [weak self] in
                    guard let self, self.connectionID == requestedConnectionID else { return }
                    self.disconnect()
                    self.connectionDetail = "USB 相机已断开。重新连接后可再次检测。"
                }
                device = CCAPIDevice(productName: candidate.name)
                activeLink = .usb
                phase = .connected
                connectionDetail = "已通过 USB 打开相机会话。进入拍摄模式可接收机身新增的 JPEG。"
                startEventMonitor()
                return
            } catch {
                candidate.close()
                #if DEBUG
                CameraConnectJournal.shared.record("usb-result", triggerID: nil, context: context,
                                                   result: (error as? USBLinkError)?.diagnosticCode
                                                       ?? (error is CancellationError ? "cancelled" : "failed"))
                #endif
                guard requestedConnectionID == connectionID, phase == .connecting else { return }
                usb = nil
                usbIssue = error.localizedDescription
                if !preference.allowsWiFi {
                    phase = .failed
                    connectionDetail = usbIssue
                    return
                }
            }
        }
        connectionDetail = "正在验证 Wi-Fi 相机的 CCAPI 地址…"
        #if DEBUG
        CameraConnectJournal.shared.record("wifi-start", triggerID: nil, context: context)
        #endif
        do {
            let root = try CameraAddress.rootURL(from: addressText)
            // Remember the submitted origin even when discovery times out.
            UserDefaults.standard.set(CameraAddress.displayString(for: root), forKey: CameraAddress.configuredOriginKey)
            let connected = try await CCAPIClient.connect(root: root, context: context)
            let newDevice = await connected.device()
            let newSettings = await connected.currentSettings()
            guard requestedConnectionID == connectionID, phase == .connecting else {
                await connected.shutdown()
                return
            }
            client = connected
            activeLink = .wifi
            automaticEnabledAt = autoAdjustEnabled ? Date() : nil
            device = newDevice
            settings = newSettings
            phase = .connected
            addressText = CameraAddress.displayString(for: root)
            if settings.aperture == nil && settings.shutter == nil && settings.iso == nil
                && settings.exposure == nil && settings.whiteBalance == nil {
                connectionDetail = "已连接，但没有读到曝光设置。仍可以尝试拍摄。"
            } else {
                connectionDetail = "已连接。App 在前台时可跟随机身拍摄，也可使用 App 快门。"
            }
            startEventMonitor()
            if shootVisible {
                startLiveViewIfPossible()
            }
        } catch {
            guard requestedConnectionID == connectionID else { return }
            client = nil
            phase = .failed
            if let issue = error as? CameraPairingFailure, case .confirmation(let pin) = issue {
                pendingCameraPin = pin
            }
            let cameraError = error as? CCAPIError
            connectRefused = cameraError == .unauthorized || cameraError == .cameraTemporarilyRefused
                || cameraError == .cameraLoginHeldBack
            let needsLogin = cameraError == .unauthorized || cameraError == .loginRequired || error is CameraLoginFailure
            if needsLogin,
               let origin = try? CameraAddress.rootURL(from: addressText),
               let profile = try? CameraTrustProfile.load(),
               origin.scheme == "https", let host = origin.host, profile.matches(host: host, port: origin.port ?? 443) {
                cameraLoginOrigin = origin
            }
            connectionDetail = [usbIssue, message(from: error)].compactMap { $0 }.joined(separator: "\n")
        }
    }

    func saveCameraLogin(username: String, password: String, origin: URL) throws {
        guard phase == .failed, cameraLoginOrigin == origin, preferredLink != .usb,
              (try? CameraAddress.rootURL(from: addressText)) == origin,
              let profile = try CameraTrustProfile.load(), let host = origin.host,
              profile.matches(host: host, port: origin.port ?? 443) else {
            throw CCAPIError.invalidAddress
        }
        try CameraDigestLogin.save(username: username, password: password, for: profile)
    }

    func confirmCameraPin(_ pin: CameraPeerPin, trigger: CameraConnectTrigger) async {
        guard canConnect(trigger) else { return }
        guard pendingCameraPin == pin else {
            recordRejectedConnection(trigger, reason: "pairing-no-longer-pending")
            return
        }
        pendingCameraPin = nil
        guard let origin = try? CameraAddress.rootURL(from: addressText),
              origin.host?.lowercased() == pin.origin.host?.lowercased(), origin.scheme == "https",
              origin.port == (pin.origin.port ?? 443) else {
            connectionDetail = "地址已更改，请重新连接。"
            recordRejectedConnection(trigger, reason: "pairing-address-changed")
            return
        }
        do { try pin.confirm(in: .standard) }
        catch {
            connectionDetail = error.localizedDescription
            recordRejectedConnection(trigger, reason: "pairing-confirmation-failed")
            return
        }
        await connect(trigger: trigger)
    }

    func inspectUSBControls() async {
        guard let usb, activeLink == .usb, !usbControlChecks else { return }
        let id = connectionID
        usbControlChecks = true
        defer { if id == connectionID { usbControlChecks = false } }
        do {
            try await usb.enableControls()
            let available = await usb.currentSettings()
            guard id == connectionID else { return }
            settings = available
            usbControlsGranted = true
            let features = [canUseAppShutter ? "App 快门" : nil,
                            usb.controls.canWrite(.exposure) && available.exposure?.ability.isEmpty == false ? "曝光补偿" : nil,
                            usb.controls.canWrite(.whiteBalance) && available.whiteBalance?.ability.isEmpty == false ? "白平衡" : nil].compactMap { $0 }
            usbControlMessage = features.isEmpty ? "机身未报告可用的标准 PTP 控制，USB 可继续收图。" : "机身报告支持：" + features.joined(separator: "、")
        } catch {
            if id == connectionID { usbControlMessage = "USB 控制检查未完成。" + error.localizedDescription }
        }
    }

    func disconnect(trigger: CameraConnectTrigger? = nil) {
        if let trigger,
           let reason = connectionGate.cancelRejection(at: trigger.uptime, connecting: phase == .connecting) {
            recordRejectedConnection(trigger, reason: reason.rawValue)
            return
        }
        #if DEBUG
        CameraConnectJournal.shared.record("disconnect", triggerID: trigger?.id, context: activeConnectContext,
                                           connectionID: connectionID, phase: phase.rawValue, link: preferredLink.rawValue)
        activeConnectContext = nil
        #endif
        connectionGate.finish(at: ProcessInfo.processInfo.systemUptime, failed: false)
        invalidateFollow(reason: "已断开，停止接收和自动调参。")
        stopLiveView()
        connectionID = UUID()
        let previous = client
        client = nil
        usb?.close()
        usb = nil
        activeLink = nil
        usbControlsGranted = false
        usbControlMessage = nil
        phase = .disconnected
        connectionDetail = "已断开。"
        device = CCAPIDevice()
        settings = CameraSettings()
        clearLiveViewAnalysis()
        Task { await previous?.shutdown() }
    }

    func setForegroundActive(_ active: Bool) {
        guard foregroundActive != active else { return }
        foregroundActive = active
        invalidateFollow(reason: active ? "回到前台，重新建立照片基线。" : "后台已暂停接收和调参；回到前台后只处理新照片。", preserveReceivedPhoto: true)
        if active { startEventMonitor(); startLiveViewIfPossible() }
        else { stopLiveView() }
    }

    func setFollowEnabled(_ enabled: Bool) {
        guard followEnabled != enabled else { return }
        followEnabled = enabled
        invalidateFollow(reason: enabled ? "正在建立基线，随后接收新照片。" : "机身跟拍已暂停；App 快门仍可使用。")
        startEventMonitor()
    }

    func setAutoAdjustEnabled(_ enabled: Bool) {
        if activeLink == .usb {
            guard canAdjustCamera, usbWantsAdjustment != enabled else { return }
            usbWantsAdjustment = enabled
            if enabled { usb?.discardBufferedBeforeEnablingAdjustment() }
        } else {
            guard autoAdjustEnabled != enabled else { return }
            autoAdjustEnabled = enabled
        }
        automaticEnabledAt = enabled ? Date() : nil
        adjustmentRevision &+= 1
        adjustmentLog = [enabled ? "已开启。只对后续新照片尝试调整下一张设置。" : "已暂停自动调参，仍可接收、分析和预览新照片。"]
        if adjustmentInFlight { adjustmentLog.append("先前已发送的设置请求可能仍会完成，后续请求已停止。") }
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

    func capture(tappedAt: ContinuousClock.Instant = .now) async {
        guard !isProcessingPhoto else { return }
        guard let client = photoSource, canUseAppShutter, isConnected, foregroundActive, eventReady else {
            shootMessage = "请先连接相机并等待新照片接收就绪。"
            return
        }
        let epoch = followEpoch
        isTriggeringShutter = true
        stopLiveView()
        defer {
            isTriggeringShutter = false
            startPhotoWorker()
            startLiveViewIfPossible()
        }
        do {
            await liveViewStopTask?.value
            guard accepts(epoch) else { return }
            // One event consumer, including the final check before a requested shutter.
            try await pollEvents(using: client, epoch: epoch, freshAfter: Date())
            guard accepts(epoch), eventReady else { return }
            guard followState.pendingCount == 0, !photoWorkflow.isBusy else {
                shootMessage = "相机有新照片待处理，请稍后再按 App 快门。"
                return
            }
            let token = UUID()
            appCaptureToken = token
            pendingAppTap = tappedAt
            shootMessage = "正在发送一次快门请求…"
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(25))
                guard let self, self.followEpoch == epoch, self.appCaptureToken == token else { return }
                self.appCaptureToken = nil
                self.shootMessage = "等待新增 JPEG 超时。不会重复按快门；相机照片仍以实际接收事件为准。"
                self.startPhotoWorker()
                self.startLiveViewIfPossible()
            }
            // No pre-shot adjustment and no second poller inside captureJPEG().
            FollowShotReceipt.note("app-shutter-requested")
            try await client.triggerShutter()
            FollowShotReceipt.note("app-shutter-accepted")
            guard accepts(epoch) else { return }
            if appCaptureToken == token {
                shootMessage = "快门请求已接受，等待相机新增照片。机身与 App 同时拍摄时不推断照片归属。"
            }
        } catch {
            guard accepts(epoch) else { return }
            if appCaptureToken != nil {
                shootMessage = "快门请求未确认。不会自动重试。" + message(from: error)
            }
        }
    }

    func importItem(_ item: PhotosPickerItem) async {
        guard !isProcessingPhoto else { return }
        guard photoWorkflow.begin(.importing) else { return }
        // A deliberate import should stay on screen and must never drive camera writes.
        if followEnabled { setFollowEnabled(false) }
        adjustmentLog = ["相册来源只分析与预览；机身跟拍已暂停，重新开启后只接收新照片。"]
        stopLiveView()
        defer {
            photoWorkflow.finish()
            startPhotoWorker()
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
            await present(data: data, note: "已从相册导入。", showOriginalFirst: true)
        } catch {
            resultMessage = "导入照片失败。"
            tab = .results
        }
    }

    func usbPhotoChoices() throws -> [USBPhotoChoice] {
        guard let usb, activeLink == .usb else { throw USBLinkError.disconnected }
        return try usb.jpegChoices()
    }

    func importUSBPhoto(_ photo: USBPhotoChoice) async {
        guard let usb, activeLink == .usb, tab == .results, !isProcessingPhoto,
              photoWorkflow.begin(.importing) else { return }
        let epoch = followEpoch
        let valid = { self.followEpoch == epoch && self.tab == .results && self.foregroundActive && self.usb === usb }
        defer { photoWorkflow.finish(); startPhotoWorker() }
        do {
            let data = try await usb.read(photo)
            guard valid() else { return }
            await present(data: data, note: "已从 USB 相机读取所选原片。", source: "USB 导入 · \(photo.name)", valid: valid)
        } catch {
            if valid() { resultMessage = error.localizedDescription }
        }
    }

    func select(preset: StylePreset) {
        guard !isProcessingPhoto else { return }
        selectedPreset = preset
        selectedBrowseEngine = nil
        showingOriginal = false
    }

    var browseRequestID: UUID? {
        tab == .results && foregroundActive ? browseStyles.revision : nil
    }

    func analyzeBrowsePhoto(revision: UUID?) async {
        guard let revision, revision == browseRequestID, let data = originalData else { return }
        await browseStyles.analyze(data, revision: revision, client: studio.serviceClient,
                                   goal: styleGoal, instruction: appliedSituation)
    }

    func retryBrowseAnalysis() {
        guard browseStyles.canRetry, originalData != nil else { return }
        if selectedBrowseEngine != nil { showingOriginal = true }
        selectedBrowseEngine = nil
        browseStyles.invalidate()
    }

    func selectBrowseEngine(_ id: String) {
        guard browseStyles.images[id] != nil else { return }
        selectedBrowseEngine = id
        showingOriginal = false
    }

    var browseImage: UIImage? {
        if !showingOriginal, let id = selectedBrowseEngine, let image = browseStyles.images[id] { return image }
        return displayedResult
    }

    func browseExport() throws -> PhotoExport {
        guard !(cameraOriginalPending && resultIsCameraPhoto) else { throw PhotoExportError.originalPending }
        guard let originalData, !isProcessingPhoto, !isApplyingContext else { throw PhotoExportError.noSelection }
        let look: PhotoExport.Look
        if showingOriginal {
            look = .original
        } else if let id = selectedBrowseEngine {
            guard browseStyles.images[id] != nil, let proxy = browseStyles.conditioningJPEG else {
                throw PhotoExportError.noSelection
            }
            look = .server(id: id, preset: styleGoal.preset, proxy: proxy, client: try studio.serviceClient())
        } else {
            guard styledImages[selectedPreset] != nil else { throw PhotoExportError.noSelection }
            look = .local(selectedPreset, resultStats)
        }
        return PhotoExport(original: originalData, situation: appliedSituation, look: look)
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
            startPhotoWorker()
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
        let requestChanged = styleGoal != newGoal || appliedSituation != newSituation
        styleGoal = newGoal
        appliedSituation = newSituation
        if originalData != nil {
            selectedBrowseEngine = nil
            if requestChanged { browseStyles.invalidate() }
        }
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

    private func accepts(_ epoch: UUID) -> Bool {
        followEpoch == epoch && foregroundActive && isConnected && tab == .shoot
    }

    private func syncFollowCounts() {
        pendingPhotoCount = followState.pendingCount
        skippedPhotoCount = followState.skippedCount
    }

    private func invalidateFollow(reason: String, preserveReceivedPhoto: Bool = false) {
        if !preserveReceivedPhoto { studio.reset() }
        studio.cancelChart()
        pendingAppTap = nil
        timedAppShot = nil
        usb?.setReceiving(false)
        if adjustmentInFlight { adjustmentLog.append("先前已发送的设置结果待核对，模式变化后不再发送后续设置。") }
        followEpoch = UUID() // Invalidate before cancelling any asynchronous work.
        eventReady = false
        eventTask?.cancel()
        eventTask = nil
        pollTask?.task.cancel()
        pollTask = nil
        workerTask?.cancel() // Its gate is released only by its own defer.
        appCaptureToken = nil
        followState.resetBaseline()
        syncFollowCounts()
        followStatus = reason
    }

    private func startEventMonitor() {
        guard isConnected, foregroundActive, tab == .shoot, eventTask == nil, let client = photoSource else { return }
        usb?.setReceiving(true)
        let epoch = followEpoch
        eventTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.followEpoch == epoch { self.eventTask = nil } }
            while !Task.isCancelled && self.accepts(epoch) {
                do {
                    try await self.pollEvents(using: client, epoch: epoch)
                    if self.followState.pauseReason != nil { break }
                } catch {
                    guard !Task.isCancelled, self.accepts(epoch) else { break }
                    self.eventFailure(error)
                    try? await Task.sleep(for: .seconds(1))
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// All event reads, including pre-write checks, share this single in-flight task.
    private func pollEvents(using client: any CameraPhotoSource, epoch: UUID, freshAfter: Date? = nil) async throws {
        while let running = pollTask {
            try await running.task.value
            guard accepts(epoch) else { throw CCAPIError.cancelled }
            if freshAfter.map({ running.startedAt >= $0 }) ?? true { return }
            // A different waiter may already have installed a fresher poll.
            if pollTask?.id == running.id { pollTask = nil }
        }
        guard accepts(epoch) else { throw CCAPIError.cancelled }
        let id = UUID()
        let startedAt = Date()
        let task = Task<Void, Error> { [weak self] in
            let locators = try await client.pollAddedEvents()
            guard let self, self.accepts(epoch), !Task.isCancelled else { throw CCAPIError.cancelled }
            self.acceptAdded(locators, at: Date())
        }
        pollTask = (id, startedAt, task)
        defer { if pollTask?.id == id { pollTask = nil } }
        try await task.value
    }

    private func acceptAdded(_ locators: [String], at date: Date) {
        let observed = ContinuousClock.now
        let notices = usb?.lastPollNotices ?? [:]
        if !followEnabled && appCaptureToken == nil && !followState.needsBaseline
            && (workerTask != nil || followState.pendingCount > 0) {
            // Preserve a requested App photo across empty/companion polls while
            // following is off. A different new shot makes its identity uncertain.
            let ignored = followState.enqueue(locators: locators, at: date, notices: notices, observed: observed)
            if ignored.didInvalidateAnalysis {
                studio.reset()
                followState.resetBaseline()
                workerTask?.cancel()
                followStatus = "跟拍已暂停。收到其他拍摄事件，本次归属不确定，已停止旧照片处理和调参。"
            }
            if followState.pauseReason != nil {
                eventReady = false
                followStatus = "新照片记录达到容量，已停止跟拍和调参。请断开后重新连接。"
            }
            syncFollowCounts()
            return
        }
        let baseline = followState.needsBaseline || (!followEnabled && appCaptureToken == nil)
        let update = baseline
            ? followState.recordBaseline(locators: locators, at: date)
            : followState.enqueue(locators: locators, at: date, notices: notices, observed: observed)
        if !baseline && update.didInvalidateAnalysis {
            studio.reset()
            timedAppShot = nil
            if !baseline, update.newJPEGCount == 1, !update.autoAdjustSuppressed, appCaptureToken != nil, let tap = pendingAppTap {
                timedAppShot = (followState.latestSequence, tap)
            }
        }
        syncFollowCounts()
        if !locators.isEmpty {
            FollowShotReceipt.note("event", [
                "items": locators.count, "storages": locators.map(Self.storageName), "extensions": locators.map { ($0 as NSString).pathExtension.uppercased() },
                "baseline": baseline, "newJPEG": update.newJPEGCount, "rawOnly": update.rawOnly,
                "skipped": update.skippedCount, "pending": followState.pendingCount,
                "followEnabled": followEnabled, "appShutterWaiting": appCaptureToken != nil])
        }
        if followState.pauseReason != nil {
            eventReady = false
            workerTask?.cancel()
            appCaptureToken = nil
            followStatus = "新照片记录达到容量，已停止跟拍和调参。请断开后重新连接，重新建立基线。"
            return
        }
        eventReady = true
        followInterrupted = false
        if baseline {
            followStatus = followEnabled
                ? "接收就绪，等待此后机身拍摄的新 JPEG。连接前、暂停或断线期间的排队照片不回补。"
                : "机身跟拍已暂停；App 快门仍可使用。"
        } else if update.newJPEGCount > 0 && followState.pendingCount > 0 {
            if appCaptureToken != nil { shootMessage = "已收到快门等待期间的相机新增 JPEG，由统一接收流程处理。" }
            appCaptureToken = nil
            followStatus = update.autoAdjustSuppressed
                ? "收到连拍或积压照片，优先处理最新 JPEG；本批跳过自动调参。"
                : "已收到相机新增 JPEG，正在处理。"
        } else if update.rawOnly {
            followStatus = "收到新照片事件，但没有 JPEG。请使用 JPEG 或 RAW+JPEG；不会读取旧图代替。"
        } else if update.skippedCount > 0 {
            followStatus = "已忽略旧照片的延迟配对，不会重新分析或调参。"
        }
        startPhotoWorker()
    }

    private func eventFailure(_ error: Error) {
        studio.reset()
        timedAppShot = nil
        eventReady = false
        followInterrupted = true
        followState.resetBaseline() // Retain seen identities; discard uncertain pending work.
        workerTask?.cancel()
        appCaptureToken = nil
        syncFollowCounts()
        if let error = error as? CCAPIError, error == .eventPollingUnavailable {
            followStatus = error.userMessage
        } else {
            followStatus = "接收中断，已停止旧照片调参。正在重连并重建基线。" + message(from: error)
        }
    }

    private func startPhotoWorker() {
        guard workerTask == nil, !photoWorkflow.isBusy, !isRendering, !isTriggeringShutter,
              foregroundActive, eventReady, isConnected, followState.pendingCount > 0,
              let client = photoSource else { return }
        let id = UUID()
        let epoch = followEpoch
        workerID = id
        workerTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.workerID == id {
                    self.workerTask = nil
                    self.workerID = nil
                    self.startPhotoWorker()
                    self.startLiveViewIfPossible()
                }
            }
            while !Task.isCancelled && self.accepts(epoch) && self.eventReady {
                guard !self.photoWorkflow.isBusy, !self.isRendering, !self.isTriggeringShutter,
                      let ticket = self.followState.next() else { break }
                self.syncFollowCounts()
                await self.processCameraPhoto(ticket, using: client, epoch: epoch)
            }
        }
    }

    private func current(_ ticket: FollowPhotoTicket, epoch: UUID) -> Bool {
        accepts(epoch) && eventReady && followState.isLatest(ticket)
    }

    private func mayAdjust(_ ticket: FollowPhotoTicket, epoch: UUID, revision: UInt64) -> Bool {
        let age = Date().timeIntervalSince(ticket.receivedAt)
        guard let enabledAt = automaticEnabledAt, ticket.receivedAt >= enabledAt else { return false }
        if usb?.wasBufferedBeforeAdjustment(ticket.locator) == true { return false }
        return current(ticket, epoch: epoch) && followState.mayAdjust(ticket)
            && automaticAdjustmentActive && adjustmentRevision == revision
            && age >= 0 && age <= 15 && !Task.isCancelled
    }

    private func processCameraPhoto(_ ticket: FollowPhotoTicket, using client: any CameraPhotoSource, epoch: UUID) async {
        guard current(ticket, epoch: epoch), photoWorkflow.begin(.cameraPhoto) else {
            FollowShotReceipt.note("photo-skipped", ["sequence": ticket.sequence, "current": current(ticket, epoch: epoch)])
            return
        }
        FollowShotReceipt.note("photo-started", ["sequence": ticket.sequence])
        // Whatever way this photo's handling ends, the status line the user sees is kept with it.
        defer { FollowShotReceipt.note("photo-ended", ["sequence": ticket.sequence, "status": followStatus,
                                                       "current": current(ticket, epoch: epoch),
                                                       "cancelled": Task.isCancelled]) }
        stopLiveView()
        let adjustmentVersion = adjustmentRevision
        defer { photoWorkflow.finish() }
        let source = "相机新增照片 \(CCAPIParsing.filename(ticket.locator)) · #\(ticket.sequence)"
        do {
            await liveViewStopTask?.value
            let baseline = await client.currentSettings()
            guard current(ticket, epoch: epoch), !Task.isCancelled else { return }
            let filename = CCAPIParsing.filename(ticket.locator)
            // The camera's reduced copy first: over the camera's own Wi-Fi the original takes minutes.
            var display: Data?
            if activeLink == .wifi {
                FollowShotReceipt.note("display-started", ["sequence": ticket.sequence])
                do {
                    display = try await client.downloadDisplayJPEG(ticket.locator)
                } catch {
                    FollowShotReceipt.note("display-failed", ["sequence": ticket.sequence, "error": String(describing: error)])
                }
            }
            guard current(ticket, epoch: epoch), !Task.isCancelled else { return }
            if let display {
                await showAndAdjust(display, originalPending: true, ticket: ticket, using: client, epoch: epoch,
                                    revision: adjustmentVersion, baseline: baseline, source: source)
                guard current(ticket, epoch: epoch), !Task.isCancelled else { return }
            }
            if display != nil, latestPhotoSource == source {
                // The original takes minutes over the camera's own Wi-Fi and holds up every other request, so it
                // stays on the card until the user saves or shares this photo.
                cameraOriginalPending = true
                deferredOriginal = (ticket.locator, filename, source)
                FollowShotReceipt.note("original-deferred", ["sequence": ticket.sequence])
                followStatus += " 原图留在相机里，保存或分享时再下载。"
                return
            }
            FollowShotReceipt.note("download-started", ["sequence": ticket.sequence])
            let jpeg = try await client.downloadOriginalJPEG(ticket.locator)
            FollowShotReceipt.note("download-finished", ["sequence": ticket.sequence, "bytes": jpeg.count])
            guard current(ticket, epoch: epoch), !Task.isCancelled else { return }
            await showAndAdjust(jpeg, originalPending: false, ticket: ticket, using: client, epoch: epoch,
                                revision: adjustmentVersion, baseline: baseline, source: source)
        } catch {
            FollowShotReceipt.note("photo-failed", ["sequence": ticket.sequence, "error": message(from: error)])
            guard current(ticket, epoch: epoch), !Task.isCancelled else { return }
            followStatus = "这张新增照片未完成处理，不会调整相机。" + message(from: error)
            adjustmentLog = [source, message(from: error)]
        }
    }

    /// Brings the full-size file for the camera photo on screen, when the user saves or shares it.
    func fetchOriginalForExport() async throws {
        guard let wanted = deferredOriginal else { throw PhotoExportError.noSelection }
        guard isConnected, activeLink == .wifi, let client = photoSource else { throw PhotoExportError.cameraNeeded }
        guard workerTask == nil, photoWorkflow.begin(.cameraPhoto) else { throw PhotoExportError.cameraBusy }
        defer { photoWorkflow.finish(); startPhotoWorker() }
        FollowShotReceipt.note("original-requested")
        let started = ContinuousClock.now
        let jpeg: Data
        do {
            jpeg = try await client.downloadOriginalJPEG(wanted.locator)
        } catch {
            FollowShotReceipt.note("original-failed", ["error": String(describing: error),
                                                      "seconds": ShotPreviewTiming.seconds(started, .now)])
            throw error
        }
        // Same photo, full size: the previews on screen stay, only what save and share use changes.
        let stillShown = latestPhotoSource == wanted.source
        if stillShown { originalData = jpeg; cameraOriginalPending = false }
        studio.attachOriginal(jpeg, filename: wanted.filename)
        if deferredOriginal?.locator == wanted.locator { deferredOriginal = nil }
        FollowShotReceipt.note("original-attached", ["bytes": jpeg.count, "stillShown": stillShown,
                                                    "seconds": ShotPreviewTiming.seconds(started, .now)])
    }

    /// Shows one camera photo, from its reduced copy or its original, and plans the next shot from it.
    private func showAndAdjust(_ jpeg: Data, originalPending: Bool, ticket: FollowPhotoTicket,
                               using client: any CameraPhotoSource, epoch: UUID, revision adjustmentVersion: UInt64,
                               baseline: CameraSettings, source: String) async {
            let downloaded = ContinuousClock.now
            let tap = timedAppShot.flatMap { $0.sequence == ticket.sequence && $0.tap <= ticket.notice ? $0.tap : nil }
            let isTimingTarget = studio.chartSession != nil
            studio.receive(jpeg, filename: CCAPIParsing.filename(ticket.locator), originalPending: originalPending, notice: ticket.notice, appTap: tap, downloaded: downloaded, goal: styleGoal, instruction: appliedSituation)
            let metadata = PhotoMetadataReader.read(jpeg)
            FollowShotReceipt.note("photo-metadata", ["fromDisplay": originalPending,
                                                     "exposureBias": metadata.exposureBiasStops != nil,
                                                     "whiteBalance": metadata.isAutoWhiteBalance != nil])
            let stats = await Self.sample(jpeg)
            guard current(ticket, epoch: epoch), !Task.isCancelled else { return }
            let shown = await present(data: jpeg, note: originalPending ? "已显示相机新增照片的预览图，原图随后下载；后续设置调整只作用于下一张。" : "已自动读取相机新增原片；后续设置调整只作用于下一张。", source: source, openResults: false, preparedStats: stats,
                valid: { self.current(ticket, epoch: epoch) && !Task.isCancelled })
            FollowShotReceipt.note("local-render", ["sequence": ticket.sequence, "shown": shown,
                                                    "styles": styledImages.count, "message": resultMessage ?? ""])
            guard shown, current(ticket, epoch: epoch), !Task.isCancelled else { return }
            adjustmentLog = [source]
            if isTimingTarget {
                followStatus = "已接收计时靶照片，本张仅测预览耗时。"
                return
            }
            guard mayAdjust(ticket, epoch: epoch, revision: adjustmentVersion), let stats else {
                adjustmentLog.append(automaticAdjustmentActive
                    ? "本张只分析与预览：存在更新照片、连拍积压、过期或缺少有效测量，未写相机设置。"
                    : "自动调参已暂停，本张只分析与预览。")
                followStatus = "已读取新照片，未调整下一张设置。"
                return
            }
            let suggestion = StyleContext.captureSuggestion(from: stats, goal: styleGoal, situation: appliedSituation)
            await adjustNextShot(ticket, using: client, epoch: epoch, revision: adjustmentVersion,
                                 baseline: baseline, metadata: metadata, suggestion: suggestion)
            if current(ticket, epoch: epoch) { followStatus = "已处理新照片；下一张设置结果见下方记录。" }
    }

    private func adjustNextShot(_ ticket: FollowPhotoTicket, using client: any CameraPhotoSource, epoch: UUID,
                                revision: UInt64, baseline: CameraSettings, metadata: CameraPhotoMetadata,
                                suggestion: ExposureSuggestion) async {
        let tuningConnectionID = connectionID
        var names = [CCAPIName.exposure, CCAPIName.whiteBalance]
        while !names.isEmpty {
            guard mayAdjust(ticket, epoch: epoch, revision: revision) else {
                if accepts(epoch) { adjustmentLog.append("后续写入已停止：照片或自动调参状态已变化。") }
                return
            }
            do {
                // Catch an already-arrived next shot before each individual PUT.
                try await pollEvents(using: client, epoch: epoch, freshAfter: Date())
                guard mayAdjust(ticket, epoch: epoch, revision: revision) else { return }
                let currentSettings = await client.currentSettings()
                guard mayAdjust(ticket, epoch: epoch, revision: revision) else { return }
                settings = currentSettings
                let plan = NextShotPlanner.plan(suggestion: suggestion, baseline: baseline,
                                                current: currentSettings, metadata: metadata)
                let name = names.removeFirst()
                for note in plan.notes where (name == CCAPIName.exposure ? !note.contains("白平衡") : note.contains("白平衡")) && !adjustmentLog.contains(note) {
                    adjustmentLog.append(note)
                }
                guard let change = plan.changes.first(where: { $0.setting.name == name }) else { continue }
                try await pollEvents(using: client, epoch: epoch, freshAfter: Date())
                guard mayAdjust(ticket, epoch: epoch, revision: revision) else { return }
                adjustmentLog.append("正在设置下一张的 \(name == CCAPIName.exposure ? "曝光补偿" : "白平衡")：\(change.value)。")
                adjustmentInFlight = true
                let confirmed: CCAPISetting
                do {
                    confirmed = try await client.writeSetting(change.setting, value: change.value)
                    adjustmentInFlight = false
                } catch {
                    adjustmentInFlight = false
                    throw error
                }
                guard current(ticket, epoch: epoch) else { return }
                if name == CCAPIName.exposure { settings.exposure = confirmed }
                else { settings.whiteBalance = confirmed }
                adjustmentLog.append("已读回确认 \(name == CCAPIName.exposure ? "曝光补偿" : "白平衡")：\(CCAPIText.settingValue(confirmed))。")
            } catch {
                if let ccapi = error as? CCAPIError,
                   (ccapi == .settingAcceptedUnconfirmed || ccapi == .settingReadbackMismatch),
                   tuningConnectionID == connectionID {
                    // Leaving shooting mode cannot turn an uncertain, already-sent
                    // write into a confirmed failure. Pause even after epoch change.
                    if activeLink == .usb { usbWantsAdjustment = false } else { autoAdjustEnabled = false }
                    automaticEnabledAt = nil
                    adjustmentRevision &+= 1
                    adjustmentLog.append(message(from: error))
                    adjustmentLog.append("自动调参已暂停。请核对机身设置后再开启；不会重试刚才的写入。")
                } else if accepts(epoch) {
                    adjustmentLog.append(message(from: error))
                }
                // No second setting after a failed or unconfirmed request.
                return
            }
        }
    }

    @discardableResult
    private func present(data: Data, note: String, source: String = "相册导入", openResults: Bool = true, showOriginalFirst: Bool = false, preparedStats: LuminanceStats? = nil, valid: () -> Bool = { true }) async -> Bool {
        guard let image = UIImage(data: data) else {
            if valid() {
                resultMessage = "照片数据无法打开。"
                if openResults { tab = .results }
            }
            return false
        }
        guard valid() else { return false }
        isRendering = true
        defer { isRendering = false }
        if showOriginalFirst {
            bindOriginal(image, data: data, source: source, cameraPhoto: false)
            resultMessage = nil
            showingOriginal = true
            tab = .results
        }
        let stats: LuminanceStats?
        if let preparedStats { stats = preparedStats }
        else { stats = await Self.sample(data) }
        guard valid() else { return false }
        let renderSituation = appliedSituation
        let renderGoal = styleGoal
        let rendered = await Task.detached(priority: .userInitiated) {
            StyleRenderer.renderAll(imageData: data, stats: stats, situation: renderSituation)
        }.value
        guard valid() else { return false }
        var images: [StylePreset: UIImage] = [:]
        for (preset, jpeg) in rendered {
            if let styled = UIImage(data: jpeg) {
                images[preset] = styled
            }
        }
        if !showOriginalFirst {
            // Camera-origin data is published only after its ticket is still known to be valid.
            bindOriginal(image, data: data, source: source, cameraPhoto: !openResults)
            showingOriginal = images[renderGoal.preset] == nil
        }
        resultStats = stats
        styledImages = images
        selectedPreset = renderGoal.preset
        resultMessage = images[renderGoal.preset] == nil ? note + "\n目标风格没有生成，可查看原图。" : note
        if openResults && !showOriginalFirst { tab = .results }
        return true
    }

    private func bindOriginal(_ image: UIImage, data: Data, source: String, cameraPhoto: Bool) {
        originalImage = image
        originalData = data
        latestPhotoSource = source
        resultIsCameraPhoto = cameraPhoto
        cameraOriginalPending = false
        resultStats = nil
        styledImages = [:]
        selectedBrowseEngine = nil
        browseStyles.invalidate()
    }

    private func startLiveViewIfPossible() {
        guard foregroundActive, tab == .shoot, activeLink == .wifi, shootVisible, !isProcessingPhoto, liveViewTask == nil else { return }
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
        let previousLiveView = liveViewTask
        let hadLiveView = previousLiveView != nil || recentLiveViewFrame != nil
        liveGeneration += 1
        liveViewTask?.cancel()
        liveViewTask = nil
        recentLiveViewFrame = nil
        previewStats = nil
        suggestion = nil
        analysisBins = []
        guard hadLiveView, let client else { return }
        let pendingStop = liveViewStopTask
        liveViewStopTask = Task {
            await pendingStop?.value
            await previousLiveView?.value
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
            await client.sampleApertureOnce()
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

    /// The card a camera file sits on, e.g. `card1`: the path part right after `contents`.
    private nonisolated static func storageName(_ locator: String) -> String {
        let parts = locator.split(separator: "/")
        guard let index = parts.firstIndex(of: "contents"), index + 1 < parts.count else { return "" }
        return String(parts[index + 1])
    }

    private nonisolated static func sample(_ data: Data) async -> LuminanceStats? {
        await Task.detached(priority: .userInitiated) {
            ImageSampler.stats(from: data)
        }.value
    }

    private func message(from error: Error) -> String {
        if let pairing = error as? CameraPairingFailure { return pairing.localizedDescription }
        if let login = error as? CameraLoginFailure { return login.localizedDescription }
        if let usbError = error as? USBLinkError { return usbError.localizedDescription }
        if let ccapi = error as? CCAPIError {
            return ccapi.userMessage
        }
        return "操作没有完成。"
    }
}

enum ConnectionPhase: String, Equatable {
    case disconnected
    case connecting
    case connected
    case failed
}
