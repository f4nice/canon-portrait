import Foundation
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

    static func connect(root: URL) async throws -> CCAPIClient {
        let session = makeSession()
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
        _ = try await send(path: path, method: "PUT", body: body, timeout: 8)
        do {
            return try await readSetting(name: setting.name, preferredVersion: setting.version)
        } catch {
            var copy = setting
            copy.value = value
            return copy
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
        case .cancelled, .unauthorized, .timedOut, .unreachable, .insecureHTTPBlocked, .invalidAddress:
            return false
        case .requestFailed(_, _), .notCCAPI, .unexpectedResponse, .noJPEG:
            return true
        }
    }

    /// Drains old events, releases the shutter with AF, then downloads the newest JPEG.
    func captureJPEG() async throws -> Data {
        _ = try? await pollAdded()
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
            if let locator = newest(added.filter(CCAPIParsing.isJPEGLocator)) {
                return try await downloadJPEG(locator)
            }
            try await Task.sleep(for: .milliseconds(450))
        }
        if let locator = try await newestJPEGLocator() {
            return try await downloadJPEG(locator)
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
        var lastError: CCAPIError = .unexpectedResponse
        for version in versions {
            do {
                _ = try await send(
                    path: "/ccapi/\(version)/shooting/control/shutterbutton",
                    method: "POST",
                    body: body,
                    timeout: 20
                )
                return
            } catch let error as CCAPIError {
                lastError = error
                if case .requestFailed(let status, _) = error, status == 404 {
                    continue
                }
                throw error
            }
        }
        throw lastError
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
                return CCAPIParsing.addedContents(from: result.data)
            } catch let error as CCAPIError {
                lastError = error
                if case .cancelled = error { throw error }
                if case .unauthorized = error { throw error }
            }
        }
        throw lastError
    }

    /// Fallback when polling does not report `addedcontents`. Directory listings are capped because CCAPI returns pages of about 100 files.
    private func newestJPEGLocator() async throws -> String? {
        for version in versions {
            var visited = Set<String>()
            var budget = 10
            if let found = try await findJPEG(
                path: "/ccapi/\(version)/contents",
                depth: 0,
                visited: &visited,
                budget: &budget
            ) {
                return found
            }
        }
        return nil
    }

    private func findJPEG(
        path: String,
        depth: Int,
        visited: inout Set<String>,
        budget: inout Int
    ) async throws -> String? {
        if depth > 4 || budget <= 0 { return nil }
        let key = path.split(separator: "?").first.map(String.init)?.lowercased() ?? path.lowercased()
        if visited.contains(key) { return nil }
        visited.insert(key)
        budget -= 1
        let query = depth == 0 ? [] : [URLQueryItem(name: "order", value: "desc")]
        let data: Data
        do {
            data = try await send(path: path, method: "GET", body: nil, query: query, timeout: 8).data
        } catch let error as CCAPIError {
            if case .unauthorized = error { throw error }
            if case .cancelled = error { throw error }
            return nil
        }
        let locators = CCAPIParsing.contentLocators(from: data)
        if let best = newest(locators.filter(CCAPIParsing.isJPEGLocator)) {
            return best
        }
        let directories = locators
            .filter { !CCAPIParsing.isMediaLocator($0) }
            .sorted {
                CCAPIParsing.filename($0).localizedStandardCompare(CCAPIParsing.filename($1)) == .orderedDescending
            }
        for directory in directories {
            if let found = try await findJPEG(path: directory, depth: depth + 1, visited: &visited, budget: &budget) {
                return found
            }
        }
        return nil
    }

    private func downloadJPEG(_ locator: String) async throws -> Data {
        guard CCAPIParsing.isJPEGLocator(locator) else { throw CCAPIError.noJPEG }
        let direct = try await send(path: locator, method: "GET", body: nil, timeout: 30).data
        if let jpeg = CCAPIParsing.firstJPEG(in: direct), jpeg.count > 800 {
            return jpeg
        }
        let display = try await send(
            path: locator,
            method: "GET",
            body: nil,
            query: [URLQueryItem(name: "kind", value: "display")],
            timeout: 30
        ).data
        if let jpeg = CCAPIParsing.firstJPEG(in: display), jpeg.count > 800 {
            return jpeg
        }
        throw CCAPIError.noJPEG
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
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw Self.map(error)
        } catch is CancellationError {
            throw CCAPIError.cancelled
        } catch {
            throw CCAPIError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw CCAPIError.unexpectedResponse }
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
        guard components.scheme == "http" || components.scheme == "https" else { return nil }
        if !query.isEmpty {
            var items = components.queryItems ?? []
            items.append(contentsOf: query)
            components.queryItems = items
        }
        return components.url
    }

    private static func discoverVersions(session: URLSession, root: URL) async throws -> [String] {
        let rootResult = try await perform(session: session, root: root, path: "/ccapi", method: "GET", timeout: 6)
        if (200...299).contains(rootResult.status) {
            let parsed = CCAPIParsing.versions(in: rootResult.data)
            if !parsed.isEmpty { return parsed }
        } else if rootResult.status == 401 || rootResult.status == 403 {
            throw CCAPIError.unauthorized
        }
        var found: [String] = []
        for candidate in ["ver130", "ver120", "ver110", "ver100"] {
            let probe = try? await perform(
                session: session,
                root: root,
                path: "/ccapi/\(candidate)/deviceinformation",
                method: "GET",
                timeout: 5
            )
            if let probe, (200...299).contains(probe.status) {
                found.append(candidate)
            }
        }
        if found.isEmpty { throw CCAPIError.notCCAPI }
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
                guard CCAPIParsing.jsonObject(from: info.data) != nil else {
                    lastError = .notCCAPI
                    continue
                }
                var device = CCAPIParsing.device(from: info.data)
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
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CCAPIError.unexpectedResponse }
            return (http.statusCode, data)
        } catch let error as CCAPIError {
            throw error
        } catch let error as URLError {
            throw Self.map(error)
        } catch is CancellationError {
            throw CCAPIError.cancelled
        } catch {
            throw CCAPIError.unreachable
        }
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    private static func map(_ error: URLError) -> CCAPIError {
        switch error.code {
        case .timedOut:
            return .timedOut
        case .cancelled:
            return .cancelled
        case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed:
            return .insecureHTTPBlocked
        default:
            return .unreachable
        }
    }
}
