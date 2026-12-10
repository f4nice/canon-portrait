import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Isolated transport regression check; URLProtocol intercepts every request, so no camera is contacted.
// swiftc -parse-as-library Camera/PortraitCamera/CCAPI/{CCAPIModels,CCAPIParsing,CCAPIClient}.swift \
//   Camera/Tools/capture_check.swift -o /tmp/capture_check && /tmp/capture_check

private func captureExpect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
    if !condition() { fatalError("capture check failed at line \(line)") }
}

private enum CaptureScenario: Sendable {
    case rawOnly
    case jpeg(Data)
    case drainFailure
    case malformedDrain
    case discoveryLoginRejected
    case deviceFailure(Int)
    case entryEmpty
    case entryFailure(Int)
    case entryTimeout
}

private struct CaptureRequests {
    var shutters = 0
    var listings = 0
    var downloads: [String] = []
    var urls: [String] = []
}

private final class CaptureFixtureStore: @unchecked Sendable {
    static let shared = CaptureFixtureStore()
    private let lock = NSLock()
    private var scenario: CaptureScenario = .rawOnly
    private var polls = 0
    private var requests = CaptureRequests()
    private let base = "http://capture-fixture.invalid:8080/ccapi/ver100"

    func install(_ scenario: CaptureScenario) {
        lock.lock()
        defer { lock.unlock() }
        self.scenario = scenario
        polls = 0
        requests = CaptureRequests()
    }

    func snapshot() -> CaptureRequests {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func reply(to request: URLRequest) -> (Int, Data)? {
        lock.lock()
        defer { lock.unlock() }
        let url = request.url!
        let path = url.path
        requests.urls.append(url.absoluteString)
        if path == "/ccapi" {
            if case .entryEmpty = scenario { return json([:]) }
            if case .entryTimeout = scenario { return nil }
            if case .entryFailure(let status) = scenario {
                return (status, Data(#"{"message":"Fixture rejected the capability lookup"}"#.utf8))
            }
            return json(["ver100": [["url": "/ccapi/ver100/deviceinformation"]]])
        }
        if path.hasSuffix("/deviceinformation") {
            if case .discoveryLoginRejected = scenario { return (401, Data()) }
            if case .deviceFailure(let status) = scenario { return (status, Data()) }
            return json(["productname": "Capture fixture"])
        }
        if path.hasSuffix("/devicestatus/battery") { return json(["batterylist": [["level": "80"]]]) }
        if path.hasSuffix("/topurlfordev") {
            return json(["ver110": [["path": "/ccapi/ver110/event/polling", "get": true]]])
        }
        if path.hasSuffix("/event/polling") {
            captureExpect(path.contains("/ver110/") && url.query == "timeout=immediately")
            polls += 1
            if polls == 1 {
                if case .drainFailure = scenario { return (503, Data()) }
                if case .malformedDrain = scenario { return (200, Data("not JSON".utf8)) }
                // A queued old JPEG must be discarded before the new shutter request.
                return json(["addedcontents": [base + "/contents/sd/100CANON/OLD_0001.JPG"]])
            }
            let name: String
            if case .rawOnly = scenario { name = "NEW_0002.CR3" } else { name = "NEW_0002.JPG" }
            return json(["addedcontents": [base + "/contents/sd/100CANON/" + name]])
        }
        if path.hasSuffix("/shooting/control/shutterbutton") {
            captureExpect(request.httpMethod == "POST")
            requests.shutters += 1
            return json([:])
        }
        if path.hasSuffix("/shooting/liveview/flip"), case .jpeg(let data) = scenario {
            return (200, data)
        }
        if path.hasSuffix("/contents") || path.hasSuffix("/contents/sd") || path.hasSuffix("/100CANON") {
            requests.listings += 1
            if path.hasSuffix("/contents") { return json(["url": [base + "/contents/sd"]]) }
            if path.hasSuffix("/contents/sd") { return json(["url": [base + "/contents/sd/100CANON"]]) }
            return json(["url": [base + "/contents/sd/100CANON/OLD_0001.JPG"]])
        }
        if path.hasSuffix(".JPG") {
            requests.downloads.append(path)
            if url.query?.contains("kind=display") == true { return (200, jpegFixture()) }
            if path.hasSuffix("/NEW_0002.JPG"), case .jpeg(let data) = scenario { return (200, data) }
            return (200, jpegFixture())
        }
        fatalError("Unexpected fixture request: \(request.httpMethod ?? "GET") \(url)")
    }

    private func json(_ value: [String: Any]) -> (Int, Data) {
        (200, try! JSONSerialization.data(withJSONObject: value))
    }
}

private final class CaptureURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let (status, data) = CaptureFixtureStore.shared.reply(to: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// A real 2x2 JPEG, with another JPEG inside an APP segment to exercise thumbnail skipping.
private func jpegFixture(large: Bool = false) -> Data {
    let encoded = "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAACAAIDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDq6KKK/os/Kj//2Q=="
    let original = Data(base64Encoded: encoded)!
    var result = Data([0xFF, 0xD8, 0xFF, 0xE1])
    let length = original.count + 2
    result.append(contentsOf: [UInt8(length >> 8), UInt8(length & 0xFF)])
    result.append(original)
    if large {
        // Legal APP2 segments make the original exceed 3 MB without changing its decoded pixels.
        for _ in 0..<52 {
            result.append(contentsOf: [0xFF, 0xE2, 0xEA, 0x62]) // 60,002 including the length field.
            result.append(Data(repeating: 0x11, count: 60_000))
        }
    }
    result.append(original.dropFirst(2))
    return result
}

private func fixtureClient(_ scenario: CaptureScenario) async throws -> CCAPIClient {
    CaptureFixtureStore.shared.install(scenario)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CaptureURLProtocol.self]
    return try await CCAPIClient.connect(
        root: URL(string: "http://capture-fixture.invalid:8080")!,
        session: URLSession(configuration: configuration)
    )
}

@main
private struct CaptureCheck {
    static func main() async throws {
        let origin = "http://capture-fixture.invalid:8080"
        let devicePath = "/ccapi/ver100/deviceinformation"
        let batteryPath = "/ccapi/ver100/devicestatus/battery"
        let deviceFailures: [(CaptureScenario, CCAPIError)] = [
            (.discoveryLoginRejected, .loginRequired), (.deviceFailure(403), .cameraTemporarilyRefused),
            (.deviceFailure(404), .notCCAPI)
        ]
        for (scenario, expectedError) in deviceFailures {
            do {
                _ = try await fixtureClient(scenario)
                fatalError("Expected the device information request to fail")
            } catch let error as CCAPIError {
                captureExpect(error == expectedError)
            }
            captureExpect(CaptureFixtureStore.shared.snapshot().urls == [origin + devicePath])
        }
        print("PASS: device information 401, 403 and 404 stop discovery before any additional request")

        let optionalEntryCases: [CaptureScenario] = [
            .entryEmpty, .entryFailure(401), .entryFailure(403), .entryFailure(404), .entryFailure(503), .entryTimeout
        ]
        for scenario in optionalEntryCases {
            let connected = try await fixtureClient(scenario)
            let device = await connected.device()
            captureExpect(device.productName == "Capture fixture" && device.batteryLevel == "80")
            captureExpect(CaptureFixtureStore.shared.snapshot().urls == [devicePath, "/ccapi", batteryPath].map { origin + $0 })
            await connected.shutdown()
        }
        print("PASS: optional empty, rejected or timed-out capability lookup keeps ver100 with no version probing")

        let raw = try await fixtureClient(.rawOnly)
        do {
            _ = try await raw.captureJPEG()
            fatalError("RAW-only shot returned a JPEG")
        } catch CCAPIError.noJPEG {}
        let rawRequests = CaptureFixtureStore.shared.snapshot()
        captureExpect(rawRequests.shutters == 1 && rawRequests.listings == 0 && rawRequests.downloads.isEmpty)
        await raw.shutdown()
        print("PASS: RAW-only with an old card JPEG returns noJPEG without listing or downloading old content")

        for scenario in [CaptureScenario.drainFailure, .malformedDrain] {
            let client = try await fixtureClient(scenario)
            do {
                _ = try await client.captureJPEG()
                fatalError("Capture continued after failed event drain")
            } catch is CCAPIError {}
            captureExpect(CaptureFixtureStore.shared.snapshot().shutters == 0)
            await client.shutdown()
        }
        print("PASS: failed or malformed event drain prevents the shutter request")

        for image in [jpegFixture(), jpegFixture(large: true)] {
            let client = try await fixtureClient(.jpeg(image))
            let received = try await client.captureJPEG()
            captureExpect(received == image)
            let requests = CaptureFixtureStore.shared.snapshot()
            captureExpect(requests.shutters == 1 && requests.listings == 0)
            captureExpect(requests.downloads.count == 1 && requests.downloads[0].hasSuffix("/NEW_0002.JPG"))
            captureExpect(!requests.urls.contains { $0.contains("kind=display") })
            await client.shutdown()
        }
        print("PASS: new small and >3 MB JPEG originals return exact bytes without display requests")

        let large = jpegFixture(large: true)
        captureExpect(large.count > 3_000_000)
        captureExpect(CCAPIParsing.firstJPEG(in: large) == nil)
        captureExpect(CCAPIParsing.originalJPEG(in: large, maxBytes: 128 * 1024 * 1024) == large)
        captureExpect(CCAPIParsing.originalJPEG(in: large, maxBytes: large.count - 1) == nil)
        let live = try await fixtureClient(.jpeg(large))
        do {
            _ = try await live.liveViewFrame()
            fatalError("Live View accepted an oversized frame")
        } catch CCAPIError.unexpectedResponse {}
        await live.shutdown()
        print("PASS: Live View retains the 3 MB limit while original downloads use their separate limit")

        let original = jpegFixture()
        for invalid in [Data([0x00, 0x01]) + original, Data(original.dropLast(2))] {
            captureExpect(CCAPIParsing.originalJPEG(in: invalid, maxBytes: 128 * 1024 * 1024) == nil)
            let client = try await fixtureClient(.jpeg(invalid))
            do {
                _ = try await client.captureJPEG()
                fatalError("Wrapped or truncated original returned an embedded JPEG")
            } catch CCAPIError.noJPEG {}
            captureExpect(!CaptureFixtureStore.shared.snapshot().urls.contains { $0.contains("kind=display") })
            await client.shutdown()
        }
        let followed = original + original
        let check = CCAPIParsing.checkOriginalJPEG(followed, maxBytes: 128 * 1024 * 1024)
        captureExpect(check.accepted && check.frameBytes == original.count && check.trailingBytes == original.count)
        captureExpect(CCAPIParsing.checkOriginalJPEG(Data(#"{"message":"x"}"#.utf8), maxBytes: 1024).branch == "not-jpeg-start")
        captureExpect(CCAPIParsing.checkOriginalJPEG(Data(original.dropLast(2)), maxBytes: 1 << 20).branch == "no-complete-image")
        print("PASS: wrapped and truncated originals with embedded JPEG thumbnails are rejected")
        print("All capture checks passed; no camera or external HTTP transport was used")
    }
}
