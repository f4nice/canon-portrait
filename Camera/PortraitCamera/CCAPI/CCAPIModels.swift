import Foundation

/// Camera root such as `http://192.168.1.2:8080`. CCAPI paths are appended by the client.
enum CameraAddress {
    /// Address used in Canon's own CCAPI examples. Cameras acting as a Wi-Fi access point often use it; the camera screen wins if it shows something else.
    static let commonExample = "http://192.168.1.2:8080"

    static let configuredOriginKey = "camera.ccapi.configuredOrigin"

    static func initialAddress(saved: String?, paired: URL?) -> String {
        if let saved, let root = try? rootURL(from: saved) { return displayString(for: root) }
        return paired.map(displayString(for:)) ?? ""
    }

    static func rootURL(from raw: String) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw CCAPIError.invalidAddress }
        if !text.contains("://") {
            text = "http://\(text)"
        }
        guard var components = URLComponents(string: text) else { throw CCAPIError.invalidAddress }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw CCAPIError.invalidAddress
        }
        components.scheme = scheme
        guard let host = components.host, !host.isEmpty else { throw CCAPIError.invalidAddress }
        if components.port == nil {
            components.port = scheme == "https" ? 443 : 8080
        }
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw CCAPIError.invalidAddress }
        return url
    }

    static func displayString(for url: URL) -> String {
        var text = url.absoluteString
        while text.hasSuffix("/") {
            text.removeLast()
        }
        return text
    }
}

enum CCAPIName {
    static let aperture = "av"
    static let shutter = "tv"
    static let iso = "iso"
    /// Exposure compensation. CCAPI calls this setting "exposure".
    static let exposure = "exposure"
    static let whiteBalance = "wb"
}

struct CCAPIDevice: Equatable {
    var productName: String?
    var firmwareVersion: String?
    var batteryLevel: String?
}

struct CCAPISetting: Equatable {
    var name: String
    var version: String
    var value: String
    var ability: [String]
}

struct CameraSettings: Equatable {
    var aperture: CCAPISetting?
    var shutter: CCAPISetting?
    var iso: CCAPISetting?
    var exposure: CCAPISetting?
    var whiteBalance: CCAPISetting?
}

enum CCAPIError: Error, Equatable {
    case invalidAddress
    case unreachable
    case timedOut
    case localNetworkDenied
    case cameraCertificate
    case addressNotPaired(paired: String)
    case insecureHTTPBlocked
    case loginRequired
    case cameraTemporarilyRefused
    case cameraLoginHeldBack
    case unauthorized
    case requestFailed(status: Int, message: String?)
    case notCCAPI
    case unexpectedResponse
    case noJPEG
    case cancelled
    case eventPollingBusy
    case eventPollingUnavailable
    case invalidContentLocator
    case settingAcceptedUnconfirmed
    case settingReadbackMismatch

    static func deviceAuthentication(status: Int, challenged: Bool, answered: Bool) -> Self? {
        switch status {
        case 401: return answered ? .unauthorized : .loginRequired
        case 403: return challenged ? .requestFailed(status: 403, message: nil) : .cameraTemporarilyRefused
        default: return nil
        }
    }

    var userMessage: String {
        switch self {
        case .invalidAddress:
            return "相机地址无效。请输入类似 http://192.168.1.2:8080 的局域网地址。"
        case .unreachable:
            return "找不到相机。请确认手机已加入相机 Wi-Fi，并且相机已打开 CCAPI。"
        case .timedOut:
            return "相机没有及时响应。请先在 iPhone 设置里确认 Wi-Fi 连的是相机热点，再核对地址是否为机身当前显示的地址。"
        case .localNetworkDenied:
            return "系统没有允许「人像」访问本地网络。请到 设置 → 隐私与安全性 → 本地网络 打开后再连接。"
        case .addressNotPaired(let paired):
            return "这个地址还没有配对，无法验证机身证书。已配对的机身地址是 \(paired)。请核对机身当前显示的地址；地址变了需要重新配对。"
        case .cameraCertificate:
            return "无法验证机身的 HTTPS 证书。请核对机身地址、日期和已配对的相机证书。"
        case .insecureHTTPBlocked:
            return "系统拦截了明文 HTTP。请使用相机的局域网地址。"
        case .loginRequired:
            return "需要输入机身 CCAPI 账号。"
        case .cameraTemporarilyRefused:
            return "机身暂时拒绝连接，请稍后再试，不要连续点。"
        case .cameraLoginHeldBack:
            return "上次连接时机身连续两次拒绝了登录应答，这次没有再发送，以免机身停止应答约一小时。请把相机关机再开机，然后重新连接。"
        case .unauthorized:
            return "机身拒绝了 CCAPI 登录。请核对相机「用户认证 → 编辑帐户」中的用户名和密码。"
        case .requestFailed(let status, let message):
            if let friendly = CCAPIParsing.localizedCameraMessage(message) {
                return friendly
            }
            if status == 404 {
                return "这台相机没有提供这个 CCAPI 接口。"
            }
            if status == 0 {
                return "相机没有接受这个设置。"
            }
            return "相机返回了错误（HTTP \(status)）。"
        case .notCCAPI:
            return "未能发现可读取的 CCAPI 接口。请核对机身显示的地址和 Camera Control API 状态。"
        case .unexpectedResponse:
            return "相机的响应无法识别。"
        case .noJPEG:
            return "没有找到可下载的 JPEG。如果相机只保存 RAW，请改成 JPEG 或 RAW+JPEG。"
        case .cancelled:
            return "操作已取消。"
        case .eventPollingUnavailable:
            return "这台相机没有应答新照片事件接口，暂时无法自动接收新照片。"
        case .eventPollingBusy:
            return "相机事件或拍摄操作仍在进行，请等待当前操作结束。"
        case .invalidContentLocator:
            return "照片地址不属于当前相机的原始媒体内容，已拒绝下载。"
        case .settingAcceptedUnconfirmed:
            return "设置请求已发出，但生效结果未确认；不会自动重试，请先核对当前参数。"
        case .settingReadbackMismatch:
            return "设置请求已提交，但相机读回值与目标不一致；尚未确认生效，请核对当前参数。"
        }
    }
}

enum CCAPIText {
    static func whiteBalance(_ token: String) -> String {
        switch token {
        case "auto": return "自动"
        case "awbwhite": return "自动（白色优先）"
        case "daylight": return "日光"
        case "shade": return "阴影"
        case "cloudy": return "阴天"
        case "tungsten": return "白炽灯"
        case "whitefluorescent": return "白色荧光灯"
        case "fluorescent": return "荧光灯"
        case "flash": return "闪光灯白平衡"
        case "custom": return "自定义"
        case "colortemp": return "色温"
        default: return token
        }
    }

    static func battery(_ level: String) -> String {
        switch level.lowercased() {
        case "full": return "电量充足"
        case "high": return "电量高"
        case "half": return "电量大约一半"
        case "quarter": return "电量偏低"
        case "low": return "电量低"
        case "empty", "none": return "电量耗尽"
        default:
            if let number = Int(level) { return "电量 \(number)%" }
            return "电量 \(level)"
        }
    }

    static func settingValue(_ setting: CCAPISetting) -> String {
        if setting.name == CCAPIName.whiteBalance {
            return whiteBalance(setting.value)
        }
        return setting.value
    }
}

/// The steps one camera photo goes through, from the event that announced it to the first preview frame.
/// Written to `follow-shot-stages.json` in Caches: step names, sizes and status text only, no image data.
enum FollowShotReceipt {
    private static let lock = NSLock()
    private static var entries: [[String: Any]] = []

    static func note(_ stage: String, _ fields: [String: Any] = [:]) {
        #if DEBUG
        var entry = fields
        entry["stage"] = stage
        entry["time"] = Date().timeIntervalSince1970
        let data: Data? = lock.withLock {
            entries = Array((entries + [entry]).suffix(120))
            return try? JSONSerialization.data(withJSONObject: [
                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                "entries": entries])
        }
        guard let data, let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? data.write(to: cache.appendingPathComponent("follow-shot-stages.json"), options: .atomic)
        #endif
    }
}
