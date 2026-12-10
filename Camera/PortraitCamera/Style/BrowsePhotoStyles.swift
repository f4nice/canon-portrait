import Foundation
import Observation
import UIKit

@MainActor @Observable
final class BrowsePhotoStyles {
    /// A changed photo, applied goal, or explicit retry gets a distinct revision.
    private(set) var revision: UUID?
    private(set) var images: [String: UIImage] = [:]
    private(set) var conditioningJPEG: Data?
    private(set) var rankedStyle: String?
    private(set) var status: String?
    private(set) var canRetry = false
    private var finishedRevision: UUID?
    private var activeRun: UUID?

    func invalidate() {
        revision = UUID()
        finishedRevision = nil
        activeRun = nil
        images = [:]
        conditioningJPEG = nil
        rankedStyle = nil
        status = nil
        canRetry = false
    }

    func analyze(_ data: Data, revision id: UUID, client: () throws -> StyleServiceClient,
                 goal: PhotoStyleGoal, instruction: String) async {
        guard revision == id, finishedRevision != id, !Task.isCancelled else { return }
        let run = UUID()
        activeRun = run
        status = "正在分析原图并生成调色预览…"
        do {
            let service = try client()
            let input = try await StylePreviewJPEG.make(data)
            try Task.checkCancellation()
            let response = try await service.process(image: input, reference: nil, requestID: run.uuidString,
                                                     preset: goal.preset.rawValue, instruction: instruction,
                                                     englishPrompt: "", strength: 0.7)
            guard revision == id, activeRun == run, !Task.isCancelled else { return }
            images = try response.decodedPreviews()
            conditioningJPEG = images.isEmpty ? nil : input
            rankedStyle = response.results.first { $0.engine == "siglip" && $0.status == "ready" }?.rankings.first?.label
            var missing: [String] = []
            if rankedStyle == nil { missing.append("SigLIP 风格判断") }
            if images["cliptone"] == nil { missing.append("CLIPtone") }
            if images["irodori"] == nil { missing.append("Irodori") }
            canRetry = !missing.isEmpty
            status = canRetry ? missing.joined(separator: "、") + " 暂不可用。" : nil
        } catch {
            FollowShotReceipt.note("browse-failed", ["detail": StyleFailure.detail(error), "cancelled": Task.isCancelled])
            guard revision == id, activeRun == run, !Task.isCancelled else { return }
            status = error.localizedDescription
            canRetry = true
        }
        finishedRevision = id
    }
}
