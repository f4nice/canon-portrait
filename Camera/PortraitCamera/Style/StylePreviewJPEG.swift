import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum StylePreviewJPEG {
    static func make(_ source: Data) async throws -> Data {
        let work = Task.detached(priority: .userInitiated) { try encode(source) }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
    }

    private static func encode(_ data: Data) throws -> Data {
        try Task.checkCancellation()
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { throw StyleServiceError.invalidResponse }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 1280,
                                         kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            throw StyleServiceError.invalidResponse
        }
        try Task.checkCancellation()
        let output = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw StyleServiceError.invalidResponse
        }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw StyleServiceError.invalidResponse }
        return output as Data
    }
}

extension ModelStyleResponse {
    func decodedPreviews() throws -> [String: UIImage] {
        var previews: [String: UIImage] = [:]
        for result in results where result.engine != "siglip" && result.status == "ready" {
            guard let raw = result.imageBase64, raw.utf8.count < 12 * 1024 * 1024,
                  let data = Data(base64Encoded: raw),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...2000).contains(width), (1...2000).contains(height),
                  let image = UIImage(data: data) else { throw StyleServiceError.invalidResponse }
            previews[result.engine] = image
        }
        return previews
    }
}
