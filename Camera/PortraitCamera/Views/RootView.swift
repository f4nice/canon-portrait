import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var tabs = model
        TabView(selection: $tabs.tab) {
            ConnectView()
                .tabItem { Label("连接", systemImage: "wifi") }
                .tag(AppTab.connect)
            ShootView()
                .tabItem { Label("拍摄模式", systemImage: "camera") }
                .tag(AppTab.shoot)
            ResultsView()
                .tabItem { Label("浏览模式", systemImage: "photo") }
                .tag(AppTab.results)
        }
        .onAppear { model.setForegroundActive(scenePhase == .active) }
        .onChange(of: scenePhase) { _, phase in model.setForegroundActive(phase == .active) }
    }
}
