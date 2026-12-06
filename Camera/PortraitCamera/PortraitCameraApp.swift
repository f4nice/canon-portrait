import SwiftUI

@main
struct PortraitCameraApp: App {
    @State private var model = AppModel()
    @State private var studio = ModelStudio()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(studio)
                .onChange(of: model.originalImage.map { ObjectIdentifier($0) }) { _, _ in studio.resetForSourceChange() }
                .onChange(of: model.styleGoal) { _, _ in studio.resetForSourceChange() }
                .onChange(of: model.appliedSituation) { _, _ in studio.resetForSourceChange() }
                .onChange(of: model.tab) { _, _ in studio.cancelPending() }
                .onChange(of: scenePhase) { _, phase in if phase != .active { studio.cancelPending() } }
        }
    }
}
