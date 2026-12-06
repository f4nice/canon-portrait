import SwiftUI
import UIKit

struct ShootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    CameraFollowCard()
                    ZStack {
                        RoundedRectangle(cornerRadius: 16)
                            .fill(Color.black)
                        if let image = model.liveViewImage {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .padding(4)
                        } else {
                            Text(model.activeLink == .usb ? "USB 收图模式：在机身取景，拍摄后在这里查看照片。" : model.isConnected
                                 ? (model.liveViewMessage == nil ? "正在获取实时取景…" : "实时取景暂不可用，仍可接收机身新照片")
                                 : "连接相机后，这里会显示取景画面")
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(3.0 / 2.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    AdviceCard(suggestion: model.suggestion, bins: model.analysisBins)

                    if model.resultIsCameraPhoto, let image = model.displayedResult {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(model.latestPhotoSource ?? "最近收到的相机照片")
                                .font(.headline)
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 320)
                                .accessibilityIdentifier("camera.lastPhoto")
                            Button("浏览这张照片（暂停跟拍）") { model.tab = .results }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("camera.browseLastPhoto")
                            if let message = model.resultMessage { StatusText(text: message) }
                        }
                    }

                    StyleContextCard(source: model.resultIsCameraPhoto ? .original : .liveView)

                    if model.isConnected {
                        Text(settingsSummary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        Task { await model.capture() }
                    } label: {
                        Text(model.isCapturing ? "等待相机新照片…" : "App 快门")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.canUseAppShutter || !model.eventReady || model.isProcessingPhoto)
                    .accessibilityIdentifier("camera.shutter")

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
            .navigationTitle("拍摄模式")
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
