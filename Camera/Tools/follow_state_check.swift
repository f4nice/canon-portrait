import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() { fatalError("follow state check failed at line \(line): \(message)") }
}

@main
struct FollowStateCheck {
    private static let root = "http://camera.invalid:8080/ccapi/ver100/contents/sd/100CANON/"
    private static let now = Date(timeIntervalSince1970: 1_000)

    private static func image(_ number: Int, ext: String = "JPG") -> String {
        root + "IMG_\(number).\(ext)"
    }

    static func main() {
        baselineAndDeduplication()
        rawJPEGPairing()
        burstsAndOverflow()
        rawOnlyAndSupersession()
        capacityPauseAndRebaseline()
        print("follow state checks passed")
    }

    private static func baselineAndDeduplication() {
        var state = CameraFollowState()
        let baseline = state.enqueue(locators: [image(1), image(1, ext: "CR3")], at: now)
        expect(baseline.isBaseline && baseline.baselineIgnoredCount == 2, "baseline records but ignores old media")
        expect(state.seenCount == 2 && state.pendingCount == 0 && state.next() == nil, "baseline never creates a photo ticket")
        let duplicate = state.enqueue(locators: [image(1), image(1, ext: "CR3")], at: now.addingTimeInterval(1))
        expect(duplicate.duplicateCount == 2 && duplicate.newMediaCount == 0, "normalized complete locators deduplicate")
        expect(!duplicate.didInvalidateAnalysis, "duplicate events do not create a new analysis revision")

        var partialBaseline = CameraFollowState()
        _ = partialBaseline.recordBaseline(locators: [image(3, ext: "CR3")], at: now)
        let baselineCompanion = partialBaseline.enqueue(locators: [image(3)], at: now.addingTimeInterval(1))
        expect(baselineCompanion.newJPEGCount == 1 && baselineCompanion.skippedCount == 1 && partialBaseline.next() == nil, "a delayed baseline JPEG remains ignored and its skip is counted")
        expect(!baselineCompanion.didInvalidateAnalysis, "a baseline companion cannot revive an old photograph")

        let new = state.enqueue(locators: [image(2), image(2)], at: now.addingTimeInterval(2))
        expect(new.newJPEGCount == 1 && new.duplicateCount == 1 && state.pendingCount == 1, "same-batch duplicates do not queue twice")
        let ticket = state.next()!
        expect(ticket.locator == image(2) && state.mayAdjust(ticket), "a new single JPEG can be the current candidate")
        let timestamp = ticket.receivedAt
        let sequence = state.latestSequence
        _ = state.enqueue(locators: [image(2)], at: now.addingTimeInterval(100))
        expect(state.latestSequence == sequence && ticket.receivedAt == timestamp, "a duplicate never refreshes a photo's age")
        expect(state.isLatest(ticket) && state.next() == nil, "deduplication preserves a current in-flight ticket without another download")

        let otherDirectory = image(2).replacingOccurrences(of: "/sd/100CANON/", with: "/cfex/200CANON/")
        _ = state.enqueue(locators: [otherDirectory], at: now.addingTimeInterval(101))
        let other = state.next()!
        expect(other.locator == otherDirectory && other.photoStem != ticket.photoStem, "equal filenames in different storage paths are different photos")
        expect(!state.isLatest(ticket), "a new complete locator supersedes an older photo")
    }

    private static func rawJPEGPairing() {
        for batch in [[image(10), image(10, ext: "CR3")], [image(10, ext: "CR3"), image(10)]] {
            var state = CameraFollowState()
            _ = state.recordBaseline(locators: [], at: now)
            let update = state.enqueue(locators: batch, at: now)
            let ticket = state.next()!
            expect(update.newMediaCount == 2 && update.newJPEGCount == 1 && update.newPhotoCount == 1, "RAW and JPEG share one full-path stem")
            expect(!update.rawOnly && !update.autoAdjustSuppressed && state.mayAdjust(ticket), "RAW/JPEG order in one batch cannot invalidate its JPEG")
        }

        var jpegFirst = CameraFollowState()
        _ = jpegFirst.recordBaseline(locators: [], at: now)
        _ = jpegFirst.enqueue(locators: [image(11)], at: now)
        let ticket = jpegFirst.next()!
        let revision = jpegFirst.revision
        let rawLater = jpegFirst.enqueue(locators: [image(11, ext: "CR3")], at: now.addingTimeInterval(1))
        expect(!rawLater.rawOnly && !rawLater.didInvalidateAnalysis, "a late RAW counterpart is not a new photograph")
        expect(jpegFirst.revision == revision && jpegFirst.mayAdjust(ticket), "pairing also works across polls")

        var rawFirst = CameraFollowState()
        _ = rawFirst.recordBaseline(locators: [], at: now)
        expect(rawFirst.enqueue(locators: [image(12, ext: "CR3")], at: now).rawOnly, "RAW first is explicitly reported until its JPEG arrives")
        let jpegLater = rawFirst.enqueue(locators: [image(12)], at: now.addingTimeInterval(20))
        let recovered = rawFirst.next()!
        expect(jpegLater.newJPEGCount == 1 && !jpegLater.rawOnly && rawFirst.mayAdjust(recovered), "a later paired JPEG becomes a usable current ticket")
        expect(recovered.receivedAt == now, "a delayed JPEG retains its photograph's first-media time for caller freshness checks")
        expect(now.addingTimeInterval(20).timeIntervalSince(recovered.receivedAt) > 15, "a JPEG arriving twenty seconds after RAW is too old for a fifteen-second adjustment gate")

        var mixedOldPair = CameraFollowState()
        _ = mixedOldPair.recordBaseline(locators: [image(13, ext: "CR3")], at: now)
        _ = mixedOldPair.enqueue(locators: [image(13), image(14, ext: "CR3")], at: now)
        _ = mixedOldPair.enqueue(locators: [image(14)], at: now.addingTimeInterval(1))
        let mixedLatest = mixedOldPair.next()!
        expect(mixedOldPair.mayAdjust(mixedLatest), "an ignored baseline companion cannot turn the only new photo into a burst")

        var lateOldRAW = CameraFollowState()
        _ = lateOldRAW.recordBaseline(locators: [], at: now)
        _ = lateOldRAW.enqueue(locators: [image(15)], at: now)
        _ = lateOldRAW.next()
        _ = lateOldRAW.enqueue(locators: [image(15, ext: "CR3"), image(16)], at: now.addingTimeInterval(1))
        let newSingle = lateOldRAW.next()!
        expect(lateOldRAW.mayAdjust(newSingle), "an older JPEG's late RAW cannot turn one new JPEG into a burst")
    }

    private static func burstsAndOverflow() {
        var burst = CameraFollowState()
        _ = burst.recordBaseline(locators: [], at: now)
        let update = burst.enqueue(locators: [image(20), image(21), image(22)], at: now)
        expect(update.newJPEGCount == 3 && update.newPhotoCount == 3, "all JPEGs in a burst are recognized")
        expect(update.autoAdjustSuppressed && burst.pendingCount == 3, "a multi-photo batch suppresses automatic adjustment")
        let newest = burst.next()!
        expect(newest.locator == image(22) && burst.isLatest(newest) && !burst.mayAdjust(newest), "the latest burst JPEG may display but cannot write settings")
        expect(burst.pendingCount == 0 && burst.skippedCount == 2, "latest-first explicitly counts the two older queued photos")
        let repeats = burst.enqueue(locators: [image(20), image(21), image(22)], at: now.addingTimeInterval(1))
        expect(repeats.duplicateCount == 3 && burst.autoAdjustSuppressed, "duplicate polls cannot clear burst suppression")

        var overflow = CameraFollowState(maxPending: 2)
        _ = overflow.recordBaseline(locators: [], at: now)
        let over = overflow.enqueue(locators: [image(30), image(31), image(32)], at: now)
        expect(overflow.pendingCount == 2 && over.skippedCount == 1 && over.autoAdjustSuppressed, "overflow is bounded and explicitly reported")
        let last = overflow.next()!
        expect(last.locator == image(32) && overflow.skippedCount == 2 && !overflow.mayAdjust(last), "overflow retains only the newest display candidate")
        let later = overflow.enqueue(locators: [image(33)], at: now.addingTimeInterval(2))
        let laterTicket = overflow.next()!
        expect(!later.autoAdjustSuppressed && overflow.mayAdjust(laterTicket), "a later unambiguous single shot can resume adjustment")

        var delayedJPEGs = CameraFollowState()
        _ = delayedJPEGs.recordBaseline(locators: [], at: now)
        _ = delayedJPEGs.enqueue(locators: [image(34, ext: "CR3"), image(35, ext: "CR3")], at: now)
        let delayed = delayedJPEGs.enqueue(locators: [image(34), image(35)], at: now.addingTimeInterval(1))
        let delayedLatest = delayedJPEGs.next()!
        expect(delayed.newJPEGCount == 2 && delayed.autoAdjustSuppressed && !delayedJPEGs.mayAdjust(delayedLatest), "multiple JPEG stems remain a burst even when their RAW stems were already known")
        _ = delayedJPEGs.enqueue(locators: [image(36, ext: "CR3")], at: now.addingTimeInterval(2))
        let obsolete = delayedJPEGs.enqueue(locators: [image(34, ext: "JPEG")], at: now.addingTimeInterval(3))
        expect(obsolete.newJPEGCount == 1 && obsolete.skippedCount == 1 && delayedJPEGs.next() == nil, "a delayed JPEG for an older stem cannot overtake a newer RAW-only shot")
        expect(!delayedJPEGs.mayAdjust(delayedLatest), "the old JPEG remains ineligible after a newer RAW-only shot")
    }

    private static func rawOnlyAndSupersession() {
        var state = CameraFollowState()
        _ = state.recordBaseline(locators: [], at: now)
        _ = state.enqueue(locators: [image(40)], at: now)
        let first = state.next()!
        let sequence = state.latestSequence
        let raw = state.enqueue(locators: [image(41, ext: "CR3")], at: now.addingTimeInterval(1))
        expect(raw.rawOnly && raw.didInvalidateAnalysis && state.latestSequence > sequence, "new RAW-only media invalidates the old JPEG revision")
        expect(!state.isLatest(first) && !state.mayAdjust(first) && state.next() == nil, "old photo analysis cannot write after a newer RAW-only photo")
        _ = state.enqueue(locators: [image(42)], at: now.addingTimeInterval(2))
        let second = state.next()!
        expect(!state.isLatest(first) && state.mayAdjust(second), "a newer JPEG supersedes in-flight work")
        state.resetBaseline()
        expect(state.needsBaseline && !state.isLatest(second), "reconnect/background reset invalidates all outstanding work")
        let baseline = state.enqueue(locators: [image(42), image(43)], at: now.addingTimeInterval(3))
        expect(baseline.isBaseline && state.pendingCount == 0, "the first reconnect batch establishes a baseline")
        let old = state.enqueue(locators: [image(40), image(41, ext: "CR3"), image(42), image(43)], at: now.addingTimeInterval(4))
        expect(old.newMediaCount == 0 && old.duplicateCount == 4, "rebaselining never forgets earlier seen locators")
        let unsupported = state.enqueue(locators: [image(44, ext: "HIF")], at: now.addingTimeInterval(5))
        expect(unsupported.didInvalidateAnalysis && unsupported.newMediaCount == 1 && state.next() == nil, "new non-JPEG media also prevents stale settings writes")
    }

    private static func capacityPauseAndRebaseline() {
        var state = CameraFollowState(maxSeen: 3)
        _ = state.recordBaseline(locators: [image(50)], at: now)
        _ = state.enqueue(locators: [image(51)], at: now)
        let ticket = state.next()!
        let full = state.enqueue(locators: [image(52)], at: now.addingTimeInterval(1))
        expect(full.pauseReason == .seenLimitReached && state.seenCount == 3, "reaching the seen bound pauses instead of evicting keys")
        expect(state.isPaused && state.pendingCount == 0 && !state.mayAdjust(ticket), "capacity pause invalidates old work")
        state.resetBaseline()
        _ = state.recordBaseline(locators: [image(53)], at: now.addingTimeInterval(2))
        expect(state.pauseReason == .seenLimitReached && state.seenCount == 3, "rebaseline cannot silently clear a capacity pause or seen history")
        expect(state.next() == nil && !FollowPauseReason.seenLimitReached.userMessage.isEmpty, "pause has explicit user feedback and cannot emit work")
    }
}
