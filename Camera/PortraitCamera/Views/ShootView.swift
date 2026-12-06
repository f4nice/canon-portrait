import SwiftUI
import UIKit

struct ShootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16)
                            .fill(Color.black)
                        if let image = model.liveViewImage {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .padding(4)
                        } else {
                            Text(model.isConnected ? "正在获取实时取景…" : "连接相机后，这里会显示取景画面")
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(3.0 / 2.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    AdviceCard(suggestion: model.suggestion, bins: model.analysisBins)

                    StyleContextCard(source: .liveView)

                    if model.isConnected {
                        Text(settingsSummary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        Task { await model.capture() }
                    } label: {
                        Text(model.isCapturing ? "正在拍摄…" : "拍摄")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.isConnected || model.isProcessingPhoto)

                    if !model.isConnected {
                        Text("没有相机时不能按快门。可以从相册导入一张照片，仍然会分析亮度并生成风格。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    ImportPhotoButton()
                        .disabled(model.isCapturing)

                    if let message = model.liveViewMessage {
                        StatusText(text: message)
                    }
                    if let message = model.shootMessage {
                        StatusText(text: message)
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("拍摄")
            .onAppear { model.shootScreenDidAppear() }
            .onDisappear { model.shootScreenDidDisappear() }
        }
    }

    private var settingsSummary: String {
        let parts = [
            labeled("光圈", model.settings.aperture),
            labeled("快门", model.settings.shutter),
            labeled("ISO", model.settings.iso),
            labeled("补偿", model.settings.exposure),
            labeled("白平衡", model.settings.whiteBalance)
        ].compactMap { $0 }
        if parts.isEmpty { return "还没有读到相机的曝光设置。" }
        return parts.joined(separator: "  ")
    }

    private func labeled(_ title: String, _ setting: CCAPISetting?) -> String? {
        guard let setting else { return nil }
        return "\(title) \(CCAPIText.settingValue(setting))"
    }
}
