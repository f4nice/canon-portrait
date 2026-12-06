import Foundation
import CoreFoundation
import ImageIO

enum PhotoMetadataReader {
    /// Reads only original-file EXIF. No pixel decoding or metadata rewriting.
    static func read(_ data: Data) -> CameraPhotoMetadata {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
        ), let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
           let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] else {
            return CameraPhotoMetadata(exposureBiasStops: nil, isAutoWhiteBalance: nil)
        }

        let bias = finiteNumber(exif[kCGImagePropertyExifExposureBiasValue as String])
        let whiteBalance = finiteNumber(exif[kCGImagePropertyExifWhiteBalance as String])
        let isAuto: Bool?
        switch whiteBalance {
        case 0?: isAuto = true
        case 1?: isAuto = false
        default: isAuto = nil
        }
        return CameraPhotoMetadata(exposureBiasStops: bias, isAutoWhiteBalance: isAuto)
    }

    private static func finiteNumber(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.isFinite ? value : nil
    }
}
