import PhotosUI
import SwiftUI

struct AdviceCard: View {
    var suggestion: ExposureSuggestion?
    var bins: [Int]
    var title = "实时取景曝光参考"

    var body: some View {
        StudioCard(title: title, systemImage: "chart.bar.xaxis") {
            if let suggestion {
                Text(suggestion.flash.title)
                    .font(.title2.bold())
                Text(suggestion.exposureText)
                if let token = suggestion.whiteBalanceCandidates.first {
                    Text("白平衡可尝试 \(CCAPIText.whiteBalance(token))。")
                }
                Text(suggestion.flash.detail)
                    .font(.footnote)
                    .foregroundStyle(StudioTheme.secondaryText)
            } else {
                Text("还没有画面可以分析。")
                    .foregroundStyle(StudioTheme.secondaryText)
            }
            if bins.contains(where: { $0 > 0 }) {
                HistogramBars(bins: bins)
            }
        }
    }
}

struct HistogramBars: View {
    var bins: [Int]

    var body: some View {
        let peak = max(bins.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(bins.enumerated()), id: \.offset) { _, count in
                RoundedRectangle(cornerRadius: 2)
                    .fill(StudioTheme.secondaryText)
                    .frame(height: max(4, 36 * CGFloat(count) / CGFloat(peak)))
            }
        }
        .frame(height: 36)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("亮度直方图")
    }
}

struct ImportPhotoButton: View {
    @Environment(AppModel.self) private var model
    @State private var item: PhotosPickerItem?

    var body: some View {
        PhotosPicker(selection: $item, matching: .images, preferredItemEncoding: .current) {
            Label("从相册导入", systemImage: "photo")
        }
        .buttonStyle(StudioSecondaryButtonStyle())
        .disabled(model.isProcessingPhoto)
        .onChange(of: item) { _, newValue in
            guard let newValue else { return }
            Task {
                await model.importItem(newValue)
                item = nil
            }
        }
    }
}

struct StatusText: View {
    var text: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "info.circle")
                .foregroundStyle(StudioTheme.secondaryText)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(StudioTheme.text)
                .fixedSize(horizontal: false, vertical: true)
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(StudioTheme.raised, in: RoundedRectangle(cornerRadius: 12))
    }
}
