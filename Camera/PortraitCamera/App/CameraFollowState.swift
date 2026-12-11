import Foundation

enum FollowPauseReason: String, Equatable, Sendable {
    case seenLimitReached
    case sequenceExhausted

    var userMessage: String {
        switch self {
        case .seenLimitReached:
            return "去重记录已达到上限，跟拍已暂停。请结束本次跟拍，再开始新的跟拍会话。"
        case .sequenceExhausted:
            return "本次跟拍序号已耗尽，已暂停自动处理。请结束本次跟拍会话。"
        }
    }
}

struct FollowPhotoTicket: Equatable, Identifiable, Sendable {
    let locator: String
    let photoStem: String
    let sequence: UInt64
    let revision: UInt64
    let receivedAt: Date
    var notice: ContinuousClock.Instant = .now

    var id: UInt64 { sequence }
}

struct FollowBatchUpdate: Equatable, Sendable {
    let newMediaCount: Int
    let newJPEGCount: Int
    let newPhotoCount: Int
    let duplicateCount: Int
    /// Skips made by this enqueue/baseline call. `CameraFollowState.skippedCount` also includes next().
    let skippedCount: Int
    let isBaseline: Bool
    let rawOnly: Bool
    let autoAdjustSuppressed: Bool
    let pauseReason: FollowPauseReason?
    let didInvalidateAnalysis: Bool

    var baselineIgnoredCount: Int { isBaseline ? newMediaCount : 0 }
}

/// A single poller's bounded state. The caller owns foreground epochs, I/O and ticket age checks.
/// Locators must already be normalized by the camera client; deduplication uses the entire string.
struct CameraFollowState {
    let maxPending: Int
    let maxSeen: Int

    private(set) var latestSequence: UInt64 = 0
    private(set) var revision: UInt64 = 0
    private(set) var needsBaseline = true
    private(set) var autoAdjustSuppressed = false
    private(set) var pauseReason: FollowPauseReason?
    private(set) var skippedCount = 0

    private var seen = Set<String>()
    private var seenStems = Set<String>()
    private var baselineStems = Set<String>()
    private var currentPhotoStems = Set<String>()
    private var firstSeenAtByStem: [String: Date] = [:]
    private var currentBatchSuppressed = false
    private var pending: [FollowPhotoTicket] = []
    private var latestJPEG: FollowPhotoTicket?

    var pendingCount: Int { pending.count }
    var seenCount: Int { seen.count }
    var isPaused: Bool { pauseReason != nil }

    init(maxPending: Int = 8, maxSeen: Int = 4096) {
        precondition(maxPending > 0 && maxSeen > 0)
        self.maxPending = maxPending
        self.maxSeen = maxSeen
    }

    /// Reconnect/backgrounding must invalidate work, but must not make old media new again.
    /// A capacity pause is deliberately not cleared by rebaselining.
    mutating func resetBaseline() {
        discardPending()
        latestJPEG = nil
        baselineStems.formUnion(seenStems)
        currentPhotoStems.removeAll(keepingCapacity: true)
        currentBatchSuppressed = false
        needsBaseline = true
        guard !isPaused else { return }
        guard advanceRevision(), advanceSequence() else { return }
        autoAdjustSuppressed = false
    }

    @discardableResult
    mutating func recordBaseline(locators: [String], at: Date) -> FollowBatchUpdate {
        let skippedBefore = skippedCount
        resetBaseline()
        let batch = remember(locators, at: at)
        baselineStems.formUnion(seenStems)
        if !isPaused { needsBaseline = false }
        return update(batch, isBaseline: true, skippedBefore: skippedBefore, invalidated: true)
    }

    @discardableResult
    mutating func enqueue(locators: [String], at: Date, notices: [String: ContinuousClock.Instant] = [:], observed: ContinuousClock.Instant = .now) -> FollowBatchUpdate {
        if needsBaseline { return recordBaseline(locators: locators, at: at) }
        let skippedBefore = skippedCount
        let batch = remember(locators, at: at)
        let jpegs = batch.media.filter { $0.kind == .jpeg }
        if isPaused {
            // These locators are remembered, but cannot be processed after the bounded ledger fills.
            skippedCount += jpegs.count
            return update(batch, isBaseline: false, skippedBefore: skippedBefore, invalidated: !batch.media.isEmpty)
        }
        // Only the newest observed photograph(s) may gain a delayed JPEG counterpart. A JPEG for
        // an older or baseline RAW must not revive old analysis after a newer photograph arrived.
        let eligibleStems = batch.newStemKeys.isEmpty ? currentPhotoStems : batch.newStemKeys
        let eligibleJPEGs = jpegs.filter { eligibleStems.contains($0.stem) && !baselineStems.contains($0.stem) }
        skippedCount += jpegs.count - eligibleJPEGs.count
        // A late RAW counterpart of an already known JPEG is the same photograph, even in a later poll.
        let invalidated = batch.newStems > 0 || !eligibleJPEGs.isEmpty
        guard invalidated else {
            return update(batch, isBaseline: false, skippedBefore: skippedBefore, invalidated: false)
        }
        guard advanceRevision() else {
            skippedCount += eligibleJPEGs.count
            return update(batch, isBaseline: false, skippedBefore: skippedBefore, invalidated: true)
        }
        latestJPEG = nil
        if !batch.newStemKeys.isEmpty {
            currentPhotoStems = batch.newStemKeys
            currentBatchSuppressed = batch.newStemKeys.count > 1
            autoAdjustSuppressed = currentBatchSuppressed || eligibleJPEGs.isEmpty
        } else {
            // Delayed companions cannot turn a known burst back into a single-shot decision.
            autoAdjustSuppressed = currentBatchSuppressed || Set(eligibleJPEGs.map(\.stem)).count > 1
        }
        if eligibleJPEGs.isEmpty {
            // RAW-only and other unsupported new media invalidate all old JPEG analysis.
            _ = advanceSequence()
            discardPending()
        } else {
            for media in eligibleJPEGs {
                guard advanceSequence() else { break }
                let ticket = FollowPhotoTicket(
                    locator: media.locator,
                    photoStem: media.stem,
                    sequence: latestSequence,
                    revision: revision,
                    receivedAt: firstSeenAtByStem[media.stem] ?? at,
                    notice: notices[media.locator] ?? observed
                )
                pending.append(ticket)
                latestJPEG = ticket
                if pending.count > maxPending {
                    pending.removeFirst()
                    skippedCount += 1
                    autoAdjustSuppressed = true
                    currentBatchSuppressed = true
                }
            }
        }
        let rawOnly = eligibleJPEGs.isEmpty && batch.media.contains { $0.kind == .raw && batch.newStemKeys.contains($0.stem) }
        return update(batch, isBaseline: false, skippedBefore: skippedBefore, invalidated: true, rawOnly: rawOnly)
    }

    /// Latest-first policy: one newest JPEG is returned; all older queued JPEGs are explicitly counted.
    mutating func next() -> FollowPhotoTicket? {
        guard !isPaused, !needsBaseline, let newest = pending.popLast() else { return nil }
        discardPending()
        return newest
    }

    /// Identity/freshness revision only. The caller must separately check receivedAt and its own epoch.
    func isLatest(_ ticket: FollowPhotoTicket) -> Bool {
        !isPaused && !needsBaseline && ticket.revision == revision && latestJPEG == ticket
    }

    /// A burst or queue overflow may still display the newest JPEG, but must not drive camera settings.
    func mayAdjust(_ ticket: FollowPhotoTicket) -> Bool {
        isLatest(ticket) && !autoAdjustSuppressed
    }

    private enum MediaKind: Equatable {
        case jpeg, raw, other
    }

    private struct Media {
        let locator: String
        let stem: String
        let kind: MediaKind
    }

    private struct RememberedBatch {
        var media: [Media] = []
        var newStems = 0
        var newStemKeys = Set<String>()
        var duplicates = 0
    }

    private static func media(_ locator: String) -> Media? {
        // Only pairing/classification remove the suffix/query. The seen key remains the full locator.
        let path = String(locator.prefix { $0 != "?" && $0 != "#" })
        guard let dot = path.lastIndex(of: ".") else { return nil }
        let ext = path[path.index(after: dot)...].lowercased()
        let kind: MediaKind
        switch ext {
        case "jpg", "jpeg": kind = .jpeg
        case "cr2", "cr3", "raw": kind = .raw
        case "hif", "heif", "heic", "mov", "mp4", "wav": kind = .other
        default: return nil
        }
        return Media(locator: locator, stem: String(path[..<dot]), kind: kind)
    }

    private mutating func remember(_ locators: [String], at: Date) -> RememberedBatch {
        var batch = RememberedBatch()
        guard !isPaused else { return batch }
        for locator in locators {
            guard let media = Self.media(locator) else { continue }
            if seen.contains(locator) {
                batch.duplicates += 1
                continue
            }
            seen.insert(locator)
            if seenStems.insert(media.stem).inserted {
                batch.newStems += 1
                batch.newStemKeys.insert(media.stem)
                firstSeenAtByStem[media.stem] = at
            }
            batch.media.append(media)
            if seen.count >= maxSeen {
                pause(.seenLimitReached)
                break
            }
        }
        return batch
    }

    private func update(_ batch: RememberedBatch, isBaseline: Bool, skippedBefore: Int, invalidated: Bool, rawOnly: Bool = false) -> FollowBatchUpdate {
        let jpegs = batch.media.filter { $0.kind == .jpeg }
        return FollowBatchUpdate(
            newMediaCount: batch.media.count,
            newJPEGCount: jpegs.count,
            newPhotoCount: batch.newStems,
            duplicateCount: batch.duplicates,
            skippedCount: skippedCount - skippedBefore,
            isBaseline: isBaseline,
            rawOnly: !isBaseline && rawOnly,
            autoAdjustSuppressed: autoAdjustSuppressed,
            pauseReason: pauseReason,
            didInvalidateAnalysis: invalidated
        )
    }

    private mutating func discardPending() {
        skippedCount += pending.count
        pending.removeAll(keepingCapacity: true)
    }

    private mutating func advanceRevision() -> Bool {
        guard revision < UInt64.max else { pause(.sequenceExhausted); return false }
        revision += 1
        return true
    }

    private mutating func advanceSequence() -> Bool {
        guard latestSequence < UInt64.max else { pause(.sequenceExhausted); return false }
        latestSequence += 1
        return true
    }

    private mutating func pause(_ reason: FollowPauseReason) {
        pauseReason = reason
        autoAdjustSuppressed = true
        if revision < UInt64.max { revision += 1 }
        if latestSequence < UInt64.max { latestSequence += 1 }
        latestJPEG = nil
        discardPending()
    }
}
