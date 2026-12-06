import CoreGraphics
import Foundation
import ImageIO
import Vision

enum ImageSampler {
    static func stats(from data: Data) -> LuminanceStats? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 180
        ] as CFDictionary
        guard let sourceImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let maxSide = 180.0
        let longest = Double(max(sourceImage.width, sourceImage.height))
        let scale = longest > maxSide ? maxSide / longest : 1
        let width = max(1, Int((Double(sourceImage.width) * scale).rounded()))
        let height = max(1, Int((Double(sourceImage.height) * scale).rounded()))

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            // Flip so row 0 is the top. Vision boxes stay bottom-left and are converted below.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }

        let face = largestFace(in: sourceImage).map { box in
            RectMath.visionBoxToTopLeft(
                x: Double(box.origin.x),
                y: Double(box.origin.y),
                width: Double(box.size.width),
                height: Double(box.size.height),
                imageWidth: width,
                imageHeight: height
            )
        }

        var count = 0
        var luminanceSum = 0.0
        var luminanceSquaredSum = 0.0
        var saturationSum = 0.0
        var shadowCount = 0
        var highlightCount = 0
        var bins = [Int](repeating: 0, count: 8)
        var redSum = 0.0
        var greenSum = 0.0
        var blueSum = 0.0
        var borderCount = 0
        var borderRed = 0.0
        var borderGreen = 0.0
        var borderBlue = 0.0
        var faceCount = 0
        var faceLuminance = 0.0

        let borderX = Double(width) * 0.15
        let borderY = Double(height) * 0.15

        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                let red = Double(pixels[offset]) / 255
                let green = Double(pixels[offset + 1]) / 255
                let blue = Double(pixels[offset + 2]) / 255
                let luminance = (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
                count += 1
                luminanceSum += luminance
                luminanceSquaredSum += luminance * luminance
                let maximum = max(red, max(green, blue))
                let minimum = min(red, min(green, blue))
                saturationSum += maximum > 0.001 ? (maximum - minimum) / maximum : 0
                redSum += red
                greenSum += green
                blueSum += blue
                if luminance < 0.18 { shadowCount += 1 }
                if luminance > 0.90 { highlightCount += 1 }
                let bin = min(7, Int(luminance * 8))
                bins[bin] += 1

                let insideFace = face.map { rect in
                    x >= rect.x && y >= rect.y && x < rect.x + rect.width && y < rect.y + rect.height
                } ?? false
                if insideFace {
                    faceCount += 1
                    faceLuminance += luminance
                }
                let onBorder = Double(x) < borderX
                    || Double(y) < borderY
                    || Double(x) >= Double(width) - borderX
                    || Double(y) >= Double(height) - borderY
                if onBorder && !insideFace {
                    borderCount += 1
                    borderRed += red
                    borderGreen += green
                    borderBlue += blue
                }
            }
        }
        guard count > 0 else { return nil }

        let sample: RGBSample
        if borderCount >= 30 {
            sample = RGBSample(
                red: borderRed / Double(borderCount),
                green: borderGreen / Double(borderCount),
                blue: borderBlue / Double(borderCount)
            )
        } else {
            sample = RGBSample(red: redSum / Double(count), green: greenSum / Double(count), blue: blueSum / Double(count))
        }

        let faceMean: Double? = faceCount >= 16 ? faceLuminance / Double(faceCount) : nil
        return LuminanceStats(
            mean: luminanceSum / Double(count),
            shadowFraction: Double(shadowCount) / Double(count),
            highlightFraction: Double(highlightCount) / Double(count),
            bins: bins,
            faceMean: faceMean,
            whiteBalanceSample: sample,
            meanSaturation: saturationSum / Double(count),
            luminanceContrast: sqrt(max(0, luminanceSquaredSum / Double(count) - pow(luminanceSum / Double(count), 2)))
        )
    }

    private static func largestFace(in image: CGImage) -> CGRect? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        return request.results?
            .map(\.boundingBox)
            .max { ($0.width * $0.height) < ($1.width * $1.height) }
    }
}
