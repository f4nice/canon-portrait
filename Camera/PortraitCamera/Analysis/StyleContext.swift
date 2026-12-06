import Foundation

enum PhotoStyleGoal: String, CaseIterable, Identifiable, Hashable, Sendable {
    case automatic
    case natural
    case warm
    case clean
    case moody

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "自动"
        case .natural: return "自然"
        case .warm: return "暖调"
        case .clean: return "清透"
        case .moody: return "暗调氛围"
        }
    }

    var subtitle: String {
        switch self {
        case .automatic: return "按可测特征适度处理，不预设特定风格。"
        case .natural: return "保留原有色彩与层次，减少过度处理。"
        case .warm: return "以偏暖色彩为目标，不把有意暖色自动校正掉。"
        case .clean: return "保留明亮层次和适度色彩，清透不等于过曝。"
        case .moody: return "保留较暗亮度与氛围，不自动提亮。"
        }
    }
}

struct ParsedPhotoSituation: Equatable, Sendable {
    var isBacklit = false
    var isIndoor = false
    var isLowLight = false
    var preserveDarkMood = false
    var preferLowSaturation = false
    var preserveColorTone = false
    var recognized: [String] = []
    var unrecognized: [String] = []
}

struct PhotoStyleCandidate: Equatable, Identifiable, Sendable {
    let goal: PhotoStyleGoal
    let reasons: [String]
    var id: String { goal.rawValue }
    var title: String { goal.title }
    var reason: String { reasons.joined(separator: "；") }
}

struct PhotoStyleAnalysis: Equatable, Sendable {
    let target: PhotoStyleGoal
    let observations: [String]
    let candidates: [PhotoStyleCandidate]
    let goalDifferences: [String]
    let postProcessingAdvice: [String]
    let nextShotAdvice: [String]
    let limitations: [String]
    let situation: ParsedPhotoSituation
    var isLiveView = false

    var sourceTitle: String { isLiveView ? "实时取景分析" : "当前原片分析" }

    var forLiveView: PhotoStyleAnalysis {
        func label(_ text: String) -> String {
            text.replacingOccurrences(of: "原片", with: "取景画面")
        }
        return PhotoStyleAnalysis(
            target: target,
            observations: observations.map(label),
            candidates: candidates.map { PhotoStyleCandidate(goal: $0.goal, reasons: $0.reasons.map(label)) },
            goalDifferences: goalDifferences.map(label),
            postProcessingAdvice: postProcessingAdvice.map(label),
            nextShotAdvice: nextShotAdvice.map(label),
            limitations: limitations.map { $0.hasPrefix("尚未解析的说明：") ? $0 : label($0) },
            situation: situation,
            isLiveView: true
        )
    }
}

/// Transparent local rules for original-photo measurements, not a learned style classifier.
enum StyleContext {
    private enum Intent: CaseIterable, Hashable {
        case backlit, indoor, lowLight, darkMood, lowSaturation, colorTone

        var label: String {
            switch self {
            case .backlit: return "逆光"
            case .indoor: return "室内"
            case .lowLight: return "弱光"
            case .darkMood: return "保留暗调"
            case .lowSaturation: return "低饱和"
            case .colorTone: return "保留有意色调"
            }
        }
    }

    private static let phrases: [(Intent, String)] = [
        (.backlit, "逆光"), (.backlit, "背光"),
        (.indoor, "室内"), (.indoor, "屋内"), (.indoor, "房间里"),
        (.lowLight, "弱光"), (.lowLight, "低光"), (.lowLight, "光线不足"),
        (.lowLight, "光线很暗"), (.lowLight, "光线暗"), (.lowLight, "夜景"),
        (.darkMood, "保留暗调"), (.darkMood, "保持暗调"), (.darkMood, "暗调"),
        (.darkMood, "保留低调氛围"), (.darkMood, "保持低调氛围"),
        (.darkMood, "不要提亮"), (.darkMood, "不想提亮"),
        (.darkMood, "不自动提亮"), (.darkMood, "不提亮"), (.darkMood, "别提亮"),
        (.lowSaturation, "低饱和度"), (.lowSaturation, "低饱和"),
        (.lowSaturation, "降低饱和度"), (.lowSaturation, "降低饱和"),
        (.lowSaturation, "减少饱和度"), (.lowSaturation, "不要太鲜艳"),
        (.lowSaturation, "不要鲜艳"), (.lowSaturation, "不想太鲜艳"),
        (.colorTone, "保留色调"), (.colorTone, "保持色调"),
        (.colorTone, "保留暖调"), (.colorTone, "保留冷调"),
        (.colorTone, "保持暖调"), (.colorTone, "保持冷调"),
        (.colorTone, "不改白平衡"), (.colorTone, "不要改白平衡"),
        (.colorTone, "不要校正白平衡"), (.colorTone, "不自动白平衡")
    ]

    /// Recognizes a small, disclosed vocabulary. It never infers or changes the selected goal.
    static func parseSituation(_ text: String) -> ParsedPhotoSituation {
        var result = ParsedPhotoSituation()
        var positive = Set<Intent>()
        var negative = Set<Intent>()
        let ordered = phrases.sorted {
            if $0.1.count != $1.1.count { return $0.1.count > $1.1.count }
            return $0.1 < $1.1
        }
        let appliedText = String(text.prefix(600))
        let clauses = appliedText.components(separatedBy: CharacterSet(charactersIn: "，,、:：。.!！?？;；\n\r"))
        for rawClause in clauses {
            let clause = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clause.isEmpty else { continue }
            var occupied: [NSRange] = []
            for (intent, phrase) in ordered {
                var remaining = clause.startIndex..<clause.endIndex
                while let range = clause.range(of: phrase, range: remaining) {
                    remaining = range.upperBound..<clause.endIndex
                    let phraseRange = NSRange(range, in: clause)
                    if occupied.contains(where: { NSIntersectionRange($0, phraseRange).length > 0 }) { continue }
                    let negation = negationRange(before: range.lowerBound, in: clause)
                    if let negation {
                        negative.insert(intent)
                        occupied.append(NSRange(negation.lowerBound..<range.upperBound, in: clause))
                        appendUnique("未采用：\(intent.label)（说明中被否定）", to: &result.recognized)
                    } else {
                        positive.insert(intent)
                        occupied.append(phraseRange)
                        appendUnique(intent.label, to: &result.recognized)
                    }
                }
            }
            let rest = NSMutableString(string: clause)
            for range in occupied.sorted(by: { $0.location > $1.location }) {
                rest.replaceCharacters(in: range, with: " ")
            }
            var leftover = rest as String
            for filler in ["我希望", "我想要", "希望", "想要", "当前", "现在", "正在", "拍摄时", "拍摄", "照片", "画面", "场景", "并且", "同时", "以及", "而且", "属于", "是在", "有点", "有些", "比较", "的", "和", "与", "并", "但", "也", "我", "是", "在"] {
                leftover = leftover.replacingOccurrences(of: filler, with: " ")
            }
            leftover = leftover.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if !leftover.isEmpty { appendUnique(leftover, to: &result.unrecognized) }
        }
        func enabled(_ intent: Intent) -> Bool { positive.contains(intent) && !negative.contains(intent) }
        result.isBacklit = enabled(.backlit)
        result.isIndoor = enabled(.indoor)
        result.isLowLight = enabled(.lowLight)
        result.preserveDarkMood = enabled(.darkMood)
        result.preferLowSaturation = enabled(.lowSaturation)
        result.preserveColorTone = enabled(.colorTone)
        for intent in Intent.allCases where positive.contains(intent) && negative.contains(intent) {
            result.recognized.removeAll { $0 == intent.label }
            appendUnique("“\(intent.label)”存在相互矛盾的描述，未应用。", to: &result.recognized)
        }
        return result
    }

    private static func negationRange(before index: String.Index, in text: String) -> Range<String.Index>? {
        let prefix = text[..<index]
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        for negation in ["并不是", "不想要", "不需要", "不希望", "不要太", "不想太", "不是很", "不怎么", "不是", "并非", "没有", "不在", "不要", "不想", "无需", "不太", "别", "不", "非"] {
            if trimmed.hasSuffix(negation) {
                return text.range(of: negation, options: .backwards, range: text.startIndex..<index)
            }
        }
        return nil
    }

    /// The caller supplies measurements from the unprocessed original photo.
    static func analyze(stats: LuminanceStats?, goal: PhotoStyleGoal, situation: String) -> PhotoStyleAnalysis {
        let parsed = parseSituation(situation)
        var editing: [String] = []
        var nextShot: [String] = []
        if parsed.preserveDarkMood || goal == .moody {
            editing.append("保留暗调氛围，不自动抬高整体亮度；先检查人物和暗部是否仍有细节。")
            nextShot.append("下一张保留暗调，不做正向曝光补偿；必要的负向高光保护仍可保留。")
        }
        if parsed.preferLowSaturation { editing.append("按说明降低饱和度，仍需对照肤色和重要颜色。") }
        if goal == .warm || goal == .clean || goal == .moody || parsed.preserveColorTone {
            nextShot.append("保留有意色调，不因画面或背景呈暖色、蓝色就自动改白平衡。")
        }
        if parsed.isBacklit { nextShot.append("你说明是逆光：下一张先核对人物与背景的亮度差，补光和曝光要分别考虑。") }
        if parsed.isIndoor { nextShot.append("你说明在室内：留意混合光源，背景色不能单独证明白平衡错误。") }
        if parsed.isLowLight { nextShot.append("你说明是弱光：下一张留意快门、ISO 和补光；这里不据风格名称生成机身参数。") }
        if nextShot.isEmpty { nextShot.append("下一张仍需结合实际取景与相机当前可写参数，风格候选本身不产生新机身指令。") }

        var limits = ["这是原片的亮度、色彩和直方图规则分析，不是完整 AI 风格分类，也不提供风格概率。", "候选会受主体、背景和光线影响；未识别构图、镜头、胶片品牌或摄影师风格。"]
        if !parsed.unrecognized.isEmpty {
            limits.append("尚未解析的说明：\(parsed.unrecognized.joined(separator: "；"))")
            limits.append("情况说明仅应用已识别意图；未识别部分不会自动改变目标或生成参数。")
        }
        if situation.count > 600 { limits.append("只应用前 600 字说明，超出部分未解析。") }
        guard let stats, let mean = metric(stats.mean) else {
            return PhotoStyleAnalysis(target: goal, observations: [], candidates: [], goalDifferences: ["导入或拍摄原片后，再比较与“\(goal.title)”目标的差距。"], postProcessingAdvice: editing, nextShotAdvice: nextShot, limitations: limits, situation: parsed)
        }

        let saturation = metric(stats.meanSaturation)
        let contrast = metric(stats.luminanceContrast, maximum: 0.5)
        let direction = colorDirection(stats.whiteBalanceSample)
        let warm = direction == 1
        let cool = direction == -1
        var observations: [String] = []
        if mean < 0.26 { observations.append("原片整体较暗。") }
        else if mean < 0.42 { observations.append("原片整体亮度偏低。") }
        else if mean < 0.66 { observations.append("原片整体亮度处于中间范围。") }
        else { observations.append("原片整体较亮。") }
        if let face = metric(stats.faceMean) {
            observations.append(face < 0.36 ? "检测区域的人脸亮度偏低，不能仅按背景判断人物曝光。" : "人脸区域与全图亮度分开测量，风格候选不代表肤色已经合适。")
        }
        if let shadow = metric(stats.shadowFraction), shadow > 0.58 { observations.append("直方图中暗部像素占比较多。") }
        if let highlight = metric(stats.highlightFraction), highlight > 0.12 { observations.append("直方图中亮部像素较多，留意高光细节。") }
        if warm { observations.append("边缘 RGB 采样呈暖色倾向；可能来自背景或有意光线，不等于白平衡错误。") }
        else if cool { observations.append("边缘 RGB 采样呈蓝色倾向；可能来自背景或有意光线，不等于白平衡错误。") }
        else if direction == 0 { observations.append("边缘 RGB 采样没有明显的暖/蓝倾向。") }
        else { limits.append("本次没有有效的边缘色彩采样，未据此判断暖/蓝倾向。") }
        if let saturation {
            observations.append(saturation < 0.18 ? "平均色彩饱和度较低。" : saturation > 0.45 ? "平均色彩饱和度较高。" : "平均色彩饱和度处于中间范围。")
        } else { limits.append("本次没有有效饱和度测量，未把缺值当作低饱和。") }
        if let contrast {
            observations.append(contrast < 0.10 ? "亮度反差较低。" : contrast > 0.22 ? "亮度反差较强。" : "亮度反差适中。")
        } else { limits.append("本次没有有效对比度测量，未把缺值当作低反差。") }

        var candidates: [PhotoStyleCandidate] = []
        if mean < 0.42 {
            candidates.append(PhotoStyleCandidate(goal: .moody, reasons: ["整体亮度偏低，具有暗调的可观察特征", "也可能是曝光不足，不能仅凭亮度判断有意风格"]))
        }
        if warm {
            candidates.append(PhotoStyleCandidate(goal: .warm, reasons: ["边缘采样偏暖", "暖色背景本身也会产生此特征，需对照主体与原片"]))
        }
        if mean >= 0.50, mean <= 0.78, let saturation, saturation <= 0.40,
           let contrast, contrast <= 0.22 {
            candidates.append(PhotoStyleCandidate(goal: .clean, reasons: ["整体较明亮，色彩较克制", "亮度反差未呈明显强烈分布"]))
        }
        if direction == 0 && mean >= 0.38 && mean <= 0.70 {
            candidates.append(PhotoStyleCandidate(goal: .natural, reasons: ["整体亮度在中间范围", "未发现明显暖/蓝采样倾向，暂列自然观感候选"]))
        }
        var gap: [String] = []
        switch goal {
        case .automatic:
            gap.append("自动目标没有指定某一种风格；候选只描述原片，不会替你切换目标。")
            if editing.isEmpty { editing.append("先做适度亮度与层次处理，对照原片确认效果。") }
        case .natural:
            if direction == nil { gap.append("缺少有效色彩采样，尚不能比较自然目标的色彩倾向。") }
            else { gap.append(warm || cool ? "原片边缘有明显色彩倾向；自然目标需核对实际光线，不自动认定为偏色。" : "原片没有明显暖/蓝采样倾向，可优先保留原有色彩。") }
            editing.append("以保留色彩和层次为主，不因风格名称强行增加对比或饱和。")
        case .warm:
            if direction == nil { gap.append("缺少有效色彩采样，尚不能判断与暖调目标的差距。") }
            else { gap.append(warm ? "原片已出现暖色特征，不必继续叠加很强的暖色。" : "原片尚未呈明显暖色特征，与暖调目标仍有差距。") }
            editing.append("后期适度向暖色调整，并对照肤色；避免把暖调等同于全图发黄。")
        case .clean:
            gap.append(mean < 0.42 ? "原片整体较暗，与清透目标的亮度观感仍有差距。" : "清透还需检查高光、暗部层次与主体，较亮不等于已经清透。")
            editing.append("后期以干净层次和适度饱和为主，避免高光变白或统一加蓝。")
        case .moody:
            gap.append(mean > 0.55 ? "原片整体较亮，与保留暗调的目标仍有差距。" : "原片已有较暗亮度特征，仍需检查人物与暗部细节。")
        }
        if parsed.preferLowSaturation, let saturation {
            gap.append(saturation > 0.30 ? "原片仍有较明显的色彩浓度，与说明中的低饱和要求有差距。" : "原片色彩已较淡，低饱和处理应克制。")
        }
        if parsed.preserveDarkMood && goal != .moody { gap.append("已保留你选择的“\(goal.title)”目标；说明中的保留暗调仅限制提亮，不自动切换目标。") }
        return PhotoStyleAnalysis(target: goal, observations: observations, candidates: candidates, goalDifferences: gap, postProcessingAdvice: editing, nextShotAdvice: nextShot, limitations: limits, situation: parsed)
    }

    /// Protects declared photographic intent without inventing mode-specific camera tokens.
    static func captureSuggestion(from stats: LuminanceStats, goal: PhotoStyleGoal, situation: String) -> ExposureSuggestion {
        let parsed = parseSituation(situation)
        var suggestion = ExposureHeuristics.suggest(from: stats)
        if goal == .moody || parsed.preserveDarkMood {
            suggestion.exposureDeltaStops = min(0, suggestion.exposureDeltaStops)
            suggestion.exposureText = suggestion.exposureDeltaStops < -0.15
                ? suggestion.exposureText + "保留暗调，仅保留必要的负向曝光保护。"
                : "按目标或说明保留暗调，不自动提高曝光补偿。"
        }
        if goal == .warm || goal == .clean || goal == .moody || parsed.preserveColorTone {
            suggestion.whiteBalanceCandidates = []
        }
        return suggestion
    }

    private static func metric(_ value: Double?, maximum: Double = 1) -> Double? {
        guard let value, value.isFinite, value >= 0, value <= maximum else { return nil }
        return value
    }

    private static func colorDirection(_ sample: RGBSample) -> Int? {
        guard metric(sample.red) != nil, metric(sample.green) != nil, metric(sample.blue) != nil,
              max(sample.red, max(sample.green, sample.blue)) > 0.05 else { return nil }
        if sample.red > sample.blue * 1.15, sample.red - sample.blue > 0.04 { return 1 }
        if sample.blue > sample.red * 1.15, sample.blue - sample.red > 0.04 { return -1 }
        return 0
    }

    private static func appendUnique(_ text: String, to values: inout [String]) {
        if !values.contains(text) { values.append(text) }
    }
}
