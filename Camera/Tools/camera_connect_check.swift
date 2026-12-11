import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif

@main
struct CameraConnectCheck {
    @MainActor
    static func main() async throws {
        try checkGateAndJournal()
        try await checkAuthorizationDeadline()
        checkStoredLink()
        checkAuthentication()
        print("Camera connection timing, receipts, USB authorization budget, and link preference passed.")
    }

    private static func checkGateAndJournal() throws {
        var gate = CameraConnectGate()
        precondition(gate.connectRejection(at: 0, connecting: false, capturing: true) == .capturing)
        precondition(gate.connectRejection(at: 0, connecting: false, capturing: false) == nil)
        gate.begin(at: 0)
        precondition(gate.connectRejection(at: 0.5, connecting: true, capturing: false) == .connecting)
        precondition(gate.cancelRejection(at: 0.999, connecting: true) == .cancellingTooSoon)
        precondition(gate.cancelRejection(at: 1, connecting: true) == nil)
        precondition(gate.cancelRejection(at: 0.5, connecting: false) == nil)
        gate.finish(at: 1, failed: true)
        precondition(gate.connectRejection(at: 3.999, connecting: false, capturing: false) == .afterFailure)
        precondition(gate.connectRejection(at: 4, connecting: false, capturing: false) == nil)
        gate.begin(at: 4)
        gate.finish(at: 5, failed: false)
        precondition(gate.connectRejection(at: 5, connecting: false, capturing: false) == nil)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("journal.json")
        let journal = CameraConnectJournal(file: file)
        let windowEventSequence = CameraInputSequence.next()
        journal.press(true, lastTouchSeq: 12)
        journal.press(false, lastTouchSeq: 12)
        let trigger = CameraConnectTrigger(source: .button, action: .connect)
        let viewID = UUID()
        let input = CameraTriggerInput(lastTouchSeq: 12, lastTouchEndedAgoMs: 3, activeTouchCount: 0,
                                       viewInstanceID: viewID, stackSymbols: ["fixture"], accessibility: ["voiceOver": "off"])
        journal.triggered(trigger, phase: "disconnected", input: input)
        let connectionID = UUID()
        let context = journal.begin(trigger, connectionID: connectionID, phase: "disconnected", link: "Wi-Fi")
        precondition(context.flowSequence == 1 && context.triggerID == trigger.id)
        precondition(journal.sessionCreated(context) == 1)
        journal.record("flow-finished", triggerID: nil, context: context, connectionID: connectionID, phase: "failed")

        let ignored = CameraConnectTrigger(source: .button, action: .connect)
        journal.triggered(ignored, phase: "failed")
        journal.record("ignored", triggerID: ignored.id, phase: "failed", result: "afterFailure")
        var receipt = try read(file)
        let attempts = receipt["attempts"] as! [[String: Any]]
        precondition(attempts.count == 2)
        let acceptedEvents = attempts[0]["events"] as! [[String: Any]]
        precondition(acceptedEvents.map { $0["event"] as! String } == ["trigger", "flow-start", "session-created", "flow-finished"])
        precondition(acceptedEvents[2]["flowSequence"] as? Int == 1 && acceptedEvents[2]["sessionSequence"] as? Int == 1)
        let rejectedEvents = attempts[1]["events"] as! [[String: Any]]
        precondition(rejectedEvents.last?["event"] as? String == "ignored")
        precondition(rejectedEvents.last?["flowSequence"] == nil && rejectedEvents.last?["sessionSequence"] == nil)
        let presses = receipt["presses"] as! [[String: Any]]
        precondition(presses.map { $0["event"] as! String } == ["press-down", "press-up"])
        precondition((presses[0]["uptime"] as! Double) <= (presses[1]["uptime"] as! Double))
        let eventSequences = [windowEventSequence] + (presses + acceptedEvents + rejectedEvents).map { $0["seq"] as! Int }
        precondition(zip(eventSequences, eventSequences.dropFirst()).allSatisfy { $0.0 < $0.1 })
        precondition(presses[1]["lastTouchSeq"] as? Int == 12)
        precondition(acceptedEvents[0]["lastTouchSeq"] as? Int == 12)
        precondition(acceptedEvents[0]["viewInstanceID"] as? String == viewID.uuidString)
        precondition(acceptedEvents[0]["stackSymbols"] as? [String] == ["fixture"])
        precondition(acceptedEvents[0]["processInstanceID"] as? String == CameraInputSequence.processID.uuidString)

        let reopened = CameraConnectJournal(file: file)
        for _ in 0..<22 {
            let trigger = CameraConnectTrigger(source: .addressSubmit, action: .connect)
            reopened.triggered(trigger, phase: "failed")
            let flow = reopened.begin(trigger, connectionID: UUID(), phase: "failed", link: "Wi-Fi")
            precondition(reopened.sessionCreated(flow) == flow.flowSequence)
        }
        receipt = try read(file)
        precondition((receipt["attempts"] as? [Any])?.count == 20)
        precondition(receipt["lastFlow"] as? Int == 23 && receipt["lastSession"] as? Int == 23)
    }

    private static func read(_ file: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    }

    @MainActor
    private static func checkAuthorizationDeadline() async throws {
        let clock = ContinuousClock()
        let authorized = try await CameraAuthorizationDeadline.wait(until: clock.now.advanced(by: .seconds(2))) {
            true
        }
        precondition(authorized == true)

        var lateReply: CheckedContinuation<Bool, Never>?
        let timedOut = try await CameraAuthorizationDeadline.wait(until: clock.now.advanced(by: .milliseconds(120))) {
            await withCheckedContinuation { continuation in lateReply = continuation }
        }
        precondition(timedOut == nil && lateReply != nil)
        lateReply?.resume(returning: true)
        precondition(CameraLink.automatic.usbDiscoveryTime == .seconds(2) && CameraLink.automatic.allowsWiFi)
        precondition(CameraLink.usb.usbDiscoveryTime == .seconds(6) && !CameraLink.usb.allowsWiFi)
        precondition(CameraLink.wifi.usbDiscoveryTime == nil && CameraLink.wifi.allowsWiFi)
    }

    private static func checkStoredLink() {
        let suite = "camera.fixture.link." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(CameraLink.restored(from: defaults) == .automatic)
        for mode in CameraLink.allCases {
            mode.persist(in: defaults)
            precondition(CameraLink.restored(from: UserDefaults(suiteName: suite)!) == mode)
        }
        defaults.set("invalid", forKey: "camera.preferredLink")
        precondition(CameraLink.restored(from: defaults) == .automatic)
    }

    private static func checkAuthentication() {
        precondition(CCAPIError.deviceAuthentication(status: 401, challenged: false, answered: false) == .loginRequired)
        precondition(CCAPIError.deviceAuthentication(status: 401, challenged: true, answered: true) == .unauthorized)
        precondition(CCAPIError.deviceAuthentication(status: 403, challenged: false, answered: false) == .cameraTemporarilyRefused)
        precondition(CCAPIError.deviceAuthentication(status: 403, challenged: true, answered: true)
                     == .requestFailed(status: 403, message: nil))
        precondition(CCAPIError.deviceAuthentication(status: 200, challenged: false, answered: false) == nil)
        #if canImport(Security)
        let url = URL(string: "https://192.0.2.44/ccapi/ver100/deviceinformation")!
        let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: [
            "WWW-Authenticate": "Digest realm=\"private\", nonce=\"never-log\", algorithm=MD5",
            "Content-Type": "application/json; charset=utf-8",
            "Retry-After": "10"
        ])!
        let fields = CameraConnectionTrace.responseHeaders(response)
        precondition(fields["wwwAuthenticatePresent"] as? Bool == true)
        precondition(fields["wwwAuthenticateSchemes"] as? [String] == ["digest"])
        precondition(fields["retryAfter"] as? String == "10" && fields["contentType"] as? String == "application/json")
        precondition((fields["responseHeaderNames"] as? [String])?.contains("www-authenticate") == true)
        precondition(!String(describing: fields).contains("never-log"))
        precondition(CameraConnectionTrace.localAddressParts("192.0.2.44")?.lastSegment == "44")
        precondition(CameraConnectionTrace.localAddressParts("fe80::10%en0")?.lastSegment == "10")
        precondition(CameraConnectionTrace.localAddressParts(nil) == nil)
        #if CAMERA_CONNECT_CHECK
        precondition(CCAPIClient.checkDebugSkippedDigestChallenge() == .loginRequired)
        #endif
        #endif
    }
}
