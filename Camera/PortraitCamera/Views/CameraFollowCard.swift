import SwiftUI

struct CameraFollowCard: View {
    @Environment(AppModel.self) private var model
    @State private var showingOptions = false

    private var phase: (title: String, symbol: String) {
        if !model.isConnected { return ("尚未连接相机", "camera") }
        if model.eventReady { return ("接收就绪", "checkmark.circle.fill") }
        if model.followInterrupted { return ("接收中断", "exclamationmark.triangle.fill") }
        return ("正在准备", "hourglass")
    }

    var body: some View {
        StudioCard(title: "跟拍与下一张设置", systemImage: "camera.badge.ellipsis") {
            // One glance: preparing, ready or interrupted. Ready only after an event read has succeeded.
            Label(phase.title, systemImage: phase.symbol)
                .font(.headline)
                .foregroundStyle(model.isConnected && model.eventReady ? StudioTheme.success : StudioTheme.text)
                .symbolRenderingMode(.hierarchical)
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.raised, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("camera.followPhase")
            Text(model.followStatus)
                .font(.subheadline)
                .foregroundStyle(StudioTheme.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("camera.followStatus")
            Text("开关：机身跟拍\(model.followEnabled ? "开启" : "暂停") · 自动调参\(model.automaticAdjustmentActive ? "开启" : "暂停")")
                .font(.footnote.weight(.medium))
                .foregroundStyle(StudioTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if model.pendingPhotoCount > 0 || model.skippedPhotoCount > 0 {
                Text("待处理 \(model.pendingPhotoCount) 张 · 已跳过积压 \(model.skippedPhotoCount) 张")
                    .font(.footnote)
                    .foregroundStyle(StudioTheme.secondaryText)
                    .monospacedDigit()
            }

            DisclosureGroup(isExpanded: $showingOptions) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("在机身上拍照，App 自动读取新 JPEG、分析并处理。离开拍摄模式或进入后台就暂停。")
                        .font(.subheadline)
                        .foregroundStyle(StudioTheme.secondaryText)
                    Toggle("跟随机身拍摄", isOn: Binding(
                        get: { model.followEnabled }, set: { model.setFollowEnabled($0) }
                    ))
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("camera.follow")
                    Text("关闭跟拍后，只处理 App 快门等待期间收到的新照片；是否调整下一张仍由下方开关决定。")
                        .font(.footnote)
                        .foregroundStyle(StudioTheme.secondaryText)
                    Divider().overlay(StudioTheme.border)
                    Toggle("自动调整下一张", isOn: Binding(
                        get: { model.automaticAdjustmentActive }, set: { model.setAutoAdjustEnabled($0) }
                    ))
                    .frame(minHeight: 44)
                    .disabled(model.activeLink == .usb && !model.canAdjustCamera)
                    .accessibilityIdentifier("camera.autoAdjust")
                    if model.activeLink == .usb && !model.canAdjustCamera {
                        Text("当前 USB 连接尚未通过调参能力检查，自动调参不可用。")
                            .font(.footnote)
                            .foregroundStyle(StudioTheme.secondaryText)
                    }
                    Text("只尝试曝光补偿和白平衡，使用机身允许值并读回确认。原片不变，闪光只给建议。")
                        .font(.footnote)
                        .foregroundStyle(StudioTheme.secondaryText)
                    Text("连拍优先显示最近收到的 JPEG；有积压或顺序不确定时跳过自动调参。")
                        .font(.footnote)
                        .foregroundStyle(StudioTheme.secondaryText)
                    if !model.adjustmentLog.isEmpty {
                        Divider().overlay(StudioTheme.border)
                        Text("下一张设置记录")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(model.adjustmentLog.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.footnote)
                                .foregroundStyle(StudioTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, 12)
                .fixedSize(horizontal: false, vertical: true)
            } label: {
                Label("跟拍、调参与记录", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(StudioTheme.text)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("camera.followOptions")
        }
    }
}
