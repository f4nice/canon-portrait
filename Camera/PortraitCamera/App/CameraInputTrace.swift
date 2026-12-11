#if DEBUG
import Foundation
import ObjectiveC.runtime
import SwiftUI
import UIKit

/// Records the events UIKit delivers to this app. UIKit still owns dispatch and hit testing.
@MainActor
final class CameraInputTrace {
    static let shared = CameraInputTrace()

    private struct Entry: Codable, Sendable {
        let seq: Int
        let processInstanceID: UUID
        let kind: String
        let uptime: TimeInterval
        var phase: String?
        var touchSeq: Int?
        var touchTimestamp: TimeInterval?
        var eventTimestamp: TimeInterval?
        var touchType: String?
        var tapCount: Int?
        var majorRadius: Double?
        var force: Double?
        var windowPoint: [Double]?
        var inButton: Bool?
        var hitViewClass: String?
        var windowClass: String?
        var isKeyWindow: Bool?
        var eventTouchCount: Int?
        var moveCount: Int?
        var maxDisplacement: Double?
        var keyCategory: String?
        var applicationState: String?
        var viewInstanceID: UUID?
        var buttonScreenBounds: [Double]?

        init(_ kind: String, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            seq = CameraInputSequence.next()
            processInstanceID = CameraInputSequence.processID
            self.kind = kind
            self.uptime = uptime
        }

        enum CodingKeys: String, CodingKey {
            case seq, processInstanceID, kind, uptime, phase, touchSeq, touchTimestamp, eventTimestamp
            case touchType, tapCount, majorRadius, force, windowPoint, inButton, hitViewClass, windowClass
            case isKeyWindow, eventTouchCount, moveCount, maxDisplacement, keyCategory, applicationState
            case viewInstanceID, buttonScreenBounds
        }
    }

    private struct Archive: Codable, Sendable {
        let build: String?
        let processInstanceID: UUID
        let captureMethod: String
        let entries: [Entry]
    }

    private struct TouchState {
        let id: Int
        let start: CGPoint
        var lastTimestamp: TimeInterval
        var moveCount = 0
        var maxDisplacement = 0.0

        mutating func recordMove(_ point: CGPoint, timestamp: TimeInterval) {
            guard timestamp > lastTimestamp else { return }
            lastTimestamp = timestamp
            moveCount += 1
            includeDisplacement(to: point)
        }

        mutating func includeDisplacement(to point: CGPoint) {
            maxDisplacement = max(maxDisplacement, hypot(Double(point.x - start.x), Double(point.y - start.y)))
        }
    }

    private struct DeferredHit {
        let seq: Int
        let touch: UITouch
    }

    private let writer = DispatchQueue(label: "camera.window.input.trace")
    private let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("camera-window-input.json")
    private var entries: [Entry] = []
    private var active: [ObjectIdentifier: TouchState] = [:]
    private var touchCounter = 0
    private var lastTouch: (seq: Int, finishedAt: TimeInterval?)?
    private var installed = false
    private var appObservers: [NSObjectProtocol] = []
    private weak var buttonView: CameraConnectButtonProbe?
    private var lastFrame: CGRect?
    private var lastFrameViewID: UUID?
    private var lastFrameWindow: ObjectIdentifier?

    private init() {
        if let file, let data = try? Data(contentsOf: file),
           let archive = try? JSONDecoder().decode(Archive.self, from: data) {
            entries = Array(archive.entries.suffix(200))
        }
    }

    /// SwiftUI creates UIApplication. In Debug only, wrap its public sendEvent:
    /// on the concrete application class and immediately forward the same event once.
    func install(on application: UIApplication) {
        guard !installed else { return }
        let targetClass: AnyClass = type(of: application)
        let selector = #selector(UIApplication.sendEvent(_:))
        guard let method = class_getInstanceMethod(targetClass, selector),
              let encoding = method_getTypeEncoding(method) else { return }

        typealias Original = @convention(c) (UIApplication, Selector, UIEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let wrapper: @convention(block) (UIApplication, UIEvent) -> Void = { app, event in
            // UIKit dispatches application events on the main thread.
            MainActor.assumeIsolated {
                let trace = CameraInputTrace.shared
                let before = trace.entries.last?.seq
                let deferred = trace.capture(event)
                let captured = trace.entries.last?.seq != before
                original(app, selector, event)
                if captured {
                    trace.fillHitViews(deferred)
                    trace.save()
                }
            }
        }
        class_replaceMethod(targetClass, selector, imp_implementationWithBlock(wrapper), encoding)
        installed = true
        for notice in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification,
                       UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            appObservers.append(NotificationCenter.default.addObserver(forName: notice, object: application,
                                                                       queue: .main) { _ in
                MainActor.assumeIsolated { CameraInputTrace.shared.recordApplicationState() }
            })
        }
        recordApplicationState()
    }

    var lastTouchSeq: Int? { lastTouch?.seq }

    func triggerSnapshot(viewID: UUID?, at uptime: TimeInterval) -> CameraTriggerInput {
        let endedMs = lastTouch?.finishedAt.map { max(0, (uptime - $0) * 1_000) }
        let stack = Thread.callStackSymbols.prefix(16).map(Self.symbolName)
        return CameraTriggerInput(lastTouchSeq: lastTouch?.seq, lastTouchEndedAgoMs: endedMs,
                                  activeTouchCount: active.count, viewInstanceID: viewID, stackSymbols: stack,
                                  accessibility: [
                                    "voiceOver": Self.state(UIAccessibility.isVoiceOverRunning),
                                    "switchControl": Self.state(UIAccessibility.isSwitchControlRunning),
                                    "assistiveTouch": Self.state(UIAccessibility.isAssistiveTouchRunning),
                                    "guidedAccess": Self.state(UIAccessibility.isGuidedAccessEnabled)
                                  ])
    }

    func viewVisibility(_ shown: Bool, id: UUID) {
        var entry = Entry(shown ? "connect-view-appear" : "connect-view-disappear")
        entry.viewInstanceID = id
        append(entry)
        if !shown, buttonView?.instanceID == id {
            buttonView = nil
            lastFrame = nil
            lastFrameViewID = nil
            lastFrameWindow = nil
        }
        save()
    }

    func refreshButton(_ view: CameraConnectButtonProbe) {
        guard let window = view.window, let id = view.instanceID, !view.bounds.isEmpty else { return }
        buttonView = view
        let frame = view.convert(view.bounds, to: window)
        let screenFrame = window.convert(frame, to: window.screen.coordinateSpace)
        let windowID = ObjectIdentifier(window)
        guard screenFrame != lastFrame || id != lastFrameViewID || windowID != lastFrameWindow else { return }
        lastFrame = screenFrame
        lastFrameViewID = id
        lastFrameWindow = windowID
        var entry = Entry("connect-button-frame")
        entry.viewInstanceID = id
        entry.buttonScreenBounds = [Double(screenFrame.minX), Double(screenFrame.minY),
                                    Double(screenFrame.width), Double(screenFrame.height)]
        entry.windowClass = NSStringFromClass(type(of: window))
        entry.isKeyWindow = window.isKeyWindow
        append(entry)
        save()
    }

    func refreshButton(id: UUID) {
        if let buttonView, buttonView.instanceID == id { refreshButton(buttonView) }
    }

    private func capture(_ event: UIEvent) -> [DeferredHit] {
        let received = ProcessInfo.processInfo.systemUptime
        switch event.type {
        case .touches:
            let touches = event.allTouches ?? []
            return touches.compactMap { recordTouch($0, in: event, at: received, eventCount: touches.count) }
        case .presses:
            if let event = event as? UIPressesEvent {
                for press in event.allPresses {
                    var entry = Entry("key-press", at: received)
                    entry.eventTimestamp = event.timestamp
                    entry.phase = Self.phase(press.phase)
                    entry.keyCategory = press.key == nil ? "press-type-\(press.type.rawValue)" : "hardware-keyboard"
                    append(entry)
                }
            }
        default: break
        }
        return []
    }

    private func recordTouch(_ touch: UITouch, in event: UIEvent, at received: TimeInterval,
                             eventCount: Int) -> DeferredHit? {
        let object = ObjectIdentifier(touch)
        let window = touch.window
        let point = touch.location(in: window)
        var tracking: TouchState?
        let phase: String
        switch touch.phase {
        case .began:
            guard active[object] == nil else { return nil }
            touchCounter += 1
            let state = TouchState(id: touchCounter, start: point, lastTimestamp: touch.timestamp)
            active[object] = state
            tracking = state
            lastTouch = (state.id, nil)
            phase = "began"
        case .moved:
            active[object]?.recordMove(point, timestamp: touch.timestamp)
            return nil
        case .ended, .cancelled:
            tracking = active.removeValue(forKey: object)
            tracking?.includeDisplacement(to: point)
            if let tracking { lastTouch = (tracking.id, touch.timestamp) }
            phase = touch.phase == .ended ? "ended" : "cancelled"
        default:
            return nil
        }

        var entry = Entry("window-touch", at: received)
        entry.phase = phase
        entry.touchSeq = tracking?.id
        entry.touchTimestamp = touch.timestamp
        entry.eventTimestamp = event.timestamp
        entry.touchType = Self.touchType(touch.type)
        entry.tapCount = touch.tapCount
        entry.majorRadius = Double(touch.majorRadius)
        entry.force = Double(touch.force)
        if let window {
            entry.windowPoint = [Double(point.x), Double(point.y)]
            entry.windowClass = NSStringFromClass(type(of: window))
            entry.isKeyWindow = window.isKeyWindow
            if let buttonView, let buttonWindow = buttonView.window {
                entry.inButton = window === buttonWindow && buttonView.convert(buttonView.bounds, to: window).contains(point)
            }
        }
        entry.hitViewClass = touch.view.map { NSStringFromClass(type(of: $0)) }
        entry.eventTouchCount = eventCount
        entry.moveCount = tracking?.moveCount
        entry.maxDisplacement = tracking?.maxDisplacement
        append(entry)
        return entry.hitViewClass == nil ? DeferredHit(seq: entry.seq, touch: touch) : nil
    }

    private func fillHitViews(_ deferred: [DeferredHit]) {
        for hit in deferred {
            if let view = hit.touch.view, let index = entries.lastIndex(where: { $0.seq == hit.seq }) {
                entries[index].hitViewClass = NSStringFromClass(type(of: view))
            }
        }
    }

    private func recordApplicationState() {
        var entry = Entry("application-state")
        switch UIApplication.shared.applicationState {
        case .active: entry.applicationState = "active"
        case .inactive: entry.applicationState = "inactive"
        case .background: entry.applicationState = "background"
        @unknown default: entry.applicationState = "unknown"
        }
        append(entry)
        save()
    }

    private static func phase(_ phase: UIPress.Phase) -> String {
        switch phase {
        case .began: return "began"
        case .changed: return "changed"
        case .stationary: return "stationary"
        case .ended: return "ended"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    private static func touchType(_ type: UITouch.TouchType) -> String {
        switch type {
        case .direct: return "direct"
        case .indirect: return "indirect"
        case .pencil: return "pencil"
        case .indirectPointer: return "indirectPointer"
        @unknown default: return "unknown"
        }
    }

    private static func state(_ value: Bool) -> String { value ? "on" : "off" }

    private static func symbolName(_ frame: String) -> String {
        let parts = frame.split(whereSeparator: \.isWhitespace)
        guard let address = parts.firstIndex(where: { $0.hasPrefix("0x") }), address > 0 else {
            return "unavailable"
        }
        let symbol = parts.dropFirst(address + 1).prefix { $0 != "+" }.joined(separator: " ")
        return symbol.isEmpty ? String(parts[address - 1]) : "\(parts[address - 1]) \(symbol)"
    }

    private func append(_ entry: Entry) {
        entries.append(entry)
        if entries.count > 200 { entries.removeFirst(entries.count - 200) }
    }

    private func save() {
        guard let file else { return }
        let archive = Archive(build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                              processInstanceID: CameraInputSequence.processID,
                              captureMethod: installed ? "UIApplication.sendEvent" : "not-installed", entries: entries)
        writer.async {
            do {
                try JSONEncoder().encode(archive).write(to: file, options: .atomic)
            } catch {
                NSLog("Camera input trace write failed (%d)", Int32(clamping: (error as NSError).code))
            }
        }
    }
}

@MainActor
final class CameraConnectButtonProbe: UIView {
    var instanceID: UUID?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        CameraInputTrace.shared.refreshButton(self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CameraInputTrace.shared.refreshButton(self)
    }
}

struct CameraConnectButtonBounds: UIViewRepresentable {
    let id: UUID

    func makeUIView(context: Context) -> CameraConnectButtonProbe {
        let view = CameraConnectButtonProbe()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.instanceID = id
        return view
    }

    func updateUIView(_ view: CameraConnectButtonProbe, context: Context) {
        view.instanceID = id
        CameraInputTrace.shared.refreshButton(view)
    }
}
#endif
