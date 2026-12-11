import SwiftUI
#if DEBUG
import UIKit
#endif

@main
struct PortraitCameraApp: App {
    @State private var model = AppModel()
    #if DEBUG
    @State private var didCheckLocalLogin = false
    #endif

    init() { PhotoExport.removeAbandonedFiles() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task {
                    #if DEBUG
                    CameraInputTrace.shared.install(on: UIApplication.shared)
                    if CommandLine.arguments.contains(CameraDigestLogin.localCheckArgument) {
                        if !didCheckLocalLogin {
                            didCheckLocalLogin = true
                            _ = CameraDigestLogin.checkLocally()
                        }
                        return
                    }
                    #endif
                    model.studio.checkConnection()
                }
                .onChange(of: model.styleGoal) { _, _ in model.studio.reset() }
                .onChange(of: model.appliedSituation) { _, _ in model.studio.reset() }
        }
    }
}
