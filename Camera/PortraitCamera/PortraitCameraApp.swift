import SwiftUI

@main
struct PortraitCameraApp: App {
    @State private var model = AppModel()

    init() { PhotoExport.removeAbandonedFiles() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { model.studio.checkConnection() }
                .onChange(of: model.styleGoal) { _, _ in model.studio.reset() }
                .onChange(of: model.appliedSituation) { _, _ in model.studio.reset() }
        }
    }
}
