import Foundation

struct RGBSample: Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    var luminance: Double {
        (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
    }
}

struct PixelRect: Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
}

enum RectMath {
    /// Vision boxes use a bottom-left origin. Returned pixels use a top-left origin.
    static func visionBoxToTopLeft(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        imageWidth: Int,
        imageHeight: Int
    ) -> PixelRect {
        guard imageWidth > 0, imageHeight > 0 else {
            return PixelRect(x: 0, y: 0, width: 0, height: 0)
        }
        let rawX = Int((x * Double(imageWidth)).rounded(.down))
        let rawY = Int(((1 - y - height) * Double(imageHeight)).rounded(.down))
        let rawWidth = max(1, Int((width * Double(imageWidth)).rounded(.toNearestOrAwayFromZero)))
        let rawHeight = max(1, Int((height * Double(imageHeight)).rounded(.toNearestOrAwayFromZero)))
        let clampedX = min(max(0, rawX), imageWidth - 1)
        let clampedY = min(max(0, rawY), imageHeight - 1)
        let clampedWidth = min(rawWidth, imageWidth - clampedX)
        let clampedHeight = min(rawHeight, imageHeight - clampedY)
        return PixelRect(x: clampedX, y: clampedY, width: max(0, clampedWidth), height: max(0, clampedHeight))
    }
}

struct LuminanceStats: Equatable, Sendable {
    var mean: Double
    var shadowFraction: Double
    var highlightFraction: Double
    var bins: [Int]
    var faceMean: Double?
    /// Sampled from the frame edges so skin does not look like a white-balance error.
    var whiteBalanceSample: RGBSample
    /// Mean per-pixel HSV saturation, in 0...1; absent in older samples.
    var meanSaturation: Double? = nil
    /// Standard deviation of sampled luminance, in 0...0.5.
    var luminanceContrast: Double? = nil
}

enum FlashAdvice: String, Equatable {
    case useFlash
    case fill
    case noFlash

    var title: String {
        switch self {
        case .useFlash: return "建议开闪"
        case .fill: return "建议补光"
        case .noFlash: return "可以不闪"
        }
    }

    var detail: String {
        switch self {
        case .useFlash:
            return "人物偏暗。机身没有内置闪光灯，建议使用外接闪光灯。这里只给建议，不会远程控制闪光灯。"
        case .fill:
            return "可以补一点光。机身没有内置闪光灯，远程闪光灯控制也还没做，请自行决定开不开灯。"
        case .noFlash:
            return "现有光线够用，可以不闪。"
        }
    }
}

struct ExposureSuggestion: Equatable {
    /// Adjustment relative to the exposure used for the analyzed frame.
    var exposureDeltaStops: Double
    var whiteBalanceCandidates: [String]
    var flash: FlashAdvice
    var exposureText: String
}

enum ExposureHeuristics {
    static func suggest(from stats: LuminanceStats) -> ExposureSuggestion {
        let subject = stats.faceMean ?? stats.mean
        let target = stats.faceMean == nil ? 0.46 : 0.58
        var stops = log2(target / max(subject, 0.04))
        let backlit = stats.faceMean.map { face in
            face + 0.12 < stats.mean || (stats.highlightFraction > 0.08 && face < 0.42)
        } ?? false
        if backlit {
            stops = min(max(stops, 0), 0.7)
        } else if stats.highlightFraction > 0.12 {
            stops = min(stops, -0.3)
        }
        stops = min(2, max(-2, stops))

        let flash: FlashAdvice
        if subject < 0.26 || (stats.faceMean == nil && stats.shadowFraction > 0.58) {
            flash = .useFlash
        } else if subject < 0.42 || backlit {
            flash = .fill
        } else {
            flash = .noFlash
        }

        let exposureText: String
        if abs(stops) < 0.15 {
            exposureText = "曝光看起来合适。"
        } else if stops > 0 {
            exposureText = "建议把曝光补偿提高约 \(formatStops(stops)) 档。"
        } else {
            exposureText = "建议把曝光补偿降低约 \(formatStops(abs(stops))) 档。"
        }

        return ExposureSuggestion(
            exposureDeltaStops: stops,
            whiteBalanceCandidates: whiteBalanceCandidates(for: stats.whiteBalanceSample),
            flash: flash,
            exposureText: exposureText
        )
    }

    static func whiteBalanceCandidates(for sample: RGBSample) -> [String] {
        let red = sample.red
        let green = sample.green
        let blue = sample.blue
        guard red > 0.05 || green > 0.05 || blue > 0.05 else { return [] }
        if red > blue * 1.28, red > green * 1.05 {
            return ["auto", "daylight", "awbwhite"]
        }
        if blue > red * 1.22, blue > green * 0.95 {
            return ["cloudy", "shade", "auto"]
        }
        return []
    }

    static func parseExposureStops(_ raw: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "＋", with: "+")
            .replacingOccurrences(of: "EV", with: "")
            .replacingOccurrences(of: "ev", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        var sign = 1.0
        if text.hasPrefix("+") {
            text.removeFirst()
        } else if text.hasPrefix("-") {
            sign = -1
            text.removeFirst()
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        let parts = text.split { $0 == " " || $0 == "\t" }.map(String.init)
        var total = 0.0
        for part in parts {
            if part.contains("/") {
                let bits = part.split(separator: "/")
                guard bits.count == 2,
                      let numerator = Double(bits[0]),
                      let denominator = Double(bits[1]),
                      denominator != 0 else {
                    return nil
                }
                total += numerator / denominator
            } else if let number = Double(part) {
                total += number
            } else {
                return nil
            }
        }
        return sign * total
    }

    static func nearestExposureValue(targetStops: Double, ability: [String]) -> String? {
        guard targetStops.isFinite else { return nil }
        let parsed: [(String, Double)] = ability.compactMap { token in
            guard let stops = parseExposureStops(token), stops.isFinite else { return nil }
            return (token, stops)
        }
        return parsed.min { abs($0.1 - targetStops) < abs($1.1 - targetStops) }?.0
    }

    /// Converts a frame-relative adjustment to an absolute camera ability token.
    static func exposureValueToApply(current: String, deltaStops: Double, ability: [String]) -> String? {
        guard let currentStops = parseExposureStops(current), currentStops.isFinite,
              deltaStops.isFinite else { return nil }
        let targetStops = currentStops + deltaStops
        guard let chosen = nearestExposureValue(targetStops: targetStops, ability: ability),
              let chosenStops = parseExposureStops(chosen) else {
            return nil
        }
        if chosen == current { return nil }
        if abs(chosenStops - currentStops) < 0.15 { return nil }
        if abs(chosenStops - targetStops) >= abs(currentStops - targetStops) - 0.05 {
            return nil
        }
        return chosen
    }

    static func whiteBalanceToApply(current: String, candidates: [String], ability: [String]) -> String? {
        let allowed = Set(ability)
        guard let choice = candidates.first(where: { allowed.contains($0) }) else { return nil }
        if choice == current { return nil }
        return choice
    }

    static func formatStops(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
