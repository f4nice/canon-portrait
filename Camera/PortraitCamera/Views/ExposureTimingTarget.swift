import CoreImage
import SwiftUI
import Vision

struct ExposureTimingTarget: View {
    let session: UUID
    private static let context = CIContext(options: [.cacheIntermediates: false])

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            if let image = Self.code(for: session) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().padding(22)
                    .frame(maxWidth: .infinity).background(.white)
            }
        }
        .frame(height: 240)
        .accessibilityLabel("曝光计时靶，请用机身拍摄整个方码")
    }

    private static func code(for session: UUID) -> CGImage? {
        let stamp = Int(ProcessInfo.processInfo.systemUptime * 1000)
        let payload = "YIP1|\(session.uuidString)|\(stamp)"
        guard let qr = CIFilter(name: "CIQRCodeGenerator", parameters: [
            "inputMessage": Data(payload.utf8), "inputCorrectionLevel": "M"
        ])?.outputImage else { return nil }
        return context.createCGImage(qr, from: qr.extent)
    }

    nonisolated static func read(_ preview: Data, for session: UUID) -> ContinuousClock.Instant? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        guard (try? VNImageRequestHandler(data: preview, options: [:]).perform([request])) != nil else { return nil }
        for result in request.results ?? [] {
            let fields = (result.payloadStringValue ?? "").components(separatedBy: "|")
            guard fields.count == 3, fields[0] == "YIP1", fields[1] == session.uuidString,
                  let milliseconds = Int64(fields[2]), milliseconds >= 0 else { continue }
            let age = ProcessInfo.processInfo.systemUptime - Double(milliseconds) / 1000
            guard (0...120).contains(age) else { continue }
            return ContinuousClock.now.advanced(by: .seconds(-age))
        }
        return nil
    }
}
