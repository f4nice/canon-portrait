import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingConnectionHelp = false
    @State private var showingCameraLogin = false
    #if DEBUG
    @AppStorage(CCAPIClient.skipLoginDefaultsKey) private var skipCameraLogin = false
    @State private var localLoginStatus: String?
    @State private var connectViewInstance = UUID()
    #endif

    var body: some View {
        @Bindable var form = model
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    connectionHero
                    if let detail = model.connectionDetail { StatusText(text: detail) }

                    if model.cameraLoginOrigin != nil, model.preferredLink != .usb {
                        Button("输入机身 CCAPI 账号") { showingCameraLogin = true }
                            .buttonStyle(StudioSecondaryButtonStyle())
                            .accessibilityIdentifier("camera.digestLogin")
                    }

                    if let pin = model.pendingCameraPin {
                        StudioCard(title: "确认机身证书", systemImage: "lock.shield") {
                            Text(pin.origin.absoluteString)
                            Text(pin.displayFingerprint)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                            Button("指纹一致，信任并连接") {
                                let trigger = makeTrigger(.fingerprint)
                                Task { await model.confirmCameraPin(pin, trigger: trigger) }
                            }
                                .buttonStyle(StudioSecondaryButtonStyle())
                        }
                    }

                    StudioCard(title: "连接方式", systemImage: "link") {
                        Group {
                            if dynamicTypeSize.isAccessibilitySize {
                                Picker("连接方式", selection: $form.preferredLink) {
                                    ForEach(CameraLink.allCases) { link in Text(link.rawValue).tag(link) }
                                }
                                .pickerStyle(.menu)
                            } else {
                                Picker("连接方式", selection: $form.preferredLink) {
                                    ForEach(CameraLink.allCases) { link in Text(link.rawValue).tag(link) }
                                }
                                .pickerStyle(.segmented)
                            }
                        }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("camera.transport")
                        .disabled(model.isConnected || model.phase == .connecting)

                        if model.preferredLink != .wifi {
                            Label(model.preferredLink == .automatic ? "自动优先查找 USB，再尝试 Wi-Fi 地址。" : "用数据线连接相机与 iPhone。", systemImage: "cable.connector")
                                .font(.subheadline)
                                .foregroundStyle(StudioTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if model.preferredLink != .usb {
                            Text("Wi-Fi 地址以机身 Camera Control API 显示为准。")
                                .font(.subheadline)
                                .foregroundStyle(StudioTheme.secondaryText)
                            TextField("相机地址", text: $form.addressText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .accessibilityIdentifier("camera.address")
                            .accessibilityLabel("相机地址")
                            .submitLabel(.go)
                            .padding(14)
                            .frame(minHeight: 48)
                            .background(StudioTheme.background, in: RoundedRectangle(cornerRadius: 12))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(StudioTheme.border, lineWidth: 1)
                            }
                            .disabled(model.isConnected || model.phase == .connecting)
                            .onSubmit {
                                let trigger = makeTrigger(.addressSubmit)
                                Task { await model.connect(trigger: trigger) }
                            }

                        #if DEBUG
                        Toggle("连接时不加载机身账号（调试）", isOn: $skipCameraLogin)
                            .accessibilityIdentifier("camera.debugSkipLogin")
                            .disabled(model.isConnected || model.phase == .connecting)
                        Button("检查本机机身账号（不连接相机）") {
                            localLoginStatus = CameraDigestLogin.checkLocally()
                        }
                        .buttonStyle(StudioSecondaryButtonStyle())
                        .accessibilityIdentifier("camera.debugLocalLoginCheck")
                        .disabled(model.phase == .connecting)
                        if let localLoginStatus { StatusText(text: localLoginStatus) }
                        #endif

                        Button("填入 HTTP 示例（8080）") { model.useCommonAddress() }
                            .buttonStyle(StudioSecondaryButtonStyle())
                            .disabled(model.isConnected || model.phase == .connecting)

                        }

                        Button {
                            performConnectButtonAction(source: .button)
                        } label: {
                            HStack(spacing: 10) {
                                if model.phase == .connecting {
                                    ProgressView().tint(.black)
                                    Text("取消连接")
                                } else {
                                    Image(systemName: model.isConnected ? "personalhotspot.slash" : "camera")
                                    Text(model.isConnected ? "断开相机" : "连接相机")
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(cameraConnectButtonStyle)
                        .accessibilityIdentifier("camera.connect")
                        #if DEBUG
                        .accessibilityAction(.default) { performConnectButtonAction(source: .accessibility) }
                        .background {
                            CameraConnectButtonBounds(id: connectViewInstance)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in
                            CameraInputTrace.shared.refreshButton(id: connectViewInstance)
                        }
                        #endif
                        .controlSize(.large)
                        .disabled(model.isCapturing)

                        // The same message as at the top of the page, where the tap happened.
                        if model.phase == .failed, let detail = model.connectionDetail {
                            StatusText(text: detail)
                                .accessibilityIdentifier("camera.connectFailure")
                        }
                    }

                    if let link = model.activeLink {
                        StudioCard(title: "当前连接", systemImage: link == .usb ? "cable.connector" : "wifi") {
                            Label("当前连接：\(link.rawValue)", systemImage: link == .usb ? "cable.connector" : "wifi")
                                .font(.headline)
                                .accessibilityIdentifier("camera.activeTransport")
                            if link == .usb {
                                if !model.usbControlsGranted {
                                    Button("检查 USB 快门与调参能力") { Task { await model.inspectUSBControls() } }
                                        .buttonStyle(StudioSecondaryButtonStyle())
                                        .disabled(model.usbControlChecks)
                                }
                                if let message = model.usbControlMessage { StatusText(text: message) }
                            }
                        }
                    }

                    if model.isConnected {
                        StudioCard(title: "设备状态", systemImage: "camera.aperture") {
                            Text(model.device.productName ?? "已连接，型号未返回")
                                .font(.title3.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            if let firmware = model.device.firmwareVersion {
                                Text("固件 \(firmware)").font(.subheadline).foregroundStyle(StudioTheme.secondaryText)
                            }
                            if let battery = model.device.batteryLevel {
                                Text(CCAPIText.battery(battery)).font(.subheadline).foregroundStyle(StudioTheme.secondaryText)
                            }
                            Divider().overlay(StudioTheme.border)
                            settingLine("光圈", model.settings.aperture)
                            settingLine("快门", model.settings.shutter)
                            settingLine("ISO", model.settings.iso)
                            settingLine("曝光补偿", model.settings.exposure)
                            settingLine("白平衡", model.settings.whiteBalance)
                        }
                    }

                    DisclosureGroup(isExpanded: $showingConnectionHelp) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("USB：用数据线连接相机与 iPhone。R5 Mark II 在「选择USB连接应用程序」中选「照片导入/遥控」。")
                            Text("手机可以先加入相机的 Wi-Fi。佳能文档里的示例是 \(CameraAddress.commonExample)，相机当热点时经常使用这个地址；请以相机实际显示为准。")
                            Text("Wi-Fi 使用机身 Camera Control API 显示的地址；蓝牙可用于佳能 Camera Connect 配对。自动选择会按连接流程尝试 USB 和 Wi-Fi。")
                            Text("无需填写 Canon 密钥。闪光只提供外接补光建议，应用不会控制闪光灯。")
                        }
                        .font(.subheadline)
                        .foregroundStyle(StudioTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                    } label: {
                        Label("连接帮助与使用说明", systemImage: "questionmark.circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(StudioTheme.text)
                            .frame(minHeight: 44, alignment: .leading)
                    }
                    .accessibilityIdentifier("camera.connectionHelp")
                    .studioCard()
                }
                .frame(maxWidth: StudioTheme.contentMaxWidth)
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(StudioTheme.background.ignoresSafeArea())
            .navigationTitle("连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(StudioTheme.background, for: .navigationBar)
        }
        #if DEBUG
        .onAppear { CameraInputTrace.shared.viewVisibility(true, id: connectViewInstance) }
        .onDisappear { CameraInputTrace.shared.viewVisibility(false, id: connectViewInstance) }
        #endif
        .sheet(isPresented: $showingCameraLogin) {
            if let origin = model.cameraLoginOrigin {
                CameraLoginSheet(origin: origin) { username, password in
                    let trigger = makeTrigger(.loginForm)
                    guard model.canConnect(trigger) else { return false }
                    do {
                        try model.saveCameraLogin(username: username, password: password, origin: origin)
                    } catch {
                        model.recordRejectedConnection(trigger, reason: "login-save-failed")
                        throw error
                    }
                    showingCameraLogin = false
                    Task { await model.connect(trigger: trigger) }
                    return true
                }
            }
        }
    }

    private func performConnectButtonAction(source: CameraConnectSource) {
        let action: CameraConnectAction = model.phase == .connecting ? .cancel
            : (model.isConnected ? .disconnect : .connect)
        let trigger = makeTrigger(source, action: action)
        guard !model.isCapturing else {
            model.recordRejectedConnection(trigger, reason: CameraConnectGate.Rejection.capturing.rawValue)
            return
        }
        switch action {
        case .connect: Task { await model.connect(trigger: trigger) }
        case .cancel, .disconnect: model.disconnect(trigger: trigger)
        }
    }

    private func makeTrigger(_ source: CameraConnectSource, action: CameraConnectAction = .connect) -> CameraConnectTrigger {
        let trigger = CameraConnectTrigger(source: source, action: action)
        #if DEBUG
        let input = CameraInputTrace.shared.triggerSnapshot(viewID: connectViewInstance, at: trigger.uptime)
        CameraConnectJournal.shared.triggered(trigger, phase: model.phase.rawValue, input: input)
        #endif
        return trigger
    }

    private var cameraConnectButtonStyle: StudioPrimaryButtonStyle {
        #if DEBUG
        StudioPrimaryButtonStyle(tracksCameraPress: true)
        #else
        StudioPrimaryButtonStyle()
        #endif
    }

    private var connectionHero: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 62, weight: .regular))
                    .foregroundStyle(StudioTheme.text)
                    .padding(18)
                    .background(StudioTheme.raised, in: Circle())
                    .overlay { Circle().strokeBorder(StudioTheme.border, lineWidth: 1) }
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("连接你的相机")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(StudioTheme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("在机身拍摄，在这里查看与调色。")
                    .font(.body)
                    .foregroundStyle(StudioTheme.secondaryText)
            }
            StudioConnectionBadge(title: connectionTitle, isActive: model.isConnected)
        }
        .padding(.vertical, 12)
    }

    private var connectionTitle: String {
        if model.isConnected { return "相机已连接" }
        if model.phase == .connecting { return "正在建立连接" }
        if model.phase == .failed { return "连接未完成" }
        return "尚未连接相机"
    }

    private func settingLine(_ title: String, _ setting: CCAPISetting?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title).foregroundStyle(StudioTheme.secondaryText)
            Spacer(minLength: 8)
            Text(setting.map(CCAPIText.settingValue) ?? "未读取")
                .foregroundStyle(StudioTheme.text)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

private struct CameraLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var saveError: String?

    let origin: URL
    let save: (String, String) throws -> Bool

    var body: some View {
        NavigationStack {
            Form {
                Text(CameraAddress.displayString(for: origin))
                TextField("机身用户名", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("机身密码", text: $password)
                    .textContentType(.password)
                if let saveError { Text(saveError).foregroundStyle(.red) }
            }
            .navigationTitle("机身 CCAPI 账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并连接") {
                        do {
                            if try save(username, password) { password = "" }
                        } catch {
                            saveError = (error as? CameraLoginFailure)?.localizedDescription
                                ?? "无法保存机身登录。请核对连接地址和账号输入。"
                        }
                    }
                    .disabled(username.isEmpty || password.isEmpty)
                }
            }
        }
    }
}
