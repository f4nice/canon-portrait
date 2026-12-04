import SwiftUI
import UIKit

struct ResultsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var form = model
        NavigationStack {
            Group {
                if model.originalImage == nil && !model.isRendering {
                    ContentUnavailableView {
                        Label("还没有照片", systemImage: "photo")
                    } description: {
                        Text("拍一张，或从相册导入。没有相机时，导入后仍会自动出图。")
                    } actions: {
                        ImportPhotoButton()
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(Color.black.opacity(0.9))
                                if model.isRendering {
                                    ProgressView("正在生成优化图…")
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
                                    }
                                }
                            }

                            Toggle("查看原图", isOn: $form.showingOriginal)
                                .disabled(model.originalImage == nil)

                            AdviceCard(suggestion: model.suggestion, bins: model.analysisBins)

                            Text("点「拍摄」或导入后会自动生成优化图。自然人像、暖调、清透是临时预设，等你提供参考网站后再换成真实风格。这里没有手动滑杆。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)

                            if let message = model.resultMessage {
                                StatusText(text: message)
                            }

                            ImportPhotoButton()
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle("成片")
        }
    }
}
