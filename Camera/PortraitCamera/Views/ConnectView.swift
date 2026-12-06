import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var form = model
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("手机先加入相机的 Wi-Fi，再填写相机地址。佳能文档里的示例是 \(CameraAddress.commonExample)，相机当热点时经常是这个地址，以相机屏幕显示的为准。")
                        .foregroundStyle(.secondary)

                    TextField("相机地址", text: $form.addressText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .accessibilityIdentifier("camera.address")
                        .submitLabel(.go)
                        .padding(12)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .disabled(model.isConnected || model.phase == .connecting)
                        .onSubmit { Task { await model.connect() } }

                    Button("填入常见热点地址") {
                        model.useCommonAddress()
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isConnected || model.phase == .connecting)

                    Button {
                        Task {
                            if model.isConnected {
                                model.disconnect()
                            } else {
                                await model.connect()
                            }
                        }
                    } label: {
                        if model.phase == .connecting {
                            HStack {
                                ProgressView()
                                Text("正在连接")
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Text(model.isConnected ? "断开" : "连接")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("camera.connect")
                    .controlSize(.large)
                    .disabled(model.phase == .connecting || model.isCapturing)

                    if let detail = model.connectionDetail {
                        StatusText(text: detail)
                    }

                    if model.isConnected {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(model.device.productName ?? "已连接，型号未返回")
                                .font(.headline)
                            if let firmware = model.device.firmwareVersion {
                                Text("固件 \(firmware)")
                                    .foregroundStyle(.secondary)
                            }
                            if let battery = model.device.batteryLevel {
                                Text(CCAPIText.battery(battery))
                                    .foregroundStyle(.secondary)
                            }
                            settingLine("光圈", model.settings.aperture)
                            settingLine("快门", model.settings.shutter)
                            settingLine("ISO", model.settings.iso)
                            settingLine("曝光补偿", model.settings.exposure)
                            settingLine("白平衡", model.settings.whiteBalance)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                    }

                    Text("不需要填写 Canon 密钥。这台相机没有内置闪光灯；应用只会建议要不要外接补光，不会控制闪光灯。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("连接")
        }
    }

    private func settingLine(_ title: String, _ setting: CCAPISetting?) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(setting.map(CCAPIText.settingValue) ?? "未读取")
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }
}
