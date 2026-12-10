#if DEBUG && canImport(Network) && canImport(Security)
import CryptoKit
import Foundation
import Network

/// One bounded discovery receipt. Authentication values, certificates and full local addresses are excluded.
final class CameraConnectionTrace: @unchecked Sendable {
    private static let writer = DispatchQueue(label: "camera.discovery.trace")
    private static var newest: UUID?
    private static let localAddressKey = "camera.debug.previousLocalAddress"
    private static let localAddressSaltKey = "camera.debug.localAddressSalt"
    private let id = UUID()
    private let origin: URL
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var events = [[String: Any]]()
    private var receipt = [String: Any]()
    private var previousAddressDigest: Data?
    private var localAddressSalt = Data()
    private var storedLocalAddress = false

    init(root: URL, hasAnchor: Bool, hasLogin: Bool, flowSequence: Int?, sessionSequence: Int?) {
        origin = root
        Self.writer.sync {
            // Keep the receipts of the four flows before this one: camera-discovery.1.json is the most recent.
            if let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
                func file(_ index: Int) -> URL {
                    dir.appendingPathComponent(index == 0 ? "camera-discovery.json" : "camera-discovery.\(index).json")
                }
                try? FileManager.default.removeItem(at: file(4))
                for index in (0..<4).reversed() { try? FileManager.default.moveItem(at: file(index), to: file(index + 1)) }
            }
            Self.newest = id
            receipt = ["attempt": id.uuidString, "started": Date().timeIntervalSince1970,
                       "host": root.host ?? "", "port": root.port ?? (root.scheme == "https" ? 443 : 80),
                       "rootInstalled": hasAnchor, "loginProvisioned": hasLogin]
            receipt["build"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            receipt["flowSequence"] = flowSequence
            receipt["sessionSequence"] = sessionSequence
            let defaults = UserDefaults.standard
            if let salt = defaults.data(forKey: Self.localAddressSaltKey) {
                localAddressSalt = salt
            } else {
                localAddressSalt = Data(UUID().uuidString.utf8)
                defaults.set(localAddressSalt, forKey: Self.localAddressSaltKey)
            }
            previousAddressDigest = defaults.data(forKey: Self.localAddressKey)
        }
        event("session-created")
        event("wifi-interface", Self.wifiInterfaceFields(camera: root.host))
        monitor.pathUpdateHandler = { [weak self] path in
            self?.event("wifi-path", Self.pathFields(path))
        }
        monitor.start(queue: Self.writer)
    }

    deinit { monitor.cancel() }

    /// What the phone's own Wi-Fi interface says about reaching the camera, read locally without any traffic.
    /// `cameraOnLink` false means the phone is not on the camera's subnet, so the request cannot arrive.
    static func wifiInterfaceFields(camera host: String?) -> [String: Any] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return ["interfaceRead": false] }
        defer { freeifaddrs(list) }
        var fields: [String: Any] = ["interfaceRead": true, "ipv4": false]
        var camera = in_addr()
        let cameraIsIPv4 = host.map { inet_pton(AF_INET, $0, &camera) == 1 } ?? false
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            guard String(cString: entry.ifa_name) == "en0", let address = entry.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET), let mask = entry.ifa_netmask else { continue }
            let local = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            fields["ipv4"] = true
            fields["localAddressLastSegment"] = String(UInt32(bigEndian: local) & 0xff)
            fields["prefixLength"] = bits.nonzeroBitCount
            fields["selfAssigned"] = UInt32(bigEndian: local) >> 16 == 0xA9FE
            if cameraIsIPv4 { fields["cameraOnLink"] = local & bits == camera.s_addr & bits }
            break
        }
        return fields
    }

    static func pathFields(_ path: NWPath) -> [String: Any] {
        var info: [String: Any] = ["status": String(describing: path.status),
                                    "wifi": path.usesInterfaceType(.wifi)]
        if path.status == .unsatisfied {
            info["unsatisfiedReason"] = String(describing: path.unsatisfiedReason)
            info["localNetworkDenied"] = path.unsatisfiedReason == .localNetworkDenied
        }
        return info
    }

    static func responseHeaders(_ response: HTTPURLResponse) -> [String: Any] {
        let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")
        let schemes = challenge.map(CameraAuthChallengeDiagnostic.summaries(in:))?
            .compactMap { $0["scheme"] as? String } ?? []
        var fields: [String: Any] = [
            "responseHeaderNames": response.allHeaderFields.keys.map { String(describing: $0).lowercased() }.sorted(),
            "wwwAuthenticatePresent": challenge != nil,
            "wwwAuthenticateSchemes": schemes
        ]
        if let contentType = response.value(forHTTPHeaderField: "Content-Type") {
            let mediaType = contentType.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
            if let mediaType, mediaType.utf8.count <= 96, mediaType.contains("/") { fields["contentType"] = mediaType }
        }
        if let retryAfter = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
           retryAfter.utf8.count <= 64 {
            if let seconds = Int(retryAfter), seconds >= 0 {
                fields["retryAfter"] = retryAfter
            } else {
                let date = DateFormatter()
                date.locale = Locale(identifier: "en_US_POSIX")
                date.timeZone = TimeZone(secondsFromGMT: 0)
                date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                if date.date(from: retryAfter) != nil { fields["retryAfter"] = retryAfter }
            }
        }
        return fields
    }

    static func localAddressParts(_ address: String?) -> (bytes: Data, lastSegment: String)? {
        guard let address else { return nil }
        if let v4 = IPv4Address(address), let last = v4.rawValue.last {
            return (v4.rawValue, String(last))
        }
        let withoutZone = address.split(separator: "%", maxSplits: 1).first.map(String.init) ?? address
        if let v6 = IPv6Address(withoutZone) {
            let last = Array(v6.rawValue.suffix(2))
            return (v6.rawValue, String(UInt16(last[0]) << 8 | UInt16(last[1]), radix: 16))
        }
        return nil
    }

    func localAddressFields(_ address: String?) -> [String: Any] {
        guard let parts = Self.localAddressParts(address) else { return [:] }
        return Self.writer.sync {
            let digest = Data(HMAC<SHA256>.authenticationCode(for: parts.bytes, using: SymmetricKey(data: localAddressSalt)))
            var fields: [String: Any] = ["localAddressLastSegment": parts.lastSegment]
            if let previousAddressDigest { fields["localAddressMatchesPrevious"] = digest == previousAddressDigest }
            if Self.newest == id, !storedLocalAddress {
                storedLocalAddress = true
                UserDefaults.standard.set(digest, forKey: Self.localAddressKey)
            }
            return fields
        }
    }

    static func errorFields(_ error: NSError, depth: Int = 0) -> [String: Any] {
        var info = [String: Any]()
        for (key, value) in error.userInfo {
            switch key {
            case NSUnderlyingErrorKey:
                if depth < 3, let nested = value as? NSError {
                    info[key] = errorFields(nested, depth: depth + 1)
                }
            case "_kCFStreamErrorCodeKey", "_kCFStreamErrorDomainKey":
                if let number = value as? NSNumber { info[key] = number }
            case NSURLErrorFailingURLErrorKey, NSURLErrorFailingURLStringErrorKey:
                if var url = URLComponents(string: String(describing: value)) {
                    url.user = nil; url.password = nil; url.query = nil; url.fragment = nil
                    info[key] = url.string
                }
            case "_NSURLErrorNWPathKey":
                let description = String(describing: value).lowercased()
                info[key] = ["unsatisfied", "satisfied", "local network prohibited", "denied", "wifi"].filter {
                    description.contains($0) && !($0 == "satisfied" && description.contains("unsatisfied"))
                }
            default:
                info[key] = "<omitted>"
            }
        }
        return ["domain": error.domain, "code": error.code, "userInfo": info]
    }

    func event(_ name: String, _ fields: [String: Any] = [:], summary: [String: Any] = [:]) {
        Self.writer.async { [self] in
            guard Self.newest == id, events.count < 96 else { return }
            var item = fields
            item["event"] = name
            item["at"] = Date().timeIntervalSince1970
            events.append(item)
            receipt.merge(summary) { _, new in new }
            receipt["events"] = events
            if let line = try? JSONSerialization.data(withJSONObject: item) {
                NSLog("CCAPI[%@] %@", id.uuidString, String(decoding: line, as: UTF8.self))
            }
            guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                  let data = try? JSONSerialization.data(withJSONObject: receipt) else { return }
            try? data.write(to: dir.appendingPathComponent("camera-discovery.json"), options: .atomic)
        }
    }

    private var tallies = [String: [String: Int]]()
    private var tallyWritten = Date.distantPast

    /// Per-path totals of Digest answers for the whole session. Events stop at 96, these do not.
    func tally(path: String, status: Int, count: Int, upFront: Bool, repeated: Bool, behind: Bool = false) {
        let key = path.range(of: "/contents/").map { String(path[..<$0.upperBound]) + "*" } ?? path
        Self.writer.async { [self] in
            guard Self.newest == id, tallies.count < 48 || tallies[key] != nil else { return }
            var row = tallies[key] ?? [:]
            row["answers", default: 0] += 1
            row["status\(status)", default: 0] += 1
            if !upFront { row["fromChallenge", default: 0] += 1 }
            if repeated { row["repeated", default: 0] += 1 }
            if behind { row["behindAccepted", default: 0] += 1 }
            row["lastCount"] = count
            tallies[key] = row
            receipt["digestTally"] = tallies
            receipt["digestTallyAt"] = Date().timeIntervalSince1970
            // Refusals are written at once, successes at most once a second.
            guard !(200...299).contains(status) || Date().timeIntervalSince(tallyWritten) >= 1 else { return }
            tallyWritten = Date()
            guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                  let data = try? JSONSerialization.data(withJSONObject: receipt) else { return }
            try? data.write(to: dir.appendingPathComponent("camera-discovery.json"), options: .atomic)
        }
    }

    func endDiscovery(_ fields: [String: Any]) {
        monitor.cancel()
        event("discovery-finished", fields, summary: fields.merging(["finished": Date().timeIntervalSince1970]) { _, new in new })
    }

    // After a timeout, compare against a Wi-Fi-bound TCP connection to this one camera.
    // No HTTP bytes or credentials are sent. Readiness establishes only TCP reachability.
    func probeTCP() {
        guard let host = origin.host, let port = UInt16(exactly: origin.port ?? (origin.scheme == "https" ? 443 : 80)),
              let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
        event("wifi-interface", Self.wifiInterfaceFields(camera: host))
        let params = NWParameters.tcp
        params.requiredInterfaceType = .wifi
        let connection = NWConnection(host: .init(host), port: endpointPort, using: params)
        connection.stateUpdateHandler = { [self, weak connection] state in
            guard let connection else { return }
            var fields = connection.currentPath.map(Self.pathFields) ?? [:]
            switch state {
            case .ready: fields["state"] = "ready"
            case .failed(let error): fields["state"] = "failed"; fields["error"] = String(describing: error)
            case .waiting(let error):
                fields["state"] = "waiting"; fields["error"] = String(describing: error)
                event("tcp-probe", fields)
                return
            default: return
            }
            event("tcp-probe", fields)
            connection.cancel()
        }
        connection.start(queue: Self.writer)
        Self.writer.asyncAfter(deadline: .now() + 4) { [self, connection] in
            if case .cancelled = connection.state { return }
            if case .failed = connection.state { return }
            event("tcp-probe-deadline", connection.currentPath.map(Self.pathFields) ?? [:])
            connection.cancel()
        }
    }
}
#endif
