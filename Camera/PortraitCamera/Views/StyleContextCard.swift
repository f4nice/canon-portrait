import SwiftUI

struct StyleContextCard: View {
    enum AnalysisSource: Equatable {
        case original
        case liveView
    }

    @Environment(AppModel.self) private var model
    @FocusState private var isEditingSituation: Bool
    @State private var showsLimitations = false
    var source: AnalysisSource

    private let goals: [PhotoStyleGoal] = [.automatic, .natural, .warm, .clean, .moody]

    var body: some View {
        @Bindable var form = model
        let report = analysis
        let isBusy = model.isProcessingPhoto || model.isApplyingContext

        VStack(alignment: .leading, spacing: 14) {
            Text("情况说明")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 6) {
                Text("我想拍的效果与当前情况")
                    .font(.subheadline.bold())
                TextField(
                    "例如：室内逆光，想保留暗调和低饱和，肤色自然",
                    text: $form.situationDraft,
                    axis: .vertical
                )
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
                .focused($isEditingSituation)
                .disabled(isBusy)
                .accessibilityLabel("情况说明")
                .accessibilityHint("可以描述场景、光线和希望保留的效果，最多六百字。")
                .accessibilityIdentifier("situation.input")

                Text(situationLengthText)
                    .font(.footnote)
                    .foregroundStyle(model.situationDraft.count > 600 ? Color.orange : Color.secondary)
                Text("目前按暗调、低饱和、室内、逆光、弱光等关键词理解说明，尚不能理解所有自由描述。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("目标风格", selection: $form.goalDraft) {
                ForEach(goals, id: \.id) { goal in
                    Text(goal.title).tag(goal)
                }
            }
            .pickerStyle(.menu)
            .disabled(isBusy)
            .accessibilityIdentifier("style.goal")

            Text(model.goalDraft.subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if model.hasContextChanges {
                Label("有未应用的修改", systemImage: "pencil")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("style.unsaved")
            } else {
                Label("已应用目标：\(model.styleGoal.title)", systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("style.applied")
            }

            if !model.appliedSituation.isEmpty {
                Text("已应用说明：\(model.appliedSituation)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !report.situation.recognized.isEmpty {
                    Text("说明解读：\(report.situation.recognized.joined(separator: "、"))")
                        .font(.footnote)
                        .accessibilityIdentifier("situation.recognized")
                }
                if !report.situation.unrecognized.isEmpty {
                    Text("未解析：\(report.situation.unrecognized.joined(separator: "；"))。这些描述尚未自动应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("situation.unrecognized")
                }
            }

            Button {
                isEditingSituation = false
                Task { await model.applyStyleContext() }
            } label: {
                HStack {
                    if model.isApplyingContext { ProgressView() }
                    Text(model.isApplyingContext ? "正在应用…" : "应用说明与目标")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isBusy || !model.hasContextChanges)
            .accessibilityIdentifier("style.apply")

            Button {
                isEditingSituation = false
                Task { await model.resetStyleContext() }
            } label: {
                Text("恢复默认说明与目标")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isBusy)
            .accessibilityIdentifier("style.reset")

            Text("有照片时，应用会按目标重新生成预览；原片保留。下一张拍摄建议仅供参考，不在这里自动执行。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                Text(sourceTitle)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(sourceDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if hasImage && !report.observations.isEmpty {
                    factSection("可见特征", lines: report.observations)

                    if !report.candidates.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("接近的风格候选")
                                .font(.subheadline.bold())
                                .accessibilityAddTraits(.isHeader)
                            ForEach(report.candidates, id: \.id) { candidate in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(candidate.goal.title)
                                        .font(.subheadline.bold())
                                    ForEach(Array(candidate.reasons.enumerated()), id: \.offset) { _, reason in
                                        Text(reason)
                                            .font(.subheadline)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }

                    factSection("与已应用目标的差距", lines: report.goalDifferences)
                    factSection("当前照片：后期建议", lines: report.postProcessingAdvice)
                    factSection("下一张：拍摄建议", lines: report.nextShotAdvice)
                } else {
                    Label(emptyMessage, systemImage: source == .original ? "photo" : "viewfinder")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !report.limitations.isEmpty {
                    DisclosureGroup("判断边界", isExpanded: $showsLimitations) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(report.limitations.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .accessibilityIdentifier("style.limitations")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("style.analysis")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { isEditingSituation = false }
            }
        }
    }

    private var analysis: PhotoStyleAnalysis {
        switch source {
        case .original: return model.resultStyleAnalysis
        case .liveView: return model.previewStyleAnalysis
        }
    }

    private var hasImage: Bool {
        switch source {
        case .original: return model.originalImage != nil
        case .liveView: return model.liveViewImage != nil
        }
    }

    private var sourceTitle: String {
        switch source {
        case .original: return "当前原片的风格分析"
        case .liveView: return "当前实时取景的风格分析"
        }
    }

    private var sourceDetail: String {
        switch source {
        case .original: return "分析始终基于原片。切换预览风格或查看原图，不会把分析来源换成调色后的成片。"
        case .liveView: return "分析基于实时取景，不代表拍摄后的原片。没有有效画面时不作风格判断。"
        }
    }

    private var emptyMessage: String {
        switch source {
        case .original: return "还没有可分析的原片。可以先填写说明和目标，再拍摄或从相册导入。"
        case .liveView: return "还没有可分析的实时取景。可以先填写说明和目标，连接相机后再查看画面分析。"
        }
    }

    private var situationLengthText: String {
        let count = model.situationDraft.count
        return count > 600 ? "\(count)/600 字；应用时仅保留前 600 字。" : "\(count)/600 字"
    }

    @ViewBuilder
    private func factSection(_ title: String, lines: [String]) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.subheadline.bold())
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
