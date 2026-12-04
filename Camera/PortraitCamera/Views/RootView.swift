import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var tabs = model
        TabView(selection: $tabs.tab) {
            ConnectView()
                .tabItem { Label("连接", systemImage: "wifi") }
                .tag(AppTab.connect)
            ShootView()
                .tabItem { Label("拍摄", systemImage: "camera") }
                .tag(AppTab.shoot)
            ResultsView()
                .tabItem { Label("成片", systemImage: "photo") }
                .tag(AppTab.results)
        }
    }
}
