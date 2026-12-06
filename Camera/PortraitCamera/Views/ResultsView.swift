import SwiftUI
import UIKit

struct ResultsView: View {
    @Environment(AppModel.self) private var model
    @State private var choosingUSBPhoto = false
    @State private var usbPhotos: [USBPhotoChoice] = []
    @State private var usbListMessage: String?

    var body: some View {
        @Bindable var form = model
        NavigationStack {
            Group {
                if model.originalImage == nil && !model.isRendering {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            browseModeNotice
                            ContentUnavailableView {
                                Label("还没有照片", systemImage: "photo")
                            } description: {
                                Text("拍一张，或从相册导入。没有相机时，导入后仍会自动出图。")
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
                            browseModeNotice
                            if let source = model.latestPhotoSource { Text(source).font(.footnote).foregroundStyle(.secondary) }
                            ZStack {
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(Color.black.opacity(0.9))
                                if model.isRendering {
                                    ProgressView("正在生成成片预览…")
                                        .tint(.white)
                                        .foregroundStyle(.white)
                                } else if let image = model.displayedResult {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .padding(4)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .aspectRatio(3.0 / 2.0, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 16))

                            if let message = model.resultMessage {
                                StatusText(text: message)
                            }

                            ImportPhotoButton()

                            Text("预览风格（不改动已应用目标）")
                                .font(.subheadline.bold())

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(StylePreset.allCases) { preset in
                                        Button {
                                            model.select(preset: preset)
                                        } label: {
                                            VStack(spacing: 2) {
                                                Text(preset.title)
                                                if preset.isTemporary {
                                                    Text("临时预设")
                                                        .font(.caption2)
                                                }
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .background(
                                                model.selectedPreset == preset && !model.showingOriginal
                                                    ? Color.accentColor.opacity(0.22)
                                                    : Color.secondary.opacity(0.12),
                                                in: Capsule()
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(model.isProcessingPhoto || model.isApplyingContext)
                                        .accessibilityLabel("\(preset.title)，预览风格")
                                        .accessibilityHint("只切换当前预览，不改变目标风格。")
                                    }
                                }
                            }

                            Toggle("查看原图", isOn: $form.showingOriginal)
                                .disabled(model.originalImage == nil || model.isProcessingPhoto || model.isApplyingContext)
                                .accessibilityIdentifier("result.original")

                            StyleContextCard(source: .original)

                            AdviceCard(suggestion: model.resultSuggestion, bins: model.resultBins, title: "原片曝光参考（用于下一张）")

                            Text("当前提供自动优化、自然人像、暖调、清透、暗调氛围五种本地预览，拍摄或导入后按已应用目标选中。预览最长边最多 2000 像素；原片保留原尺寸，全尺寸导出尚未提供。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .navigationTitle("浏览模式")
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
