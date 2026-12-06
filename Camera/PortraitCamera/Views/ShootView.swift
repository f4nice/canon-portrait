import SwiftUI
import UIKit

struct ShootView: View {
    @Environment(AppModel.self) private var model
    @State private var showingExposure = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            if model.studio.displayed == nil && model.studio.chartSession == nil {
                                StudioSectionHeader(title: model.isConnected ? (model.device.productName ?? "相机取景") : "取景工作台",
                                                    subtitle: canvasStatus, systemImage: "viewfinder")
                            }
                            if let session = model.studio.chartSession {
                                ExposureTimingTarget(session: session)
                                Text("用机身对准整个方码，半按对焦后拍一张。保持此页在前台。")
                            } else {
                                PhotoCanvas(image: canvasImage,
                                            emptyTitle: emptyCanvasTitle,
                                            emptyMessage: model.activeLink == .usb
                                                ? "在机身上取景与拍摄，新照片会在这里显示。"
                                                : model.isConnected ? "机身拍摄的新 JPEG 仍会在这里接收与处理。"
                                                : "连接相机后查看现场画面，也可以先导入照片。",
                                            aspectRatio: canvasAspectRatio,
                                            imageAccessibilityIdentifier: model.studio.displayed != nil ? "studio.shotPreview" : (model.activeLink == .usb && model.resultIsCameraPhoto ? "camera.lastPhoto" : "camera.liveView"))
                                    .padding(.horizontal, canvasImage == nil ? 0 : -8)
                                    .overlay {
                                        if model.studio.displayed != nil, let t = model.studio.timing {
                                            ShotFrameObserver(id: t.id, server: model.studio.selectedEngine != nil, report: model.studio.displayedFrame)
                                                .allowsHitTesting(false)
                                        }
                                    }
                            }
                            if model.studio.chartSession == nil {
                                ShotStyleStrip()
                            }
                            PhotoExportActions(mode: .shoot)
                            if model.activeLink == .wifi, model.studio.displayed != nil {
                                Button("回到实时取景") { model.studio.reset() }
                            }
                        }
                        .id("shoot.preview")

                        if model.isConnected {
                            Text(settingsSummary)
                                .font(.footnote)
                                .foregroundStyle(StudioTheme.secondaryText)
                                .monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 2)
                        }

                        shutterButton
                        ShotPreviewCard()
                        if model.activeLink == .usb && !model.canUseAppShutter {
                            Text("USB 可接收机身新照片。要使用 App 快门，请在连接页检查 USB 快门与调参能力。")
                                .font(.footnote)
                                .foregroundStyle(StudioTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let message = model.shootMessage { StatusText(text: message) }
                        if let message = model.liveViewMessage { StatusText(text: message) }
                        if !model.isConnected {
                            Text("没有相机时不能按快门。导入照片也能分析画面并生成风格预览。")
                                .font(.footnote)
                                .foregroundStyle(StudioTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ImportPhotoButton()
                            .disabled(model.isCapturing)

                        if model.resultIsCameraPhoto, let image = model.displayedResult {
                            StudioCard(title: "最近收到的照片", systemImage: "photo.on.rectangle") {
                                Text(model.latestPhotoSource ?? "相机新增照片")
                                    .font(.subheadline)
                                    .foregroundStyle(StudioTheme.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                                if model.activeLink != .usb && model.studio.displayed == nil {
                                    PhotoCanvas(image: image,
                                                aspectRatio: image.size.width / max(image.size.height, 1),
                                                imageAccessibilityIdentifier: "camera.lastPhoto")
                                }
                                Button {
                                    model.tab = .results
                                } label: {
                                    Label("浏览这张照片（暂停跟拍）", systemImage: "arrow.up.right")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(StudioSecondaryButtonStyle())
                                .accessibilityIdentifier("camera.browseLastPhoto")
                                if let message = model.resultMessage { StatusText(text: message) }
                            }
                        }

                        CameraFollowCard()
                        StyleContextCard(source: model.resultIsCameraPhoto ? .original : .liveView)

                        DisclosureGroup(isExpanded: $showingExposure) {
                            AdviceCard(suggestion: model.suggestion, bins: model.analysisBins)
                                .padding(.top, 10)
                        } label: {
                            Label("实时取景曝光参考", systemImage: "chart.bar.xaxis")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(StudioTheme.text)
                                .frame(minHeight: 44, alignment: .leading)
                        }
                        .accessibilityIdentifier("camera.exposureReference")
                        .padding(.horizontal, 2)
                    }
                    .frame(maxWidth: StudioTheme.contentMaxWidth)
                    .padding(16)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: model.studio.chartSession) { _, session in
                    if session != nil { scroll.scrollTo("shoot.preview", anchor: .top) }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(StudioTheme.background.ignoresSafeArea())
            .navigationTitle("拍摄模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(StudioTheme.background, for: .navigationBar)
            .onAppear { model.shootScreenDidAppear() }
            .onDisappear { model.shootScreenDidDisappear() }
        }
    }

    private var shutterButton: some View {
        Button {
            let tap = ContinuousClock.now
            Task { await model.capture(tappedAt: tap) }
        } label: {
            HStack(spacing: 16) {
                ZStack {
                    Circle().strokeBorder(StudioTheme.accent, lineWidth: 2)
                    Circle().fill(StudioTheme.text).padding(6)
                    if model.isCapturing {
                        ProgressView().tint(.black)
                    }
                }
                .frame(width: 62, height: 62)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.isCapturing ? "等待相机新照片…" : "App 快门")
                        .font(.headline)
                    Text(model.isCapturing ? "相机新增 JPEG 到达后显示" : "发送一次快门请求")
                        .font(.footnote)
                        .foregroundStyle(StudioTheme.secondaryText)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(StudioSecondaryButtonStyle())
        .controlSize(.large)
        .disabled(!model.canUseAppShutter || !model.eventReady || model.isProcessingPhoto)
        .accessibilityIdentifier("camera.shutter")
    }

    private var canvasImage: UIImage? {
        if let preview = model.studio.displayed { return preview }
        if model.activeLink == .usb { return model.resultIsCameraPhoto ? model.displayedResult : nil }
        return model.liveViewImage
    }

    private var canvasAspectRatio: CGFloat {
        if (model.activeLink == .usb || model.studio.displayed != nil), let image = canvasImage {
            return max(0.78, image.size.width / max(image.size.height, 1))
        }
        return 3.0 / 2.0
    }

    private var canvasStatus: String {
        if model.activeLink == .usb {
            if model.isProcessingPhoto { return "USB 收图 · 正在处理新照片" }
            return canvasImage == nil ? "USB 收图 · 请在机身上取景" : "USB · 最近已完成的相机照片"
        }
        if !model.isConnected { return "尚未连接 · 可从相册开始" }
        if model.isProcessingPhoto { return "正在处理照片 · 取景画面暂停更新" }
        if model.liveViewImage != nil && model.liveViewMessage == nil { return "实时取景 · 拍摄模式" }
        return model.eventReady ? "已连接 · 等待取景画面" : "已连接 · 正在建立新照片基线"
    }

    private var emptyCanvasTitle: String {
        if model.activeLink == .usb { return "USB 收图模式" }
        if !model.isConnected { return "等待相机画面" }
        if model.liveViewMessage != nil { return "实时取景暂不可用" }
        if model.isProcessingPhoto { return "正在处理照片" }
        return "正在获取实时取景…"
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
        return parts.joined(separator: "  ·  ")
    }

    private func labeled(_ title: String, _ setting: CCAPISetting?) -> String? {
        guard let setting else { return nil }
        return "\(title) \(CCAPIText.settingValue(setting))"
    }
}
