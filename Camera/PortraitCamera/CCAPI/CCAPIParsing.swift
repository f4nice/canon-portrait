import Foundation

/// Tolerant readers for the public CCAPI JSON shape. Cameras vary between `url` and `path`, and between string and number values.
enum CCAPIParsing {
    /// Versions whose API list names the event polling resource with GET, newest first. The list comes from
    /// `/ccapi` or, on bodies that answer it with a short message, from `/ccapi/ver100/topurlfordev`.
    static func eventPollingVersions(in data: Data) -> [String] {
        guard let list = jsonObject(from: data) as? [String: Any] else { return [] }
        var found: [String] = []
        for (key, value) in list {
            guard let version = versionTokens(in: key).first, let entries = value as? [[String: Any]] else { continue }
            let listed = entries.contains { entry in
                let path = (entry["path"] as? String) ?? (entry["url"] as? String) ?? ""
                return path.hasSuffix("/event/polling") && (entry["get"] as? Bool ?? true)
            }
            if listed, !found.contains(version) { found.append(version) }
        }
        return found.sorted { versionRank($0) > versionRank($1) }
    }

    static func versions(in data: Data) -> [String] {
        guard let json = jsonObject(from: data) else {
            return versionTokens(in: String(data: data, encoding: .utf8) ?? "")
                .sorted { versionRank($0) > versionRank($1) }
        }
        var found = Set(versionTokens(in: String(data: data, encoding: .utf8) ?? ""))
        if let dictionary = json as? [String: Any] {
            for key in dictionary.keys {
                found.formUnion(versionTokens(in: key))
            }
        }
        for string in collectStrings(json) {
            found.formUnion(versionTokens(in: string))
        }
        return found.sorted { versionRank($0) > versionRank($1) }
    }

    static func device(from data: Data) -> CCAPIDevice {
        guard let object = jsonObject(from: data) as? [String: Any] else {
            return CCAPIDevice()
        }
        return CCAPIDevice(
            productName: object["productname"] as? String,
            firmwareVersion: object["firmwareversion"] as? String,
            batteryLevel: nil
        )
    }

    static func batteryLevel(from data: Data) -> String? {
        guard let object = jsonObject(from: data) as? [String: Any],
              let list = object["batterylist"] as? [Any] else {
            return nil
        }
        for item in list {
            guard let entry = item as? [String: Any], let level = entry["level"] else { continue }
            if let text = stringify(level) { return text }
        }
        return nil
    }

    static func setting(from data: Data) throws -> (value: String, ability: [String]) {
        guard let object = jsonObject(from: data) as? [String: Any] else {
            throw CCAPIError.unexpectedResponse
        }
        if object["value"] == nil, object["message"] != nil {
            throw CCAPIError.requestFailed(status: 0, message: object["message"] as? String)
        }
        guard let raw = object["value"], let value = stringify(raw) else {
            throw CCAPIError.unexpectedResponse
        }
        let ability = (object["ability"] as? [Any])?.compactMap { stringify($0) } ?? []
        return (value, ability)
    }

    static func addedContents(from data: Data) -> [String] {
        guard let object = jsonObject(from: data) as? [String: Any],
              let value = object["addedcontents"] else {
            return []
        }
        return collectStrings(value)
    }

    static func contentLocators(from data: Data) -> [String] {
        guard let json = jsonObject(from: data) else { return [] }
        return collectStrings(json).filter { locator in
            locator.lowercased().contains("contents/")
        }
    }

    static func message(in data: Data) -> String? {
        guard let object = jsonObject(from: data) as? [String: Any] else { return nil }
        return object["message"] as? String
    }

    static func localizedCameraMessage(_ message: String?) -> String? {
        guard let message, !message.isEmpty else { return nil }
        switch message {
        case "Device busy":
            return "相机正忙，请稍后再试。"
        case "During shooting or recording":
            return "相机正在拍摄或录像。"
        case "Mode not supported":
            return "当前相机模式不支持这个操作。"
        case "Out of focus":
            return "对焦失败，请对准人物后再拍。"
        case "Can not write to card", "Cannot write to card":
            return "相机无法把照片写入存储卡。"
        case "Invalid parameter":
            return "相机不接受这个参数。"
        case "Taken in preparation":
            return "相机还在准备连接，请稍后再试。"
        default:
            return "相机返回了错误（\(message)）。"
        }
    }

    static func isJPEGLocator(_ locator: String) -> Bool {
        let path = pathWithoutQuery(locator).lowercased()
        return path.hasSuffix(".jpg") || path.hasSuffix(".jpeg")
    }

    static func isMediaLocator(_ locator: String) -> Bool {
        let path = pathWithoutQuery(locator).lowercased()
        let extensions = [".jpg", ".jpeg", ".cr2", ".cr3", ".hif", ".heif", ".heic", ".mov", ".mp4", ".wav"]
        return extensions.contains { path.hasSuffix($0) }
    }

    static func filename(_ locator: String) -> String {
        let path = pathWithoutQuery(locator)
        return path.split(separator: "/").last.map(String.init) ?? path
    }

    static func firstJPEG(in data: Data, maxBytes: Int = 3_000_000) -> Data? {
        var reader = JPEGFrameReader(maxBytes: maxBytes)
        for byte in data {
            if let frame = reader.append(byte) {
                return frame
            }
            if reader.overflowed { return nil }
        }
        return nil
    }

    /// What an original download turned out to be. `trailingBytes` counts data after the first complete image:
    /// camera files may carry further pictures there, so it is recorded and no longer a reason to refuse.
    struct OriginalJPEGCheck: Equatable {
        var branch: String
        var frameBytes = 0
        var trailingBytes = 0
        var accepted: Bool { branch == "ok" }
    }

    static func checkOriginalJPEG(_ data: Data, maxBytes: Int) -> OriginalJPEGCheck {
        guard data.count <= maxBytes else { return OriginalJPEGCheck(branch: "too-large") }
        guard !data.isEmpty else { return OriginalJPEGCheck(branch: "empty") }
        guard data.starts(with: [0xFF, 0xD8]) else { return OriginalJPEGCheck(branch: "not-jpeg-start") }
        guard let frame = firstJPEG(in: data, maxBytes: maxBytes) else {
            return OriginalJPEGCheck(branch: "no-complete-image")
        }
        return OriginalJPEGCheck(branch: "ok", frameBytes: frame.count, trailingBytes: data.count - frame.count)
    }

    /// Original downloads must be the file itself from its first byte, not a JPEG found inside a wrapper, and
    /// must hold one complete image.
    static func originalJPEG(in data: Data, maxBytes: Int) -> Data? {
        checkOriginalJPEG(data, maxBytes: maxBytes).accepted ? data : nil
    }

    static func jsonObject(from data: Data) -> Any? {
        var payload = data
        if payload.starts(with: [0xEF, 0xBB, 0xBF]), payload.count >= 3 {
            payload = payload.dropFirst(3)
        }
        let trimmed = payload.drop { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
        guard let first = trimmed.first, first == UInt8(ascii: "{") || first == UInt8(ascii: "[") else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: Data(trimmed))
    }

    private static func pathWithoutQuery(_ locator: String) -> String {
        locator.split(separator: "?", maxSplits: 1).first.map(String.init) ?? locator
    }

    private static func collectStrings(_ value: Any) -> [String] {
        if let text = value as? String { return [text] }
        if let list = value as? [Any] { return list.flatMap { collectStrings($0) } }
        if let dictionary = value as? [String: Any] {
            return dictionary.values.flatMap { collectStrings($0) }
        }
        return []
    }

    private static func versionTokens(in text: String) -> [String] {
        let characters = Array(text)
        var index = 0
        var tokens: [String] = []
        while index + 3 < characters.count {
            let isVersion = characters[index] == "v"
                && characters[index + 1] == "e"
                && characters[index + 2] == "r"
                && characters[index + 3].isNumber
            if isVersion {
                var end = index + 3
                while end < characters.count, characters[end].isNumber {
                    end += 1
                }
                tokens.append(String(characters[index..<end]))
                index = end
            } else {
                index += 1
            }
        }
        return tokens
    }

    private static func versionRank(_ token: String) -> Int {
        let digits = token.drop(while: { !$0.isNumber })
        return Int(digits) ?? -1
    }

    private static func stringify(_ value: Any) -> String? {
        if value is NSNull { return nil }
        if let text = value as? String { return text }
        guard let number = value as? NSNumber else { return nil }
        if String(describing: type(of: number)).contains("Boolean") {
            return nil
        }
        let scalar = number.doubleValue
        if scalar.rounded() == scalar, abs(scalar) < 1_000_000_000 {
            return String(Int(scalar))
        }
        return String(format: "%.4g", locale: Locale(identifier: "en_US_POSIX"), scalar)
    }
}

/// Stops at the first real JPEG end marker, skipping the thumbnail stored inside APP segments.
struct JPEGFrameReader {
    private enum Phase {
        case hunt
        case huntFF
        case betweenMarkers
        case marker
        case lengthHigh
        case lengthLow
        case skip
        case scan
        case scanFF
    }

    private let maxBytes: Int
    private var phase: Phase = .hunt
    private var frame: [UInt8] = []
    private var lengthHigh: UInt8 = 0
    private var skipRemaining = 0
    private var scanAfterSegment = false
    private(set) var overflowed = false

    init(maxBytes: Int = 3_000_000) {
        self.maxBytes = maxBytes
    }

    mutating func append(_ byte: UInt8) -> Data? {
        if overflowed { return nil }
        switch phase {
        case .hunt:
            if byte == 0xFF { phase = .huntFF }
            return nil
        case .huntFF:
            if byte == 0xD8 {
                frame = [0xFF, 0xD8]
                if frame.count > maxBytes {
                    overflowed = true
                    return nil
                }
                phase = .betweenMarkers
            } else if byte != 0xFF {
                phase = .hunt
            }
            return nil
        default:
            frame.append(byte)
            if frame.count > maxBytes {
                overflowed = true
                return nil
            }
            return advance(byte)
        }
    }

    private mutating func advance(_ byte: UInt8) -> Data? {
        switch phase {
        case .betweenMarkers:
            if byte == 0xFF { phase = .marker }
            return nil
        case .marker:
            if byte == 0xFF { return nil }
            if byte == 0xD9 {
                return finish()
            }
            if byte == 0x00 || (byte >= 0xD0 && byte <= 0xD7) {
                phase = .betweenMarkers
                return nil
            }
            scanAfterSegment = byte == 0xDA
            phase = .lengthHigh
            return nil
        case .lengthHigh:
            lengthHigh = byte
            phase = .lengthLow
            return nil
        case .lengthLow:
            let length = (Int(lengthHigh) << 8) | Int(byte)
            let payload = length - 2
            if payload < 0 {
                overflowed = true
                return nil
            }
            if payload == 0 {
                phase = scanAfterSegment ? .scan : .betweenMarkers
                scanAfterSegment = false
            } else {
                skipRemaining = payload
                phase = .skip
            }
            return nil
        case .skip:
            skipRemaining -= 1
            if skipRemaining == 0 {
                phase = scanAfterSegment ? .scan : .betweenMarkers
                scanAfterSegment = false
            }
            return nil
        case .scan:
            if byte == 0xFF { phase = .scanFF }
            return nil
        case .scanFF:
            if byte == 0x00 || (byte >= 0xD0 && byte <= 0xD7) {
                phase = .scan
                return nil
            }
            if byte == 0xFF { return nil }
            if byte == 0xD9 { return finish() }
            phase = .betweenMarkers
            return nil
        case .hunt, .huntFF:
            return nil
        }
    }

    private mutating func finish() -> Data {
        let data = Data(frame)
        phase = .hunt
        frame = []
        lengthHigh = 0
        skipRemaining = 0
        scanAfterSegment = false
        return data
    }
}
