import SwiftUI

@main
struct PortraitCameraApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() { BrowsePhotoExport.removeAbandonedFiles() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { model.studio.checkConnection() }
                .onChange(of: model.styleGoal) { _, _ in model.studio.reset() }
                .onChange(of: model.appliedSituation) { _, _ in model.studio.reset() }
                .onChange(of: scenePhase) { _, phase in if phase != .active { model.studio.reset() } }
        }
    }
}
