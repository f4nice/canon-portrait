import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// HTTP client for Canon's public Camera Control API.
///
/// Paths follow the published CCAPI list (ver100 and later versions the camera advertises):
/// `GET /ccapi`, `deviceinformation`, `devicestatus/battery`,
/// `shooting/settings/{av,tv,iso,exposure,wb}`,
/// `POST shooting/liveview`, `GET shooting/liveview/flip`,
/// `POST shooting/control/shutterbutton`, `GET event/polling`, and `contents`.
/// Flash endpoints are intentionally not called. The app only gives flash advice.
actor CCAPIClient {
    let root: URL
    private let versions: [String]
    private let session: URLSession
    private var deviceInfo: CCAPIDevice
    private var liveViewVersion: String?
    private var frameInFlight = false
    private var eventPollInFlight = false
    private var legacyCaptureInProgress = false
    private var shutterInFlight = false

    static func connect(root: URL) async throws -> CCAPIClient {
        let session = try makeSession(for: root)
        do {
            return try await connect(root: root, session: session)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    /// Allows an isolated URLProtocol session in transport checks.
    static func connect(root: URL, session: URLSession) async throws -> CCAPIClient {
        let versions = try await discoverVersions(session: session, root: root)
        let device = try await fetchDevice(session: session, root: root, versions: versions)
        return CCAPIClient(root: root, versions: versions, session: session, deviceInfo: device)
    }

    private init(root: URL, versions: [String], session: URLSession, deviceInfo: CCAPIDevice) {
        self.root = root
        self.versions = versions
        self.session = session
        self.deviceInfo = deviceInfo
    }

    func device() -> CCAPIDevice {
        deviceInfo
    }

    func shutdown() {
        session.invalidateAndCancel()
    }

    func currentSettings() async -> CameraSettings {
        CameraSettings(
            aperture: await readOptional(CCAPIName.aperture),
            shutter: await readOptional(CCAPIName.shutter),
            iso: await readOptional(CCAPIName.iso),
            exposure: await readOptional(CCAPIName.exposure),
            whiteBalance: await readOptional(CCAPIName.whiteBalance)
        )
    }

    func writeSetting(_ setting: CCAPISetting, value: String) async throws -> CCAPISetting {
        guard setting.ability.contains(value) else {
            throw CCAPIError.requestFailed(status: 0, message: "Invalid parameter")
        }
        let body = try JSONSerialization.data(withJSONObject: ["value": value])
        let path = "/ccapi/\(setting.version)/shooting/settings/\(setting.name)"
        if Task.isCancelled { throw CCAPIError.cancelled }
        do {
            _ = try await send(path: path, method: "PUT", body: body, timeout: 8)
        } catch let error as CCAPIError {
            switch error {
            case .timedOut, .unreachable, .cancelled:
                // Losing the response does not prove that the PUT failed to change the camera.
                throw CCAPIError.settingAcceptedUnconfirmed
            case .requestFailed(let status, _) where (500...599).contains(status):
                // A server error may happen after applying the setting; require explicit recovery.
                throw CCAPIError.settingAcceptedUnconfirmed
            default:
                throw error
            }
        }
        let confirmed: (value: String, ability: [String])
        do {
            let result = try await send(path: path, method: "GET", body: nil, timeout: 8)
            confirmed = try CCAPIParsing.setting(from: result.data)
        } catch {
            // The PUT may already have changed the camera. Never invent a successful readback.
            throw CCAPIError.settingAcceptedUnconfirmed
        }
        guard confirmed.value == value else { throw CCAPIError.settingReadbackMismatch }
        return CCAPISetting(name: setting.name, version: setting.version,
                            value: confirmed.value, ability: confirmed.ability)
    }

    /// One consumer at a time, including across actor suspension points.
    func pollAddedEvents() async throws -> [String] {
        guard !eventPollInFlight, !legacyCaptureInProgress else { throw CCAPIError.eventPollingBusy }
        eventPollInFlight = true
        defer { eventPollInFlight = false }
        return canonicalBatch(try await pollAdded())
    }

    /// Only triggers the shutter. The application's single event consumer owns all polling.
    func triggerShutter() async throws {
        guard !legacyCaptureInProgress, !shutterInFlight else { throw CCAPIError.eventPollingBusy }
        shutterInFlight = true
        defer { shutterInFlight = false }
        try await releaseShutter()
    }

    /// Canonical media identity: same camera origin, original content path, no display query.
    nonisolated func canonicalContentLocator(_ locator: String) -> String? {
        guard !locator.isEmpty, locator == locator.trimmingCharacters(in: .whitespacesAndNewlines),
              !locator.contains("\\"), !locator.hasPrefix("//"),
              !locator.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        guard let raw = URLComponents(string: locator),
              !raw.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !raw.percentEncodedPath.lowercased().contains("%2f"),
              !raw.percentEncodedPath.lowercased().contains("%5c") else { return nil }
        let absolute: URL?
        if locator.hasPrefix("/") || locator.hasPrefix("ccapi/") {
            absolute = URL(string: locator.hasPrefix("/") ? locator : "/" + locator, relativeTo: root)?.absoluteURL
        } else {
            absolute = URL(string: locator)
        }
        guard let absolute, Self.sameOrigin(absolute, root),
              let supplied = URLComponents(url: absolute, resolvingAgainstBaseURL: true),
              supplied.user == nil, supplied.password == nil else { return nil }
        let encodedPath = supplied.percentEncodedPath.lowercased()
        guard !encodedPath.contains("%2f"), !encodedPath.contains("%5c") else { return nil }
        let path = supplied.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 5, parts[0].isEmpty, parts[1] == "ccapi",
              parts[2].hasPrefix("ver"), !parts[2].dropFirst(3).isEmpty,
              parts[2].dropFirst(3).allSatisfy({ $0.isASCII && $0.isNumber }),
              parts[3] == "contents", !path.contains("%"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              CCAPIParsing.isMediaLocator(path),
              var canonical = URLComponents(url: root, resolvingAgainstBaseURL: true) else { return nil }
        canonical.user = nil
        canonical.password = nil
        canonical.path = path
        canonical.query = nil
        canonical.fragment = nil
        return canonical.url?.absoluteString
    }

    func downloadOriginalJPEG(_ locator: String) async throws -> Data {
        guard let canonical = canonicalContentLocator(locator) else { throw CCAPIError.invalidContentLocator }
        return try await downloadJPEG(canonical)
    }

    private func canonicalBatch(_ locators: [String]) -> [String] {
        var seen = Set<String>()
        return locators.compactMap { locator in
            guard let canonical = canonicalContentLocator(locator), seen.insert(canonical).inserted else { return nil }
            return canonical
        }
    }

    func startLiveView() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "liveviewsize": "small",
            "cameradisplay": "on"
        ])
        var lastError: CCAPIError = .unexpectedResponse
        let ordered = preferredVersions(startingWith: liveViewVersion)
        for version in ordered {
            do {
                _ = try await send(
                    path: "/ccapi/\(version)/shooting/liveview",
                    method: "POST",
                    body: body,
                    timeout: 8
                )
                liveViewVersion = version
                return
            } catch let error as CCAPIError {
                lastError = error
                if shouldTryAnotherVersion(error) { continue }
                throw error
            }
        }
        throw lastError
    }

    func stopLiveView() async {
        guard let body = try? JSONSerialization.data(withJSONObject: ["liveviewsize": "off"]) else { return }
        let ordered = preferredVersions(startingWith: liveViewVersion)
        for version in ordered {
            let path = "/ccapi/\(version)/shooting/liveview"
            if let status = try? await send(path: path, method: "POST", body: body, timeout: 4).status,
               (200...299).contains(status) {
                return
            }
            if let status = try? await send(path: path, method: "DELETE", body: nil, timeout: 4).status,
               (200...299).contains(status) {
                return
            }
        }
    }

    func waitUntilIdle() async {
        for _ in 0..<40 where frameInFlight {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func liveViewFrame() async throws -> Data {
        frameInFlight = true
        defer { frameInFlight = false }
        var lastError: CCAPIError = .unexpectedResponse
        for version in preferredVersions(startingWith: liveViewVersion) {
            do {
                let data = try await firstJPEG(
                    path: "/ccapi/\(version)/shooting/liveview/flip",
                    timeout: 5
                )
                liveViewVersion = version
                return data
            } catch let error as CCAPIError {
                lastError = error
                if shouldTryAnotherVersion(error) { continue }
                throw error
            }
        }
        throw lastError
    }

    private func shouldTryAnotherVersion(_ error: CCAPIError) -> Bool {
        switch error {
        case .cancelled, .unauthorized, .timedOut, .unreachable, .insecureHTTPBlocked, .cameraCertificate, .invalidAddress,
             .localNetworkDenied, .addressNotPaired,
             .eventPollingBusy, .invalidContentLocator, .settingAcceptedUnconfirmed, .settingReadbackMismatch:
            return false
        case .requestFailed(_, _), .notCCAPI, .unexpectedResponse, .noJPEG:
            return true
        }
    }

    /// Drains old events, releases the shutter with AF, then downloads a newly reported JPEG.
    func captureJPEG() async throws -> Data {
        guard !legacyCaptureInProgress, !eventPollInFlight, !shutterInFlight else { throw CCAPIError.eventPollingBusy }
        legacyCaptureInProgress = true
        defer { legacyCaptureInProgress = false }
        // Without a successful drain, a queued old JPEG event could be mistaken for this shot.
        _ = try await pollAdded()
        try await releaseShutter()
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            try Task.checkCancellation()
            let added: [String]
            do {
                added = try await pollAdded()
            } catch let error as CCAPIError {
                if case .unauthorized = error { throw error }
                if case .cancelled = error { throw error }
                added = []
            }
            if let locator = newest(canonicalBatch(added).filter(CCAPIParsing.isJPEGLocator)) {
                return try await downloadOriginalJPEG(locator)
            }
            try await Task.sleep(for: .milliseconds(450))
        }
        throw CCAPIError.noJPEG
    }

    private func readOptional(_ name: String) async -> CCAPISetting? {
        try? await readSetting(name: name, preferredVersion: nil)
    }

    private func readSetting(name: String, preferredVersion: String?) async throws -> CCAPISetting {
        var lastError: CCAPIError = .requestFailed(status: 404, message: nil)
        for version in preferredVersions(startingWith: preferredVersion) {
            do {
                let result = try await send(
                    path: "/ccapi/\(version)/shooting/settings/\(name)",
                    method: "GET",
                    body: nil,
                    timeout: 8
                )
                let parsed = try CCAPIParsing.setting(from: result.data)
                #if DEBUG && canImport(Security)
                (session.delegate as? CCAPISessionDelegate)?.trace?.event(
                    "setting-read", ["path": "/ccapi/\(version)/shooting/settings/\(name)",
                                     "status": result.status, "value": parsed.value])
                #endif
                return CCAPISetting(name: name, version: version, value: parsed.value, ability: parsed.ability)
            } catch let error as CCAPIError {
                lastError = error
                if case .cancelled = error { throw error }
                if case .unauthorized = error { throw error }
            } catch {
                lastError = .unexpectedResponse
            }
        }
        throw lastError
    }

    private func releaseShutter() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["af": true])
        guard let version = versions.contains("ver100") ? "ver100" : versions.first else { throw CCAPIError.notCCAPI }
        // Never retry a control POST on another version after an ambiguous outcome.
        _ = try await send(path: "/ccapi/\(version)/shooting/control/shutterbutton",
                           method: "POST", body: body, timeout: 20)
    }

    private func pollAdded() async throws -> [String] {
        var lastError: CCAPIError = .unexpectedResponse
        for version in versions {
            do {
                let result = try await send(
                    path: "/ccapi/\(version)/event/polling",
                    method: "GET",
                    body: nil,
                    query: [URLQueryItem(name: "continue", value: "off")],
                    timeout: 6
                )
                guard let object = CCAPIParsing.jsonObject(from: result.data) as? [String: Any] else {
                    throw CCAPIError.unexpectedResponse
                }
                if object["addedcontents"] == nil, let message = object["message"] {
                    throw CCAPIError.requestFailed(status: 0, message: message as? String)
                }
                if let contents = object["addedcontents"],
                   !(contents is String) && !(contents is [Any]) && !(contents is [String: Any]) {
                    throw CCAPIError.unexpectedResponse
                }
                return CCAPIParsing.addedContents(from: result.data)
            } catch let error as CCAPIError {
                lastError = error
                if case .requestFailed(let status, _) = error, status == 404 { continue }
                throw error
            }
        }
        throw lastError
    }

    private func downloadJPEG(_ locator: String) async throws -> Data {
        guard CCAPIParsing.isJPEGLocator(locator) else { throw CCAPIError.noJPEG }
        let direct = try await send(path: locator, method: "GET", body: nil, timeout: 30).data
        guard let original = CCAPIParsing.originalJPEG(in: direct, maxBytes: 128 * 1024 * 1024) else {
            throw CCAPIError.noJPEG
        }
        return original
    }

    private func newest(_ locators: [String]) -> String? {
        locators.max {
            CCAPIParsing.filename($0).localizedStandardCompare(CCAPIParsing.filename($1)) == .orderedAscending
        }
    }

    private func preferredVersions(startingWith preferred: String?) -> [String] {
        guard let preferred, versions.contains(preferred) else { return versions }
        return [preferred] + versions.filter { $0 != preferred }
    }

    private struct HTTPResult {
        var status: Int
        var data: Data
    }

    private func send(
        path: String,
        method: String,
        body: Data?,
        query: [URLQueryItem] = [],
        timeout: TimeInterval
    ) async throws -> HTTPResult {
        guard let url = makeURL(path: path, query: query) else { throw CCAPIError.unexpectedResponse }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await Self.load(request, session: session)
        } catch let error as URLError {
            throw Self.failure(for: error, session: session)
        } catch is CancellationError {
            throw CCAPIError.cancelled
        } catch {
            throw CCAPIError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw CCAPIError.unexpectedResponse }
        guard let responseURL = http.url, Self.sameOrigin(responseURL, root) else { throw CCAPIError.unexpectedResponse }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw CCAPIError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            throw CCAPIError.requestFailed(status: http.statusCode, message: CCAPIParsing.message(in: data))
        }
        return HTTPResult(status: http.statusCode, data: data)
    }

    private func firstJPEG(path: String, timeout: TimeInterval) async throws -> Data {
        let result = try await send(path: path, method: "GET", body: nil, timeout: timeout)
        guard let jpeg = CCAPIParsing.firstJPEG(in: result.data) else {
            throw CCAPIError.unexpectedResponse
        }
        return jpeg
    }

    private func makeURL(path: String, query: [URLQueryItem]) -> URL? {
        let base: URL?
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            base = URL(string: path)
        } else {
            let absolutePath = path.hasPrefix("/") ? path : "/" + path
            base = URL(string: absolutePath, relativeTo: root)?.absoluteURL
        }
        guard let base, var components = URLComponents(url: base, resolvingAgainstBaseURL: true) else {
            return nil
        }
        guard let destination = components.url, Self.sameOrigin(destination, root),
              components.user == nil, components.password == nil else { return nil }
        if !query.isEmpty {
            var items = components.queryItems ?? []
            items.append(contentsOf: query)
            components.queryItems = items
        }
        return components.url
    }

    private static func discoverVersions(session: URLSession, root: URL) async throws -> [String] {
        let rootResult = try await perform(session: session, root: root, path: "/ccapi", method: "GET", timeout: 18)
        if (200...299).contains(rootResult.status) {
            let parsed = CCAPIParsing.versions(in: rootResult.data)
            #if DEBUG && canImport(Security)
            (session.delegate as? CCAPISessionDelegate)?.trace?.event(
                "discovery-versions", ["versions": parsed, "responseBytes": rootResult.data.count])
            #endif
            if !parsed.isEmpty { return parsed }
        } else if rootResult.status == 401 || rootResult.status == 403 {
            throw CCAPIError.unauthorized
        }
        var found: [String] = []
        var rejectedLogin = false
        for candidate in ["ver130", "ver120", "ver110", "ver100"] {
            let probe = try? await perform(
                session: session,
                root: root,
                path: "/ccapi/\(candidate)/deviceinformation",
                method: "GET",
                timeout: 5
            )
            guard let probe else { continue }
            if (200...299).contains(probe.status) {
                found.append(candidate)
            } else if probe.status == 401 || probe.status == 403 {
                rejectedLogin = true
            }
        }
        if found.isEmpty { throw rejectedLogin ? CCAPIError.unauthorized : CCAPIError.notCCAPI }
        return found
    }

    private static func fetchDevice(session: URLSession, root: URL, versions: [String]) async throws -> CCAPIDevice {
        var lastError: CCAPIError = .notCCAPI
        for version in versions {
            do {
                let info = try await perform(
                    session: session,
                    root: root,
                    path: "/ccapi/\(version)/deviceinformation",
                    method: "GET",
                    timeout: 6
                )
                guard (200...299).contains(info.status) else {
                    if info.status == 401 || info.status == 403 { throw CCAPIError.unauthorized }
                    lastError = .requestFailed(status: info.status, message: CCAPIParsing.message(in: info.data))
                    continue
                }
                var device = CCAPIParsing.device(from: info.data)
                guard [device.productName, device.firmwareVersion].compactMap({ $0 }).contains(where: {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }) else {
                    lastError = .notCCAPI
                    continue
                }
                #if DEBUG && canImport(Security)
                (session.delegate as? CCAPISessionDelegate)?.trace?.event(
                    "device-read", ["path": "/ccapi/\(version)/deviceinformation", "status": info.status,
                                    "model": device.productName ?? ""])
                #endif
                if let battery = try? await perform(
                    session: session,
                    root: root,
                    path: "/ccapi/\(version)/devicestatus/battery",
                    method: "GET",
                    timeout: 5
                ), (200...299).contains(battery.status) {
                    device.batteryLevel = CCAPIParsing.batteryLevel(from: battery.data)
                }
                return device
            } catch let error as CCAPIError {
                lastError = error
                if case .unauthorized = error { throw error }
                if case .cancelled = error { throw error }
            }
        }
        throw lastError
    }

    private static func perform(
        session: URLSession,
        root: URL,
        path: String,
        method: String,
        timeout: TimeInterval
    ) async throws -> (status: Int, data: Data) {
        guard let url = URL(string: path, relativeTo: root)?.absoluteURL else {
            throw CCAPIError.unexpectedResponse
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        #if DEBUG && canImport(Security)
        let trace = (session.delegate as? CCAPISessionDelegate)?.trace
        trace?.event("request", ["method": method, "url": url.absoluteString, "requestTimeout": timeout,
                                  "sessionRequestTimeout": session.configuration.timeoutIntervalForRequest,
                                  "sessionResourceTimeout": session.configuration.timeoutIntervalForResource])
        #endif
        do {
            let (data, response) = try await load(request, session: session)
            guard let http = response as? HTTPURLResponse else { throw CCAPIError.unexpectedResponse }
            #if DEBUG && canImport(Security)
            trace?.event("response", ["url": url.absoluteString, "status": http.statusCode])
            if path == "/ccapi" { trace?.endDiscovery(["status": http.statusCode]) }
            #endif
            return (http.statusCode, data)
        } catch let error as CCAPIError {
            throw error
        } catch let error as URLError {
            #if DEBUG && canImport(Security)
            trace?.event("request-error", CameraConnectionTrace.errorFields(error as NSError))
            if path == "/ccapi" {
                trace?.endDiscovery(["urlError": error.code.rawValue])
                if error.code == .timedOut { trace?.probeTCP() }
            }
            #endif
            throw failure(for: error, session: session)
        } catch is CancellationError {
            throw CCAPIError.cancelled
        } catch {
            throw CCAPIError.unreachable
        }
    }

    /// Sends one request. When the camera asks for a Digest algorithm that the system never
    /// raises as a challenge, answers it once here for the paired HTTPS origin only.
    private static func load(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        #if canImport(Security)
        guard let delegate = session.delegate as? CCAPISessionDelegate else {
            return try await session.data(for: request)
        }
        var signed = request
        delegate.signAhead(&signed)
        let first = try await session.data(for: signed)
        guard let http = first.1 as? HTTPURLResponse, http.statusCode == 401,
              let retry = delegate.signedRetry(of: signed, after: http) else { return first }
        return try await session.data(for: retry)
        #else
        return try await session.data(for: request)
        #endif
    }

    private static func failure(for error: URLError, session: URLSession) -> Error {
        let mapped = map(error)
        #if canImport(Security)
        guard let delegate = session.delegate as? CCAPISessionDelegate else { return mapped }
        if let failure = delegate.pairingFailure { return failure }
        if mapped == .cameraCertificate, let paired = delegate.pairedElsewhere {
            return CCAPIError.addressNotPaired(paired: paired)
        }
        #endif
        return mapped
    }

    private static func makeSession(for root: URL) throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.allowsCellularAccess = false
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = CCAPISessionDelegate()
        #if canImport(Security)
        if root.scheme?.lowercased() == "https", let host = root.host, let profile = try CameraTrustProfile.load() {
            if profile.matches(host: host, port: root.port ?? 443) {
                delegate.cameraTrust = profile
                delegate.cameraLogin = try CameraDigestLogin.load(for: profile)
            } else {
                // The typed address has no pairing. Name the paired one if the certificate is then rejected.
                delegate.pairedElsewhere = CameraAddress.displayString(for: profile.origin)
            }
        }
        #if DEBUG
        delegate.trace = CameraConnectionTrace(root: root, hasAnchor: delegate.cameraTrust != nil, hasLogin: delegate.cameraLogin != nil)
        #endif
        #endif
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private nonisolated static func sameOrigin(_ left: URL, _ right: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return left.scheme?.lowercased() == right.scheme?.lowercased()
            && left.host?.lowercased() == right.host?.lowercased() && port(left) == port(right)
    }

    /// Allows the Digest fallback to run against an isolated URLProtocol session in transport checks.
    #if canImport(Security)
    static func checkSession(configuration: URLSessionConfiguration, login: CameraDigestLogin) -> URLSession {
        let delegate = CCAPISessionDelegate()
        delegate.cameraLogin = login
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }
    #endif

    private static func map(_ error: URLError) -> CCAPIError {
        // iOS reports a refused Local Network permission as an unsatisfied path, not as a timeout.
        if let path = (error as NSError).userInfo["_NSURLErrorNWPathKey"],
           String(describing: path).lowercased().contains("local network prohibited") {
            return .localNetworkDenied
        }
        switch error.code {
        case .timedOut:
            return .timedOut
        case .cancelled:
            return .cancelled
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .secureConnectionFailed:
            return .cameraCertificate
        case .appTransportSecurityRequiresSecureConnection:
            return .insecureHTTPBlocked
        default:
            return .unreachable
        }
    }
}

private final class CCAPISessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    #if canImport(Security)
    // Configured before the session is created. Each session is restricted to one camera origin.
    fileprivate var cameraTrust: CameraTrustProfile?
    fileprivate var cameraLogin: CameraDigestLogin?
    private let decisionLock = NSLock()
    private var failure: CameraPairingFailure?
    fileprivate var pairingFailure: CameraPairingFailure? { decisionLock.withLock { failure } }
    /// Display address of the stored pairing when the session's own address has none.
    fileprivate var pairedElsewhere: String?

    // Digest answered in the client. Guarded by decisionLock.
    private var systemDigestAnswers = 0
    private var digest: CameraDigestChallenge?
    private var digestCount = 0

    private func sign(_ request: inout URLRequest, with challenge: CameraDigestChallenge, count: Int) {
        guard let login = cameraLogin, let url = request.url else { return }
        request.setValue(challenge.authorization(
            username: login.username, password: login.password, method: request.httpMethod ?? "GET",
            uri: CameraDigestChallenge.requestTarget(of: url),
            cnonce: CameraDigestChallenge.clientNonce(), count: count), forHTTPHeaderField: "Authorization")
    }

    /// Reuses the last accepted challenge so later requests need one round trip.
    fileprivate func signAhead(_ request: inout URLRequest) {
        guard let url = request.url, cameraLogin?.covers(url) == true else { return }
        let next: (CameraDigestChallenge, Int)? = decisionLock.withLock {
            guard let digest else { return nil }
            digestCount += 1
            return (digest, digestCount)
        }
        if let next { sign(&request, with: next.0, count: next.1) }
    }

    /// A signed copy of `request` for a 401 the system left unanswered, or nil to report the 401.
    fileprivate func signedRetry(of request: URLRequest, after response: HTTPURLResponse) -> URLRequest? {
        let header = response.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
        let offered = CameraDigestChallenge.strongest(in: header)
        var retry: URLRequest?
        let systemAnswers = decisionLock.withLock { systemDigestAnswers }
        if let offered, systemAnswers == 0, let url = request.url, response.url == url,
           cameraLogin?.covers(url) == true {
            // The same nonce rejected twice means the account is wrong, not that the nonce expired.
            let repeated = decisionLock.withLock { () -> Bool in
                let same = request.value(forHTTPHeaderField: "Authorization") != nil && digest?.nonce == offered.nonce
                digest = same ? nil : offered
                digestCount = same ? 0 : 1
                return same
            }
            if !repeated {
                var signed = request
                sign(&signed, with: offered, count: 1)
                retry = signed
            }
        }
        #if DEBUG
        let all = CameraDigestChallenge.challenges(in: header)
        trace?.event("auth-challenge", [
            "path": request.url?.path ?? "", "schemes": all.compactMap { $0["scheme"] },
            "algorithms": all.filter { $0["scheme"] == "digest" }.map { $0["algorithm"] ?? "MD5 (default)" },
            "qop": all.compactMap { $0["qop"] }, "loginProvisioned": cameraLogin != nil,
            "systemDigestAnswers": systemAnswers, "clientDigestAnswer": retry != nil])
        #endif
        return retry
    }

    #if DEBUG
    fileprivate var trace: CameraConnectionTrace?

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard task.originalRequest?.url?.path == "/ccapi" else { return }
        let transactions: [[String: Any]] = metrics.transactionMetrics.map { metric in
            var result: [String: Any] = ["proxy": metric.isProxyConnection, "reused": metric.isReusedConnection,
                                         "connectStart": metric.connectStartDate != nil, "connectEnd": metric.connectEndDate != nil,
                                         "tlsStart": metric.secureConnectionStartDate != nil, "tlsEnd": metric.secureConnectionEndDate != nil,
                                         "requestStart": metric.requestStartDate != nil, "responseStart": metric.responseStartDate != nil]
            if let response = metric.response as? HTTPURLResponse { result["status"] = response.statusCode }
            return result
        }
        trace?.event("metrics", ["transactions": transactions], summary: ["transactions": transactions])
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, level: "task", completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, level: "session", completionHandler)
    }

    private func answer(_ challenge: URLAuthenticationChallenge, level: String,
                        _ complete: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let isTrust = space.authenticationMethod == NSURLAuthenticationMethodServerTrust
        #if DEBUG
        let fields: [String: Any] = ["level": level, "method": space.authenticationMethod, "host": space.host,
                                     "port": space.port, "previousFailures": challenge.previousFailureCount]
        trace?.event("challenge-enter", fields, summary: isTrust ? ["serverTrustChallenge": true] : ["httpAuthChallenge": space.authenticationMethod])
        #endif
        var trustError: Int?
        var credential: URLCredential?
        let disposition: URLSession.AuthChallengeDisposition
        let label: String
        if isTrust, let cameraTrust {
            do {
                guard space.protocol?.lowercased() == "https", let trust = space.serverTrust else {
                    throw CameraPairingFailure.unverified
                }
                try cameraTrust.verify(trust, host: space.host, port: space.port, sslError: { trustError = $0 })
                credential = URLCredential(trust: trust)
                disposition = .useCredential
                label = "useCredential"
            } catch {
                decisionLock.withLock { failure = (error as? CameraPairingFailure) ?? .unverified }
                disposition = .cancelAuthenticationChallenge
                label = "cancelAuthenticationChallenge"
            }
        } else if isTrust || level == "session" {
            disposition = .performDefaultHandling
            label = "performDefaultHandling"
        } else if let login = cameraLogin?.credential(for: space, failures: challenge.previousFailureCount) {
            credential = login
            decisionLock.withLock { systemDigestAnswers += 1 }
            disposition = .useCredential
            label = "useCredential"
        } else {
            disposition = .rejectProtectionSpace
            label = "rejectProtectionSpace"
        }
        #if DEBUG
        var decision = fields
        decision["disposition"] = label
        var summary: [String: Any] = [:]
        if isTrust, cameraTrust != nil {
            summary["trustAccepted"] = disposition == .useCredential
            if let trustError { summary["appleTrustError"] = trustError }
        }
        trace?.event("challenge-complete", decision.merging(summary) { _, new in new }, summary: summary)
        #endif
        complete(disposition, credential)
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
