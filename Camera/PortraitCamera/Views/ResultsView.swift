import SwiftUI
import UIKit

struct ResultsView: View {
    @Environment(AppModel.self) private var model
    @State private var choosingUSBPhoto = false
    @State private var usbPhotos: [USBPhotoChoice] = []
    @State private var usbListMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if model.originalImage == nil && !model.isRendering {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            browseModeNotice
                            ContentUnavailableView {
                                Label("还没有照片", systemImage: "photo")
                            } description: {
                                Text("选一张人像，查看原图风格并比较调色效果。预览图会发给你配对的风格服务器。")
                            } actions: {
                                ImportPhotoButton()
                            }

                            if let message = model.resultMessage {
                                StatusText(text: message)
                            }

                            StyleContextCard(source: .original)
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(Color.black.opacity(0.9))
                                if let image = model.browseImage {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .padding(4)
                                        .accessibilityLabel("浏览照片")
                                        .accessibilityIdentifier("browse.preview")
                                } else if model.isRendering {
                                    ProgressView("正在载入照片…")
                                        .tint(.white)
                                        .foregroundStyle(.white)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .aspectRatio(previewAspectRatio, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .padding(.horizontal, -8)

                            BrowseStylePicker()
                            PhotoExportActions(mode: .browse)

                            if let source = model.latestPhotoSource { Text(source).font(.footnote).foregroundStyle(.secondary) }
                            if let message = model.resultMessage { StatusText(text: message) }
                            ImportPhotoButton()
                            browseModeNotice

                            StyleContextCard(source: .original)

                            AdviceCard(suggestion: model.resultSuggestion, bins: model.resultBins, title: "原片曝光参考（用于下一张）")

                            Text("保存或分享会从原图按原分辨率生成所选效果。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .navigationTitle("浏览模式")
            .task(id: model.browseRequestID) { [revision = model.browseRequestID] in
                await model.analyzeBrowsePhoto(revision: revision)
            }
            .sheet(isPresented: $choosingUSBPhoto) {
                NavigationStack {
                    List(usbPhotos) { photo in
                        Button(photo.name) {
                            choosingUSBPhoto = false
                            Task { await model.importUSBPhoto(photo) }
                        }
                    }
                    .overlay {
                        if usbPhotos.isEmpty { Text(usbListMessage ?? "相机目录中没有 JPEG。") }
                    }
                    .navigationTitle("USB 相机中的 JPEG")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { choosingUSBPhoto = false } }
                        ToolbarItem(placement: .confirmationAction) { Button("刷新") { loadUSBPhotos() } }
                    }
                }
            }
        }
    }

    private var previewAspectRatio: CGFloat {
        guard let size = model.originalImage?.size, size.height > 0 else { return 3.0 / 2.0 }
        return max(0.78, size.width / size.height)
    }

    private var browseModeNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("浏览模式：看图、导入和调色。已停止跟拍和自动调参；返回拍摄模式后只处理此后新照片。", systemImage: "photo.on.rectangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("camera.browseMode")
            if model.activeLink == .usb {
                Button("从 USB 相机选择照片") { loadUSBPhotos(); choosingUSBPhoto = true }
                    .buttonStyle(.bordered)
                    .disabled(model.isProcessingPhoto)
            }
        }
    }

    private func loadUSBPhotos() {
        do {
            usbPhotos = try model.usbPhotoChoices()
            usbListMessage = nil
        } catch {
            usbPhotos = []
            usbListMessage = error.localizedDescription
        }
    }
}


private struct BrowseStylePicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var form = model
        let analysis = model.browseStyles
        if let original = model.originalImage {
            VStack(alignment: .leading, spacing: 8) {
                if let style = analysis.rankedStyle {
                    Text("SigLIP · 原图最接近「\(style)」")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("browse.ranking")
                }
                if let status = analysis.status {
                    HStack(spacing: 8) {
                        if !analysis.canRetry { ProgressView().controlSize(.small) }
                        Text(status).font(.footnote).foregroundStyle(StudioTheme.secondaryText)
                        if analysis.canRetry {
                            Button("重试") { model.retryBrowseAnalysis() }
                                .accessibilityIdentifier("browse.retry")
                        }
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        StudioStyleThumbnail(title: "原图", image: original, isSelected: model.showingOriginal) {
                            model.showingOriginal = true
                        }
                        .accessibilityIdentifier("browse.style.original")
                        ForEach(["cliptone", "irodori"], id: \.self) { id in
                            if let image = analysis.images[id] {
                                StudioStyleThumbnail(title: id == "cliptone" ? "CLIPtone" : "Irodori", image: image,
                                                     isSelected: !model.showingOriginal && model.selectedBrowseEngine == id) {
                                    model.selectBrowseEngine(id)
                                }
                                .accessibilityIdentifier("browse.style.\(id)")
                            }
                        }
                        if !model.styledImages.isEmpty { Divider().accessibilityHidden(true) }
                        ForEach(StylePreset.allCases) { preset in
                            if let image = model.styledImages[preset] {
                                StudioStyleThumbnail(title: preset.title, image: image,
                                                     isSelected: model.selectedBrowseEngine == nil && model.selectedPreset == preset && !model.showingOriginal) {
                                    model.select(preset: preset)
                                }
                                .disabled(model.isProcessingPhoto || model.isApplyingContext)
                                .accessibilityIdentifier("result.style.\(preset.rawValue)")
                                .accessibilityHint("切换当前预览，保留已应用的拍摄目标。")
                            }
                        }
                    }
                }

                Toggle("查看原图", isOn: $form.showingOriginal)
                    .disabled(model.isProcessingPhoto || model.isApplyingContext)
                    .accessibilityIdentifier("result.original")
            }
        }
    }
}
