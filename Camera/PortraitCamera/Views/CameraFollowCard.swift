import SwiftUI

struct CameraFollowCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("拍摄模式", systemImage: "camera.fill")
                .font(.headline)
            Text("在机身上拍照，App 自动读取新 JPEG、分析并处理。离开此模式或进入后台就暂停。")
                .font(.subheadline)
            Toggle("跟随机身拍摄", isOn: Binding(
                get: { model.followEnabled }, set: { model.setFollowEnabled($0) }
            ))
            .accessibilityIdentifier("camera.follow")
            Text("关闭跟拍后，只处理 App 快门等待期间收到的新照片；是否调整下一张仍由下方开关决定。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Toggle("自动调整下一张", isOn: Binding(
                get: { model.automaticAdjustmentActive },
                set: { model.setAutoAdjustEnabled($0) }
            ))
            .disabled(model.activeLink == .usb && !model.canAdjustCamera)
            .accessibilityIdentifier("camera.autoAdjust")
            Text("只尝试曝光补偿和白平衡，使用机身允许值并读回确认。原片不变，闪光只给建议。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(model.followStatus)
                .font(.subheadline)
                .accessibilityIdentifier("camera.followStatus")
            if model.pendingPhotoCount > 0 || model.skippedPhotoCount > 0 {
                Text("待处理 \(model.pendingPhotoCount) 张 · 已跳过积压 \(model.skippedPhotoCount) 张。连拍优先显示最近收到的 JPEG，存在顺序不确定时跳过调参。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !model.adjustmentLog.isEmpty {
                Divider()
                Text("下一张设置记录").font(.subheadline.bold())
                ForEach(Array(model.adjustmentLog.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
