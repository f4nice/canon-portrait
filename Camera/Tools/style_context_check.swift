import Foundation

private var checks = 0

private func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
    checks += 1
    if !condition() { fatalError("style context check failed at line \(line)") }
}

private func sample(
    mean: Double = 0.52,
    face: Double? = nil,
    shadow: Double = 0.15,
    highlight: Double = 0.02,
    color: RGBSample = RGBSample(red: 0.5, green: 0.5, blue: 0.5),
    saturation: Double? = 0.28,
    contrast: Double? = 0.16
) -> LuminanceStats {
    LuminanceStats(mean: mean, shadowFraction: shadow, highlightFraction: highlight,
                   bins: [1, 2, 3, 4, 4, 3, 2, 1], faceMean: face,
                   whiteBalanceSample: color, meanSaturation: saturation,
                   luminanceContrast: contrast)
}

private func run() {
    expect(Set(PhotoStyleGoal.allCases).count == 5)
    expect(PhotoStyleGoal.allCases.allSatisfy { !$0.title.isEmpty && !$0.subtitle.isEmpty })
    let empty = StyleContext.parseSituation("  \n ")
    expect(empty.recognized.isEmpty && empty.unrecognized.isEmpty)

    let brief = StyleContext.parseSituation("室内，逆光，弱光。保留暗调、低饱和，保持色调")
    expect(brief.isIndoor && brief.isBacklit && brief.isLowLight)
    expect(brief.preserveDarkMood && brief.preferLowSaturation && brief.preserveColorTone)
    expect(!brief.recognized.isEmpty)
    expect(StyleContext.parseSituation("不要提亮").preserveDarkMood)
    expect(StyleContext.parseSituation("不想提亮").preserveDarkMood)
    expect(StyleContext.parseSituation("我想要暗调，低饱和").preserveDarkMood)
    expect(!StyleContext.parseSituation("不要暗调").preserveDarkMood)
    expect(!StyleContext.parseSituation("不要不提亮").preserveDarkMood)

    let denied = StyleContext.parseSituation("不是逆光，不在室内，没有弱光。不要保留暗调，不要低饱和，不想保留色调")
    expect(!denied.isBacklit && !denied.isIndoor && !denied.isLowLight)
    expect(!denied.preserveDarkMood && !denied.preferLowSaturation && !denied.preserveColorTone)
    let conflict = StyleContext.parseSituation("逆光，不是逆光；低饱和，不要低饱和")
    expect(!conflict.isBacklit && !conflict.preferLowSaturation)
    expect(conflict.recognized.contains(where: { $0.contains("相互矛盾") }))
    expect(!conflict.recognized.contains("逆光"))

    let partial = StyleContext.parseSituation("室内。想像电影《花样年华》，不想暖调")
    expect(partial.isIndoor)
    expect(!partial.preserveColorTone)
    expect(partial.unrecognized.contains(where: { $0.contains("花样年华") }))
    expect(partial.unrecognized.contains(where: { $0.contains("不想暖调") }))
    let unchangedGoal = StyleContext.analyze(stats: sample(), goal: .automatic, situation: "不想暖调")
    expect(unchangedGoal.target == .automatic)
    expect(!unchangedGoal.candidates.contains(where: { $0.goal == .warm }))
    expect(unchangedGoal.limitations.contains(where: { $0.contains("不想暖调") }))

    let neutral = StyleContext.analyze(stats: sample(), goal: .natural, situation: "")
    expect(neutral.sourceTitle == "当前原片分析")
    expect(neutral.candidates.contains(where: { $0.goal == .natural }))
    expect(neutral.candidates.allSatisfy { !$0.reason.isEmpty && !$0.title.isEmpty })
    expect(!neutral.observations.contains(where: { $0.contains("概率") || $0.contains("%") }))
    let missing = StyleContext.analyze(stats: nil, goal: .warm, situation: "室内")
    expect(missing.candidates.isEmpty && missing.target == .warm)
    expect(missing.observations.isEmpty)
    expect(missing.situation.isIndoor)
    let oldSample = StyleContext.analyze(stats: sample(saturation: nil, contrast: nil), goal: .automatic, situation: "")
    expect(oldSample.limitations.contains(where: { $0.contains("饱和度测量") }))
    expect(oldSample.limitations.contains(where: { $0.contains("对比度测量") }))
    expect(!oldSample.observations.contains("平均色彩饱和度较低。"))
    let invalid = StyleContext.analyze(stats: sample(color: RGBSample(red: .nan, green: 0.5, blue: 0.5), saturation: .nan, contrast: -1), goal: .natural, situation: "")
    expect(invalid.limitations.contains(where: { $0.contains("有效的边缘色彩") }))
    expect(!invalid.candidates.contains(where: { $0.goal == .natural }))

    let warmBackground = sample(color: RGBSample(red: 0.72, green: 0.55, blue: 0.38))
    let warmAnalysis = StyleContext.analyze(stats: warmBackground, goal: .natural, situation: "")
    expect(warmAnalysis.candidates.contains(where: { $0.goal == .warm }))
    expect(warmAnalysis.observations.contains(where: { $0.contains("背景") && $0.contains("不等于白平衡错误") }))
    let dark = sample(mean: 0.20, face: 0.18, shadow: 0.70, color: RGBSample(red: 0.3, green: 0.3, blue: 0.3))
    let darkAnalysis = StyleContext.analyze(stats: dark, goal: .moody, situation: "保留暗调，低饱和")
    expect(darkAnalysis.candidates.contains(where: { $0.goal == .moody && $0.reason.contains("曝光不足") }))
    expect(!darkAnalysis.postProcessingAdvice.isEmpty && !darkAnalysis.nextShotAdvice.isEmpty)

    let preview = StyleContext.analyze(stats: sample(), goal: .automatic, situation: "像原片Z的感觉").forLiveView
    expect(preview.sourceTitle == "实时取景分析")
    expect(preview.observations.allSatisfy { !$0.contains("原片") })
    expect(preview.goalDifferences.allSatisfy { !$0.contains("原片") })
    expect(preview.limitations.contains(where: { $0.contains("原片Z") }))
    expect(preview.forLiveView == preview)
    let tooLong = String(repeating: "字", count: 600) + "保留暗调"
    expect(!StyleContext.parseSituation(tooLong).preserveDarkMood)
    expect(StyleContext.analyze(stats: sample(), goal: .automatic, situation: tooLong).limitations.contains(where: { $0.contains("600") }))

    let baseDark = ExposureHeuristics.suggest(from: dark)
    expect(baseDark.exposureDeltaStops > 0)
    let moody = StyleContext.captureSuggestion(from: dark, goal: .moody, situation: "")
    expect(moody.exposureDeltaStops == 0 && moody.whiteBalanceCandidates.isEmpty)
    expect(moody.exposureText.contains("保留暗调"))
    let preserveDark = StyleContext.captureSuggestion(from: dark, goal: .natural, situation: "保留暗调")
    expect(preserveDark.exposureDeltaStops == 0)
    let deniedDark = StyleContext.captureSuggestion(from: dark, goal: .automatic, situation: "不要保留暗调")
    expect(deniedDark.exposureDeltaStops == baseDark.exposureDeltaStops)
    let bright = sample(mean: 0.90, face: 0.90, shadow: 0, highlight: 0.4)
    let protectHighlights = StyleContext.captureSuggestion(from: bright, goal: .moody, situation: "")
    expect(protectHighlights.exposureDeltaStops < 0)
    expect(protectHighlights.exposureDeltaStops == ExposureHeuristics.suggest(from: bright).exposureDeltaStops)
    let baseWarm = ExposureHeuristics.suggest(from: warmBackground)
    expect(!baseWarm.whiteBalanceCandidates.isEmpty)
    for goal in [PhotoStyleGoal.warm, .clean, .moody] {
        expect(StyleContext.captureSuggestion(from: warmBackground, goal: goal, situation: "").whiteBalanceCandidates.isEmpty)
    }
    expect(StyleContext.captureSuggestion(from: warmBackground, goal: .automatic, situation: "").whiteBalanceCandidates == baseWarm.whiteBalanceCandidates)
    expect(StyleContext.captureSuggestion(from: warmBackground, goal: .natural, situation: "保留色调").whiteBalanceCandidates.isEmpty)
    expect(StyleContext.captureSuggestion(from: warmBackground, goal: .automatic, situation: "不要保留色调").whiteBalanceCandidates == baseWarm.whiteBalanceCandidates)
}

@main
struct StyleContextCheck {
    static func main() {
        run()
        print("style context checks passed (\(checks))")
    }
}
