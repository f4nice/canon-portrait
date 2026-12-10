import Foundation

enum CameraConnectSource: String, Sendable {
    case button, addressSubmit, loginForm, fingerprint
    #if DEBUG
    case accessibility
    #endif
}

enum CameraConnectAction: String, Sendable {
    case connect, cancel, disconnect
}

struct CameraConnectTrigger: Sendable {
    let id = UUID()
    let source: CameraConnectSource
    let action: CameraConnectAction
    let uptime = ProcessInfo.processInfo.systemUptime
}

struct CameraConnectContext: Sendable {
    let triggerID: UUID
    let flowSequence: Int
}

struct CameraConnectGate {
    enum Rejection: String {
        case connecting, capturing, afterFailure, afterRefusal, cancellingTooSoon
    }

    private var startedAt: TimeInterval?
    private var failedAt: TimeInterval?
    private var refusedAt: TimeInterval?

    func connectRejection(at time: TimeInterval, connecting: Bool, capturing: Bool) -> Rejection? {
        if connecting { return .connecting }
        if capturing { return .capturing }
        // The camera shuts out every request after three refused answers; a quick second connection after a
        // refusal is the easiest way to get there.
        if let refusedAt, time - refusedAt < 60 { return .afterRefusal }
        if let failedAt, time - failedAt < 3 { return .afterFailure }
        return nil
    }

    mutating func begin(at time: TimeInterval) {
        startedAt = time
        failedAt = nil
    }

    mutating func finish(at time: TimeInterval, failed: Bool, refused: Bool = false) {
        startedAt = nil
        if failed { failedAt = time }
        if failed && refused { refusedAt = time }
    }

    func cancelRejection(at time: TimeInterval, connecting: Bool) -> Rejection? {
        guard connecting, let startedAt, time - startedAt < 1 else { return nil }
        return .cancellingTooSoon
    }
}

@MainActor
enum CameraAuthorizationDeadline {
    @MainActor private final class Wait<Value> {
        var continuation: CheckedContinuation<Value?, Error>?
        var timer: Task<Void, Never>?
        var authorization: Task<Void, Never>?

        func finish(_ result: Result<Value?, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            authorization?.cancel()
            timer = nil
            authorization = nil
            continuation.resume(with: result)
        }
    }

    /// Image Capture authorization can outlive cancellation. A late answer must not
    /// start discovery after the caller has already proceeded to Wi-Fi.
    static func wait<Value>(until deadline: ContinuousClock.Instant,
                            operation: @escaping @MainActor () async -> Value) async throws -> Value? {
        let wait = Wait<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                wait.continuation = continuation
                guard !Task.isCancelled else {
                    wait.finish(.failure(CancellationError()))
                    return
                }
                guard ContinuousClock().now < deadline else {
                    wait.finish(.success(nil))
                    return
                }
                wait.timer = Task {
                    do {
                        try await ContinuousClock().sleep(until: deadline)
                        wait.finish(.success(nil))
                    } catch { }
                }
                wait.authorization = Task {
                    let value = await operation()
                    let inTime = ContinuousClock().now < deadline
                    wait.finish(.success(inTime ? value : nil))
                }
            }
        } onCancel: {
            Task { @MainActor in wait.finish(.failure(CancellationError())) }
        }
    }
}

#if DEBUG
enum CameraInputSequence {
    static let processID = UUID()
    private static let lock = NSLock()
    private static var value = 0

    static func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

struct CameraTriggerInput {
    let lastTouchSeq: Int?
    let lastTouchEndedAgoMs: Double?
    let activeTouchCount: Int
    let viewInstanceID: UUID?
    let stackSymbols: [String]
    let accessibility: [String: String]
}

final class CameraConnectJournal: @unchecked Sendable {
    static let shared = CameraConnectJournal(file: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("camera-connect-attempt.json"))

    private struct Event: Codable {
        let event: String
        let timestamp: TimeInterval
        let uptime: TimeInterval
        let seq: Int?
        let processInstanceID: UUID?
        var lastTouchSeq: Int?
        var lastTouchEndedAgoMs: Double?
        var activeTouchCount: Int?
        var viewInstanceID: UUID?
        var stackSymbols: [String]?
        var accessibility: [String: String]?
        var flowSequence: Int?
        var sessionSequence: Int?
        var connectionID: UUID?
        var phase: String?
        var link: String?
        var result: String?
        var authorization: String?

        init(_ event: String) {
            self.event = event
            seq = CameraInputSequence.next()
            processInstanceID = CameraInputSequence.processID
            timestamp = Date().timeIntervalSince1970
            uptime = ProcessInfo.processInfo.systemUptime
        }
    }

    private struct Entry: Codable {
        let triggerID: UUID
        let source: String
        let action: String
        let uptime: TimeInterval
        var events: [Event]
    }

    private struct Archive: Codable {
        var build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        var lastFlow = 0
        var lastSession = 0
        var presses: [Event] = []
        var attempts: [Entry] = []
        var disconnects: [Event] = []
    }

    private let lock = NSLock()
    private let file: URL?
    private var archive: Archive

    init(file: URL?) {
        self.file = file
        archive = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Archive.self, from: $0) } ?? Archive()
        archive.build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    func press(_ isPressed: Bool, lastTouchSeq: Int? = nil) {
        lock.withLock {
            var event = Event(isPressed ? "press-down" : "press-up")
            event.lastTouchSeq = lastTouchSeq
            archive.presses = Array((archive.presses + [event]).suffix(40))
            save()
        }
    }

    func triggered(_ trigger: CameraConnectTrigger, phase: String, input: CameraTriggerInput? = nil) {
        lock.withLock {
            var event = Event("trigger")
            event.phase = phase
            event.lastTouchSeq = input?.lastTouchSeq
            event.lastTouchEndedAgoMs = input?.lastTouchEndedAgoMs
            event.activeTouchCount = input?.activeTouchCount
            event.viewInstanceID = input?.viewInstanceID
            event.stackSymbols = input?.stackSymbols
            event.accessibility = input?.accessibility
            archive.attempts.append(Entry(triggerID: trigger.id, source: trigger.source.rawValue,
                                          action: trigger.action.rawValue, uptime: trigger.uptime, events: [event]))
            if archive.attempts.count > 20 { archive.attempts.removeFirst(archive.attempts.count - 20) }
            save()
        }
    }

    func begin(_ trigger: CameraConnectTrigger, connectionID: UUID, phase: String, link: String) -> CameraConnectContext {
        lock.withLock {
            archive.lastFlow += 1
            let context = CameraConnectContext(triggerID: trigger.id, flowSequence: archive.lastFlow)
            var event = Event("flow-start")
            event.flowSequence = context.flowSequence
            event.connectionID = connectionID
            event.phase = phase
            event.link = link
            append(event, to: context.triggerID)
            return context
        }
    }

    func sessionCreated(_ context: CameraConnectContext) -> Int {
        lock.withLock {
            archive.lastSession += 1
            var event = Event("session-created")
            event.flowSequence = context.flowSequence
            event.sessionSequence = archive.lastSession
            append(event, to: context.triggerID)
            return archive.lastSession
        }
    }

    func record(_ name: String, triggerID: UUID?, context: CameraConnectContext? = nil,
                connectionID: UUID? = nil, phase: String? = nil, link: String? = nil,
                result: String? = nil, authorization: String? = nil) {
        lock.withLock {
            var event = Event(name)
            event.flowSequence = context?.flowSequence
            event.connectionID = connectionID
            event.phase = phase
            event.link = link
            event.result = result
            event.authorization = authorization
            if let triggerID = triggerID ?? context?.triggerID {
                append(event, to: triggerID)
            } else {
                archive.disconnects = Array((archive.disconnects + [event]).suffix(20))
                save()
            }
        }
    }

    private func append(_ event: Event, to triggerID: UUID) {
        guard let index = archive.attempts.lastIndex(where: { $0.triggerID == triggerID }) else { return }
        archive.attempts[index].events.append(event)
        save()
    }

    private func save() {
        guard let file else { return }
        do {
            let data = try JSONEncoder().encode(archive)
            try data.write(to: file, options: .atomic)
        } catch {
            NSLog("CCAPI connect journal write failed (%d)", Int32(clamping: (error as NSError).code))
        }
    }
}
#endif
