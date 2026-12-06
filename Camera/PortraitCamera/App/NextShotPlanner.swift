import Foundation

/// Capture evidence from the original JPEG. Missing EXIF is never inferred from pixels.
struct CameraPhotoMetadata: Equatable, Sendable {
    var exposureBiasStops: Double?
    var isAutoWhiteBalance: Bool?
}

struct CameraSettingChange: Equatable {
    var setting: CCAPISetting
    var value: String
}

struct NextShotPlan: Equatable {
    var changes: [CameraSettingChange]
    var notes: [String]
}

/// Makes a proposal only. The caller must recheck its event epoch, latest photo,
/// foreground state, age, settings, and ability immediately before each write.
enum NextShotPlanner {
    static func plan(
        suggestion: ExposureSuggestion,
        baseline: CameraSettings,
        current: CameraSettings,
        metadata: CameraPhotoMetadata
    ) -> NextShotPlan {
        var plan = NextShotPlan(changes: [], notes: [])
        planExposure(suggestion, baseline: baseline, current: current, metadata: metadata, into: &plan)
        planWhiteBalance(suggestion, baseline: baseline, current: current, metadata: metadata, into: &plan)
        return plan
    }

    private static func planExposure(
        _ suggestion: ExposureSuggestion,
        baseline: CameraSettings,
        current: CameraSettings,
        metadata: CameraPhotoMetadata,
        into plan: inout NextShotPlan
    ) {
        let delta = suggestion.exposureDeltaStops
        guard delta.isFinite else {
            plan.notes.append("曝光建议无效，未调整下一张曝光补偿。")
            return
        }
        guard abs(delta) >= 0.15 else {
            plan.notes.append("当前目标无需调整下一张曝光补偿。")
            return
        }
        guard let earlier = baseline.exposure, earlier.name == CCAPIName.exposure,
              let latest = current.exposure, latest.name == CCAPIName.exposure else {
            plan.notes.append("无法确认相机曝光补偿，保留曝光建议但未写入。")
            return
        }
        guard earlier.value == latest.value else {
            plan.notes.append("相机曝光补偿已改变，跳过这张照片的曝光调整。")
            return
        }
        guard let currentStops = ExposureHeuristics.parseExposureStops(latest.value), currentStops.isFinite else {
            plan.notes.append("无法解析当前曝光补偿，保留曝光建议但未写入。")
            return
        }
        guard let sourceStops = metadata.exposureBiasStops, sourceStops.isFinite else {
            plan.notes.append("原片缺少有效曝光补偿 EXIF，保留曝光建议但未写入。")
            return
        }
        guard abs(sourceStops - currentStops) <= 0.15 + 0.000000001 else {
            plan.notes.append("原片曝光补偿与当前机身不一致，跳过这张照片的曝光调整。")
            return
        }
        guard !latest.ability.isEmpty else {
            plan.notes.append("相机未提供曝光补偿允许值，未调整下一张曝光补偿。")
            return
        }

        let limitedDelta = min(0.7, max(-0.7, delta))
        // Filter before nearest-value selection: a sparse ability list must not
        // turn a 0.7-stop proposal into a larger camera step.
        let boundedAbility = latest.ability.filter { token in
            guard let value = ExposureHeuristics.parseExposureStops(token), value.isFinite else { return false }
            return abs(value - currentStops) <= 0.7 + 0.000000001
        }
        guard let value = ExposureHeuristics.exposureValueToApply(
            current: latest.value, deltaStops: limitedDelta, ability: boundedAbility
        ) else {
            plan.notes.append("允许值内没有合适且不超过 0.7 档的曝光步长，未调整下一张曝光补偿。")
            return
        }
        plan.changes.append(CameraSettingChange(setting: latest, value: value))
    }

    private static func planWhiteBalance(
        _ suggestion: ExposureSuggestion,
        baseline: CameraSettings,
        current: CameraSettings,
        metadata: CameraPhotoMetadata,
        into plan: inout NextShotPlan
    ) {
        guard !suggestion.whiteBalanceCandidates.isEmpty else {
            plan.notes.append("当前目标未要求改变白平衡，保留机身白平衡。")
            return
        }
        guard let earlier = baseline.whiteBalance, earlier.name == CCAPIName.whiteBalance,
              let latest = current.whiteBalance, latest.name == CCAPIName.whiteBalance else {
            plan.notes.append("无法确认相机白平衡，保留白平衡建议但未写入。")
            return
        }
        guard earlier.value == latest.value else {
            plan.notes.append("相机白平衡已改变，跳过这张照片的白平衡调整。")
            return
        }
        guard ["auto", "awbwhite"].contains(latest.value) else {
            plan.notes.append("机身正在使用手动白平衡，保留白平衡建议但未写入。")
            return
        }
        guard metadata.isAutoWhiteBalance == true else {
            if metadata.isAutoWhiteBalance == false {
                plan.notes.append("原片使用手动白平衡，保留白平衡建议但未写入。")
            } else {
                plan.notes.append("原片缺少自动白平衡 EXIF 证据，保留白平衡建议但未写入。")
            }
            return
        }
        guard !latest.ability.isEmpty else {
            plan.notes.append("相机未提供白平衡允许值，保留白平衡建议但未写入。")
            return
        }
        guard let value = ExposureHeuristics.whiteBalanceToApply(
            current: latest.value, candidates: suggestion.whiteBalanceCandidates, ability: latest.ability
        ) else {
            plan.notes.append("白平衡已符合建议或没有匹配的允许值，未调整下一张白平衡。")
            return
        }
        plan.changes.append(CameraSettingChange(setting: latest, value: value))
    }
}
