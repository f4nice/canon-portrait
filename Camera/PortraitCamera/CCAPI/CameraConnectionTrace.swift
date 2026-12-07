#if DEBUG && canImport(Network) && canImport(Security)
import Foundation
import Network

/// One bounded discovery receipt. Camera credentials, certificate data and headers never enter it.
final class CameraConnectionTrace: @unchecked Sendable {
    private static let writer = DispatchQueue(label: "camera.discovery.trace")
    private static var newest: UUID?
    private let id = UUID()
    private let origin: URL
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var events = [[String: Any]]()
    private var receipt = [String: Any]()

    init(root: URL, hasAnchor: Bool, hasLogin: Bool) {
        origin = root
        Self.writer.sync {
            Self.newest = id
            receipt = ["attempt": id.uuidString, "started": Date().timeIntervalSince1970,
                       "host": root.host ?? "", "port": root.port ?? (root.scheme == "https" ? 443 : 80),
                       "rootInstalled": hasAnchor, "loginProvisioned": hasLogin]
        }
        event("session-created")
        monitor.pathUpdateHandler = { [weak self] path in
            self?.event("wifi-path", Self.pathFields(path))
        }
        monitor.start(queue: Self.writer)
    }

    deinit { monitor.cancel() }

    static func pathFields(_ path: NWPath) -> [String: Any] {
        var info: [String: Any] = ["status": String(describing: path.status),
                                    "wifi": path.usesInterfaceType(.wifi)]
        if path.status == .unsatisfied {
            info["unsatisfiedReason"] = String(describing: path.unsatisfiedReason)
            info["localNetworkDenied"] = path.unsatisfiedReason == .localNetworkDenied
        }
        return info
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

    func endDiscovery(_ fields: [String: Any]) {
        monitor.cancel()
        event("discovery-finished", fields, summary: fields.merging(["finished": Date().timeIntervalSince1970]) { _, new in new })
    }

    // After a timeout, compare against a Wi-Fi-bound TCP connection to this one camera.
    // No HTTP bytes or credentials are sent. Readiness establishes only TCP reachability.
    func probeTCP() {
        guard let host = origin.host, let port = UInt16(exactly: origin.port ?? (origin.scheme == "https" ? 443 : 80)),
              let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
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
