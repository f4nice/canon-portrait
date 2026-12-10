import Foundation
import ImageCaptureCore
import CoreGraphics

enum USBLinkError: String, LocalizedError {
    case notFound, permission, ambiguous, disconnected, catalog, image, unsupported
    var diagnosticCode: String { rawValue }
    var errorDescription: String? {
        switch self {
        case .notFound: return "未发现佳能 USB 相机。请用数据线直连，开机并选择「照片导入/遥控」。"
        case .permission: return "iPhone 未允许访问外接相机。可以在系统设置中检查「人像」的权限。"
        case .ambiguous: return "发现多台佳能 USB 相机，请只连接要使用的那一台。"
        case .disconnected: return "USB 相机会话已断开，请检查数据线后重新连接。"
        case .catalog: return "正在读取相机存储卡目录，完成后开始接收新照片。"
        case .image: return "无法完整读取这张 USB 原片，请检查相机和存储卡。"
        case .unsupported: return "当前 USB 会话未提供这项机身控制。"
        }
    }
}

struct USBPhotoChoice: Identifiable {
    let id: String
    let name: String
    fileprivate let sessionID: UUID
}

@MainActor
final class USBCameraSession: NSObject, CameraPhotoSource, @preconcurrency ICDeviceBrowserDelegate, @preconcurrency ICCameraDeviceDelegate {
    private let browser = ICDeviceBrowser()
    private let sessionID = UUID()
    private var camera: ICCameraDevice?
    private var closed = false
    private var opened = false
    private var catalogReady = false
    private var sessionError: Error?
    private var pending: [String] = []
    private var pendingNotices: [String: ContinuousClock.Instant] = [:]
    private(set) var lastPollNotices: [String: ContinuousClock.Instant] = [:]
    private var cachedSettings: [PTPProperty: PTPSetting] = [:]
    private var queueOverflow = false
    private var receiving = false
    var onRemoval: (() -> Void)?
    var name: String { camera?.name ?? "佳能 USB 相机" }
    private(set) var controls = PTPAbilities()

    static func isCanonUSB(_ device: ICDevice) -> Bool {
        device is ICCameraDevice && device.usbVendorID == 0x04A9 &&
            device.transportType == ICDeviceTransport.transportTypeUSB.rawValue
    }

    func open(discoveryTime: Duration, onAuthorization: (String) -> Void = { _ in }) async throws {
        #if targetEnvironment(simulator)
        onAuthorization("simulator")
        throw USBLinkError.notFound
        #else
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: discoveryTime)
        browser.delegate = self
        let permission: ICAuthorizationStatus?
        do {
            permission = try await CameraAuthorizationDeadline.wait(until: deadline) { [browser] in
                await browser.requestContentsAuthorization()
            }
        } catch {
            onAuthorization("cancelled")
            throw error
        }
        guard let permission else {
            onAuthorization("timed-out")
            throw USBLinkError.notFound
        }
        onAuthorization(String(describing: permission))
        try checkActive()
        guard permission == .authorized else { throw USBLinkError.permission }
        browser.start()
        while clock.now < deadline {
            try checkActive()
            if !(browser.devices ?? []).filter(Self.isCanonUSB).isEmpty { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        try checkActive()
        let candidates = (browser.devices ?? []).filter(Self.isCanonUSB)
        guard candidates.count <= 1 else { throw USBLinkError.ambiguous }
        guard let found = candidates.first as? ICCameraDevice else { throw USBLinkError.notFound }
        camera = found
        found.delegate = self
        beginSession(found)
        let openDeadline = clock.now.advanced(by: .seconds(12))
        while !opened && clock.now < openDeadline {
            try checkActive()
            try await Task.sleep(for: .milliseconds(100))
        }
        try checkActive()
        guard opened else { throw USBLinkError.disconnected }
        #endif
    }

    // Use the delegate form so open, removal and timeout follow the same lifetime.
    private func beginSession(_ camera: ICCameraDevice) { camera.requestOpenSession() }

    private func checkActive() throws {
        try Task.checkCancellation()
        if let sessionError { throw sessionError }
        if closed { throw USBLinkError.disconnected }
    }

    func enableControls() async throws {
        try checkActive()
        guard camera?.capabilities.contains(ICDeviceCapability.cameraDeviceCanAcceptPTPCommands.rawValue) == true else {
            throw USBLinkError.unsupported
        }
        guard await browser.requestControlAuthorization() == .authorized else { throw USBLinkError.permission }
        try checkActive()
        controls = try PTPAbilities(deviceInfo: try await command(.deviceInfo))
    }

    func setReceiving(_ enabled: Bool) {
        pending.removeAll()
        pendingNotices.removeAll()
        lastPollNotices.removeAll()
        queueOverflow = false
        receiving = enabled
    }

    // Keep already queued photographs eligible for display, but identify them as
    // predating the switch so a late JPEG cannot cause a retroactive setting write.
    private var preEnableStems = Set<String>()
    func discardBufferedBeforeEnablingAdjustment() {
        preEnableStems.formUnion(pending.map(Self.stem))
    }
    private static func stem(_ locator: String) -> String {
        let path = String(locator.prefix { $0 != "?" })
        return (path as NSString).deletingPathExtension
    }
    func wasBufferedBeforeAdjustment(_ locator: String) -> Bool { preEnableStems.contains(Self.stem(locator)) }

    func close() {
        guard !closed else { return }
        closed = true
        onRemoval = nil
        setReceiving(false)
        camera?.delegate = nil
        camera?.requestCloseSession()
        camera = nil
        browser.delegate = nil
        if browser.isBrowsing { browser.stop() }
    }

    func pollAddedEvents() async throws -> [String] {
        try checkActive()
        guard catalogReady else { throw USBLinkError.catalog }
        if queueOverflow {
            // A dropped event makes the remaining batch ambiguous.
            setReceiving(receiving)
            throw USBLinkError.image
        }
        lastPollNotices = pendingNotices
        pendingNotices.removeAll(keepingCapacity: true)
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    private func locator(_ file: ICCameraFile) -> String? {
        guard let name = file.name, !name.isEmpty, !name.contains("/"), !name.contains("?"), !name.contains("#") else { return nil }
        return "/usb/\(file.parentFolder?.ptpObjectHandle ?? 0)/\(name)?id=\(file.ptpObjectHandle)"
    }

    func jpegChoices() throws -> [USBPhotoChoice] {
        try checkActive()
        guard catalogReady else { throw USBLinkError.catalog }
        return (camera?.mediaFiles ?? []).reversed().compactMap { item in
            guard let file = item as? ICCameraFile, let name = file.name,
                  ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()),
                  let id = locator(file) else { return nil }
            return USBPhotoChoice(id: id, name: name, sessionID: sessionID)
        }
    }

    func read(_ choice: USBPhotoChoice) async throws -> Data {
        guard choice.sessionID == sessionID else { throw USBLinkError.disconnected }
        return try await downloadOriginalJPEG(choice.id)
    }

    func downloadOriginalJPEG(_ reference: String) async throws -> Data {
        try checkActive()
        guard let file = (camera?.mediaFiles ?? []).compactMap({ $0 as? ICCameraFile }).first(where: { locator($0) == reference }),
              file.fileSize > 0, file.fileSize <= 128 * 1024 * 1024 else { throw USBLinkError.image }
        let size = file.fileSize
        let started = Date()
        var data = Data()
        while Int64(data.count) < size {
            try checkActive()
            let length = min(size - Int64(data.count), 4 * 1024 * 1024)
            let chunk = try await file.requestReadData(atOffset: Int64(data.count), length: length)
            guard !chunk.isEmpty, chunk.count <= length else { throw USBLinkError.image }
            data.append(chunk)
        }
        try checkActive()
        FollowShotReceipt.note("usb-download", ["declaredBytes": size, "bytes": data.count,
                                                 "seconds": Date().timeIntervalSince(started),
                                                 "jpegStart": data.starts(with: [0xff, 0xd8])])
        guard data.count == size, data.starts(with: [0xff, 0xd8]) else { throw USBLinkError.image }
        return data
    }

    private var transaction: UInt32 = 0
    private func command(_ operation: PTPOperation, _ parameters: [UInt32] = [], data: Data? = nil) async throws -> Data {
        try checkActive()
        guard let camera, opened else { throw USBLinkError.disconnected }
        transaction &+= 1
        let id = transaction
        let packet = PTPAbilities.command(operation, parameters, id: id)
        let (payload, reply) = try await camera.requestSendPTPCommand(packet, outData: data)
        try checkActive()
        guard PTPAbilities.succeeded(reply) else { throw USBLinkError.unsupported }
        return payload
    }

    private func property(_ kind: PTPProperty) async throws -> PTPSetting {
        guard controls.canRead(kind) else { throw USBLinkError.unsupported }
        return try PTPSetting(kind, data: try await command(.propertyDescription, [UInt32(kind.rawValue)]))
    }

    func currentSettings() async -> CameraSettings {
        var settings = CameraSettings()
        let exposure = try? await property(.exposure)
        let whiteBalance = try? await property(.whiteBalance)
        cachedSettings[.exposure] = exposure
        cachedSettings[.whiteBalance] = whiteBalance
        settings.exposure = exposure?.setting
        settings.whiteBalance = whiteBalance?.setting
        if !controls.canWrite(.exposure) { settings.exposure?.ability = [] }
        if !controls.canWrite(.whiteBalance) { settings.whiteBalance?.ability = [] }
        return settings
    }

    func writeSetting(_ setting: CCAPISetting, value: String) async throws -> CCAPISetting {
        guard let kind = PTPProperty(name: setting.name), controls.canWrite(kind) else { throw USBLinkError.unsupported }
        guard let descriptor = cachedSettings[kind], descriptor.setting == setting,
              let raw = descriptor.writable[value] else { throw USBLinkError.unsupported }
        do {
            _ = try await command(.setProperty, [UInt32(kind.rawValue)], data: PTPAbilities.word(raw))
            let confirmed = try await property(kind).setting
            guard confirmed.value == value else { throw CCAPIError.settingReadbackMismatch }
            return confirmed
        } catch CCAPIError.settingReadbackMismatch {
            throw CCAPIError.settingReadbackMismatch
        } catch { throw CCAPIError.settingAcceptedUnconfirmed }
    }

    func triggerShutter() async throws {
        guard controls.canCapture else { throw USBLinkError.unsupported }
        _ = try await command(.capture, [0, 0])
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {}
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) { lost(device) }
    func didRemove(_ device: ICDevice) { lost(device) }
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard device === camera, !closed else { return }
        sessionError = error
        opened = error == nil
    }
    private func lost(_ device: ICDevice) {
        guard device === camera, !closed else { return }
        sessionError = USBLinkError.disconnected
        onRemoval?()
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) { lost(device) }
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        if device === camera { catalogReady = true }
    }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        guard self.camera === camera, catalogReady, receiving, !closed, !queueOverflow else { return }
        for case let file as ICCameraFile in items where file.wasAddedAfterContentCatalogCompleted {
            guard let ref = locator(file) else { continue }
            guard pending.count < 512 else { queueOverflow = true; pending.removeAll(); return }
            if pendingNotices[ref] == nil { pendingNotices[ref] = .now }
            pending.append(ref)
        }
    }
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) { lost(device) }
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
}
