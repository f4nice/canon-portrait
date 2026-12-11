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

    fileprivate static let deviceInformationPath = "/ccapi/ver100/deviceinformation"
    #if DEBUG
    static let skipLoginDefaultsKey = "camera.debugSkipLogin"
    #endif

    static func connect(root: URL, context: CameraConnectContext? = nil) async throws -> CCAPIClient {
        let session = try makeSession(for: root, context: context)
        do {
            return try await connect(root: root, session: session)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    /// Allows an isolated URLProtocol session in transport checks.
    static func connect(root: URL, session: URLSession) async throws -> CCAPIClient {
        var device: CCAPIDevice
        do {
            device = try await fetchDevice(session: session, root: root)
        } catch {
            #if DEBUG && canImport(Security)
            (session.delegate as? CCAPISessionDelegate)?.trace?.endDiscovery(
                ["path": deviceInformationPath, "result": "device-read-failed"])
            #endif
            throw error
        }

        // The device endpoint is authoritative; the entry point only advertises capabilities.
        let versions = await discoverVersions(session: session, root: root)
        if !Task.isCancelled, let battery = try? await perform(
            session: session, root: root, path: "/ccapi/ver100/devicestatus/battery", method: "GET", timeout: 5
        ), (200...299).contains(battery.status) {
            device.batteryLevel = CCAPIParsing.batteryLevel(from: battery.data)
        }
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

    /// One more aperture read after live view starts, for the receipt only. The connect-time read has returned
    /// `f1.0` while the body showed another value; this shows whether the value follows the camera's screen state.
    private var apertureSampled = false
    func sampleApertureOnce() async {
        #if DEBUG
        guard !apertureSampled else { return }
        apertureSampled = true
        _ = await readOptional(CCAPIName.aperture)
        #endif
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
        // The camera answers 400 to a body with the size alone; the start request sends both fields.
        guard let body = try? JSONSerialization.data(withJSONObject: ["liveviewsize": "off", "cameradisplay": "on"])
        else { return }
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
        case .cancelled, .loginRequired, .cameraTemporarilyRefused, .cameraLoginHeldBack, .unauthorized, .timedOut, .unreachable,
             .insecureHTTPBlocked, .cameraCertificate, .invalidAddress, .localNetworkDenied, .addressNotPaired,
             .eventPollingBusy, .eventPollingUnavailable, .invalidContentLocator, .settingAcceptedUnconfirmed,
             .settingReadbackMismatch:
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
                                     "status": result.status, "value": parsed.value,
                                     "abilityCount": parsed.ability.count, "abilityFirst": parsed.ability.first ?? "",
                                     "abilityLast": parsed.ability.last ?? "",
                                     "valueInAbility": parsed.ability.contains(parsed.value),
                                     "responseBytes": result.data.count])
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

    /// The polling request this camera answered, once found. Bodies with 404 on every candidate are remembered
    /// too, so an unsupported camera is asked once per connection instead of on every poll.
    private var eventRoute: (version: String, query: [URLQueryItem])?
    private var eventRouteMissing = false

    private func pollAdded() async throws -> [String] {
        if eventRouteMissing { throw CCAPIError.eventPollingUnavailable }
        var candidates: [(version: String, query: [URLQueryItem])] = []
        if let eventRoute {
            candidates = [eventRoute]
        } else {
            // Canon's reference gives polling a `timeout` from ver110 on and the older `continue` on ver100; the
            // R5 Mark II table lists polling under ver110 only. Versions the camera's own list names go first.
            let listed = await listedEventVersions()
            for version in listed + ["ver110", "ver100"] where !candidates.contains(where: { $0.version == version }) {
                let query = version == "ver100" ? URLQueryItem(name: "continue", value: "off")
                                                : URLQueryItem(name: "timeout", value: "immediately")
                candidates.append((version, [query]))
            }
        }
        var lastError: CCAPIError = .unexpectedResponse
        for candidate in candidates {
            let path = "/ccapi/\(candidate.version)/event/polling"
            do {
                let result = try await send(path: path, method: "GET", body: nil, query: candidate.query, timeout: 6)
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
                if eventRoute == nil { noteEventRoute(path, candidate.query, status: result.status) }
                eventRoute = candidate
                return CCAPIParsing.addedContents(from: result.data)
            } catch let error as CCAPIError {
                lastError = error
                if case .requestFailed(let status, _) = error, status == 404 || (status == 400 && eventRoute == nil) {
                    noteEventRoute(path, candidate.query, status: status)
                    continue
                }
                throw error
            }
        }
        if eventRoute == nil, case .requestFailed = lastError {
            eventRouteMissing = true
            throw CCAPIError.eventPollingUnavailable
        }
        throw lastError
    }

    /// Bodies that answer `/ccapi` with a short message publish their API list at `topurlfordev` instead.
    /// Read once, when the polling route is not yet known; a failure only leaves the default order.
    private func listedEventVersions() async -> [String] {
        let path = "/ccapi/ver100/topurlfordev"
        var status = 0
        var bytes = 0
        var listed: [String] = []
        do {
            let result = try await send(path: path, method: "GET", body: nil, timeout: 8)
            status = result.status
            bytes = result.data.count
            listed = CCAPIParsing.eventPollingVersions(in: result.data)
        } catch let error as CCAPIError {
            if case .requestFailed(let code, _) = error { status = code }
        } catch {}
        #if DEBUG && canImport(Security)
        (session.delegate as? CCAPISessionDelegate)?.trace?.event(
            "event-list", ["path": path, "status": status, "responseBytes": bytes, "pollingVersions": listed])
        #endif
        return listed
    }

    private func noteEventRoute(_ path: String, _ query: [URLQueryItem], status: Int) {
        #if DEBUG && canImport(Security)
        (session.delegate as? CCAPISessionDelegate)?.trace?.event(
            "event-route", ["path": path, "query": query.map { "\($0.name)=\($0.value ?? "")" }, "status": status])
        #endif
    }

    /// The camera's reduced copy of a stored JPEG (`kind=display`), a small file that arrives in seconds where
    /// the original takes minutes over the camera's own Wi-Fi.
    func downloadDisplayJPEG(_ locator: String) async throws -> Data {
        guard let canonical = canonicalContentLocator(locator) else { throw CCAPIError.invalidContentLocator }
        return try await downloadJPEG(canonical, kind: "display")
    }

    private func downloadJPEG(_ locator: String, kind: String? = nil) async throws -> Data {
        let label = kind ?? "main"
        guard CCAPIParsing.isJPEGLocator(locator) else {
            FollowShotReceipt.note("download-refused", ["branch": "not-jpeg-name"])
            throw CCAPIError.noJPEG
        }
        let started = Date()
        let result: HTTPResult
        do {
            // Not 60: that is URLRequest's own default, and a request left at the default may be held to the
            // session's 12 seconds without data instead.
            result = try await send(path: locator, method: "GET", body: nil,
                                    query: kind.map { [URLQueryItem(name: "kind", value: $0)] } ?? [],
                                    timeout: kind == nil ? 90 : 30)
        } catch {
            FollowShotReceipt.note("download-request-failed", [
                "kind": label, "error": String(describing: error), "seconds": Date().timeIntervalSince(started)])
            throw error
        }
        let received = Date()
        let check = CCAPIParsing.checkOriginalJPEG(result.data, maxBytes: 128 * 1024 * 1024)
        // Sizes, type and the file's first and last marker bytes: enough to tell another format, a cut-off
        // body and a refused original apart, without keeping any of the picture.
        FollowShotReceipt.note("download-response", [
            "kind": label, "status": result.status, "contentType": result.contentType ?? "", "contentLength": result.contentLength,
            "bytes": result.data.count, "firstBytes": result.data.prefix(4).map { String(format: "%02X", $0) }.joined(),
            "lastBytes": result.data.suffix(2).map { String(format: "%02X", $0) }.joined(),
            "branch": check.branch, "frameBytes": check.frameBytes, "trailingBytes": check.trailingBytes,
            "downloadSeconds": received.timeIntervalSince(started), "checkSeconds": Date().timeIntervalSince(received)])
        guard check.accepted else { throw CCAPIError.noJPEG }
        return result.data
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
        var contentType: String?
        var contentLength: Int64 = -1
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
            if Self.isContentPath(url.path) {
                let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
                FollowShotReceipt.note("download-url-error", [
                    "code": error.code.rawValue, "underlyingDomain": underlying?.domain ?? "",
                    "underlyingCode": underlying?.code ?? 0, "requestTimeout": timeout,
                    "sessionRequestTimeout": session.configuration.timeoutIntervalForRequest,
                    "sessionResourceTimeout": session.configuration.timeoutIntervalForResource])
            }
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
        return HTTPResult(status: http.statusCode, data: data,
                          contentType: http.value(forHTTPHeaderField: "Content-Type"),
                          contentLength: http.expectedContentLength)
    }

    /// A stored file on the camera, as opposed to a setting, an event or a live view frame.
    static func isContentPath(_ path: String) -> Bool {
        path.contains("/contents/")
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

    private static func discoverVersions(session: URLSession, root: URL) async -> [String] {
        let fallback = ["ver100"]
        #if DEBUG && canImport(Security)
        let trace = (session.delegate as? CCAPISessionDelegate)?.trace
        #endif

        do {
            let result = try await perform(session: session, root: root, path: "/ccapi", method: "GET", timeout: 18)
            let advertised = (200...299).contains(result.status) ? CCAPIParsing.versions(in: result.data) : []
            let versions = advertised.contains("ver100") ? advertised : advertised + fallback
            #if DEBUG && canImport(Security)
            let object = (try? JSONSerialization.jsonObject(with: result.data)) as? [String: Any]
            let fields: [String: Any] = ["path": "/ccapi", "status": result.status, "versions": advertised,
                                         "effectiveVersions": versions, "responseBytes": result.data.count,
                                         "topLevelKeyCount": object?.count ?? 0,
                                         // The entry point lists API paths or a short message; neither is private.
                                         "topLevelKeys": Array((object ?? [:]).keys.sorted().prefix(12)),
                                         "shortBody": result.data.count <= 256
                                             ? String(decoding: result.data, as: UTF8.self) : ""]
            trace?.event("discovery-versions", fields)
            trace?.endDiscovery(["path": "/ccapi", "status": result.status])
            #endif
            return versions
        } catch {
            #if DEBUG && canImport(Security)
            trace?.event("discovery-versions", ["path": "/ccapi", "result": "request-failed",
                                              "versions": [], "effectiveVersions": fallback])
            trace?.endDiscovery(["path": "/ccapi", "result": "optional-discovery-failed"])
            #endif
            return fallback
        }
    }

    private static func fetchDevice(session: URLSession, root: URL) async throws -> CCAPIDevice {
        let info = try await perform(session: session, root: root, path: deviceInformationPath, method: "GET", timeout: 18)
        #if canImport(Security)
        let digest = (session.delegate as? CCAPISessionDelegate)?.deviceDigest
        if info.status == 401, (session.delegate as? CCAPISessionDelegate)?.digest?.heldBack == true {
            #if DEBUG
            (session.delegate as? CCAPISessionDelegate)?.trace?.event("digest-held-back", ["path": deviceInformationPath])
            #endif
            throw CCAPIError.cameraLoginHeldBack
        }
        #else
        let digest: (challenged: Bool, answered: Bool)? = nil
        #endif
        if let error = CCAPIError.deviceAuthentication(status: info.status, challenged: digest?.challenged == true,
                                                       answered: digest?.answered == true) { throw error }
        switch info.status {
        case 200...299: break
        case 404: throw CCAPIError.notCCAPI
        default: throw CCAPIError.requestFailed(status: info.status, message: CCAPIParsing.message(in: info.data))
        }

        let device = CCAPIParsing.device(from: info.data)
        guard [device.productName, device.firmwareVersion].compactMap({ $0 }).contains(where: {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { throw CCAPIError.notCCAPI }
        #if DEBUG && canImport(Security)
        (session.delegate as? CCAPISessionDelegate)?.trace?.event(
            "device-read", ["path": deviceInformationPath, "status": info.status, "model": device.productName ?? ""])
        #endif
        return device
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
            let (data, response) = try await load(request, session: session, traceSuccess: true)
            guard let http = response as? HTTPURLResponse else { throw CCAPIError.unexpectedResponse }
            return (http.statusCode, data)
        } catch let error as CCAPIError {
            throw error
        } catch let error as URLError {
            #if DEBUG && canImport(Security)
            var fields = CameraConnectionTrace.errorFields(error as NSError)
            fields["path"] = path
            trace?.event("request-error", fields)
            if path == deviceInformationPath && error.code == .timedOut { trace?.probeTCP() }
            #endif
            throw failure(for: error, session: session)
        } catch is CancellationError {
            throw CCAPIError.cancelled
        } catch {
            throw CCAPIError.unreachable
        }
    }

    private static func load(_ request: URLRequest, session: URLSession,
                             traceSuccess: Bool = false) async throws -> (Data, URLResponse) {
        #if canImport(Security)
        let result = try await answered(request, session: session)
        #else
        let result = try await session.data(for: request)
        #endif
        #if DEBUG && canImport(Security)
        if let url = request.url, let http = result.1 as? HTTPURLResponse,
           let delegate = session.delegate as? CCAPISessionDelegate {
            if http.statusCode == 401 {
                delegate.recordAuthenticationChallenge(path: url.path, response: http, source: "final-response")
            }
            let successful = (200...299).contains(http.statusCode)
            if traceSuccess || !successful {
                var fields: [String: Any] = ["url": url.absoluteString, "path": url.path, "status": http.statusCode,
                                             "responseBytes": result.0.count]
                if !successful {
                    fields.merge(CameraConnectionTrace.responseHeaders(http)) { _, new in new }
                    if let message = CCAPIParsing.message(in: result.0) {
                        let secrets = [delegate.cameraLogin?.username, delegate.cameraLogin?.password]
                            .compactMap { $0 }.filter { !$0.isEmpty }
                        fields["message"] = secrets.contains(where: { message.contains($0) })
                            ? "<omitted>" : String(message.prefix(160))
                    }
                }
                delegate.trace?.event("response", fields)
            }
        }
        #endif
        return result
    }

    #if canImport(Security)
    /// Sends one request with the session's Digest answer. The first request takes the camera's challenge and
    /// answers it; later ones are answered up front from the same challenge. A refused answer is repeated once.
    private static func answered(_ original: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        guard let delegate = session.delegate as? CCAPISessionDelegate, let digest = delegate.digest,
              let url = original.url, let method = original.httpMethod else {
            return try await session.data(for: original)
        }
        let target = CameraDigestSession.target(of: url)
        // Polling and live view run side by side. Sent together, a later count can reach the camera before an
        // earlier one, and the camera refuses the earlier one; one request at a time keeps the counts in order.
        let queued = Date()
        await digest.gate.enter()
        defer { digest.gate.leave() }
        if isContentPath(url.path) {
            FollowShotReceipt.note("download-gate", ["waitSeconds": Date().timeIntervalSince(queued)])
        }
        var request = original
        var upFront = true
        var answer = digest.authorization(method: method, target: target)
        if let answer { request.setValue(answer.header, forHTTPHeaderField: "Authorization") }
        var result = try await session.data(for: request)
        // The first response, then at most one more per kind of 401: a challenge to adopt, and a refusal to repeat.
        var adopted = false, repeated = false
        while let http = result.1 as? HTTPURLResponse {
            let offered = http.statusCode == 401
                ? http.value(forHTTPHeaderField: "WWW-Authenticate").flatMap(CameraDigestSession.challenge(in:)) : nil
            if let sent = answer {
                #if DEBUG
                var fields: [String: Any] = ["path": url.path, "upFront": upFront, "count": sent.count,
                                             "status": http.statusCode, "repeated": repeated,
                                             "countResumed": digest.resumed]
                if http.statusCode == 401 {
                    // What the refusal says, without the values: a parsed challenge gives both facts, otherwise neither.
                    fields["challengeParsed"] = offered != nil
                    fields["behindAccepted"] = digest.behindAccepted(sent.count)
                    if let offered {
                        fields["stale"] = offered.stale
                        if let changed = digest.differs(from: offered) { fields["nonceChanged"] = changed }
                    }
                }
                // Every answer is counted in the tally; single events stop once the trace holds 96.
                delegate.trace?.tally(path: url.path, status: http.statusCode, count: sent.count,
                                      upFront: upFront, repeated: repeated,
                                      behind: http.statusCode == 401 && digest.behindAccepted(sent.count))
                delegate.trace?.event("digest-answer", fields)
                #endif
                if (200...299).contains(http.statusCode) {
                    digest.accepted(count: sent.count)
                } else if http.statusCode == 403 {
                    digest.reject()
                } else if http.statusCode == 401, offered?.stale != true {
                    digest.refused()
                }
            }
            guard http.statusCode == 401, !digest.rejected else { break }
            // A different nonce is a new challenge whether or not the camera marks the old one stale.
            if let offered, answer == nil || offered.stale || digest.differs(from: offered) == true, !adopted {
                adopted = true
                upFront = false
                digest.adopt(offered)
            } else if answer != nil, !repeated,
                      upFront || offered.map({ digest.differs(from: $0) == false }) == true {
                // An up-front answer is repeated with the next count. An answer to a fresh challenge is repeated
                // only when the camera offers the same nonce again: it still holds counts from an earlier
                // session that this app has no record of, so the count moves well ahead.
                if !upFront { digest.skipAhead(64) }
                repeated = true
            } else {
                break
            }
            answer = digest.authorization(method: method, target: target)
            guard let next = answer else { break }
            request.setValue(next.header, forHTTPHeaderField: "Authorization")
            delegate.digestAnswered(path: url.path)
            result = try await session.data(for: request)
        }
        return result
    }
    #endif

    private static func failure(for error: URLError, session: URLSession) -> Error {
        let mapped = map(error)
        #if canImport(Security)
        guard let delegate = session.delegate as? CCAPISessionDelegate else { return mapped }
        if let failure = delegate.pairingFailure { return failure }
        #if DEBUG
        if delegate.cancelledForSkippedLogin && (error.code == .cancelled || error.code == .userCancelledAuthentication
            || error.code == .userAuthenticationRequired) { return CCAPIError.loginRequired }
        #endif
        if mapped == .cameraCertificate, let paired = delegate.pairedElsewhere {
            return CCAPIError.addressNotPaired(paired: paired)
        }
        #endif
        return mapped
    }

    private static func makeSession(for root: URL, context: CameraConnectContext?) throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.allowsCellularAccess = false
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 180
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = CCAPISessionDelegate()
        #if canImport(Security)
        #if DEBUG
        let skipLogin = UserDefaults.standard.bool(forKey: skipLoginDefaultsKey)
        delegate.skipLogin = skipLogin
        #endif
        if root.scheme?.lowercased() == "https", let host = root.host, let profile = try CameraTrustProfile.load() {
            if profile.matches(host: host, port: root.port ?? 443) {
                delegate.cameraTrust = profile
                #if DEBUG
                if !skipLogin { delegate.cameraLogin = try CameraDigestLogin.load(for: profile, flowSequence: context?.flowSequence) }
                #else
                delegate.cameraLogin = try CameraDigestLogin.load(for: profile)
                #endif
                delegate.digest = delegate.cameraLogin.map { CameraDigestSession(login: $0) }
            } else {
                // The typed address has no pairing. Name the paired one if the certificate is then rejected.
                delegate.pairedElsewhere = CameraAddress.displayString(for: profile.origin)
            }
        }
        #if DEBUG
        let sessionSequence = context.map { CameraConnectJournal.shared.sessionCreated($0) }
        delegate.trace = CameraConnectionTrace(root: root, hasAnchor: delegate.cameraTrust != nil, hasLogin: delegate.cameraLogin != nil,
                                               flowSequence: context?.flowSequence, sessionSequence: sessionSequence)
        if skipLogin {
            CameraDigestLogin.recordSkippedLogin(flowSequence: context?.flowSequence)
            delegate.trace?.event("login-skipped", ["loginProvisioned": false])
        }
        #endif
        #endif
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private nonisolated static func sameOrigin(_ left: URL, _ right: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return left.scheme?.lowercased() == right.scheme?.lowercased()
            && left.host?.lowercased() == right.host?.lowercased() && port(left) == port(right)
    }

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
    /// Answers Digest challenges for this session. The system's own Digest handling is not used.
    fileprivate var digest: CameraDigestSession?
    fileprivate func digestAnswered(path: String) {
        guard path == CCAPIClient.deviceInformationPath else { return }
        decisionLock.withLock { deviceAnswer = true }
    }
    private let decisionLock = NSLock()
    private var failure: CameraPairingFailure?
    fileprivate var pairingFailure: CameraPairingFailure? { decisionLock.withLock { failure } }
    private var deviceChallenge = false
    private var deviceAnswer = false
    fileprivate var deviceDigest: (challenged: Bool, answered: Bool) {
        decisionLock.withLock { (deviceChallenge, deviceAnswer) }
    }
    /// Display address of the stored pairing when the session's own address has none.
    fileprivate var pairedElsewhere: String?

    #if DEBUG
    fileprivate var trace: CameraConnectionTrace?
    fileprivate var skipLogin = false
    private var skippedLoginChallenge = false
    fileprivate var cancelledForSkippedLogin: Bool { decisionLock.withLock { skippedLoginChallenge } }
    private var systemDigestAnswers = 0

    fileprivate func recordAuthenticationChallenge(path: String, response: HTTPURLResponse?, source: String) {
        guard let trace else { return }
        let header = response?.value(forHTTPHeaderField: "WWW-Authenticate")
        let summaries = header.map(CameraAuthChallengeDiagnostic.summaries(in:)) ?? []
        var schemes = summaries.compactMap { $0["scheme"] as? String }
        if schemes.isEmpty && source == "system-digest" { schemes = ["digest"] }
        let digest = summaries.filter { $0["scheme"] as? String == "digest" }
        var fields: [String: Any] = [
            "path": path, "source": source, "schemes": schemes,
            "algorithms": digest.compactMap { $0["algorithm"] as? String },
            "qop": digest.flatMap { $0["qop"] as? [String] ?? [] },
            "challengeFields": summaries, "headerPresent": header != nil,
            "loginProvisioned": cameraLogin != nil,
            "systemDigestAnswers": decisionLock.withLock { systemDigestAnswers },
            "clientDigestAnswer": false
        ]
        if let response { fields["status"] = response.statusCode }
        trace.event("auth-challenge", fields)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let path = task.originalRequest?.url?.path else { return }
        if CCAPIClient.isContentPath(path) {
            // Where a file download stood when it ended: sent or not, headers or not, how much of the body.
            let start = metrics.taskInterval.start
            func after(_ date: Date?) -> Any { date.map { $0.timeIntervalSince(start) } ?? NSNull() }
            FollowShotReceipt.note("download-transactions", [
                "taskSeconds": metrics.taskInterval.duration,
                "transactions": metrics.transactionMetrics.map { metric -> [String: Any] in
                    let response = metric.response as? HTTPURLResponse
                    return ["reused": metric.isReusedConnection, "connectStart": after(metric.connectStartDate),
                            "requestStart": after(metric.requestStartDate), "requestEnd": after(metric.requestEndDate),
                            "responseStart": after(metric.responseStartDate), "responseEnd": after(metric.responseEndDate),
                            "status": response?.statusCode ?? 0,
                            "contentType": response?.value(forHTTPHeaderField: "Content-Type") ?? "",
                            "contentLength": response?.expectedContentLength ?? -1,
                            "bodyBytesReceived": metric.countOfResponseBodyBytesReceived,
                            "authorizationHeaderPresent": metric.request.value(forHTTPHeaderField: "Authorization") != nil]
                }])
        }
        for metric in metrics.transactionMetrics {
            if let response = metric.response as? HTTPURLResponse, response.statusCode == 401,
               response.value(forHTTPHeaderField: "WWW-Authenticate") != nil {
                recordAuthenticationChallenge(path: path, response: response, source: "transaction")
            }
        }
        guard let trace else { return }
        let transactions: [[String: Any]] = metrics.transactionMetrics.map { metric in
            var result: [String: Any] = ["proxy": metric.isProxyConnection, "reused": metric.isReusedConnection,
                                         "connectStart": metric.connectStartDate != nil, "connectEnd": metric.connectEndDate != nil,
                                         "tlsStart": metric.secureConnectionStartDate != nil, "tlsEnd": metric.secureConnectionEndDate != nil,
                                         "requestStart": metric.requestStartDate != nil, "responseStart": metric.responseStartDate != nil,
                                         "authorizationHeaderPresent": metric.request.value(forHTTPHeaderField: "Authorization") != nil]
            result.merge(trace.localAddressFields(metric.localAddress)) { _, new in new }
            if let response = metric.response as? HTTPURLResponse {
                result["status"] = response.statusCode
                if !(200...299).contains(response.statusCode) {
                    result.merge(CameraConnectionTrace.responseHeaders(response)) { _, new in new }
                }
            }
            return result
        }
        trace.event("metrics", ["path": path, "transactions": transactions],
                    summary: path == CCAPIClient.deviceInformationPath ? ["transactions": transactions] : [:])
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, level: "task", path: task.originalRequest?.url?.path, completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, level: "session", path: nil, completionHandler)
    }

    private func answer(_ challenge: URLAuthenticationChallenge, level: String, path: String?,
                        _ complete: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let isTrust = space.authenticationMethod == NSURLAuthenticationMethodServerTrust
        let isDigest = space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest
        let deviceDigestChallenge = !space.isProxy() && isDigest && path == CCAPIClient.deviceInformationPath
        if deviceDigestChallenge { decisionLock.withLock { deviceChallenge = true } }
        #if DEBUG
        var fields: [String: Any] = ["level": level, "method": space.authenticationMethod, "host": space.host,
                                     "port": space.port, "previousFailures": challenge.previousFailureCount]
        if let path { fields["path"] = path }
        trace?.event("challenge-enter", fields, summary: isTrust ? ["serverTrustChallenge": true] : ["httpAuthChallenge": space.authenticationMethod])
        #endif
        var trustError: Int?
        var leafReissued = false
        var credential: URLCredential?
        let disposition: URLSession.AuthChallengeDisposition
        let label: String
        if isTrust, let cameraTrust {
            do {
                guard space.protocol?.lowercased() == "https", let trust = space.serverTrust else {
                    throw CameraPairingFailure.unverified
                }
                try cameraTrust.verify(trust, host: space.host, port: space.port, sslError: { trustError = $0 },
                                       leafReissued: { leafReissued = true })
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
        } else {
            // Digest is answered in `answered(_:session:)`; rejecting here hands the 401 back to it.
            #if DEBUG
            if skipLogin && deviceDigestChallenge {
                decisionLock.withLock { skippedLoginChallenge = true }
                disposition = .cancelAuthenticationChallenge
                label = "cancelAuthenticationChallenge"
            } else {
                disposition = .rejectProtectionSpace
                label = "rejectProtectionSpace"
            }
            #else
            disposition = .rejectProtectionSpace
            label = "rejectProtectionSpace"
            #endif
        }
        #if DEBUG
        var decision = fields
        decision["disposition"] = label
        var summary: [String: Any] = [:]
        if isTrust, cameraTrust != nil {
            summary["trustAccepted"] = disposition == .useCredential
            if let trustError { summary["appleTrustError"] = trustError }
            if leafReissued { summary["leafReissued"] = true }
        }
        trace?.event("challenge-complete", decision.merging(summary) { _, new in new }, summary: summary)
        if let path, space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest {
            recordAuthenticationChallenge(path: path, response: challenge.failureResponse as? HTTPURLResponse,
                                          source: "system-digest")
        }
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

#if DEBUG && CAMERA_CONNECT_CHECK && canImport(Security)
extension CCAPIClient {
    // Build-only fixture; the task is never resumed and no camera is contacted.
    nonisolated static func checkDebugSkippedDigestChallenge() -> CCAPIError? {
        let url = URL(string: "https://192.0.2.44/ccapi/ver100/deviceinformation")!
        let delegate = CCAPISessionDelegate()
        delegate.skipLogin = true
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        let space = URLProtectionSpace(host: "192.0.2.44", port: 443, protocol: "https", realm: "fixture",
                                       authenticationMethod: NSURLAuthenticationMethodHTTPDigest)
        final class Sender: NSObject, URLAuthenticationChallengeSender {
            func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { }
            func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { }
            func cancel(_ challenge: URLAuthenticationChallenge) { }
            func performDefaultHandling(for challenge: URLAuthenticationChallenge) { }
            func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { }
        }
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
                                                    previousFailureCount: 0, failureResponse: nil,
                                                    error: nil, sender: Sender())
        var disposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(session, task: task, didReceive: challenge) { value, credential in
            precondition(credential == nil)
            disposition = value
        }
        guard disposition == .cancelAuthenticationChallenge else { return nil }
        return failure(for: URLError(.cancelled), session: session) as? CCAPIError
    }
}
#endif
