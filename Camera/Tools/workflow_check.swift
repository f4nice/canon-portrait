import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() {
        fatalError("workflow check failed at line \(line): \(message)")
    }
}

@main
struct WorkflowCheck {
    static func main() {
        var workflow = PhotoWorkflowState()
        expect(!workflow.isBusy, "a new workflow is idle")
        expect(workflow.begin(.importing), "the first import acquires the workflow")
        expect(workflow.isBusy, "loading and rendering keep the workflow busy")
        expect(!workflow.begin(.capturing), "capture cannot overlap an import")
        expect(!workflow.begin(.importing), "a second import cannot overlap the first")
        guard case .importing? = workflow.operation else {
            fatalError("rejected operations must leave the original import in control")
        }
        workflow.finish()

        expect(workflow.begin(.cameraPhoto), "a camera photo acquires the shared photo gate")
        expect(!workflow.begin(.importing), "import cannot replace an in-flight camera original")
        expect(!workflow.begin(.capturing), "an App shutter cannot overtake camera-photo processing")
        workflow.finish()
        expect(!workflow.isBusy, "finishing the import releases the workflow")
        expect(workflow.begin(.capturing), "capture can begin after the import completes")
        expect(!workflow.begin(.importing), "an import cannot overwrite an in-flight capture")
        expect(!workflow.begin(.capturing), "a second capture is also rejected")
        workflow.finish()
        expect(workflow.begin(.importing), "a later import can begin after capture finishes")
        workflow.finish()

        let firstConnection = UUID()
        let secondConnection = UUID()
        let receivedAt = Date(timeIntervalSince1970: 1_000)
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let frame = RecentLiveViewFrame(jpeg: jpeg, connectionID: firstConnection, receivedAt: receivedAt)
        expect(
            frame.jpegIfFresh(for: firstConnection, at: receivedAt.addingTimeInterval(1)) == jpeg,
            "a recent frame belongs to its current connection"
        )
        expect(
            frame.jpegIfFresh(for: firstConnection, at: receivedAt.addingTimeInterval(2.001)) == nil,
            "a frame older than two seconds cannot drive camera settings"
        )
        expect(
            frame.jpegIfFresh(for: secondConnection, at: receivedAt.addingTimeInterval(1)) == nil,
            "a frame from a previous connection cannot drive the new camera"
        )
        expect(
            frame.jpegIfFresh(for: firstConnection, at: receivedAt.addingTimeInterval(-1)) == nil,
            "a future timestamp is not a fresh camera frame"
        )
        print("workflow checks passed")
    }
}
