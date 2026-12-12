import XCTest
import Combine
import UIKit
import AVFoundation
@testable import Canvas

@MainActor
final class PlaybackReliabilityTests: XCTestCase {
    private func item(_ id: String) -> CanvasMediaItem {
        CanvasMediaItem(id: id, source: .applePhotos, kind: .photo, creationDate: nil,
                        filename: "\(id).jpg", isFavorite: false, pixelWidth: 100, pixelHeight: 200,
                        albumTitle: "Test", appleAsset: nil, localURL: nil, contentHash: nil)
    }

    private var settings: CanvasSettings {
        var value = CanvasSettings()
        value.queueMode = .albumOrder
        value.layout = .single
        value.photoDuration = 100
        value.repeatEnabled = true
        value.shuffleEachLoop = false
        return value
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for playback", file: file, line: line)
    }

    func testRecoveryStatusNeverCoversAnExistingSlideButExplainsEmptyPlayback() {
        for warning in ["Checking selected albums", "Selected albums unavailable", "Photos access denied", nil] {
            XCTAssertNil(PlaybackStatusPresentation.message(hasFrame: true, selectionWarning: warning,
                mediaError: "Photos are temporarily unavailable"))
        }
        XCTAssertEqual(PlaybackStatusPresentation.message(hasFrame: false, selectionWarning: "Photos access denied", mediaError: nil), "Photos access denied")
        XCTAssertEqual(PlaybackStatusPresentation.message(hasFrame: false, selectionWarning: nil, mediaError: "Choose an album"), "Choose an album")
        XCTAssertNil(PlaybackStatusPresentation.message(hasFrame: false, selectionWarning: nil, mediaError: nil))
    }

    func testOverlappingFadesKeepIndependentClocksAndRetireOnlyAtFullOpacity() {
        let first = FrameTiming(start: 100, duration: 2)
        let next = FrameTiming(start: 101, duration: 2)
        XCTAssertEqual(first.fraction(at: 99), 0)
        XCTAssertEqual(first.fraction(at: 101), 0.5)
        XCTAssertEqual(next.fraction(at: 101), 0)
        XCTAssertLessThan(first.fraction(at: 101.999), 1)
        XCTAssertEqual(first.fraction(at: 102), 1)
        XCTAssertEqual(next.fraction(at: 102), 0.5)
        XCTAssertEqual(next.fraction(at: 104), 1)
        XCTAssertEqual(FrameTiming(start: 100, duration: 0).fraction(at: 100), 1)
    }

    func testHideBridgesCompleteFramesOnlyWhileOriginalRemainsReadable() async {
        for revoked in [false, true] {
            let items = [item("a"), item("b")]
            var lostAccess = false
            let model = PlaybackViewModel(settings: settings, mediaItems: { value in
                items.filter { !(lostAccess && $0.id == "a") && !value.filters.excludedAssetIDs.contains($0.id) }
            }, imageLoader: { _, _ in UIImage() })
            await model.reload()
            XCTAssertEqual(model.currentAsset?.id, "a")
            var frames: [String?] = []
            let observer = model.$displayedFrame.sink { frames.append($0?.asset.id) }
            var updated = settings
            updated.filters.excludedAssetIDs.insert("a")
            lostAccess = revoked
            await model.updateSettings(updated)
            XCTAssertEqual(frames, revoked ? ["a", nil, "b"] : ["a", "b"])
            observer.cancel()
            model.stop()
        }
    }

    func testUnavailablePrimaryImagesAreSkippedToNextPlayableItem() async {
        let items = [item("missing-a"), item("missing-b"), item("good")]
        var requests: [String] = []
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { item, _ in
            requests.append(item.id)
            return item.id == "good" ? UIImage() : nil
        })
        await model.reload()
        XCTAssertEqual(requests, ["missing-a", "missing-b", "good"])
        XCTAssertEqual(model.currentAsset?.id, "good")
        XCTAssertEqual(model.currentIndex, 2)
        XCTAssertFalse(model.isRecovering)
        XCTAssertNil(model.errorMessage)
        model.stop()
    }

    func testAllFailedPassIsBoundedAndKeepsLastGoodFrame() async {
        let items = [item("a"), item("b"), item("c")]
        var available = true
        var requests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { _, _ in
            requests += 1
            return available ? UIImage() : nil
        }, recoveryDelay: .seconds(60))
        await model.reload()
        let goodFrame = model.displayedFrame?.id
        available = false
        XCTAssertTrue(model.next())
        await waitUntil { model.isRecovering }
        XCTAssertEqual(requests, 4, "One initial load plus one visit per item, never an endless wrap")
        XCTAssertEqual(model.displayedFrame?.id, goodFrame)
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertNotNil(model.errorMessage)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests, 4)
        model.stop()
    }

    func testRecoveryRetriesWithoutUserNavigationAndRespectsGate() async {
        let items = [item("cloud")]
        var available = false
        var requests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { _, _ in
            requests += 1
            return available ? UIImage() : nil
        }, recoveryDelay: .milliseconds(30))
        await model.reload()
        XCTAssertTrue(model.isRecovering)
        XCTAssertNil(model.displayedFrame)
        model.setPlaybackAllowed(false)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(requests, 1, "No retries while blocked by schedule/power")
        model.setPlaybackAllowed(true)
        await waitUntil { requests >= 2 }
        available = true
        await waitUntil { model.currentAsset?.id == "cloud" }
        XCTAssertFalse(model.isRecovering)
        XCTAssertNil(model.errorMessage)
        model.stop()
    }

    func testNonRepeatingRecoveryRetriesFailedDestinationWithoutReplayingPriorPhoto() async {
        let items = [item("shown"), item("pending")]
        var value = settings
        value.repeatEnabled = false
        var pendingAvailable = false
        var requests: [String] = []
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            requests.append(item.id)
            return item.id == "shown" || pendingAvailable ? UIImage() : nil
        }, recoveryDelay: .milliseconds(30))
        await model.reload()
        XCTAssertTrue(model.next())
        await waitUntil { requests.count >= 3 }
        XCTAssertEqual(requests.filter { $0 == "shown" }.count, 1)
        XCTAssertEqual(model.currentAsset?.id, "shown")
        pendingAvailable = true
        await waitUntil { model.currentAsset?.id == "pending" }
        XCTAssertFalse(model.isRecovering)
        model.stop()
    }

    func testStopInvalidatesInFlightProviderResultAndCannotRestart() async {
        let items = [item("slow")]
        var completion: CheckedContinuation<UIImage?, Never>?
        var requests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { _, _ in
            requests += 1
            return await withCheckedContinuation { completion = $0 }
        })
        let load = Task { await model.reload() }
        await waitUntil { completion != nil }
        model.stop()
        completion?.resume(returning: UIImage())
        await load.value
        model.setPlaybackAllowed(true)
        model.togglePlaying()
        await model.reload()
        XCTAssertNil(model.displayedFrame)
        XCTAssertEqual(model.queueCount, 0)
        XCTAssertEqual(requests, 1)
    }

    func testStoppedModelReleasesAndDoesNotAdvanceAfterDismissal() async {
        let items = [item("a"), item("b")]
        var shortSettings = settings
        shortSettings.photoDuration = 1
        var requests = 0
        var model: PlaybackViewModel? = PlaybackViewModel(settings: shortSettings, mediaItems: { _ in items }, imageLoader: { _, _ in
            requests += 1
            return UIImage()
        })
        await model?.reload()
        // Let the timer enter its first suspension before ending the session.
        await Task.yield()
        weak var released = model
        model?.stop()
        model = nil
        await waitUntil { released == nil }
        try? await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(requests, 1)
    }

    func testTimerDoesNotOwnModelAcrossItsSleep() async {
        let items = [item("a")]
        var model: PlaybackViewModel? = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { _, _ in UIImage() })
        await model?.reload()
        try? await Task.sleep(for: .milliseconds(10))
        weak var released = model
        model = nil
        await waitUntil { released == nil }
    }

    func testNonRepeatingStillSlideshowFinishesInPausedState() async {
        var value = settings
        value.repeatEnabled = false
        let items = [item("last")]
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { _, _ in UIImage() })
        await model.reload()
        XCTAssertFalse(model.next())
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.currentAsset?.id, "last")
        model.stop()
    }

    func testRotationLoadsNewVisibleCompanionBeforeNextCanSkipIt() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d")]
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a"])

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "c" }
    }

    func testRotationWhileGatedRefreshesGroupWhenPlaybackBecomesAllowed() async {
        var value = settings
        value.layout = .automatic
        let items = [item("a"), item("b"), item("c")]
        var requests = 0
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { _, _ in
            requests += 1
            return UIImage()
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.togglePlaying()
        model.setPlaybackAllowed(false)
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(requests, 1)
        model.setPlaybackAllowed(true)
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertFalse(model.isPlaying, "Rotation must preserve the person's pause preference")
    }

    func testRotationWhileGatedSurvivesLibraryRefreshBeforeResume() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d")]
        var requests: [String] = []
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            requests.append(item.id)
            return UIImage()
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.togglePlaying()
        model.setPlaybackAllowed(false)
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))

        await model.refreshLibrary()
        XCTAssertEqual(requests, ["a"], "A library notification must not load photos while playback is gated")
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a"])
        model.setPlaybackAllowed(true)
        XCTAssertFalse(model.next(), "Resume must publish the pending pair before navigation can skip its companion")
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "c" }
    }

    func testGatedSettingsReloadSurvivesRefreshAndDoesNotReuseImageAfterRotation() async {
        var value = settings
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d")]
        let originalImage = UIImage()
        let refreshedImage = UIImage()
        var primaryImage = originalImage
        var primaryRequests = 0
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "a" {
                primaryRequests += 1
                return primaryImage
            }
            return UIImage()
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.togglePlaying()
        model.setPlaybackAllowed(false)
        primaryImage = refreshedImage
        value.layout = .automatic
        await model.updateSettings(value)
        await model.refreshLibrary()
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        XCTAssertEqual(primaryRequests, 1)
        XCTAssertTrue(model.currentImage === originalImage)

        model.setPlaybackAllowed(true)
        XCTAssertFalse(model.next())
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertTrue(model.currentImage === refreshedImage, "Rotation must not reuse an image invalidated by a full settings reload")
        XCTAssertEqual(primaryRequests, 2)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "c" }
    }

    func testRotationBlocksImmediateNextUntilNewCompanionIsVisible() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d")]
        var companionCompletion: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "b" {
                return await withCheckedContinuation { companionCompletion = $0 }
            }
            return UIImage()
        })
        defer {
            model.stop()
            companionCompletion?.resume(returning: nil)
        }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        let originalFrame = model.displayedFrame?.id

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        XCTAssertFalse(model.next(), "A swipe cannot skip a companion that has not appeared yet")
        XCTAssertTrue(model.isPlaying, "Waiting for rotation must not pause the slideshow")
        XCTAssertEqual(model.currentIndex, 0)
        await waitUntil { companionCompletion != nil }
        XCTAssertEqual(model.displayedFrame?.id, originalFrame)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a"])
        XCTAssertFalse(model.next())

        companionCompletion?.resume(returning: UIImage())
        companionCompletion = nil
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "c" }
    }

    func testRotatingBackRejectsLateCompanionAndRestoresNavigation() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c")]
        var companionCompletion: CheckedContinuation<UIImage?, Never>?
        var delayCompanion = true
        var companionReturned = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "b", delayCompanion {
                let image = await withCheckedContinuation { companionCompletion = $0 }
                companionReturned = true
                return image
            }
            return UIImage()
        })
        defer {
            model.stop()
            companionCompletion?.resume(returning: nil)
        }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { companionCompletion != nil }
        guard let pendingCompanion = companionCompletion else { return }

        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        delayCompanion = false
        companionCompletion = nil
        pendingCompanion.resume(returning: UIImage())
        await waitUntil { companionReturned }
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a"], "A stale landscape load must not add a hidden companion")
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.next(), "Returning to the original layout must clear the pending regroup")
        await waitUntil { model.currentAsset?.id == "b" }
        XCTAssertEqual(model.layoutAssets.map(\.id), ["b"])
    }

    func testRotationAtOddIndexAdvancesPastTheActualVisiblePair() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d"), item("e")]
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "b" }
        XCTAssertEqual(model.currentIndex, 1)

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { model.layoutAssets.map(\.id) == ["b", "c"] }
        XCTAssertEqual(model.currentIndex, 1, "Rotation must retain the person's current primary photo")
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "d" }
        XCTAssertEqual(model.currentIndex, 3)
        XCTAssertFalse(model.next())
        XCTAssertFalse(model.isPlaying)
    }

    func testResizeWithUnchangedGroupPreservesFrameWithoutLoadingAgain() async {
        var value = settings
        value.layout = .automatic
        let items = [item("a"), item("b"), item("c")]
        var requests = 0
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { _, _ in
            requests += 1
            return UIImage()
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        let originalFrame = model.displayedFrame?.id

        model.updateCanvasSize(CGSize(width: 800, height: 1200))
        model.updateCanvasSize(CGSize(width: 900, height: 1300))
        model.updateCanvasSize(CGSize(width: 900, height: 1300))
        model.updateCanvasSize(.zero)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.displayedFrame?.id, originalFrame)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a"])
        XCTAssertEqual(requests, 1, "Resizing the same visible group should not request its photos again")
        XCTAssertTrue(model.isPlaying)
    }

    func testRotationPreservesElapsedTimeAndProgressWhilePaused() async {
        var value = settings
        value.layout = .automatic
        let items = [item("a"), item("b"), item("c")]
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        await waitUntil { model.elapsed > 0 }
        model.togglePlaying()
        let pausedElapsed = model.elapsed
        let pausedProgress = model.progress

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.elapsed, pausedElapsed, accuracy: 0.001)
        XCTAssertEqual(model.progress, pausedProgress, accuracy: 0.00001)
        XCTAssertEqual(model.currentAsset?.id, "a")
    }

    func testRotationDuringFirstLoadRejectsStalePrimaryAndPreservesInitialHistory() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d")]
        let currentImage = UIImage()
        var primaryRequests = 0
        var firstPrimaryCompletion: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "a" {
                primaryRequests += 1
                if primaryRequests == 1 {
                    return await withCheckedContinuation { firstPrimaryCompletion = $0 }
                }
                return currentImage
            }
            return UIImage()
        })
        defer {
            model.stop()
            firstPrimaryCompletion?.resume(returning: nil)
        }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        let initialLoad = Task { await model.reload() }
        await waitUntil { firstPrimaryCompletion != nil }
        XCTAssertNil(model.displayedFrame)

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        let rotatedFrame = model.displayedFrame?.id
        XCTAssertTrue(model.currentImage === currentImage)

        // The original provider result deliberately ignores cancellation and
        // arrives after the complete landscape frame has been published.
        firstPrimaryCompletion?.resume(returning: UIImage())
        firstPrimaryCompletion = nil
        await initialLoad.value
        XCTAssertEqual(model.displayedFrame?.id, rotatedFrame)
        XCTAssertTrue(model.currentImage === currentImage)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "c" }
        XCTAssertTrue(model.previous())
        await waitUntil { model.currentAsset?.id == "a" }
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
    }

    func testFailedRotationCompanionDoesNotLoopOrKeepNavigationBlocked() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c"), item("d")]
        var available = false
        var requests: [String] = []
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            requests.append(item.id)
            return item.id == "b" && !available ? nil : UIImage()
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { requests.contains("b") }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "c"])
        XCTAssertFalse(model.isRecovering, "A usable primary remains visible when its companion is unavailable")
        let settledRequests = requests

        model.updateCanvasSize(CGSize(width: 1300, height: 900))
        model.updateCanvasSize(CGSize(width: 1200, height: 800))
        model.setPlaybackAllowed(false)
        model.setPlaybackAllowed(true)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(requests, settledRequests, "A failed companion must not trigger repeated loads for the same group")
        XCTAssertEqual(requests.filter { $0 == "b" }.count, 1)
        XCTAssertTrue(model.isPlaying)
        available = true
        XCTAssertTrue(model.next(), "A failed companion must release the pending rotation gate")
        await waitUntil { model.currentAsset?.id == "b" }
        XCTAssertFalse(model.isRecovering)
    }

    func testRotationDuringExhaustedReloadKeepsRecoveryUntilFreshImagesLoad() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c")]
        let originalImage = UIImage()
        let recoveredImage = UIImage()
        var availableImage: UIImage? = originalImage
        var requests: [String] = []
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            requests.append(item.id)
            return availableImage
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.togglePlaying()
        let originalFrame = model.displayedFrame?.id
        availableImage = nil
        await model.reload(rebuildQueue: true)
        XCTAssertTrue(model.isRecovering)
        XCTAssertEqual(model.displayedFrame?.id, originalFrame)
        let requestsBeforeRotation = requests.count

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { requests.count >= requestsBeforeRotation + items.count }
        XCTAssertEqual(Array(requests.suffix(items.count)), ["a", "b", "c"])
        XCTAssertTrue(model.isRecovering, "Reusing an old primary during rotation must not count as successful recovery")
        XCTAssertNil(model.displayedFrame, "The previous single is invalid in two-up mode")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)

        availableImage = recoveredImage
        model.setPlaybackAllowed(false)
        model.setPlaybackAllowed(true)
        await waitUntil { !model.isRecovering && model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertTrue(model.currentImage === recoveredImage)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)
    }

    func testExhaustedRotationLoadReleasesNavigationWhilePaused() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let items = [item("a"), item("b"), item("c")]
        var firstPendingCompletion: CheckedContinuation<UIImage?, Never>?
        var pendingRequests = 0
        var pendingAvailable = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "a" { return UIImage() }
            if item.id == "b" {
                pendingRequests += 1
                if pendingRequests == 1 {
                    return await withCheckedContinuation { firstPendingCompletion = $0 }
                }
                return pendingAvailable ? UIImage() : nil
            }
            return nil
        })
        defer {
            model.stop()
            firstPendingCompletion?.resume(returning: nil)
        }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.togglePlaying()
        XCTAssertTrue(model.next())
        await waitUntil { firstPendingCompletion != nil }

        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { model.isRecovering }
        XCTAssertNil(model.currentAsset)
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertFalse(model.isPlaying)
        firstPendingCompletion?.resume(returning: nil)
        firstPendingCompletion = nil

        pendingAvailable = true
        XCTAssertTrue(model.next(), "Manual Next must work after the rotation load has finished unsuccessfully")
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertFalse(model.isRecovering)
        XCTAssertFalse(model.isPlaying)
    }

    func testLibraryRefreshRejectsRemovedCompanionFromPendingRotation() async {
        var value = settings
        value.layout = .automatic
        value.repeatEnabled = false
        let a = item("a"), b = item("b"), c = item("c"), d = item("d")
        var items = [a, b, c, d]
        var companionCompletion: CheckedContinuation<UIImage?, Never>?
        var companionReturned = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "b" {
                let image = await withCheckedContinuation { companionCompletion = $0 }
                companionReturned = true
                return image
            }
            return UIImage()
        })
        defer {
            model.stop()
            companionCompletion?.resume(returning: nil)
        }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await model.reload()
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await waitUntil { companionCompletion != nil }
        guard let pendingCompanion = companionCompletion else { return }

        items = [a, c, d, item("e")]
        await model.refreshLibrary()
        await waitUntil { model.layoutAssets.map(\.id) == ["a", "c"] }
        let refreshedFrame = model.displayedFrame?.id
        companionCompletion = nil
        pendingCompanion.resume(returning: UIImage())
        await waitUntil { companionReturned }
        XCTAssertEqual(model.displayedFrame?.id, refreshedFrame)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "c"], "A removed companion must not reappear from an old rotation request")
        XCTAssertEqual(model.queueCount, 4)
        XCTAssertTrue(model.next())
        await waitUntil { model.currentAsset?.id == "d" }
    }

    func testNoncontiguousGroupsNavigateByOwningSlideEvenFromSecondTile() {
        let portrait = CGSize(width: 100, height: 200)
        let landscape = CGSize(width: 200, height: 100)
        let sizes = [portrait, portrait, landscape, portrait, portrait, portrait, portrait]
        let canvas = CGSize(width: 1366, height: 1024)
        let singles: Set<Int> = [4]
        XCTAssertEqual(PlaybackGroupResolver.groupStarts(imageSizes: sizes, layout: .automatic, canvasSize: canvas, singleMediaIndices: singles), [0, 2, 3, 4, 6])
        for (current, expected) in [(0, 2), (1, 2), (2, 3), (3, 4), (4, 6), (5, 4), (6, 0)] {
            XCTAssertEqual(PlaybackGroupResolver.nextGroupIndex(imageSizes: sizes, currentIndex: current, direction: 1, layout: .automatic, canvasSize: canvas, repeatEnabled: true, singleMediaIndices: singles), expected)
        }
        XCTAssertEqual(PlaybackGroupResolver.nextGroupIndex(imageSizes: sizes, currentIndex: 6, direction: -1, layout: .automatic, canvasSize: canvas, repeatEnabled: false, singleMediaIndices: singles), 4)
    }
}

private final class TestAudioPlayer: CanvasAudioPlayer {
    var volume: Float = 0
    var currentTime: TimeInterval = 0
    var starts = 0
    var pauses = 0
    func play() -> Bool { starts += 1; return true }
    func pause() { pauses += 1 }
    func stop() {}
}

@MainActor
final class AudioReliabilityTests: XCTestCase {
    private func service(players: [TestAudioPlayer], shuffle: Bool = false, repeatEnabled: Bool = true) -> AudioService {
        var next = 0
        let service = AudioService(playerFactory: { _ in
            defer { next += 1 }
            return players[next]
        }, activateSession: { _ in })
        var settings = CanvasSettings()
        settings.backgroundAudio = .localFiles
        settings.videoMuted = false
        settings.audioShuffle = shuffle
        settings.audioRepeat = repeatEnabled
        settings.audioFileURLs = players.indices.map { URL(fileURLWithPath: "/tmp/track-\($0).wav") }
        service.configure(settings)
        return service
    }

    func testGateBlocksStartAndResumesTheSameTrack() {
        let players = [TestAudioPlayer(), TestAudioPlayer()]
        let audio = service(players: players)
        audio.start()
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(players[0].starts, 0)
        audio.setPlaybackAllowed(true)
        XCTAssertTrue(audio.isPlaying)
        XCTAssertEqual(players[0].starts, 1)
        players[0].currentTime = 12
        audio.setPlaybackAllowed(false)
        XCTAssertFalse(audio.isPlaying)
        audio.setPlaybackAllowed(true)
        XCTAssertEqual(players[0].starts, 2)
        XCTAssertEqual(players[0].currentTime, 12)
        XCTAssertEqual(players[1].starts, 0)
        audio.stop()
    }

    func testInterruptionCannotResumeAfterCloseOrBypassSchedule() {
        let player = TestAudioPlayer()
        let audio = service(players: [player])
        audio.setPlaybackAllowed(true)
        audio.start()
        audio.handleInterruption(.began)
        audio.setPlaybackAllowed(false)
        audio.handleInterruption(.ended, options: .shouldResume)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(player.starts, 1)
        audio.setPlaybackAllowed(true)
        XCTAssertEqual(player.starts, 2)
        audio.handleInterruption(.began)
        audio.stop()
        audio.handleInterruption(.ended, options: .shouldResume)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(player.starts, 2)
    }

    func testInterruptionRequiresSystemResumePermission() {
        let player = TestAudioPlayer()
        let audio = service(players: [player])
        audio.setPlaybackAllowed(true)
        audio.start()
        audio.handleInterruption(.began)
        audio.handleInterruption(.ended)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(player.starts, 1)
    }

    func testRepeatOffPlaysEntirePlaylistExactlyOnce() {
        let players = [TestAudioPlayer(), TestAudioPlayer(), TestAudioPlayer()]
        let audio = service(players: players, repeatEnabled: false)
        audio.setPlaybackAllowed(true)
        audio.start()
        for player in players {
            XCTAssertTrue(audio.isPlaying)
            XCTAssertEqual(player.starts, 1)
            audio.handleFinished(for: player)
        }
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(players.map(\.starts), [1, 1, 1])
        // A stale callback and later gate reopening cannot restart a completed playlist.
        audio.handleFinished(for: players[0])
        audio.setPlaybackAllowed(false)
        audio.setPlaybackAllowed(true)
        XCTAssertEqual(players.map(\.starts), [1, 1, 1])
    }

    func testShuffleWithoutRepeatStillVisitsEveryTrackOnce() {
        let players = (0..<8).map { _ in TestAudioPlayer() }
        let audio = service(players: players, shuffle: true, repeatEnabled: false)
        audio.setPlaybackAllowed(true)
        audio.start()
        var completed = Set<Int>()
        for _ in players.indices {
            guard let playing = players.indices.first(where: { players[$0].starts == 1 && !completed.contains($0) }) else {
                return XCTFail("Shuffle repeated or skipped a track")
            }
            completed.insert(playing)
            audio.handleFinished(for: players[playing])
        }
        XCTAssertEqual(completed.count, players.count)
        XCTAssertEqual(players.map(\.starts), Array(repeating: 1, count: players.count))
        XCTAssertFalse(audio.isPlaying)
    }
}

@MainActor
final class FullShuffleTests: XCTestCase {
    private var settings: CanvasSettings {
        var value = CanvasSettings()
        value.queueMode = .shuffle
        value.layout = .single
        value.photoDuration = 1000
        value.shuffleEachLoop = true
        return value
    }

    private func items(_ count: Int) -> [CanvasMediaItem] {
        (0..<count).map { index in
            CanvasMediaItem(id: "apple:\(index)", source: .applePhotos, kind: .photo,
                creationDate: nil, filename: "\(index).jpg", isFavorite: false,
                pixelWidth: 100, pixelHeight: 200, albumTitle: "Album \(index % 3)",
                appleAsset: nil, localURL: nil, contentHash: nil, libraryID: "album-\(index % 3)")
        }
    }

    private func settle(_ model: PlaybackViewModel, after frame: UUID?) async {
        for _ in 0..<1000 {
            if model.displayedFrame?.id != frame || model.isRecovering { return }
            await Task.yield()
        }
        XCTFail("Playback failed to settle")
    }

    func testIncompleteShuffleCycleResumesWhenAlbumReturns() async throws {
        let all = items(2)
        var complete = false
        var value = settings
        value.repeatEnabled = false
        let model = PlaybackViewModel(settings: value,
            mediaItems: { _ in complete ? all : Array(all.prefix(1)) },
            imageLoader: { _, _ in UIImage() }, libraryIsComplete: { _ in complete })
        defer { model.stop() }
        await model.reload()
        let first = try XCTUnwrap(model.currentAsset?.id)
        XCTAssertFalse(model.next())
        await model.refreshLibrary()
        XCTAssertTrue(model.isPlaying, "Partial coverage must not complete a non-repeating slideshow")
        let heldFrame = model.displayedFrame?.id
        complete = true
        await model.refreshLibrary()
        XCTAssertEqual(model.currentAsset?.id, first, "Recovery must not interrupt the held frame")
        XCTAssertEqual(model.displayedFrame?.id, heldFrame)
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.next())
        await settle(model, after: heldFrame)
        XCTAssertNotEqual(model.currentAsset?.id, first)
        let last = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: last)
        XCTAssertEqual(model.currentAsset?.id, first)
        XCTAssertTrue(model.isPlaying)
    }

    func testOverlayEditingPreservesShuffleProgressAndCurrentFrame() async throws {
        let suite = "canvas-overlay-shuffle-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cycleStore = ShuffleCycleStore(defaults: defaults)
        var value = settings
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in self.items(1307) },
            imageLoader: { _, _ in UIImage() }, cycleStore: cycleStore)
        defer { model.stop() }
        await model.reload()
        for _ in 0..<8 {
            let frame = model.displayedFrame?.id
            XCTAssertTrue(model.next()); await settle(model, after: frame)
        }
        let cycle = cycleStore.load()
        let asset = model.currentAsset?.id
        model.setPlaybackAllowed(false)
        var layouts = OverlayLayouts()
        var portrait = OverlayOrientationLayout()
        portrait[.clock] = OverlayPlacement(x: 1, y: 0.3, alignment: .right)
        layouts.set(portrait, portrait: true)
        value.overlays.layouts = layouts
        await model.updateSettings(value)
        model.setPlaybackAllowed(true)
        XCTAssertEqual(model.currentAsset?.id, asset)
        XCTAssertEqual(cycleStore.load()?.orderedIDs, cycle?.orderedIDs)
        XCTAssertEqual(cycleStore.load()?.displayedIDs, cycle?.displayedIDs)
        XCTAssertEqual(cycleStore.load()?.lastGroupIDs, cycle?.lastGroupIDs)
        let priorFrame = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: priorFrame)
        XCTAssertFalse(cycle?.displayedIDs.contains(model.currentAsset?.id ?? "") ?? true)
    }

    func testUnavailableAlbumDoesNotRestartSmallerCycleAndRecoversAfterRelaunch() async throws {
        let suite = "canvas-partial-library-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let all = items(1307)
        var complete = false
        let provider: (CanvasSettings) -> [CanvasMediaItem] = { _ in
            complete ? all + Array(all.prefix(400)) : Array(all.prefix(7))
        }
        var model = PlaybackViewModel(settings: settings, mediaItems: provider,
            imageLoader: { _, _ in UIImage() }, cycleStore: ShuffleCycleStore(defaults: defaults),
            libraryIsComplete: { _ in complete })
        defer { model.stop() }
        await model.reload()
        var seen = Set<String>()
        for index in 0..<7 {
            XCTAssertTrue(seen.insert(try XCTUnwrap(model.currentAsset?.id)).inserted)
            if index < 6 {
                let frame = model.displayedFrame?.id
                XCTAssertTrue(model.next())
                await settle(model, after: frame)
            }
        }
        XCTAssertFalse(model.next(), "An unresolved selection is not a completed cycle")
        XCTAssertEqual(ShuffleCycleStore(defaults: defaults).load()?.displayedIDs.count, 7)
        model.setPlaybackAllowed(false)
        model.setPlaybackAllowed(true)
        await model.refreshLibrary()
        XCTAssertEqual(ShuffleCycleStore(defaults: defaults).load()?.displayedIDs.count, 7)
        model.stop()
        model = PlaybackViewModel(settings: settings, mediaItems: provider,
            imageLoader: { _, _ in UIImage() }, cycleStore: ShuffleCycleStore(defaults: defaults),
            libraryIsComplete: { _ in complete })
        await model.reload()
        XCTAssertNil(model.currentAsset, "Restart must wait, not replay the exhausted subset")
        XCTAssertEqual(ShuffleCycleStore(defaults: defaults).load()?.displayedIDs.count, 7)
        complete = true
        await model.refreshLibrary()
        XCTAssertEqual(model.queueCount, 1307)
        for index in 7..<1307 {
            XCTAssertTrue(seen.insert(try XCTUnwrap(model.currentAsset?.id)).inserted, "Repeat at \(index)")
            if index < 1306 {
                let frame = model.displayedFrame?.id
                XCTAssertTrue(model.next())
                await settle(model, after: frame)
            }
        }
        XCTAssertEqual(seen, Set(all.map(\.id)))
        let last = model.currentAsset?.id
        let frame = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: frame)
        XCTAssertNotEqual(model.currentAsset?.id, last)
    }

    func testChangingLivePhotoMotionKeepsQueueOrderAndShuffleProgress() async throws {
        let suite = "canvas-live-photo-shuffle-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cycleStore = ShuffleCycleStore(defaults: defaults)
        let live = CanvasMediaItem(id: "apple:live", source: .applePhotos, kind: .livePhoto, creationDate: nil,
            filename: "live", isFavorite: false, pixelWidth: 100, pixelHeight: 100, albumTitle: "Test",
            appleAsset: nil, localURL: nil, contentHash: nil)
        let pool = items(7) + [live]
        var value = settings
        value.filters.animateLivePhotos = false
        var reads = 0
        let model = PlaybackViewModel(settings: value, mediaItems: { config in
            reads += 1
            return pool.filter { config.filters.accepts($0.descriptor) }
        }, imageLoader: { _, _ in UIImage() }, cycleStore: cycleStore)
        defer { model.stop() }
        await model.reload()
        XCTAssertEqual(model.queueCount, 8)
        let frame = try XCTUnwrap(model.displayedFrame?.id)
        let before = try XCTUnwrap(cycleStore.load())
        let beforeReads = reads
        for motion in [true, false] {
            value.filters.animateLivePhotos = motion
            await model.updateSettings(value)
            XCTAssertEqual(model.displayedFrame?.id, frame)
            XCTAssertEqual(model.queueCount, 8)
        }
        XCTAssertEqual(reads, beforeReads, "Changing motion must not rebuild the queue")
        XCTAssertEqual(cycleStore.load()?.orderedIDs, before.orderedIDs)
        XCTAssertEqual(cycleStore.load()?.displayedIDs, before.displayedIDs)
        var seen = model.layoutAssets.map(\.id)
        while seen.count < pool.count {
            let previous = model.displayedFrame?.id
            guard model.next() else { XCTFail("Ended before every photo was shown"); return }
            await settle(model, after: previous)
            seen += model.layoutAssets.map(\.id)
        }
        XCTAssertEqual(seen, before.orderedIDs)
        XCTAssertTrue(seen.contains(live.id))
    }

    func testPhotoAddDuringPlaybackKeepsShuffleProgressAndIngestsNewItems() async throws {
        let suite = "canvas-membership-shuffle-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var pool = items(8)
        let cycleStore = ShuffleCycleStore(defaults: defaults)
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in pool },
            imageLoader: { _, _ in UIImage() }, cycleStore: cycleStore, libraryIsComplete: { _ in true })
        defer { model.stop() }
        await model.reload()
        for _ in 0..<3 {
            let frame = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: frame)
        }
        let current = try XCTUnwrap(model.currentAsset?.id)
        let displayed = cycleStore.load()?.displayedIDs
        pool = items(10)
        await model.refreshLibrary()
        XCTAssertEqual(model.currentAsset?.id, current)
        XCTAssertEqual(cycleStore.load()?.displayedIDs, displayed)
        XCTAssertEqual(model.queueCount, 10)
        let pending = Set(cycleStore.load()?.pendingIDs() ?? [])
        XCTAssertTrue(pending.contains("apple:8"))
        XCTAssertTrue(pending.contains("apple:9"))
        XCTAssertFalse(pending.contains(current))
    }

    func testTransientUnresolvedSelectionKeepsCurrentShuffleFrameWhenItemsRemain() async throws {
        let all = items(12)
        var complete = true
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in all },
            imageLoader: { _, _ in UIImage() }, libraryIsComplete: { _ in complete })
        defer { model.stop() }
        await model.reload()
        for _ in 0..<3 {
            let frame = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: frame)
        }
        let current = try XCTUnwrap(model.currentAsset?.id)
        complete = false
        await model.refreshLibrary()
        XCTAssertEqual(model.currentAsset?.id, current)
        complete = true
        await model.refreshLibrary()
        XCTAssertEqual(model.currentAsset?.id, current)
        XCTAssertTrue(model.isPlaying)
    }

    func testOver1300UniquePhotosAcrossOverlappingAlbumsAndRestart() async throws {
        let suite = "canvas-shuffle-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShuffleCycleStore(defaults: defaults)
        let all = items(1307)
        let overlapping = all + Array(all[100..<900]) + Array(all[800...])
        var value = settings
        var model = PlaybackViewModel(settings: value, mediaItems: { _ in overlapping },
                                      imageLoader: { _, _ in UIImage() }, cycleStore: store)
        defer { model.stop() }
        await model.reload()
        XCTAssertEqual(model.queueCount, 1307)
        var seen = Set<String>()
        for index in 0..<1307 {
            let id = try XCTUnwrap(model.currentAsset?.id)
            XCTAssertTrue(seen.insert(id).inserted, "Repeated \(id) at \(index)")
            if index == 503 {
                model.stop()
                // A new persistence object and model simulate process relaunch.
                model = PlaybackViewModel(settings: value, mediaItems: { _ in overlapping },
                    imageLoader: { _, _ in UIImage() }, cycleStore: ShuffleCycleStore(defaults: defaults))
                await model.reload()
            } else if index < 1306 {
                if index == 201 {
                    value.photoDuration = 2000
                    await model.updateSettings(value)
                    model.setPlaybackAllowed(false)
                    model.setPlaybackAllowed(true)
                    await model.refreshLibrary()
                }
                let old = model.displayedFrame?.id
                XCTAssertTrue(model.next())
                await settle(model, after: old)
            }
        }
        XCTAssertEqual(seen, Set(all.map(\.id)))
        let last = model.currentAsset?.id
        let old = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: old)
        XCTAssertNotEqual(model.currentAsset?.id, last)
        XCTAssertEqual(store.load()?.displayedIDs.count, 1)
    }

    func testIncompleteLibraryKeepsFailedCloudPhotosPendingAcrossRestartUntilRecovered() async throws {
        let suite = "canvas-shuffle-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let all = items(31)
        let failed = Set(all.prefix(5).map(\.id))
        var available = false
        var model = PlaybackViewModel(settings: settings, mediaItems: { _ in all }, imageLoader: { item, _ in
            available || !failed.contains(item.id) ? UIImage() : nil
        }, cycleStore: ShuffleCycleStore(defaults: defaults), libraryIsComplete: { _ in false })
        defer { model.stop() }
        await model.reload()
        var seen = Set<String>()
        for _ in 0..<26 {
            XCTAssertTrue(seen.insert(try XCTUnwrap(model.currentAsset?.id)).inserted)
            let old = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: old)
        }
        XCTAssertTrue(model.isRecovering)
        XCTAssertEqual(seen.count, 26)
        XCTAssertEqual(ShuffleCycleStore(defaults: defaults).load()?.pendingIDs().count, 5)
        model.stop()
        available = true
        model = PlaybackViewModel(settings: settings, mediaItems: { _ in all },
            imageLoader: { _, _ in UIImage() }, cycleStore: ShuffleCycleStore(defaults: defaults))
        await model.reload()
        for index in 0..<5 {
            XCTAssertTrue(seen.insert(try XCTUnwrap(model.currentAsset?.id)).inserted)
            if index < 4 {
                let old = model.displayedFrame?.id
                XCTAssertTrue(model.next())
                await settle(model, after: old)
            }
        }
        XCTAssertEqual(seen, Set(all.map(\.id)))
    }

    func testFailedCompanionIsNotConsumedAndGetsItsOwnTurn() async throws {
        var value = settings
        value.layout = .pairHorizontal
        let all = items(7)
        var requests = 0
        var failedID: String?
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all }, imageLoader: { item, _ in
            requests += 1
            if requests == 2 { failedID = item.id; return nil }
            return UIImage()
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertEqual(model.layoutAssets.count, 2, "Use the next available portrait after a failed candidate")
        XCTAssertFalse(model.layoutAssets.contains { $0.id == failedID })
        var seen = Set(model.layoutAssets.map(\.id))
        for _ in 0..<all.count {
            if seen.count >= all.count { break }
            let old = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: old)
            for asset in model.layoutAssets {
                if seen.count == all.count { break } // The second tile may open the next cycle.
                XCTAssertTrue(seen.insert(asset.id).inserted)
            }
        }
        XCTAssertEqual(seen.count, all.count)
        XCTAssertTrue(seen.contains(try XCTUnwrap(failedID)))
    }

    func testMembershipAndLayoutChangesPreserveSeenPhotos() async throws {
        var value = settings
        var all = items(20)
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        await model.reload()
        var seen = Set<String>()
        for _ in 0..<8 {
            seen.insert(try XCTUnwrap(model.currentAsset?.id))
            let old = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: old)
        }
        seen.formUnion(model.layoutAssets.map(\.id))
        let retained = model.currentAsset?.id
        all = all.filter { seen.contains($0.id) || $0.id != "apple:19" }
        all += Array(items(25).suffix(5))
        value.layout = .pairHorizontal
        value.selectedAlbums = [AlbumReference(id: "changed-selection", title: "Changed album", subtype: 0,
            estimatedCount: all.count, isSmart: false, isShared: false)]
        await model.updateSettings(value)
        XCTAssertEqual(model.currentAsset?.id, retained)
        for asset in model.layoutAssets where asset.id != retained {
            XCTAssertTrue(seen.insert(asset.id).inserted)
        }
        await model.refreshLibrary()
        for _ in 0..<all.count {
            if seen.intersection(Set(all.map(\.id))).count >= all.count { break }
            let old = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: old)
            for asset in model.layoutAssets {
                if seen.isSuperset(of: all.map(\.id)) { break } // The second tile may open the next cycle.
                XCTAssertTrue(seen.insert(asset.id).inserted)
            }
        }
        XCTAssertEqual(seen.intersection(Set(all.map(\.id))).count, all.count)
    }

    func testAuditInventorySeparatesReadableMediaFromFilteredQueue() async throws {
        let all = items(2_000)
        var value = settings
        value.filters.favoritesOnly = true
        value.selectedAlbums = [AlbumReference(id: "fixture-album", title: "Fixture album", subtype: 0,
            estimatedCount: all.count, isSmart: false, isShared: false)]
        let model = PlaybackViewModel(settings: value, mediaItems: { settings in
            settings.filters.favoritesOnly ? Array(all.prefix(627)) : all
        }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        await model.reload()
        let report = try XCTUnwrap(model.auditInventory(photosAccess: .limited))
        XCTAssertEqual(report.readableBeforeFilters, 2_000)
        XCTAssertEqual(report.eligibleBySource[PhotoSource.applePhotos.rawValue], 627)
        XCTAssertEqual(report.photosAccess, "Limited")
        XCTAssertEqual(report.albums.first?.readable, 2_000)
        XCTAssertEqual(report.albums.first?.eligible, 627)
        XCTAssertEqual(model.queueCount, 627, "An inventory check must not change the slideshow")
    }

    func testTwoThousandEligiblePhotosSettleWithoutRepeatsInOneCycle() async throws {
        var value = settings
        value.layout = .gridFour
        let all = items(2_000)
        let image = UIImage()
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all }, imageLoader: { _, _ in image })
        model.recordsPlaybackAudit = true
        defer { model.stop() }
        await model.reload()
        var audit = PlaybackAuditTrail()
        let cycleID = try XCTUnwrap(model.displayedFrame?.audit?.cycleID)
        for _ in 0..<all.count {
            let frame = try XCTUnwrap(model.displayedFrame)
            let context = try XCTUnwrap(frame.audit)
            XCTAssertEqual(context.cycleID, cycleID, "Do not start a new cycle before showing every eligible photo")
            XCTAssertEqual(context.eligible, 2_000)
            audit.record(tokens: frame.layoutAssets.map(\.id), context: context)
            if audit.latestCoverage?.observedUnique == all.count { break }
            XCTAssertTrue(model.next())
            await settle(model, after: frame.id)
        }
        XCTAssertEqual(audit.latestCoverage?.observedUnique, all.count)
        XCTAssertEqual(audit.latestCycleRepeats, 0)
        let last = try XCTUnwrap(model.displayedFrame)
        XCTAssertTrue(model.next())
        await settle(model, after: last.id)
        XCTAssertNotEqual(model.displayedFrame?.audit?.cycleID, cycleID)
    }

    func testFullGroupedCycleAndBoundaryAvoidOutgoingTiles() async throws {
        var value = settings
        value.layout = .gridFour
        let all = items(1308)
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        await model.reload()
        var seen = Set<String>()
        for _ in 0..<all.count {
            if seen.count >= all.count { break }
            for asset in model.layoutAssets { XCTAssertTrue(seen.insert(asset.id).inserted) }
            if seen.count < all.count {
                let old = model.displayedFrame?.id
                XCTAssertTrue(model.next())
                await settle(model, after: old)
            }
        }
        XCTAssertEqual(seen.count, all.count)
        let outgoing = Set(model.layoutAssets.map(\.id))
        let old = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: old)
        XCTAssertTrue(outgoing.isDisjoint(with: model.layoutAssets.map(\.id)))
    }

    func testSuspendedLoadDoesNotConsumeUnpublishedPhoto() async throws {
        let suite = "canvas-shuffle-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShuffleCycleStore(defaults: defaults)
        let all = items(10)
        var completion: CheckedContinuation<UIImage?, Never>?
        var requests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in all }, imageLoader: { _, _ in
            requests += 1
            if requests == 1 { return await withCheckedContinuation { completion = $0 } }
            return UIImage()
        }, cycleStore: store)
        defer { model.stop() }
        let initial = Task { await model.reload() }
        for _ in 0..<1000 {
            if completion != nil { break }
            await Task.yield()
        }
        let pending = try XCTUnwrap(completion)
        model.setPlaybackAllowed(false)
        pending.resume(returning: UIImage())
        await initial.value
        XCTAssertNil(model.displayedFrame)
        XCTAssertEqual(store.load()?.displayedIDs.count, 0)
        XCTAssertEqual(store.load()?.pendingIDs().count, 10)
        model.setPlaybackAllowed(true)
        await settle(model, after: nil)
        XCTAssertEqual(store.load()?.displayedIDs.count, 1)
    }

    func testSavedRepeatOffDoesNotStopShuffle() async {
        var value = settings
        value.repeatEnabled = false
        let all = items(12)
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all }, imageLoader: { _, _ in UIImage() })
        defer { model.stop() }
        await model.reload()
        for _ in 1..<all.count {
            let old = model.displayedFrame?.id
            XCTAssertTrue(model.next())
            await settle(model, after: old)
        }
        let last = model.currentAsset?.id
        let frame = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: frame)
        XCTAssertNotEqual(model.currentAsset?.id, last)
        XCTAssertTrue(model.isPlaying)
    }

    func testIncompleteLibraryFailedDestinationDoesNotBecomeForwardHistoryAfterBack() async throws {
        let all = items(4)
        var permitted = Set<String>()
        var requests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in all }, imageLoader: { item, _ in
            requests += 1
            if permitted.count < 2 { permitted.insert(item.id) }
            return permitted.contains(item.id) ? UIImage() : nil
        }, libraryIsComplete: { _ in false })
        defer { model.stop() }
        await model.reload()
        let first = model.currentAsset?.id
        var old = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: old)
        let second = model.currentAsset?.id
        XCTAssertNotEqual(first, second)
        old = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: old)
        XCTAssertTrue(model.isRecovering)
        old = model.displayedFrame?.id
        XCTAssertTrue(model.previous())
        for _ in 0..<1000 {
            if model.currentAsset?.id == first && !model.isRecovering { break }
            await Task.yield()
        }
        XCTAssertEqual(model.currentAsset?.id, first)
        old = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle(model, after: old)
        XCTAssertEqual(model.currentAsset?.id, second)
        let frameBeforeFailure = model.displayedFrame?.id
        let countBeforeFailure = requests
        XCTAssertTrue(model.next())
        await settle(model, after: frameBeforeFailure)
        XCTAssertTrue(model.isRecovering)
        XCTAssertEqual(model.displayedFrame?.id, frameBeforeFailure)
        XCTAssertEqual(requests - countBeforeFailure, 2, "Retry only the two unseen photos")
    }

    func testCompletedShuffleRestartsOnReopenEvenWithSavedRepeatOff() async throws {
        let suite = "canvas-shuffle-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let all = items(3)
        let store = ShuffleCycleStore(defaults: defaults)
        var cycle = ShuffleCycle()
        cycle.reconcile(all)
        cycle.recordDisplayed(all.map(\.id))
        cycle.recordDisplayed([all.last!.id])
        store.save(cycle)
        var value = settings
        value.repeatEnabled = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all },
            imageLoader: { _, _ in UIImage() }, cycleStore: store)
        defer { model.stop() }
        await model.reload()
        XCTAssertNotEqual(model.currentAsset?.id, all.last?.id)
        XCTAssertEqual(store.load()?.displayedIDs.count, 1)
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.next())
    }

    func testPhotoKitEnumerationHasNoFetchLimit() {
        XCTAssertEqual(PhotoLibraryService.assetFetchOptions(includeHidden: false).fetchLimit, 0)
    }
}

final class PhotoImageRequestTests: XCTestCase {
    func testCancellationBeforeRegistrationResumesAndCancelsLateRequest() async {
        let request = PhotoImageRequest()
        request.finish(.failure(CancellationError()))
        var cancellations = 0
        request.installCancellation { cancellations += 1 }
        do {
            let _: UIImage = try await withCheckedThrowingContinuation { request.install($0) }
            XCTFail("Cancelled request must throw")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(cancellations, 1)
    }

    func testLateCallbacksCannotResumeTwice() async throws {
        let request = PhotoImageRequest()
        let expected = UIImage()
        let image: UIImage = try await withCheckedThrowingContinuation {
            request.install($0)
            request.finish(.success(expected))
            request.finish(.failure(CancellationError()))
            request.finish(.success(UIImage()))
        }
        XCTAssertTrue(image === expected)
    }
}

@MainActor
final class ShuffleCycleStateTests: XCTestCase {
    private func item(_ id: String) -> CanvasMediaItem {
        CanvasMediaItem(id: id, source: .applePhotos, kind: .photo, creationDate: nil,
            filename: id, isFavorite: false, pixelWidth: 100, pixelHeight: 100,
            albumTitle: "Test", appleAsset: nil, localURL: nil, contentHash: nil)
    }

    func testBoundaryAfterRecoveryAvoidsScatteredOutgoingTilesWithoutReshuffling() {
        let all = ["a", "b", "c", "d", "e", "f"].map(item)
        let next = QueueBuilder.buildNextCycle(all, mode: .albumOrder, previousIDs: ["a", "c"])
        XCTAssertEqual(next.map(\.id), ["b", "d", "e", "f", "a", "c"])
    }

    func testRemoveAndReaddDoesNotForgetAlreadyShownIDs() {
        var cycle = ShuffleCycle()
        cycle.reconcile([item("a"), item("b"), item("c")])
        cycle.recordDisplayed(["b"])
        cycle.reconcile([item("c"), item("a"), item("d")])
        cycle.reconcile([item("b"), item("c"), item("a"), item("d")])
        XCTAssertEqual(cycle.pendingIDs(), ["a", "c", "d"])
    }

    func testEmptyProviderRefreshRetainsCoverage() {
        var cycle = ShuffleCycle()
        cycle.reconcile([item("a"), item("b")])
        cycle.recordDisplayed(["a"])
        cycle.reconcile([])
        cycle.reconcile([item("a"), item("b")])
        XCTAssertEqual(cycle.pendingIDs(), ["b"])
    }

    func testRefreshDuringRecoveryNeverReloadsAlreadyShownPhoto() async {
        var value = CanvasSettings()
        value.queueMode = .shuffle
        value.layout = .single
        value.photoDuration = 1000
        let all = [item("a"), item("b")]
        var shown: String?
        var requests: [String] = []
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in all }, imageLoader: { item, _ in
            requests.append(item.id)
            return shown == nil || shown == item.id ? UIImage() : nil
        })
        defer { model.stop() }
        await model.reload()
        shown = model.currentAsset?.id
        XCTAssertTrue(model.next())
        for _ in 0..<1000 {
            if model.isRecovering { break }
            await Task.yield()
        }
        XCTAssertTrue(model.isRecovering)
        requests = []
        await model.refreshLibrary()
        XCTAssertTrue(model.isRecovering)
        XCTAssertFalse(requests.contains(shown!))
    }
}


@MainActor
final class InitialPortraitPairingTests: XCTestCase {
    private func item(_ id: String, width: Int = 100, height: Int = 200) -> CanvasMediaItem {
        CanvasMediaItem(id: id, source: .applePhotos, kind: .photo, creationDate: nil,
            filename: "\(id).jpg", isFavorite: false, pixelWidth: width, pixelHeight: height,
            albumTitle: "Disposable", appleAsset: nil, localURL: nil, contentHash: nil)
    }
    private func image(_ size: CGSize = CGSize(width: 100, height: 200)) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(origin: .zero, size: size))
        }
    }
    private var settings: CanvasSettings {
        var value = CanvasSettings(); value.layout = .automatic; value.queueMode = .albumOrder
        value.photoDuration = 100; value.repeatEnabled = false
        return value
    }
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Playback did not settle")
    }

    func testTerminalDegradedCropCannotOverrideKnownPortraitButFinalEditCan() async {
        let loader = AssetImageLoader()
        let wide = image(CGSize(width: 200, height: 100))
        let fallback = await loader.image(forKey: "edited", expectedOrientation: .portrait) {
            PhotoImageResult(image: wide, isDegraded: true)
        }
        XCTAssertNil(fallback)
        let final = await loader.image(forKey: "edited", expectedOrientation: .portrait) {
            PhotoImageResult(image: wide, isDegraded: false)
        }
        XCTAssertTrue(final === wide)
    }

    func testLocalCurrentAspectFindsEditedPartnerAndRejectsFalsePortraitWithoutConsumingIt() async {
        let assets = [item("first"), item("actuallyWide"), item("wide", width: 200, height: 100),
                      item("edited", width: 200, height: 100)]
        let tall = image(), wide = image(CGSize(width: 200, height: 100))
        var probes: [String] = []
        var loads: [String] = []
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in assets },
            imageLoader: { item, _ in
                loads.append(item.id)
                return ["first", "edited"].contains(item.id) ? tall : wide
            }, localAspectProbe: { item in
                probes.append(item.id)
                return item.id == "edited" ? tall.size : wide.size
            })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertEqual(model.layoutAssets.map(\.id), ["first", "edited"])
        XCTAssertEqual(probes, ["wide", "edited"])
        XCTAssertEqual(loads, ["first", "actuallyWide", "edited"])
        for id in ["actuallyWide", "wide"] {
            XCTAssertTrue(model.next())
            await settle { model.currentAsset?.id == id }
            XCTAssertEqual(model.layoutAssets.map(\.id), [id])
        }
        XCTAssertFalse(model.next())
    }

    func testSlowUnavailablePartnerContinuesWithoutPublishingSolo() async {
        let assets = [item("first"), item("slow"), item("wide", width: 200, height: 100), item("last")]
        let tall = image()
        var requests: [String] = []
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in assets }, imageLoader: { item, _ in
            requests.append(item.id)
            if item.id == "slow" {
                try? await Task.sleep(for: .milliseconds(80))
                return nil
            }
            return tall
        }, shuffleTailTimeout: .milliseconds(25))
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        await settle { model.layoutAssets.map(\.id) == ["first", "last"] }
        XCTAssertEqual(requests, ["first", "slow", "last"])
        XCTAssertTrue(model.currentImage === tall)
    }

    func testOnePortraitExplainsUnavailableAndNeverPairsWithItself() async {
        let only = item("only")
        let tall = image()
        var loads = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in [only] },
            imageLoader: { _, _ in loads += 1; return tall })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertNil(model.displayedFrame)
        XCTAssertTrue(model.errorMessage?.contains("two different portraits") == true)
        XCTAssertEqual(loads, 1)
        XCTAssertFalse(model.next())
    }

    func testReversingDuringPartnerLoadRejectsLatePairAndRetriesSameRoute() async {
        let assets = [item("wide", width: 200, height: 100), item("a"), item("gap", width: 200, height: 100), item("b")]
        let tall = image(), wide = image(CGSize(width: 200, height: 100))
        var blocked = true
        var late: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in assets }, imageLoader: { item, _ in
            if item.id == "b" && blocked { return await withCheckedContinuation { late = $0 } }
            return item.pixelWidth > item.pixelHeight ? wide : tall
        })
        defer { late?.resume(returning: nil); model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        let first = model.displayedFrame?.id
        XCTAssertTrue(model.next())
        await settle { late != nil }
        XCTAssertEqual(model.displayedFrame?.id, first)
        XCTAssertFalse(model.next())
        XCTAssertTrue(model.previous())
        await settle { model.displayedFrame?.id != first }
        blocked = false
        XCTAssertTrue(model.next())
        await settle { model.layoutAssets.map(\.id) == ["a", "b"] }
        let pair = model.displayedFrame?.id
        late?.resume(returning: wide)
        late = nil
        await Task.yield()
        XCTAssertEqual(model.displayedFrame?.id, pair)
        XCTAssertTrue(model.next())
        await settle { model.currentAsset?.id == "gap" }
        XCTAssertFalse(model.next())
    }

    func testConflictingDegradedThumbnailHoldsVisibleSlideUntilCurrentRendition() async {
        let items = [item("wide", width: 200, height: 100), item("portrait"), item("partner")]
        let wide = image(CGSize(width: 200, height: 100)), portrait = image()
        let thumbnail = image(CGSize(width: 60, height: 60))
        var finish: CheckedContinuation<UIImage?, Never>?
        var published: [UIImage] = []
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items },
            previewImageLoader: { item, _, preview in
                if item.id == "wide" { return wide }
                if item.id == "partner" { return portrait }
                preview(thumbnail)
                return await withCheckedContinuation { finish = $0 }
            })
        let subscription = model.$displayedFrame.compactMap { $0?.image }.sink { published.append($0) }
        defer { subscription.cancel(); model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertTrue(model.next())
        await settle { finish != nil }
        XCTAssertTrue(model.currentImage === wide)
        finish?.resume(returning: portrait)
        await settle { model.currentImage === portrait }
        XCTAssertFalse(published.contains { $0 === thumbnail })
    }

    func testLateWidePreviewCannotReclassifyFinalPortraitWhileCompanionLoads() async {
        let items = [item("wide", width: 200, height: 100), item("a", width: 200, height: 100), item("b")]
        let wide = image(CGSize(width: 200, height: 100)), portrait = image()
        var late: ((UIImage) -> Void)?
        var companion: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items },
            imageLoader: { _, _ in await withCheckedContinuation { companion = $0 } },
            previewImageLoader: { item, _, preview in
                if item.id == "wide" { return wide }
                late = preview
                return portrait
            })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertTrue(model.navigateByDisplayedGroup(direction: 1, gestureDirection: 1))
        await settle { companion != nil }
        late?(wide)
        await Task.yield()
        XCTAssertEqual(model.currentAsset?.id, "wide")
        companion?.resume(returning: portrait)
        await settle { model.currentAsset?.id == "a" }
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        XCTAssertTrue(model.currentImage === portrait)
    }

    func testFirstPublishedFrameIncludesPairEvenWhenPrimaryPreviewArrivesEarly() async {
        let items = [item("portrait-a"), item("portrait-b"), item("landscape", width: 200, height: 100)]
        let portrait = image()
        var release: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items },
            imageLoader: { _, _ in portrait }, previewImageLoader: { _, _, preview in
                preview(portrait)
                return await withCheckedContinuation { release = $0 }
            })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        var groups: [[String]] = []
        let observation = model.$displayedFrame.compactMap { $0 }.sink { groups.append($0.layoutAssets.map(\.id)) }
        defer { observation.cancel() }
        let loading = Task { await model.reload() }
        await settle { release != nil }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(groups.isEmpty || groups.allSatisfy { $0 == ["portrait-a", "portrait-b"] }, "A portrait preview must never be published as a cropped single before its pair")
        release?.resume(returning: portrait)
        await loading.value
        XCTAssertEqual(groups.first, ["portrait-a", "portrait-b"])
        XCTAssertEqual(model.layoutAssets.map(\.id), ["portrait-a", "portrait-b"])
    }

    func testUnknownDimensionsUseDecodedImagesOnVeryFirstRenderAndBack() async {
        let items = [item("portrait-a", width: 0, height: 0), item("portrait-b", width: 0, height: 0), item("landscape", width: 200, height: 100)]
        let portrait = image(), landscape = image(CGSize(width: 200, height: 100))
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { item, _ in
            try? await Task.sleep(for: .milliseconds(10))
            return item.id == "landscape" ? landscape : portrait
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        var groups: [[String]] = []
        let observation = model.$displayedFrame.compactMap { $0 }.sink { groups.append($0.layoutAssets.map(\.id)) }
        defer { observation.cancel() }
        await model.reload()
        XCTAssertEqual(groups.first, ["portrait-a", "portrait-b"])
        XCTAssertTrue(model.next()); await settle { model.currentAsset?.id == "landscape" }
        XCTAssertEqual(model.layoutAssets.count, 1, "Landscape remains a deliberate single")
        XCTAssertTrue(model.previous()); await settle { model.currentAsset?.id == "portrait-a" }
        XCTAssertEqual(model.layoutAssets.map(\.id), ["portrait-a", "portrait-b"])
    }

    func testSlowPartnerHoldsCompleteSlideThenAdvancesAndRejectsLateDelivery() async {
        for manual in [true, false] {
            var value = settings
            value.photoDuration = manual ? 100 : 1
            let items = [item("start", width: 200, height: 100), item("a"), item("b"),
                         item("wide", width: 200, height: 100)]
            let portrait = image(), partner = image(CGSize(width: 120, height: 200))
            let wide = image(CGSize(width: 200, height: 100))
            var release: CheckedContinuation<UIImage?, Never>?
            var available = false
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
                if item.id == "a" { return portrait }
                if item.id != "b" { return wide }
                if available { return partner }
                return await withCheckedContinuation { release = $0 }
            }, shuffleTailTimeout: .milliseconds(150))
            defer { release?.resume(returning: partner); model.stop() }
            model.updateCanvasSize(CGSize(width: 1366, height: 1024))
            await model.reload()
            let visit = model.displayedFrame?.id
            if manual { model.prepareSwipe(1); model.finishSwipe(1) }
            for _ in 0..<300 where release == nil { try? await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNotNil(release)
            XCTAssertEqual(model.displayedFrame?.id, visit)
            await settle { model.currentAsset?.id == "wide" }
            XCTAssertEqual(model.displayedFrame?.gestureDirection, manual ? 1 : 0)
            model.togglePlaying()
            available = true
            release?.resume(returning: partner)
            release = nil
            await Task.yield()
            XCTAssertTrue(model.currentImage === wide)
            XCTAssertTrue(model.next())
            await settle { model.layoutAssets.map(\.id) == ["a", "b"] }
            XCTAssertTrue(model.layoutImages.last === partner)
        }
    }

    func testStalledMetadataDoesNotHoldAutoplayOrRelabelNextPhoto() async {
        var value = settings
        value.photoDuration = 1
        let items = [item("a"), item("b"), item("wide", width: 200, height: 100)]
        let portrait = image(), wide = image(CGSize(width: 200, height: 100))
        var release: CheckedContinuation<(caption: String?, placeName: String?), Never>?
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items },
            imageLoader: { item, _ in item.id == "wide" ? wide : portrait },
            overlayMetadataLoader: { item in
                if item.id == "a" { return await withCheckedContinuation { release = $0 } }
                return ("Wide", nil)
            })
        defer { release?.resume(returning: (nil, nil)); model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        let loading = Task { await model.reload() }
        await settle { release != nil }
        for _ in 0..<300 where model.overlayCaption != "Wide" {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.currentImage === wide)
        release?.resume(returning: ("Old", nil))
        release = nil
        await loading.value
        await Task.yield()
        XCTAssertEqual(model.overlayCaption, "Wide")
    }

    func testTemporarilyMissingCompanionRecoversWithoutPublishingPartialFrame() async {
        let items = [item("portrait-a"), item("portrait-b")]
        let portrait = image()
        var available = false, primaryRequests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "portrait-a" { primaryRequests += 1 }
            return item.id == "portrait-b" && !available ? nil : portrait
        }, recoveryDelay: .milliseconds(30))
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertNil(model.displayedFrame)
        XCTAssertTrue(model.isRecovering)
        available = true
        await settle { model.layoutAssets.count == 2 }
        XCTAssertEqual(model.layoutAssets.map(\.id), ["portrait-a", "portrait-b"])
        XCTAssertEqual(primaryRequests, 2)
        XCTAssertNil(model.errorMessage)
    }
    func testLateCompanionMetadataRepairsSameFrameWithoutReconnection() async {
        var items = [item("a")]
        let portrait = image(), wide = image(CGSize(width: 200, height: 100)); var primaryRequests = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "a" { primaryRequests += 1 }; return item.id == "landscape" ? wide : portrait
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload(); XCTAssertNil(model.displayedFrame)
        items += [item("b"), item("landscape", width: 200, height: 100)]
        await model.refreshLibrary()
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        XCTAssertEqual(primaryRequests, 2)
        XCTAssertTrue(model.next()); await settle { model.currentAsset?.id == "landscape" }
        XCTAssertTrue(model.previous()); await settle { model.currentAsset?.id == "a" }
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"], "Swiping back must not be needed to discover this same pair")
    }

    func testDeliberateSingleDoesNotProbeOrPairUnknownPortraits() async {
        var value = settings; value.layout = .single
        let items = [item("a", width: 0, height: 0), item("b", width: 0, height: 0)]
        let portrait = image(); var requests: [String] = []
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in
            requests.append(item.id); return portrait
        })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024)); await model.reload()
        XCTAssertEqual(requests, ["a"]); XCTAssertEqual(model.layoutAssets.map(\.id), ["a"])
        XCTAssertFalse(model.displayedFrame?.preservesIncompletePair ?? true)
    }

    func testCompanionRetryRespectsPauseAndCannotReplaceNavigatedFrame() async {
        let items = [item("a"), item("b"), item("landscape", width: 200, height: 100)]
        let portrait = image(), landscape = image(CGSize(width: 200, height: 100))
        var attempts = 0, available = false
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "b" { attempts += 1; return available ? portrait : nil }
            return item.id == "landscape" ? landscape : portrait
        }, recoveryDelay: .milliseconds(30))
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024)); await model.reload()
        XCTAssertEqual(model.currentAsset?.id, "landscape")
        model.togglePlaying(); try? await Task.sleep(for: .milliseconds(80)); XCTAssertEqual(attempts, 1)
        available = true
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.layoutAssets.map(\.id), ["landscape"])
        XCTAssertEqual(attempts, 1)
    }

    func testAutomaticAdvanceUsesDecodedPairAsAWhole() async {
        var value = settings; value.photoDuration = 1
        let items = [item("a", width: 0, height: 0), item("b", width: 0, height: 0), item("landscape", width: 200, height: 100)]
        let portrait = image(), landscape = image(CGSize(width: 200, height: 100))
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in items }, imageLoader: { item, _ in item.id == "landscape" ? landscape : portrait })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024)); await model.reload()
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        for _ in 0..<300 where model.currentAsset?.id != "landscape" { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.currentAsset?.id, "landscape")
    }
    func testFrequentLibraryRefreshesDoNotPostponeCompanionRecovery() async {
        let items = [item("a"), item("b")]; let portrait = image()
        var available = false, attempts = 0
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in items }, imageLoader: { item, _ in
            if item.id == "b" { attempts += 1; return available ? portrait : nil }; return portrait
        }, recoveryDelay: .milliseconds(60))
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024)); await model.reload()
        available = true
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(20)); await model.refreshLibrary()
        }
        XCTAssertGreaterThanOrEqual(attempts, 2, "Refresh notifications must not perpetually push back the retry deadline")
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        XCTAssertFalse(model.displayedFrame?.preservesIncompletePair ?? true)
    }
}


@MainActor
final class StableNavigationTests: XCTestCase {
    private func items(_ count: Int) -> [CanvasMediaItem] {
        (0..<count).map { CanvasMediaItem(id: "route-\($0)", source: .applePhotos, kind: .photo,
            creationDate: nil, filename: "\($0).jpg", isFavorite: false, pixelWidth: 200, pixelHeight: 100,
            albumTitle: "Route", appleAsset: nil, localURL: nil, contentHash: nil) }
    }

    private func configuration(shuffle: Bool = true) -> CanvasSettings {
        var value = CanvasSettings()
        value.queueMode = shuffle ? .shuffle : .albumOrder
        value.layout = .single
        value.photoDuration = 1000
        value.repeatEnabled = true
        value.shuffleEachLoop = true
        return value
    }

    private func seededStore(_ items: [CanvasMediaItem]) -> ShuffleCycleStore {
        let suite = "canvas-route-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ShuffleCycleStore(defaults: defaults)
        store.save(ShuffleCycle(orderedIDs: items.map(\.id)))
        return store
    }

    private func wait(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Navigation did not settle", file: file, line: line)
    }

    private func step(_ model: PlaybackViewModel, _ direction: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let frame = model.displayedFrame?.id
        XCTAssertTrue(model.navigateByDisplayedGroup(direction: direction), file: file, line: line)
        await wait({ model.displayedFrame?.id != frame || model.isRecovering }, file: file, line: line)
    }

    private func coloredImages(_ assets: [CanvasMediaItem]) -> [String: UIImage] {
        Dictionary(uniqueKeysWithValues: assets.enumerated().map { index, item in
            let size = CGSize(width: item.pixelWidth, height: item.pixelHeight)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                UIColor(hue: CGFloat(index) / CGFloat(assets.count), saturation: 1, brightness: 1, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            return (item.id, image)
        })
    }

    func testManualAndTimedShuffleWrapPublishEntireNewOrderAndReplaySeam() async throws {
        for manual in [true, false] {
            let assets = items(8), store = seededStore(assets)
            let images = coloredImages(assets)
            var value = configuration()
            value.repeatEnabled = false
            value.shuffleEachLoop = false
            var seeds = 0
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
                imageLoader: { item, _ in images[item.id] }, shuffleSeed: { seeds += 1; return 73 }, cycleStore: store)
            defer { model.stop() }
            await model.reload()
            let first = assets.map(\.id)
            for (index, id) in first.enumerated() {
                if index > 0 { await step(model, 1) }
                XCTAssertTrue(model.currentImage === images[id])
            }
            let end = model.displayedFrame?.id
            if manual {
                model.prepareSwipe(1)
                await wait { model.swipeFrame != nil }
                XCTAssertEqual(store.load()?.displayedIDs, Set(first))
                model.finishSwipe(1)
            } else {
                value.photoDuration = 1
                await model.updateSettings(value)
                await wait { model.displayedFrame?.id != end }
                model.togglePlaying()
            }
            XCTAssertEqual(model.displayedFrame?.gestureDirection, manual ? 1 : 0)
            let second = try XCTUnwrap(store.load()?.orderedIDs)
            let expected = QueueBuilder.buildNextCycle(assets, mode: .shuffle, previousIDs: [first.last!], shuffleSeed: 73)
            XCTAssertEqual(second, expected.map(\.id))
            XCTAssertNotEqual(second, first)
            XCTAssertNotEqual(second.first, first.last)
            XCTAssertEqual(Set(second), Set(first))
            XCTAssertEqual(second.count, first.count)
            XCTAssertTrue(model.currentImage === images[second[0]])
            await step(model, -1)
            XCTAssertTrue(model.currentImage === images[first.last!])
            await step(model, 1)
            XCTAssertTrue(model.currentImage === images[second[0]])
            for (index, id) in second.enumerated() {
                if index > 0 { await step(model, 1) }
                XCTAssertTrue(model.currentImage === images[id])
                XCTAssertEqual(store.load()?.displayedIDs, Set(second.prefix(index + 1)))
            }
            XCTAssertEqual(seeds, 1)
        }
    }

    func testStalledFinalPhotoYieldsToPlayableCycleAndLateResultCannotReplaceIt() async throws {
        for manual in [true, false] {
            let assets = items(4), store = seededStore(assets)
            let images = coloredImages(assets)
            let missing = assets.last!.id
            var late: CheckedContinuation<UIImage?, Never>?
            var latePreview: ((UIImage) -> Void)?
            var available = false
            var value = configuration()
            value.repeatEnabled = false
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets }, previewImageLoader: { item, _, preview in
                if item.id == missing && !available {
                    latePreview = preview
                    return await withCheckedContinuation { late = $0 }
                }
                return images[item.id]
            }, shuffleTailTimeout: .milliseconds(60), shuffleSeed: { 42 }, cycleStore: store)
            defer { late?.resume(returning: nil); model.stop() }
            await model.reload()
            await step(model, 1)
            await step(model, 1)
            let outgoing = model.displayedFrame
            if manual {
                model.prepareSwipe(1)
                model.finishSwipe(1)
            } else {
                value.photoDuration = 1
                await model.updateSettings(value)
            }
            await wait { late != nil }
            await wait { model.displayedFrame?.id != outgoing?.id }
            if model.isPlaying { model.togglePlaying() }
            let first = try XCTUnwrap(model.currentAsset?.id)
            XCTAssertNotEqual(first, outgoing?.asset.id)
            XCTAssertNotEqual(first, missing)
            XCTAssertTrue(model.currentImage === images[first])
            XCTAssertEqual(store.load()?.displayedIDs, [first])
            XCTAssertTrue(store.load()?.pendingIDs().contains(missing) == true)
            available = true
            latePreview?(try XCTUnwrap(images[missing]))
            late?.resume(returning: images[missing])
            late = nil
            try? await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(model.currentImage === images[first])
            var seen = Set([first])
            for _ in 1..<assets.count {
                await step(model, 1)
                let id = try XCTUnwrap(model.currentAsset?.id)
                XCTAssertTrue(seen.insert(id).inserted)
                XCTAssertTrue(model.currentImage === images[id])
            }
            XCTAssertEqual(seen, Set(assets.map(\.id)))
        }
    }

    func testOddTailBorrowsOnceAndPreservesEntireFreshOrderAcrossCancelRotationAndRestart() async throws {
        let assets = interleavedItems().filter { $0.kind != .video && !$0.id.hasPrefix("wide") }
        let images = coloredImages(assets), store = seededStore(assets)
        var value = configuration()
        value.layout = .automatic
        value.filters.animateLivePhotos = false
        let landscape = CGSize(width: 1366, height: 1024)
        func makePlayer() -> PlaybackViewModel {
            let player = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
                imageLoader: { item, _ in images[item.id] }, shuffleSeed: { 73 }, cycleStore: store)
            player.recordsPlaybackAudit = true
            player.updateCanvasSize(landscape)
            return player
        }
        let model = makePlayer()
        defer { model.stop() }
        await model.reload()
        await step(model, 1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["c", "d"])
        let outgoingCycle = try XCTUnwrap(store.load()?.playbackAuditID)
        model.prepareSwipe(1)
        await wait { model.swipeFrame != nil }
        model.cancelSwipe()
        XCTAssertEqual(store.load()?.pendingIDs(), ["odd"])
        XCTAssertEqual(store.load()?.orderedIDs, assets.map(\.id))
        await step(model, 1)
        let pair = model.layoutAssets.map(\.id)
        let next = try XCTUnwrap(store.load())
        XCTAssertNotEqual(next.orderedIDs, assets.map(\.id))
        XCTAssertEqual(Set(next.orderedIDs), Set(assets.map(\.id)))
        let borrowed = try XCTUnwrap(next.orderedIDs.first { ["a", "b"].contains($0) })
        XCTAssertEqual(pair, ["odd", borrowed])
        XCTAssertEqual(Set(pair).count, 2)
        XCTAssertEqual(next.displayedIDs, [borrowed])
        XCTAssertEqual(model.displayedFrame?.outgoingAudit?.cycleID, outgoingCycle)
        XCTAssertEqual(model.displayedFrame?.audit?.cycleID, next.playbackAuditID)
        XCTAssertNotEqual(outgoingCycle, next.playbackAuditID)
        for (id, image) in zip(pair, model.layoutImages) { XCTAssertTrue(image === images[id]) }
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await wait { model.layoutAssets.count == 1 }
        model.updateCanvasSize(landscape)
        await wait { model.layoutAssets.map(\.id) == pair }
        await step(model, -1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["c", "d"])
        await step(model, 1)
        XCTAssertEqual(model.layoutAssets.map(\.id), pair)
        XCTAssertEqual(store.load()?.pendingIDs(), next.orderedIDs.filter { $0 != borrowed })
        model.stop()

        let resumed = makePlayer()
        defer { resumed.stop() }
        await resumed.reload()
        var observed = [pair.last!]
        for index in 0..<2 {
            if index > 0 { await step(resumed, 1) }
            XCTAssertEqual(resumed.layoutImages.count, 2)
            for (asset, image) in zip(resumed.layoutAssets, resumed.layoutImages) {
                XCTAssertTrue(image === images[asset.id])
                observed.append(asset.id)
            }
        }
        XCTAssertEqual(observed, [borrowed] + next.orderedIDs.filter { $0 != borrowed })
        XCTAssertEqual(store.load()?.pendingIDs(), [])
    }

    func testStalledOrReorientedBorrowUsesDistinctAlternativeAndRejectsLateResult() async throws {
        for stalled in [false, true] {
            let assets = interleavedItems().filter { $0.kind != .video && !$0.id.hasPrefix("wide") }
            let images = coloredImages(assets), store = seededStore(assets)
            let wide = try XCTUnwrap(coloredImages(interleavedItems())["wide"])
            var value = configuration()
            value.layout = .automatic
            var testingBoundary = false
            var rejected: String?
            var release: CheckedContinuation<UIImage?, Never>?
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets }, imageLoader: { item, _ in
                if testingBoundary, item.id != "odd", rejected == nil {
                    rejected = item.id
                    if stalled { return await withCheckedContinuation { release = $0 } }
                    return wide
                }
                return images[item.id]
            }, shuffleTailTimeout: .milliseconds(60), shuffleSeed: { 73 }, cycleStore: store)
            defer { release?.resume(returning: nil); model.stop() }
            model.updateCanvasSize(CGSize(width: 1366, height: 1024))
            var groups: [[String]] = []
            let observer = model.$displayedFrame.compactMap { $0 }.sink { groups.append($0.layoutAssets.map(\.id)) }
            defer { observer.cancel() }
            await model.reload()
            await step(model, 1)
            testingBoundary = true
            await step(model, 1)
            let skipped = try XCTUnwrap(rejected)
            let pair = model.layoutAssets.map(\.id)
            XCTAssertEqual(pair.first, "odd")
            XCTAssertEqual(Set(pair).count, 2)
            XCTAssertFalse(pair.contains(skipped))
            XCTAssertTrue(groups.allSatisfy { Set($0).count == 2 })
            XCTAssertEqual(store.load()?.displayedIDs, Set(pair.suffix(1)))
            XCTAssertTrue(store.load()?.pendingIDs().contains(skipped) == true)
            let visit = model.displayedFrame?.id
            release?.resume(returning: wide)
            release = nil
            await Task.yield()
            XCTAssertEqual(model.displayedFrame?.id, visit)
            for (id, image) in zip(pair, model.layoutImages) { XCTAssertTrue(image === images[id]) }
            await step(model, 1)
            var remaining = Set<String>()
            for index in 0..<2 {
                if index > 0 { await step(model, 1) }
                for (item, image) in zip(model.layoutAssets, model.layoutImages) {
                    XCTAssertNotEqual(item.id, pair.last)
                    XCTAssertTrue(remaining.insert(item.id).inserted)
                    XCTAssertTrue(image === images[item.id])
                }
            }
            XCTAssertTrue(remaining.contains(skipped))
        }
    }

    func testNonRepeatingOddTailKeepsLastPairAndReleasesSwipe() async {
        let assets = interleavedItems().filter { ["a", "b", "odd"].contains($0.id) }
        let images = coloredImages(assets)
        var value = configuration(shuffle: false)
        value.layout = .automatic
        value.repeatEnabled = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets }, imageLoader: { item, _ in images[item.id] })
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        let visit = model.displayedFrame?.id
        model.prepareSwipe(1)
        model.finishSwipe(1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(model.swipeFrame)
        XCTAssertEqual(model.displayedFrame?.id, visit)
        XCTAssertTrue(model.next())
        await wait { !model.isPlaying }
        XCTAssertEqual(model.displayedFrame?.id, visit)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
    }

    func testFailedFinalPartnerHoldsLandscapeUntilPairRecovers() async throws {
        let assets = interleavedItems().filter { ["wide", "c", "d"].contains($0.id) }
        let store = seededStore(assets), images = coloredImages(assets)
        var available = false
        var value = configuration()
        value.layout = .automatic
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { item, _ in item.id == "d" && !available ? nil : images[item.id] },
            recoveryDelay: .milliseconds(60), shuffleSeed: { 73 }, cycleStore: store)
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        let held = model.displayedFrame?.id
        await step(model, 1)
        XCTAssertEqual(model.displayedFrame?.id, held)
        XCTAssertTrue(model.currentImage === images["wide"])
        XCTAssertEqual(store.load()?.pendingIDs(), ["c", "d"])
        available = true
        await wait { model.layoutAssets.map(\.id) == ["c", "d"] }
        XCTAssertEqual(store.load()?.pendingIDs(), [])
        await step(model, -1)
        XCTAssertTrue(model.currentImage === images["wide"])
        await step(model, 1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["c", "d"])
        XCTAssertTrue(model.layoutImages.last === images["d"])
    }

    func testCompletedCheckpointStartsFreshWhenSameAlbumsFinishResolving() async {
        let assets = items(4), store = seededStore(assets), images = coloredImages(assets)
        var cycle = ShuffleCycle(orderedIDs: assets.map(\.id))
        for asset in assets { cycle.recordDisplayed([asset.id]) }
        store.save(cycle)
        var complete = false
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { item, _ in images[item.id] }, shuffleSeed: { 73 }, cycleStore: store,
            libraryIsComplete: { _ in complete })
        defer { model.stop() }
        await model.reload()
        XCTAssertNil(model.displayedFrame)
        XCTAssertEqual(store.load()?.displayedIDs.count, assets.count)
        complete = true
        await model.refreshLibrary()
        let first = model.currentAsset?.id ?? ""
        XCTAssertNotEqual(first, assets.last?.id)
        XCTAssertNotNil(model.currentImage)
        XCTAssertTrue(model.currentImage === images[first])
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(store.load()?.displayedIDs, [first])
    }

    func testReopenWithOnlyUnavailableTailFindsPlayablePhotoWithoutCountingFailure() async {
        let assets = items(4), store = seededStore(assets), images = coloredImages(assets)
        var cycle = ShuffleCycle(orderedIDs: assets.map(\.id))
        for item in assets.dropLast() { cycle.recordDisplayed([item.id]) }
        store.save(cycle)
        let failed = assets.last!.id
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { item, _ in item.id == failed ? nil : images[item.id] },
            shuffleSeed: { 73 }, cycleStore: store)
        defer { model.stop() }
        await model.reload()
        let id = model.currentAsset?.id ?? ""
        XCTAssertFalse(id.isEmpty)
        XCTAssertNotEqual(id, failed)
        XCTAssertTrue(model.currentImage === images[id])
        XCTAssertEqual(store.load()?.displayedIDs, [id])
        XCTAssertTrue(store.load()?.pendingIDs().contains(failed) == true)
    }

    func testInteractiveShuffleOnlyConsumesPromotedVisitsAndRetracesAcrossWrap() async throws {
        let assets = items(4)
        let store = seededStore([assets[2], assets[0], assets[3], assets[1]])
        var loads = 0
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { _, _ in loads += 1; return UIImage() }, cycleStore: store)
        defer { model.stop() }
        model.recordsPlaybackAudit = true
        await model.reload()
        let first = model.displayedFrame?.id
        model.prepareSwipe(1)
        await wait { model.swipeFrame != nil }
        XCTAssertEqual(model.swipeFrame?.asset.id, "route-0")
        XCTAssertEqual(model.displayedFrame?.id, first)
        XCTAssertEqual(store.load()?.displayedIDs, ["route-2"])
        model.cancelDrag()
        XCTAssertNil(model.swipeFrame)
        XCTAssertEqual(model.displayedFrame?.id, first)
        XCTAssertEqual(store.load()?.displayedIDs, ["route-2"])
        func swipe(_ direction: Int) async throws -> String {
            model.prepareSwipe(direction)
            await wait { model.swipeFrame != nil }
            let prepared = try XCTUnwrap(model.swipeFrame)
            let count = loads
            model.finishSwipe(direction)
            XCTAssertEqual(model.displayedFrame?.id, prepared.id)
            XCTAssertEqual(loads, count)
            XCTAssertNil(model.swipeFrame)
            return prepared.asset.id
        }
        var route = ["route-2"]
        for _ in 0..<5 { route.append(try await swipe(1)) }
        XCTAssertEqual(Array(route.prefix(4)), ["route-2", "route-0", "route-3", "route-1"])
        let seen = store.load()?.displayedIDs
        for expected in route.dropLast().reversed() {
            let actual = try await swipe(-1)
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(model.displayedFrame?.audit?.kind, .history)
        }
        for expected in route.dropFirst() {
            let actual = try await swipe(1)
            XCTAssertEqual(actual, expected)
        }
        XCTAssertEqual(store.load()?.displayedIDs, seen)
    }

    func testInteractiveReverseDiscardsLateLoadAndCancelResumesElapsedTime() async {
        let assets = items(3)
        var delayed: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: configuration(shuffle: false), mediaItems: { _ in assets },
            imageLoader: { item, _ in
                if item.id == "route-1" { return await withCheckedContinuation { delayed = $0 } }
                return UIImage()
            })
        defer { model.stop() }
        await model.reload()
        await wait { model.elapsed > 0 }
        let elapsed = model.elapsed, first = model.displayedFrame?.id
        model.prepareSwipe(1)
        await wait { delayed != nil }
        model.finishSwipe(1)
        model.cancelDrag() // A subsequent short drag must leave the released request intact.
        try? await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(model.elapsed, elapsed)
        model.finishSwipe(-1)
        delayed?.resume(returning: UIImage())
        await wait { model.elapsed > elapsed }
        XCTAssertEqual(model.displayedFrame?.id, first)
        XCTAssertNil(model.swipeFrame)
        model.togglePlaying()
        model.prepareSwipe(-1)
        await wait { model.swipeFrame != nil }
        model.cancelDrag()
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.displayedFrame?.id, first)
    }

    func testLibraryRefreshWhileBackPreservesForwardRouteAndSeenSet() async {
        var assets = items(5)
        let store = seededStore(assets)
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: store)
        defer { model.stop() }
        await model.reload()
        await step(model, 1)
        await step(model, -1)
        XCTAssertEqual(model.currentAsset?.id, "route-0")
        let seen = store.load()?.displayedIDs
        assets += items(6).suffix(1)
        await model.refreshLibrary()
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "route-1", "Addition/refresh must not discard the saved forward destination")
        XCTAssertEqual(store.load()?.displayedIDs, seen, "Replaying history must not consume unseen photos")
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "route-2")
    }

    func testBackAtSessionStartThenForwardReturnsOriginalSlide() async {
        for shuffle in [false, true] {
            let assets = items(4)
            let model = PlaybackViewModel(settings: configuration(shuffle: shuffle), mediaItems: { _ in assets },
                imageLoader: { _, _ in UIImage() }, cycleStore: seededStore(assets))
            await model.reload()
            let first = model.currentAsset?.id
            await step(model, -1)
            XCTAssertEqual(model.currentAsset?.id, "route-3")
            await step(model, 1)
            XCTAssertEqual(model.currentAsset?.id, first, "Forward must undo Back at the first session boundary")
            model.stop()
        }
    }

    func testVisibleSlideEntersHistoryBeforeSlowOverlayMetadataCompletes() async {
        let assets = items(4)
        var release: CheckedContinuation<(caption: String?, placeName: String?), Never>?
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, overlayMetadataLoader: { item in
                if item.id == "route-1", release == nil { return await withCheckedContinuation { release = $0 } }
                return (nil, nil)
            }, cycleStore: seededStore(assets))
        defer { release?.resume(returning: (nil, nil)); model.stop() }
        await model.reload()
        await step(model, 1)
        await wait { release != nil }
        await step(model, -1)
        XCTAssertEqual(model.currentAsset?.id, "route-0", "A visible B must already have A in its route")
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "route-1", "Forward must replay visible B even if its metadata never finished")
        release?.resume(returning: (nil, nil)); release = nil
    }

    func testRapidReverseCancelsUnpublishedDestinationWithoutSkippingVisibleSlide() async {
        let assets = items(5)
        var blocked = true
        var continuations: [CheckedContinuation<UIImage?, Never>] = []
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets }, imageLoader: { item, _ in
            if item.id == "route-2", blocked { return await withCheckedContinuation { continuations.append($0) } }
            return UIImage()
        }, cycleStore: seededStore(assets))
        defer { for c in continuations { c.resume(returning: UIImage()) }; model.stop() }
        await model.reload()
        await step(model, 1)
        XCTAssertTrue(model.next())
        await wait { !continuations.isEmpty }
        await step(model, -1)
        XCTAssertEqual(model.currentAsset?.id, "route-1", "Reverse cancels the pending C destination back to visible B")
        blocked = false
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "route-2")
        for c in continuations { c.resume(returning: UIImage()) }; continuations = []
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.currentAsset?.id, "route-2", "Canceled loads cannot change the route")
    }

    func testFailedHistoricalLoadWaitsForExactPhotoInsteadOfPickingAnother() async {
        let assets = items(4)
        var unavailable = Set<String>()
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { item, _ in unavailable.contains(item.id) ? nil : UIImage() },
            recoveryDelay: .milliseconds(40), cycleStore: seededStore(assets))
        defer { model.stop() }
        await model.reload()
        await step(model, 1)
        await step(model, 1)
        unavailable = ["route-1"]
        await step(model, -1)
        XCTAssertEqual(model.currentAsset?.id, "route-2", "Keep C visible until historical B can be loaded")
        XCTAssertTrue(model.isRecovering)
        unavailable = []
        await wait { model.currentAsset?.id == "route-1" && !model.isRecovering }
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "route-2")
    }

    func testLargeSessionSharesIdenticalQueueStorageWithoutLosingRoute() {
        var history = PlaybackNavigationHistory()
        for index in 0..<1301 {
            // Match advanceShuffle: a fresh array is built from ordered IDs.
            history.append(PlaybackHistoryPosition(queue: items(1301), currentIndex: index))
        }
        XCTAssertEqual(history.positions.count, 1301)
        history.positions[0].queue.withUnsafeBufferPointer { original in
            for position in history.positions {
                position.queue.withUnsafeBufferPointer { buffer in
                    XCTAssertEqual(buffer.baseAddress, original.baseAddress,
                                   "Do not retain 1,301 full queue copies for one cycle")
                }
            }
        }
        for index in stride(from: 1299, through: 0, by: -1) {
            XCTAssertEqual(history.move(direction: -1)?.currentIndex, index)
        }
        let reversed = Array(items(1301).reversed())
        history.prepend(PlaybackHistoryPosition(queue: reversed, currentIndex: 0))
        XCTAssertEqual(history.current?.queue.first?.id, "route-1300")
        XCTAssertEqual(history.move(direction: 1)?.queue.first?.id, "route-0",
                       "A different cycle keeps its own order")
    }

    func testRouteSurvivesMoreThan64FramesAcrossMultipleShuffleCycles() async {
        let assets = items(7)
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: seededStore(assets))
        defer { model.stop() }
        await model.reload()
        var route = [model.currentAsset!.id]
        for _ in 0..<75 { await step(model, 1); route.append(model.currentAsset!.id) }
        for i in stride(from: route.count - 2, through: 0, by: -1) {
            await step(model, -1)
            XCTAssertEqual(model.currentAsset?.id, route[i], "Back must retrace completed shuffle cycles")
        }
        for expected in route.dropFirst() {
            await step(model, 1)
            XCTAssertEqual(model.currentAsset?.id, expected, "Forward must replay the same route, including prior cycle boundaries")
        }
    }

    func testCachedPortraitAndLandscapeSurviveRapidReversalAndLateDeliveries() async {
        let assets = interleavedItems().filter { ["a", "wide", "b"].contains($0.id) }
        let loader = AssetImageLoader()
        let images = [CGSize(width: 80, height: 120), CGSize(width: 160, height: 100)].map { size in
            UIGraphicsImageRenderer(size: size).image { context in
                UIColor.cyan.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        var requests = 0
        var delayPortrait = false
        var stale: ((UIImage) -> Void)?
        var pending: CheckedContinuation<UIImage?, Never>?
        var settings = configuration()
        settings.layout = .automatic
        let model = PlaybackViewModel(settings: settings, mediaItems: { _ in assets },
            previewImageLoader: { item, _, preview in
                if delayPortrait && item.id == assets[0].id {
                    stale = preview
                    return await withCheckedContinuation { pending = $0 }
                }
                return await loader.image(forKey: item.id as NSString) {
                    requests += 1
                    return PhotoImageResult(image: images[item.id == assets[1].id ? 1 : 0], isDegraded: false)
                }
            }, cycleStore: seededStore(assets))
        defer { pending?.resume(returning: nil); model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        await step(model, 1)
        delayPortrait = true
        XCTAssertTrue(model.navigateByDisplayedGroup(direction: -1, gestureDirection: -1))
        await wait { pending != nil }
        XCTAssertTrue(model.currentImage === images[1])
        await step(model, 1)
        stale?(images[0])
        pending?.resume(returning: images[0])
        pending = nil
        await Task.yield()
        XCTAssertTrue(model.currentImage === images[1])
        delayPortrait = false
        await step(model, -1)
        XCTAssertTrue(model.currentImage === images[0])
        await step(model, 1)
        XCTAssertTrue(model.currentImage === images[1])
        XCTAssertEqual(requests, 3)
    }

    func testRapidHistoricalBackForwardAndLateLoadCannotChangeDestination() async {
        let assets = items(4)
        var blocked = false
        var release: CheckedContinuation<UIImage?, Never>?
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets }, imageLoader: { item, _ in
            if blocked && item.id == "route-1" { return await withCheckedContinuation { release = $0 } }
            return UIImage()
        }, cycleStore: seededStore(assets))
        defer { release?.resume(returning: UIImage()); model.stop() }
        await model.reload(); await step(model, 1); await step(model, 1)
        blocked = true
        XCTAssertTrue(model.previous())
        await wait { release != nil }
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "route-2")
        blocked = false
        release?.resume(returning: UIImage()); release = nil
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.currentAsset?.id, "route-2")
        await step(model, -1)
        XCTAssertEqual(model.currentAsset?.id, "route-1")
    }

    func testTimerAfterBackAndMetadataRefreshUsesSavedForwardDestination() async {
        let assets = items(4)
        var value = configuration()
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: seededStore(assets))
        defer { model.stop() }
        await model.reload(); await step(model, 1); await step(model, -1)
        model.setPlaybackAllowed(false)
        await model.refreshLibrary()
        value.photoDuration = 1
        await model.updateSettings(value)
        model.setPlaybackAllowed(true)
        await wait { model.currentAsset?.id != "route-0" }
        model.togglePlaying()
        XCTAssertEqual(model.currentAsset?.id, "route-1", "Timer and gestures must follow the same saved route")
        await step(model, -1); XCTAssertEqual(model.currentAsset?.id, "route-0")
        await step(model, 1); XCTAssertEqual(model.currentAsset?.id, "route-1")
    }

    func testRemovalPrunesOnlyDeletedDestinationsAndAdditionRemainsEligible() async {
        for shuffle in [false, true] {
            var assets = items(4)
            let model = PlaybackViewModel(settings: configuration(shuffle: shuffle), mediaItems: { _ in assets },
                imageLoader: { _, _ in UIImage() }, cycleStore: seededStore(assets))
            await model.reload(); await step(model, 1); await step(model, 1)
            await step(model, -1); await step(model, -1)
            assets.removeAll { $0.id == "route-1" }
            assets += items(5).suffix(1)
            await model.refreshLibrary()
            await step(model, 1); XCTAssertEqual(model.currentAsset?.id, "route-2")
            await step(model, 1); XCTAssertEqual(model.currentAsset?.id, "route-3")
            await step(model, 1); XCTAssertEqual(model.currentAsset?.id, "route-4", "New members must remain available after replaying an older queue snapshot")
            model.stop()
        }
    }

    func testNonRepeatingBoundaryStillAllowsStableManualBackForward() async {
        let assets = items(2)
        var value = configuration(shuffle: false); value.repeatEnabled = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: seededStore(assets))
        defer { model.stop() }
        await model.reload(); await step(model, 1)
        XCTAssertFalse(model.next())
        XCTAssertFalse(model.isPlaying)
        await step(model, -1); XCTAssertEqual(model.currentAsset?.id, "route-0")
        await model.refreshLibrary()
        await step(model, 1); XCTAssertEqual(model.currentAsset?.id, "route-1")
        XCTAssertFalse(model.next())
    }


    func testRefreshDuringHistoricalDownloadRetriesThatSameDestination() async {
        let assets = items(4)
        var available = true
        let model = PlaybackViewModel(settings: configuration(), mediaItems: { _ in assets },
            imageLoader: { item, _ in item.id == "route-1" && !available ? nil : UIImage() },
            recoveryDelay: .milliseconds(40), cycleStore: seededStore(assets))
        defer { model.stop() }
        await model.reload(); await step(model, 1); await step(model, 1)
        available = false
        await step(model, -1)
        await model.refreshLibrary()
        XCTAssertEqual(model.currentAsset?.id, "route-2")
        XCTAssertTrue(model.isRecovering)
        available = true
        await wait { model.currentAsset?.id == "route-1" && !model.isRecovering }
        await step(model, 1); XCTAssertEqual(model.currentAsset?.id, "route-2")
    }

    private func interleavedItems() -> [CanvasMediaItem] {
        ["a", "wide", "movie", "wide2", "b", "c", "wide3", "d", "odd"].map { id in
            let portrait = !id.hasPrefix("wide")
            return CanvasMediaItem(id: id, source: .applePhotos,
                kind: id == "movie" ? .video : id == "b" ? .livePhoto : .photo,
                creationDate: nil, filename: id, isFavorite: false, pixelWidth: portrait ? 100 : 200,
                pixelHeight: portrait ? 200 : 100, albumTitle: "Route", appleAsset: nil,
                localURL: nil, contentHash: nil)
        }
    }

    func testInteractivePairReversalAndNonRepeatingEdgePreservePlayback() async {
        let assets = interleavedItems().filter { ["a", "wide", "b"].contains($0.id) }
        let store = seededStore(assets)
        var value = configuration(shuffle: false)
        value.layout = .automatic
        value.repeatEnabled = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: store)
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        model.prepareSwipe(1)
        await wait { model.swipeFrame?.asset.id == "wide" }
        model.finishSwipe(1)
        let last = model.displayedFrame?.id
        model.prepareSwipe(-1)
        await wait { model.swipeFrame != nil }
        XCTAssertEqual(model.swipeFrame?.layoutAssets.map(\.id), ["a", "b"])
        model.prepareSwipe(1) // Reverse mid-drag into the end of the route.
        XCTAssertNil(model.swipeFrame)
        model.finishSwipe(1)
        XCTAssertEqual(model.displayedFrame?.id, last)
        XCTAssertTrue(model.isPlaying)
        model.prepareSwipe(-1)
        await wait { model.swipeFrame != nil }
        model.finishSwipe(-1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        model.prepareSwipe(1)
        await wait { model.swipeFrame != nil }
        model.finishSwipe(1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["wide"])
    }

    func testPairSurvivesRotationAndBackBeforeStartPreservesOddTail() async {
        let assets = interleavedItems()
        let store = seededStore(assets)
        var value = configuration()
        value.layout = .automatic
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: store)
        defer { model.stop() }
        let landscape = CGSize(width: 1366, height: 1024)
        model.updateCanvasSize(landscape)
        await model.reload()
        await step(model, -1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["odd", "c"])
        await step(model, 1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["a", "b"])
        model.updateCanvasSize(CGSize(width: 1024, height: 1366))
        await wait { model.layoutAssets.map(\.id) == ["a"] }
        model.updateCanvasSize(landscape)
        await wait { model.layoutAssets.map(\.id) == ["a", "b"] }
        XCTAssertEqual(store.load()?.displayedIDs, ["a", "b", "odd", "c"])
        await step(model, 1)
        XCTAssertEqual(model.currentAsset?.id, "wide")
    }

    func testSeparatedPortraitRouteCoversEachItemOnceAndReplaysExactPairs() async {
        let original = Array(interleavedItems().dropLast())
        let expected = [["a", "b"], ["wide"], ["movie"], ["wide2"], ["c", "d"], ["wide3"]]
        for shuffle in [false, true] {
            var assets = original
            var value = configuration(shuffle: shuffle)
            value.layout = shuffle ? .automatic : .portraitPair
            value.filters.animateLivePhotos = false
            value.repeatEnabled = false
            let store = seededStore(original)
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
                imageLoader: { _, _ in UIImage() }, cycleStore: store)
            defer { model.stop() }
            model.updateCanvasSize(CGSize(width: 1366, height: 1024))
            await model.reload()
            var seen = Set<String>()
            for (index, group) in expected.enumerated() {
                if index > 0 { await step(model, 1) }
                XCTAssertEqual(model.layoutAssets.map(\.id), group)
                XCTAssertTrue(seen.isDisjoint(with: group))
                seen.formUnion(group)
                if shuffle {
                    XCTAssertEqual(store.load()?.displayedIDs, seen)
                    XCTAssertEqual(store.load()?.orderedIDs, original.map(\.id))
                }
            }
            XCTAssertEqual(seen, Set(original.map(\.id)))
            if !shuffle { XCTAssertFalse(model.next()) }
            if shuffle { assets.reverse() }
            for group in expected.dropLast().reversed() {
                await step(model, -1)
                await model.refreshLibrary()
                XCTAssertEqual(model.layoutAssets.map(\.id), group)
            }
            for group in expected.dropFirst() {
                await step(model, 1)
                XCTAssertEqual(model.layoutAssets.map(\.id), group)
            }
            if !shuffle { XCTAssertFalse(model.next()) }
        }
    }

    func testShuffleRestartKeepsInterveningUnitsPendingAndStartsNewCycleOnlyAfterCoverage() async {
        let assets = interleavedItems()
        let store = seededStore(assets)
        var value = configuration()
        value.layout = .automatic
        value.shuffleEachLoop = false
        func start() async -> PlaybackViewModel {
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets.reversed() },
                imageLoader: { _, _ in UIImage() }, cycleStore: store)
            model.updateCanvasSize(CGSize(width: 1366, height: 1024))
            await model.reload()
            return model
        }
        let first = await start()
        XCTAssertEqual(first.layoutAssets.map(\.id), ["a", "b"])
        first.stop()
        let resumed = await start()
        defer { resumed.stop() }
        XCTAssertEqual(resumed.currentAsset?.id, "wide")
        var seen: Set<String> = ["a", "b", "wide"]
        for _ in 0..<assets.count where seen.count < assets.count {
            await step(resumed, 1)
            let ids = Array(resumed.layoutAssets.map(\.id).prefix(assets.count - seen.count))
            XCTAssertTrue(seen.isDisjoint(with: ids))
            seen.formUnion(ids)
        }
        XCTAssertEqual(seen, Set(assets.map(\.id)))
        let seam = resumed.layoutAssets.map(\.id)
        XCTAssertEqual(seam.first, "odd")
        XCTAssertEqual(seam.count, 2)
        XCTAssertEqual(store.load()?.displayedIDs, Set(seam.dropFirst()))
        await step(resumed, 1)
        XCTAssertEqual(store.load()?.displayedIDs, Set(resumed.layoutAssets.map(\.id) + seam.dropFirst()))
        let wrapped = resumed.layoutAssets.map(\.id)
        XCTAssertFalse(wrapped.contains("odd"))
        await step(resumed, -1)
        XCTAssertEqual(resumed.layoutAssets.map(\.id), seam)
        await step(resumed, 1)
        XCTAssertEqual(resumed.layoutAssets.map(\.id), wrapped)
    }

    func testFailedHistoricalPartnerHoldsPreviousSlideUntilExactPairReturns() async {
        let assets = interleavedItems()
        var value = configuration()
        value.layout = .automatic
        var unavailable = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { item, _ in unavailable && item.id == "b" ? nil : UIImage() },
            recoveryDelay: .milliseconds(50), cycleStore: seededStore(assets))
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload()
        await step(model, 1)
        unavailable = true
        await step(model, -1)
        XCTAssertTrue(model.isRecovering)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["wide"])
        unavailable = false
        await wait { model.layoutAssets.map(\.id) == ["a", "b"] }
        await step(model, 1)
        XCTAssertEqual(model.layoutAssets.map(\.id), ["wide"])
    }

    func testPortraitPairsRetainBothTilesAcrossRefreshAndReverse() async {
        let portraits = items(6).map { old in
            CanvasMediaItem(id: old.id, source: .applePhotos, kind: .photo,
                creationDate: nil, filename: old.filename, isFavorite: false, pixelWidth: 100, pixelHeight: 200,
                albumTitle: "Route", appleAsset: nil, localURL: nil, contentHash: nil)
        }
        var value = configuration(); value.layout = .automatic
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 200)).image { _ in UIColor.blue.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 100, height: 200)) }
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in portraits },
            imageLoader: { _, _ in image }, cycleStore: seededStore(portraits))
        defer { model.stop() }
        model.updateCanvasSize(CGSize(width: 1366, height: 1024))
        await model.reload(); XCTAssertEqual(model.layoutAssets.map(\.id), ["route-0", "route-1"])
        await step(model, 1); XCTAssertEqual(model.layoutAssets.map(\.id), ["route-2", "route-3"])
        await step(model, -1)
        await model.refreshLibrary()
        XCTAssertEqual(model.layoutAssets.map(\.id), ["route-0", "route-1"])
        await step(model, 1); XCTAssertEqual(model.layoutAssets.map(\.id), ["route-2", "route-3"])
        await step(model, 1); XCTAssertEqual(model.layoutAssets.map(\.id), ["route-4", "route-5"])
    }


    func testAlbumAdditionWhileBackPreservesPortraitPairFutureOrderAndFullCycle() async {
        for additionCount in [1, 3] {
            let portraits = items(8 + additionCount).map { old in
                CanvasMediaItem(id: old.id, source: .applePhotos, kind: .photo,
                    creationDate: nil, filename: old.filename, isFavorite: false, pixelWidth: 100, pixelHeight: 200,
                    albumTitle: "Route", appleAsset: nil, localURL: nil, contentHash: nil)
            }
            var assets = Array(portraits.prefix(8))
            let store = seededStore(assets)
            let originalOrder = assets.map(\.id)
            var value = configuration(); value.layout = .automatic; value.repeatEnabled = false
            let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 200)).image { _ in
                UIColor.blue.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 100, height: 200))
            }
            let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
                imageLoader: { _, _ in image }, cycleStore: store)
            model.updateCanvasSize(CGSize(width: 1366, height: 1024))
            await model.reload()
            XCTAssertEqual(model.layoutAssets.map(\.id), ["route-0", "route-1"])
            await step(model, 1)
            let secondPair = model.layoutAssets.map(\.id)
            XCTAssertEqual(secondPair, ["route-2", "route-3"])
            await step(model, -1)
            let retainedFrame = model.displayedFrame?.id
            let alreadyDisplayed = store.load()!.displayedIDs

            // A membership update may enumerate existing assets in a new order.
            assets = Array(portraits.reversed())
            await model.refreshLibrary()
            XCTAssertEqual(model.displayedFrame?.id, retainedFrame, "Adding photos must not interrupt the visible pair")
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(store.load()?.displayedIDs, alreadyDisplayed)
            let reconciledOrder = store.load()!.orderedIDs
            XCTAssertEqual(Array(reconciledOrder.prefix(8)), originalOrder,
                           "Already-selected unvisited photos retain their initial order")
            XCTAssertEqual(Set(reconciledOrder.suffix(additionCount)), Set(portraits.suffix(additionCount).map(\.id)))
            await step(model, 1)
            XCTAssertEqual(model.layoutAssets.map(\.id), secondPair, "Forward must replay the exact same ordered pair")
            XCTAssertEqual(store.load()?.displayedIDs, alreadyDisplayed, "Manual replay does not advance cycle coverage")

            var covered = alreadyDisplayed
            for start in stride(from: 4, to: reconciledOrder.count, by: 2) {
                await step(model, 1)
                let pair = model.layoutAssets.map(\.id)
                XCTAssertEqual(Set(pair).count, 2)
                let actual = Array(pair.prefix(reconciledOrder.count - start))
                XCTAssertEqual(actual, Array(reconciledOrder.dropFirst(start).prefix(2)))
                XCTAssertTrue(covered.isDisjoint(with: actual), "No early repeat before every old and added photo appears")
                covered.formUnion(actual)
                XCTAssertEqual(store.load()?.displayedIDs, actual.count == 2 ? covered : Set(pair.suffix(1)))
            }
            XCTAssertEqual(covered, Set(portraits.map(\.id)))
            let outgoing = Set(model.layoutAssets.map(\.id))
            await step(model, 1)
            XCTAssertTrue(outgoing.isDisjoint(with: model.layoutAssets.map(\.id)))
            XCTAssertEqual(store.load()?.displayedIDs, Set(model.layoutAssets.map(\.id)).union(outgoing.subtracting([reconciledOrder.last!])))
            model.stop()
        }
    }

    func testInitialShuffleFixesUnvisitedOrderForTimerGesturesAndRefreshes() async {
        var assets = items(24)
        let store = seededStore([]) // Exercise the real initial shuffle, not a preloaded order.
        var value = configuration(); value.shuffleEachLoop = false; value.repeatEnabled = false
        let model = PlaybackViewModel(settings: value, mediaItems: { _ in assets },
            imageLoader: { _, _ in UIImage() }, cycleStore: store)
        defer { model.stop() }
        await model.reload()
        let initialOrder = store.load()!.orderedIDs
        XCTAssertEqual(Set(initialOrder), Set(assets.map(\.id)))
        XCTAssertEqual(initialOrder.count, assets.count)
        XCTAssertEqual(model.currentAsset?.id, initialOrder[0])
        for index in 1..<initialOrder.count {
            assets.reverse() // Photos may enumerate the same members in another order.
            await model.refreshLibrary()
            XCTAssertEqual(store.load()?.orderedIDs, initialOrder, "Refresh cannot reshuffle future, unvisited photos")
            if index == 2 {
                value.photoDuration = 1; await model.updateSettings(value)
                await wait { model.currentAsset?.id == initialOrder[index] }
                value.photoDuration = 1000; await model.updateSettings(value)
            } else { await step(model, 1) }
            XCTAssertEqual(model.currentAsset?.id, initialOrder[index])
            if index.isMultiple(of: 4) {
                await step(model, -1); XCTAssertEqual(model.currentAsset?.id, initialOrder[index - 1])
                await step(model, 1); XCTAssertEqual(model.currentAsset?.id, initialOrder[index])
            }
        }
        XCTAssertEqual(store.load()?.displayedIDs, Set(initialOrder))
        await step(model, 1)
        XCTAssertNotEqual(store.load()?.orderedIDs, initialOrder)
        XCTAssertEqual(store.load()?.displayedIDs.count, 1)
    }

}

@MainActor
final class PlaybackAuditTests: XCTestCase {
    private func context(_ cycle: UUID?, _ kind: PlaybackAuditContext.Kind = .forward) -> PlaybackAuditContext {
        PlaybackAuditContext(cycleID: cycle, kind: kind, eligible: 3, pendingBeforeFrame: 2,
            previouslyCountedIDs: [], failedLoadsSinceLastFrame: 0, sourcesResolved: true)
    }

    func testPairsRefreshHistoryAndForwardRepeatAreDistinct() {
        var trail = PlaybackAuditTrail()
        let cycle = UUID()
        trail.record(tokens: ["a", "b"], context: context(cycle))
        trail.record(tokens: ["a", "b"], context: context(cycle, .refresh))
        XCTAssertEqual(trail.entries.count, 1, "The same pixels upgrading in place aren't a new frame")
        trail.record(tokens: ["a", "c"], context: context(cycle, .refresh))
        XCTAssertEqual(trail.entries.last?.media, ["c"])
        XCTAssertEqual(trail.latestCoverage?.observedUnique, 3)
        trail.record(tokens: ["a", "b"], context: context(cycle, .history))
        XCTAssertEqual(trail.entries.last?.kind, .history)
        XCTAssertEqual(trail.latestCycleRepeats, 0)
        trail.record(tokens: ["b"], context: context(cycle))
        XCTAssertEqual(trail.latestCycleRepeats, 1)
        trail.record(tokens: ["b"], context: context(UUID()))
        XCTAssertEqual(trail.latestCycleRepeats, 0, "The same photo in a new cycle isn't an early repeat")
    }

    func testLegacyCheckpointDecodesWithoutResettingProgress() throws {
        let legacy = Data(#"{"orderedIDs":["a","b"],"displayedIDs":["a"],"lastGroupIDs":["a"]}"#.utf8)
        let cycle = try JSONDecoder().decode(ShuffleCycle.self, from: legacy)
        XCTAssertNil(cycle.playbackAuditID)
        XCTAssertEqual(cycle.pendingIDs(), ["b"])
    }

    func testOptInLocalPersistenceExportAndClear() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = folder.appending(path: "playback.json")
        let suiteName = "canvas.audit.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = PlaybackAuditStore(defaults: defaults, file: file)
        let key = "apple:private-device-id"
        let frame = UUID()
        let cycle = UUID()
        store.record(frameID: frame, mediaIDs: [key], context: context(cycle))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        store.setEnabled(true)
        store.record(frameID: frame, mediaIDs: [key], context: context(cycle))
        store.record(frameID: frame, mediaIDs: [key], context: context(cycle))
        store.flush()
        XCTAssertFalse(store.storageError)
        XCTAssertEqual(store.trail.entries.count, 1, "The same SwiftUI frame can only be logged once")
        let oldToken = store.mediaToken(key)
        let restored = PlaybackAuditStore(defaults: defaults, file: file)
        XCTAssertEqual(restored.trail.entries.first?.media, [oldToken])
        XCTAssertEqual(restored.mediaToken(key), oldToken)
        let report = String(decoding: try restored.makeExport().data(), as: UTF8.self)
        XCTAssertTrue(report.contains(oldToken))
        XCTAssertFalse(report.contains(key))
        XCTAssertFalse(report.contains("salt"))
        restored.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(restored.trail.entries.isEmpty)
        XCTAssertNotEqual(restored.mediaToken(key), oldToken)
    }
}
