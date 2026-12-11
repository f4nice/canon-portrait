import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// macOS-only checks for the real sampler/Core Image pipeline, using synthetic pixels.
@main
struct RenderCheck {
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        precondition(value(), message)
    }

    static func fixture(width: Int = 240, height: Int = 160, dark: Bool = false, cold: Bool = false, orientation: Int = 1) -> Data {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let stripe = (x / max(1, width / 4)) % 4
                let color: [UInt8] = cold ? [
                    [75, 110, 195], [65, 125, 205], [80, 130, 200], [90, 140, 215]
                ][stripe] : dark ? [
                    [24, 20, 22], [34, 27, 30], [45, 38, 40], [58, 50, 53]
                ][stripe] : [
                    [180, 100, 75], [65, 155, 170], [110, 115, 120], [190, 175, 145]
                ][stripe]
                for channel in 0..<3 { pixels[offset + channel] = color[channel] }
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifExposureBiasValue: 0,
                kCGImagePropertyExifWhiteBalance: 0
            ]
        ] as CFDictionary)
        expect(CGImageDestinationFinalize(destination), "fixture encoding")
        return output as Data
    }

    static func dimensions(_ data: Data) -> (Int, Int) {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        return (image.width, image.height)
    }

    static func main() {
        let original = fixture()
        let unchanged = original
        let metadata = PhotoMetadataReader.read(original)
        expect(metadata.exposureBiasStops == 0 && metadata.isAutoWhiteBalance == true, "capture evidence read from real JPEG EXIF")
        expect(PhotoMetadataReader.read(Data()).exposureBiasStops == nil, "missing metadata is not invented")
        let stats = ImageSampler.stats(from: original)!
        expect((stats.meanSaturation ?? 0) > 0.15, "sampler measures saturation")
        expect((stats.luminanceContrast ?? 0) > 0.02, "sampler measures contrast")
        let plain = StyleRenderer.renderAll(imageData: original, stats: stats)
        expect(plain.count == StylePreset.allCases.count, "all five previews generated")
        let warm = ImageSampler.stats(from: plain[.warm]!)!.whiteBalanceSample
        let clean = ImageSampler.stats(from: plain[.clean]!)!.whiteBalanceSample
        expect(warm.red / max(warm.blue, 0.01) > clean.red / max(clean.blue, 0.01), "warm and clean produce different tones")

        let lowSaturation = StyleRenderer.renderAll(imageData: original, stats: stats, situation: "保留低饱和")
        let normalSat = ImageSampler.stats(from: plain[.warm]!)!.meanSaturation!
        let lowSat = ImageSampler.stats(from: lowSaturation[.warm]!)!.meanSaturation!
        expect(lowSat < normalSat - 0.02, "written low-saturation intent changes pixels")

        let dark = fixture(dark: true)
        let darkStats = ImageSampler.stats(from: dark)!
        let lifted = StyleRenderer.renderAll(imageData: dark, stats: darkStats)
        let protected = StyleRenderer.renderAll(imageData: dark, stats: darkStats, situation: "保留暗调")
        let normalMean = ImageSampler.stats(from: lifted[.optimized]!)!.mean
        let protectedMean = ImageSampler.stats(from: protected[.optimized]!)!.mean
        let moodyMean = ImageSampler.stats(from: lifted[.moody]!)!.mean
        print("Dark pixels: original=\(darkStats.mean), automatic=\(normalMean), protected=\(protectedMean), moody=\(moodyMean)")
        expect(normalMean > darkStats.mean, "automatic treatment must lift a dark input rather than crush its details")
        expect(protectedMean < normalMean, "dark intent prevents automatic lifting")
        expect(abs(protectedMean - darkStats.mean) < 0.035, "dark intent preserves the input brightness")
        expect(moodyMean < normalMean, "moody target has distinct low-key rendering")
        expect(moodyMean > 0.025, "moody rendering retains visible dark details")
        expect((ImageSampler.stats(from: lifted[.moody]!)!.luminanceContrast ?? 0) > 0.01, "moody dark tones remain distinguishable")
        expect(protectedMean > 0.025, "protected automatic output must not crush to black")
        expect(original == unchanged, "original data retained unchanged")

        let rotated = fixture(orientation: 6)
        let rotatedOutput = StyleRenderer.renderAll(imageData: rotated, stats: ImageSampler.stats(from: rotated))
        let (rotatedWidth, rotatedHeight) = dimensions(rotatedOutput[.natural]!)
        expect(rotatedWidth == 160 && rotatedHeight == 240, "portrait EXIF orientation honored")
        let large = fixture(width: 2400, height: 1600)
        let resized = StyleRenderer.renderAll(imageData: large, stats: ImageSampler.stats(from: large))
        let (width, height) = dimensions(resized[.optimized]!)
        expect(max(width, height) <= 2001, "previews bounded in size")
        expect(StyleRenderer.renderAll(imageData: Data(), stats: nil).isEmpty, "invalid image fails safely")
        expect(ImageSampler.stats(from: Data()) == nil, "invalid sampling fails safely")
        if let flag = CommandLine.arguments.firstIndex(of: "--write-fixtures"), flag + 1 < CommandLine.arguments.count {
            let directory = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try! original.write(to: directory.appendingPathComponent("color-original.jpg"))
            try! dark.write(to: directory.appendingPathComponent("dark-original.jpg"))
            try! rotated.write(to: directory.appendingPathComponent("portrait-original.jpg"))
            try! large.write(to: directory.appendingPathComponent("large-original.jpg"))
            try! fixture(cold: true).write(to: directory.appendingPathComponent("blue-original.jpg"))
        }
        print("render_check passed: sampled traits, target tones, intent protection, original bytes, orientation, large preview, failure")
    }
}
