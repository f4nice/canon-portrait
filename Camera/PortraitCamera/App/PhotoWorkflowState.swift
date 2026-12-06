import Foundation

/// A frame belongs to one camera connection and is useful for adjustment only briefly.
struct RecentLiveViewFrame {
    let jpeg: Data
    let connectionID: UUID
    let receivedAt: Date

    func jpegIfFresh(for connectionID: UUID, at now: Date) -> Data? {
        let age = now.timeIntervalSince(receivedAt)
        guard self.connectionID == connectionID, age >= 0, age <= 2 else { return nil }
        return jpeg
    }
}

/// AppModel is main-actor isolated, so acquiring this gate precedes every async load.
struct PhotoWorkflowState {
    enum Operation: Equatable {
        case importing
        case capturing
        case cameraPhoto
    }

    private(set) var operation: Operation?

    var isBusy: Bool { operation != nil }

    mutating func begin(_ operation: Operation) -> Bool {
        guard !isBusy else { return false }
        self.operation = operation
        return true
    }

    mutating func finish() {
        operation = nil
    }
}
