import CoreGraphics
import CoreImage
import Foundation
import ImageIO

enum StylePreset: String, CaseIterable, Identifiable, Sendable {
    case optimized
    case natural
    case warm
    case clean
    case moody

    var id: String { rawValue }

    var title: String {
        switch self {
        case .optimized: return "自动优化"
        case .natural: return "自然人像"
        case .warm: return "暖调"
        case .clean: return "清透"
        case .moody: return "暗调氛围"
        }
    }

    /// Reference-site styles are not available yet. These three looks are stand-ins.
    var isTemporary: Bool { self != .optimized }
}

enum StyleRenderer {
    static func renderAll(imageData: Data, stats: LuminanceStats?, situation: String = "") -> [StylePreset: Data] {
        guard var source = CIImage(data: imageData, options: [.applyOrientationProperty: true]) else {
            return [:]
        }
        let extent = source.extent
        guard extent.width.isFinite, extent.height.isFinite, extent.width > 1, extent.height > 1 else {
            return [:]
        }
        let longSide = max(extent.width, extent.height)
        if longSide > 2000 {
            let scale = CGFloat(2000) / longSide
            source = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let context = CIContext(options: nil)
        var rendered: [StylePreset: Data] = [:]
        for preset in StylePreset.allCases {
            let graded = apply(grade(for: preset, stats: stats, situation: situation), to: source)
            let outputExtent = graded.extent.integral
            guard outputExtent.width > 1, outputExtent.height > 1, !outputExtent.isInfinite else { continue }
            let cropped = graded.cropped(to: outputExtent)
            if let data = context.jpegRepresentation(
                of: cropped,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                options: [:]
            ) {
                rendered[preset] = data
            }
        }
        return rendered
    }

    /// Render exactly one look at the oriented source extent. Keeping this separate
    /// from renderAll avoids materializing five full-resolution images on the phone.
    static func writeFullSize(_ data: Data, preset: StylePreset?, stats: LuminanceStats?,
                              situation: String, to url: URL) throws {
        guard let source = CIImage(data: data, options: [.applyOrientationProperty: true]),
              !source.extent.isInfinite, !source.extent.isEmpty,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw CocoaError(.fileReadCorruptFile) }
        let graded = preset.map { apply(grade(for: $0, stats: stats, situation: situation), to: source) } ?? source
        let context = CIContext(options: [.cacheIntermediates: false])
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        try context.writeJPEGRepresentation(of: graded.cropped(to: source.extent).settingProperties([:]),
                                            to: url, colorSpace: space, options: [quality: 0.97])
    }

    private struct Grade {
        var exposureEV: Double
        var contrast: Double
        var saturation: Double
        var brightness: Double
        var vibrance: Double
        var shadow: Double
        var highlight: Double
        var sharpness: Double
        var redScale: Double
        var blueScale: Double
    }

    private static func grade(for preset: StylePreset, stats: LuminanceStats?, situation: String) -> Grade {
        let brief = StyleContext.parseSituation(situation)
        var grade = baseGrade(for: preset, stats: stats)
        if let stats, min(stats.mean, stats.faceMean ?? stats.mean) < 0.42 {
            // In Core Image's linear working space, contrast above 1 around
            // middle gray can erase dark tones even after positive exposure.
            // Keep the exposure lift useful instead of crushing the input first.
            grade.contrast = min(1, grade.contrast)
        }
        if brief.preserveDarkMood || preset == .moody {
            // An intentional low-key picture must not be pulled toward middle gray.
            grade.exposureEV = min(0, grade.exposureEV)
            grade.brightness = 0
            // Contrast around middle gray can crush low-key linear-light values to black.
            grade.contrast = min(1, grade.contrast)
            grade.shadow = 0
        }
        if brief.preferLowSaturation {
            grade.saturation = min(grade.saturation, 0.75)
            grade.vibrance = min(grade.vibrance, 0)
        }
        return grade
    }

    private static func baseGrade(for preset: StylePreset, stats: LuminanceStats?) -> Grade {
        let residual: Double = {
            guard let stats else { return 0 }
            let brightness = stats.faceMean ?? stats.mean
            let target = stats.faceMean == nil ? 0.46 : 0.56
            return min(0.7, max(-0.7, log2(target / max(brightness, 0.05))))
        }()
        switch preset {
        case .optimized:
            return Grade(
                exposureEV: residual * 0.65,
                contrast: 1.06,
                saturation: 1.03,
                brightness: 0,
                vibrance: 0.12,
                shadow: residual > 0.2 ? 0.18 : 0.06,
                highlight: residual < -0.2 ? 0.75 : 0.95,
                sharpness: 0.25,
                redScale: 1.03,
                blueScale: 0.98
            )
        case .natural:
            return Grade(
                exposureEV: residual * 0.35,
                contrast: 1.04,
                saturation: 1.0,
                brightness: 0.01,
                vibrance: 0.08,
                shadow: 0.10,
                highlight: 1.0,
                sharpness: 0.15,
                redScale: 1.04,
                blueScale: 0.97
            )
        case .warm:
            return Grade(
                exposureEV: residual * 0.25 + 0.05,
                contrast: 1.03,
                saturation: 1.08,
                brightness: 0.02,
                vibrance: 0.05,
                shadow: 0.08,
                highlight: 1.0,
                sharpness: 0.10,
                redScale: 1.08,
                blueScale: 0.92
            )
        case .clean:
            return Grade(
                exposureEV: residual * 0.25,
                contrast: 1.08,
                saturation: 0.94,
                brightness: 0.01,
                vibrance: 0.02,
                shadow: 0.04,
                highlight: 0.82,
                sharpness: 0.30,
                redScale: 0.96,
                blueScale: 1.06
            )
        case .moody:
            return Grade(
                exposureEV: min(0, residual * 0.25),
                contrast: 1.0,
                saturation: 0.82,
                brightness: 0,
                vibrance: 0,
                shadow: 0,
                highlight: 0.80,
                sharpness: 0.12,
                redScale: 1.01,
                blueScale: 1.01
            )
        }
    }

    private static func apply(_ grade: Grade, to image: CIImage) -> CIImage {
        var output = image
        output = filter("CIExposureAdjust", image: output) {
            $0.setValue(NSNumber(value: grade.exposureEV), forKey: kCIInputEVKey)
        }
        output = filter("CIColorMatrix", image: output) {
            $0.setValue(CIVector(x: CGFloat(grade.redScale), y: 0, z: 0, w: 0), forKey: "inputRVector")
            $0.setValue(CIVector(x: 0, y: 1, z: 0, w: 0), forKey: "inputGVector")
            $0.setValue(CIVector(x: 0, y: 0, z: CGFloat(grade.blueScale), w: 0), forKey: "inputBVector")
            $0.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            $0.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
        }
        output = filter("CIColorControls", image: output) {
            $0.setValue(NSNumber(value: grade.contrast), forKey: kCIInputContrastKey)
            $0.setValue(NSNumber(value: grade.saturation), forKey: kCIInputSaturationKey)
            $0.setValue(NSNumber(value: grade.brightness), forKey: kCIInputBrightnessKey)
        }
        output = filter("CIVibrance", image: output) {
            $0.setValue(NSNumber(value: grade.vibrance), forKey: "inputAmount")
        }
        output = filter("CIHighlightShadowAdjust", image: output) {
            $0.setValue(NSNumber(value: grade.highlight), forKey: "inputHighlightAmount")
            $0.setValue(NSNumber(value: grade.shadow), forKey: "inputShadowAmount")
        }
        output = filter("CISharpenLuminance", image: output) {
            $0.setValue(NSNumber(value: grade.sharpness), forKey: "inputSharpness")
        }
        return output
    }

    private static func filter(_ name: String, image: CIImage, configure: (CIFilter) -> Void) -> CIImage {
        guard let filter = CIFilter(name: name) else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        configure(filter)
        return filter.outputImage ?? image
    }
}

extension PhotoStyleGoal {
    var preset: StylePreset {
        switch self {
        case .automatic: return .optimized
        case .natural: return .natural
        case .warm: return .warm
        case .clean: return .clean
        case .moody: return .moody
        }
    }
}
