import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Every request is intercepted by URLProtocol, including unexpected destinations.
private func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
    if !condition() { fatalError("event transport check failed at line \(line)") }
}

private enum Scenario: Equatable, Sendable {
    case normal, slowPoll, slowLegacy, baselineFailure, malformedBaseline, errorBaseline
    case readbackFailure, malformedReadback, readbackMismatch, putServerFailure, putClientRejected
    case putTimeout, putUnreachable, putCancelled
    case shutterRejected, shutterTimeout, foreignResponse, invalidJPEG
}

private struct Requests: Sendable {
    var polls = 0
    var shutters = 0
    var puts = 0
    var settingReads = 0
    var downloads: [String] = []
    var downloadQueries: [String?] = []
}

private struct Reply: Sendable {
    var status: Int = 200
    var data = Data()
    var delay: TimeInterval = 0
    var error: URLError?
    var responseURL: URL?
}

private final class Fixture: @unchecked Sendable {
    static let shared = Fixture()
    static let root = "http://event-fixture.invalid:8080"
    static let content = "/ccapi/ver100/contents/sd/100CANON/IMG_0001.JPG"
    private let lock = NSLock()
    private var scenario = Scenario.normal
    private var requests = Requests()
    private var writtenValue = "0"

    func install(_ scenario: Scenario) {
        lock.lock(); defer { lock.unlock() }
        self.scenario = scenario
        requests = Requests()
        writtenValue = "0"
    }

    func snapshot() -> Requests {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func reply(_ request: URLRequest) -> Reply {
        lock.lock(); defer { lock.unlock() }
        guard let url = request.url, url.host == "event-fixture.invalid", url.port == 8080 else {
            fatalError("A request escaped the isolated fixture origin")
        }
        let path = url.path
        if path == "/ccapi" {
            if scenario == .shutterRejected {
                return json(["ver100": [], "ver110": []])
            }
            return json(["ver100": [["url": "/ccapi/ver100/deviceinformation"]]])
        }
        if path.hasSuffix("/deviceinformation") { return json(["productname": "Event fixture"]) }
        if path.hasSuffix("/devicestatus/battery") { return json(["batterylist": [["level": "80"]]]) }
        // No API list here: the client falls back to its default polling order.
        if path.hasSuffix("/topurlfordev") { return Reply(status: 404) }
        if path.hasSuffix("/event/polling") {
            requests.polls += 1
            switch scenario {
            case .baselineFailure: return Reply(status: 503)
            case .malformedBaseline: return Reply(data: Data("invalid JSON".utf8))
            case .errorBaseline: return json(["message": "Device busy"])
            default: break
            }
            var response = json(["addedcontents": [
                Self.root + Self.content + "?kind=display#preview",
                Self.content.replacingOccurrences(of: "IMG_", with: "IMG%5F"),
                Self.content,
                "/ccapi/ver100/contents/sd/100CANON/IMG_0002.CR3",
                "http://other-fixture.invalid:8080" + Self.content,
                "https://event-fixture.invalid:8080" + Self.content,
                "/ccapi/ver100/contents/sd/100CANON",
            ]])
            if scenario == .slowPoll || scenario == .slowLegacy { response.delay = 0.20 }
            return response
        }
        if path.hasSuffix("/shooting/control/shutterbutton") {
            expect(request.httpMethod == "POST")
            requests.shutters += 1
            if scenario == .shutterRejected { return Reply(status: 503) }
            if scenario == .shutterTimeout { return Reply(error: URLError(.timedOut)) }
            return json([:])
        }
        if path.hasSuffix("/shooting/settings/exposure") {
            if request.httpMethod == "PUT" {
                requests.puts += 1
                if scenario == .putServerFailure { return Reply(status: 503) }
                if scenario == .putClientRejected { return Reply(status: 400) }
                if scenario == .putTimeout { return Reply(error: URLError(.timedOut)) }
                if scenario == .putUnreachable { return Reply(error: URLError(.cannotConnectToHost)) }
                if scenario == .putCancelled { return Reply(error: URLError(.cancelled)) }
                let body = requestBody(request).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
                writtenValue = body?["value"] ?? "invalid"
                return json([:])
            }
            expect(request.httpMethod == "GET")
            requests.settingReads += 1
            if scenario == .readbackFailure { return Reply(status: 503) }
            if scenario == .malformedReadback { return Reply(data: Data("not a setting".utf8)) }
            return json(["value": scenario == .readbackMismatch ? "0" : writtenValue,
                         "ability": ["0", "+1/3", "+2/3"]])
        }
        if path.hasSuffix(".JPG") {
            requests.downloads.append(path)
            requests.downloadQueries.append(url.query)
            if scenario == .foreignResponse {
                return Reply(data: originalJPEG(), responseURL: URL(string: "http://other-fixture.invalid:8080" + Self.content))
            }
            if scenario == .invalidJPEG { return Reply(data: Data([0]) + originalJPEG()) }
            return Reply(data: originalJPEG(large: true))
        }
        fatalError("Unexpected fixture endpoint")
    }

    private func json(_ value: [String: Any]) -> Reply {
        Reply(data: try! JSONSerialization.data(withJSONObject: value))
    }

    private func requestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
            if result.count > 4096 { return nil }
        }
        return result
    }
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Fixture.shared.reply(request)
        if reply.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [weak self] in self?.complete(reply) }
        } else { complete(reply) }
    }
    private func complete(_ reply: Reply) {
        lock.lock(); let cancelled = stopped; lock.unlock()
        guard !cancelled else { return }
        if let error = reply.error { client?.urlProtocol(self, didFailWithError: error); return }
        let response = HTTPURLResponse(url: reply.responseURL ?? request.url!, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
}

private func originalJPEG(large: Bool = false) -> Data {
    let base64 = "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAACAAIDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDq6KKK/os/Kj//2Q=="
    let jpeg = Data(base64Encoded: base64)!
    guard large else { return jpeg }
    var result = Data([0xFF, 0xD8])
    for _ in 0..<52 {
        result.append(contentsOf: [0xFF, 0xE2, 0xEA, 0x62])
        result.append(Data(repeating: 0x11, count: 60_000))
    }
    result.append(jpeg.dropFirst(2))
    return result
}

private func client(_ scenario: Scenario) async throws -> CCAPIClient {
    Fixture.shared.install(scenario)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    return try await CCAPIClient.connect(root: URL(string: Fixture.root)!, session: URLSession(configuration: configuration))
}

private func waitForPoll() async {
    for _ in 0..<100 {
        if Fixture.shared.snapshot().polls > 0 { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    fatalError("Isolated poll did not start")
}

@main
private struct EventTransportCheck {
    static func main() async throws {
        let canonicalClient = try await client(.normal)
        let canonical = Fixture.root + Fixture.content
        expect(canonicalClient.canonicalContentLocator(Fixture.content + "?kind=display#preview") == canonical)
        expect(canonicalClient.canonicalContentLocator(Fixture.content.replacingOccurrences(of: "IMG_", with: "IMG%5F")) == canonical)
        expect(canonicalClient.canonicalContentLocator("ccapi/ver100/contents/sd/100CANON/IMG_0001.JPG") == canonical)
        for invalid in [
            "http://other-fixture.invalid:8080" + Fixture.content,
            "https://event-fixture.invalid:8080" + Fixture.content,
            "http://event-fixture.invalid:8081" + Fixture.content,
            "http://user:pass@event-fixture.invalid:8080" + Fixture.content,
            "//event-fixture.invalid:8080" + Fixture.content,
            "/ccapi/ver100/shooting/IMG_0001.JPG",
            "/ccapi/ver100/contents/sd/100CANON",
            "/ccapi/ver100/contents/sd/../IMG_0001.JPG",
            "/ccapi/ver100/contents/sd/%2e%2e/IMG_0001.JPG",
            "/ccapi/ver100/contents/sd/%252e%252e/IMG_0001.JPG",
            "/ccapi/ver100/contents/sd%2F100CANON/IMG_0001.JPG",
            "/ccapi/ver100/contents/sd/IMG%00_0001.JPG",
        ] { expect(canonicalClient.canonicalContentLocator(invalid) == nil) }
        let batch = try await canonicalClient.pollAddedEvents()
        expect(batch == [canonical, Fixture.root + "/ccapi/ver100/contents/sd/100CANON/IMG_0002.CR3"])
        let duplicateBatch = try await canonicalClient.pollAddedEvents()
        expect(duplicateBatch == batch) // The main event consumer owns cross-batch deduplication.
        let downloaded = try await canonicalClient.downloadOriginalJPEG(canonical + "?kind=display#preview")
        expect(downloaded == originalJPEG(large: true) && downloaded.count > 3_000_000)
        expect(Fixture.shared.snapshot().downloadQueries.allSatisfy { $0 == nil })
        let beforeInvalid = Fixture.shared.snapshot().downloads.count
        do {
            _ = try await canonicalClient.downloadOriginalJPEG("http://other-fixture.invalid:8080" + Fixture.content)
            fatalError("Foreign original download was accepted")
        } catch CCAPIError.invalidContentLocator {}
        do {
            _ = try await canonicalClient.downloadOriginalJPEG(Fixture.root + "/ccapi/ver100/contents/sd/100CANON/IMG_0002.CR3")
            fatalError("RAW event was downloaded as JPEG")
        } catch CCAPIError.noJPEG {}
        expect(Fixture.shared.snapshot().downloads.count == beforeInvalid)
        await canonicalClient.shutdown()
        print("PASS: canonical media IDs, same-origin original JPEGs, duplicate batches and no display query")

        let busy = try await client(.slowPoll)
        let first = Task { try await busy.pollAddedEvents() }
        await waitForPoll()
        do { _ = try await busy.pollAddedEvents(); fatalError("Actor reentrant poll stole events") }
        catch CCAPIError.eventPollingBusy {}
        do { _ = try await busy.captureJPEG(); fatalError("Legacy capture entered a live event poll") }
        catch CCAPIError.eventPollingBusy {}
        try await busy.triggerShutter() // Triggering itself does not consume events.
        let firstBatch = try await first.value
        expect(firstBatch == batch)
        expect(Fixture.shared.snapshot().polls == 1 && Fixture.shared.snapshot().shutters == 1)
        _ = try await busy.pollAddedEvents()
        expect(Fixture.shared.snapshot().polls == 2)
        await busy.shutdown()
        print("PASS: one poll across await, no legacy overlap, independent one-POST trigger")

        let legacy = try await client(.slowLegacy)
        let oldCapture = Task { try await legacy.captureJPEG() }
        await waitForPoll()
        do { _ = try await legacy.pollAddedEvents(); fatalError("Public poll stole legacy events") }
        catch CCAPIError.eventPollingBusy {}
        do { try await legacy.triggerShutter(); fatalError("Second shutter entered legacy capture") }
        catch CCAPIError.eventPollingBusy {}
        oldCapture.cancel()
        do { _ = try await oldCapture.value; fatalError("Cancelled legacy capture completed") }
        catch CCAPIError.cancelled {}
        expect(Fixture.shared.snapshot().shutters == 0)
        await legacy.shutdown()
        print("PASS: legacy capture owns its event consumer and releases on cancellation")

        for scenario in [Scenario.baselineFailure, .malformedBaseline, .errorBaseline] {
            let c = try await client(scenario)
            do { _ = try await c.pollAddedEvents(); fatalError("Failed baseline was treated as empty success") }
            catch is CCAPIError {}
            do { _ = try await c.captureJPEG(); fatalError("Legacy capture triggered after failed baseline") }
            catch is CCAPIError {}
            expect(Fixture.shared.snapshot().shutters == 0)
            await c.shutdown()
        }
        print("PASS: failed, malformed and error-shaped baselines never become successful empty drains")

        let setting = CCAPISetting(name: CCAPIName.exposure, version: "ver100", value: "0", ability: ["0", "+1/3", "+2/3"])
        let confirmed = try await client(.normal)
        let updated = try await confirmed.writeSetting(setting, value: "+1/3")
        expect(updated.value == "+1/3")
        expect(Fixture.shared.snapshot().puts == 1 && Fixture.shared.snapshot().settingReads == 1)
        do { _ = try await confirmed.writeSetting(setting, value: "+3"); fatalError("Unsupported token was sent") }
        catch is CCAPIError {}
        expect(Fixture.shared.snapshot().puts == 1)
        await confirmed.shutdown()
        for scenario in [Scenario.readbackFailure, .malformedReadback, .readbackMismatch] {
            let c = try await client(scenario)
            do { _ = try await c.writeSetting(setting, value: "+1/3"); fatalError("Unconfirmed setting was invented") }
            catch CCAPIError.settingAcceptedUnconfirmed { expect(scenario != .readbackMismatch) }
            catch CCAPIError.settingReadbackMismatch { expect(scenario == .readbackMismatch) }
            expect(Fixture.shared.snapshot().puts == 1 && Fixture.shared.snapshot().settingReads == 1)
            await c.shutdown()
        }
        let rejectedPut = try await client(.putClientRejected)
        do { _ = try await rejectedPut.writeSetting(setting, value: "+1/3"); fatalError("Rejected PUT succeeded") }
        catch CCAPIError.requestFailed(let status, _) { expect(status == 400) }
        expect(Fixture.shared.snapshot().puts == 1 && Fixture.shared.snapshot().settingReads == 0)
        await rejectedPut.shutdown()
        for scenario in [Scenario.putTimeout, .putUnreachable, .putCancelled, .putServerFailure] {
            let c = try await client(scenario)
            do { _ = try await c.writeSetting(setting, value: "+1/3"); fatalError("Lost PUT result was called a definite failure or success") }
            catch CCAPIError.settingAcceptedUnconfirmed {}
            expect(Fixture.shared.snapshot().puts == 1 && Fixture.shared.snapshot().settingReads == 0)
            await c.shutdown()
        }
        print("PASS: one PUT plus strict GET confirmation, mismatch and accepted-unconfirmed remain distinct")

        for scenario in [Scenario.shutterRejected, .shutterTimeout] {
            let c = try await client(scenario)
            do { try await c.triggerShutter(); fatalError("Failed shutter was reported successful") }
            catch is CCAPIError {}
            expect(Fixture.shared.snapshot().shutters == 1 && Fixture.shared.snapshot().polls == 0)
            await c.shutdown()
        }
        for scenario in [Scenario.foreignResponse, .invalidJPEG] {
            let c = try await client(scenario)
            do { _ = try await c.downloadOriginalJPEG(canonical); fatalError("Invalid original transport succeeded") }
            catch is CCAPIError {}
            expect(Fixture.shared.snapshot().downloads.count == 1)
            await c.shutdown()
        }
        print("PASS: no automatic shutter retry, foreign response and wrapped JPEG rejected")
        print("All event transport checks passed; URLProtocol intercepted every request")
    }
}
