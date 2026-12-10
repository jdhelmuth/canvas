import Foundation
import UIKit
import AVFoundation

/// Recovery status belongs in Settings while a usable slide is displayed.
/// Empty playback still explains permission, selection, and download failures.
enum PlaybackStatusPresentation {
    static func message(hasFrame: Bool, selectionWarning: String?, mediaError: String?) -> String? {
        guard !hasFrame else { return nil }
        return selectionWarning ?? mediaError
    }
}

@MainActor
final class PlaybackViewModel: ObservableObject {
    /// The media and all of its visible companions are published as one
    /// value. Publishing the asset first used to remove the outgoing frame
    /// while the next image was still loading, which left SwiftUI with no
    /// outgoing view to animate against.
    struct DisplayedFrame: Identifiable {
        let id = UUID()
        let asset: CanvasMediaItem
        let image: UIImage
        let layoutImages: [UIImage]
        let layoutAssets: [CanvasMediaItem]
        let transitionSeed: UInt64
        let gestureDirection: Int
        let isLayoutRefresh: Bool
        var preservesIncompletePair = false
        var audit: PlaybackAuditContext?
    }

    @Published private(set) var isPlaying = true
    @Published private(set) var displayedFrame: DisplayedFrame?
    @Published private(set) var progress = 0.0
    @Published private(set) var errorMessage: String?
    @Published private(set) var queueCount = 0
    @Published private(set) var currentIndex = 0
    @Published private(set) var elapsed = 0.0
    private var mediaItems: ((CanvasSettings) -> [CanvasMediaItem])?
    private var libraryIsComplete: ((CanvasSettings) -> Bool)?
    private var waitingForAlbums = false
    private var imageLoader: ((CanvasMediaItem, CGSize) async -> UIImage?)?
    private var localAspectProbe: ((CanvasMediaItem) async -> CGSize?)?
    private var previewImageLoader: ((CanvasMediaItem, CGSize, @escaping (UIImage) -> Void) async -> UIImage?)?
    private var overlayMetadataLoader: ((CanvasMediaItem) async -> (caption: String?, placeName: String?))?
    private var prefetchImages: (([CanvasMediaItem], CGSize) -> Void)?
    private var decodedImageSizes: [String: CGSize] = [:]
    private var companionRetryTask: Task<Void, Never>?
    private var companionRetryGeneration: Int?
    private var needsCompanionRepair = false
    private var resumeCompanionSearch: (primary: String, candidate: String)?
    private var displayedImageIsPreview = false
    private var sessionActive = true
    private var reloadTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private let recoveryDelay: Duration
    private let shuffleTailTimeout: Duration
    private var shuffleSeed: () -> Int
    private var recoveryStartIndex: Int?
    @Published private(set) var isRecovering = false
    @Published private(set) var overlayCaption: String?
    @Published private(set) var overlayPlaceName: String?
    private var settings: CanvasSettings = .init()
    private var queue: [CanvasMediaItem] = []
    private var futureQueue: [CanvasMediaItem] = []
    private var timerTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    // Ordered playback needs the same publication-based coverage as shuffle:
    // jumping past the second portrait would skip every intervening slide.
    private var orderedDisplayed = Set<String>()
    private var deferredIDs = Set<String>()
    private var shuffleCycle = ShuffleCycle()
    private var cycleStore: ShuffleCycleStore?
    private var restoredCycle = false
    var recordsPlaybackAudit = false
    private var auditFailures = 0
    private var replayingHistory = false
    private var previousIDs: [String] = []
    private var navigationHistory = PlaybackNavigationHistory()
    private var availableItems: [String: CanvasMediaItem] = [:]
    // A destination that has not published a frame is not replayable history.
    // Opposite input cancels it back to the last committed route position.
    private var pendingNavigationDirection: Int?
    private var unpublishedRetryPosition: PlaybackHistoryPosition?
    private var configured = false
    private var currentMediaDuration: Double = 0
    private var playbackAllowed = true
    private var canvasSize: CGSize = .zero
    private var loadGeneration = 0
    private var activePreviewRequest: UUID?
    private var timerToken: UInt64 = 0
    private var reloadInFlight = false
    private var pendingReload = false
    private var pendingSettings: CanvasSettings?
    private var pendingQueueRebuild = false
    private var pendingLayoutRefresh = false
    private var pendingFrameReload = false

    // Run the existing navigator and decoder against a private, copy-on-write
    // route. It has no store, timer, metadata or prefetch side effects. Only
    // promotion can consume shuffle IDs or change the visible visit.
    private var swipe: (draft: PlaybackViewModel, direction: Int, released: Bool)?
    @Published private(set) var swipeFrame: DisplayedFrame?

    private func copyRoute(from source: PlaybackViewModel) {
        queue = source.queue
        futureQueue = source.futureQueue
        queueCount = source.queueCount
        currentIndex = source.currentIndex
        previousIDs = source.previousIDs
        navigationHistory = source.navigationHistory
        replayingHistory = source.replayingHistory
        unpublishedRetryPosition = source.unpublishedRetryPosition
        shuffleCycle = source.shuffleCycle
        orderedDisplayed = source.orderedDisplayed
        deferredIDs = source.deferredIDs
        decodedImageSizes = source.decodedImageSizes
        resumeCompanionSearch = source.resumeCompanionSearch
        needsCompanionRepair = source.needsCompanionRepair
        auditFailures = source.auditFailures
    }

    func prepareSwipe(_ direction: Int) {
        guard sessionActive, playbackAllowed, let displayedFrame, !needsFrameLoad,
              pendingNavigationDirection == nil, !reloadInFlight, !waitingForAlbums,
              swipe?.released != true else { return }
        guard swipe?.direction != direction else { return }
        cancelTimer()
        discardSwipe()
        let draft = PlaybackViewModel(settings: settings, imageLoader: imageLoader,
            localAspectProbe: localAspectProbe, shuffleTailTimeout: shuffleTailTimeout,
            shuffleSeed: shuffleSeed, libraryIsComplete: libraryIsComplete)
        // Only a complete rendition may be promoted. A thumbnail could still
        // change orientation, acquire a companion, or need an HQ upgrade.
        if let load = previewImageLoader {
            draft.previewImageLoader = { item, size, _ in await load(item, size) { _ in } }
        }
        draft.isPlaying = false
        draft.canvasSize = canvasSize
        draft.availableItems = availableItems
        draft.recordsPlaybackAudit = recordsPlaybackAudit
        draft.displayedFrame = displayedFrame
        draft.copyRoute(from: self)
        swipe = (draft, direction, false)
        guard queueCount > 1, draft.navigateByDisplayedGroup(direction: direction, gestureDirection: direction),
              let load = draft.loadTask else { return }
        Task { [weak self, weak draft] in
            await load.value
            guard let self, let draft, self.swipe?.draft === draft else { return }
            if let frame = draft.displayedFrame, frame.id != displayedFrame.id, !draft.isRecovering {
                self.swipeFrame = frame
            }
            if self.swipe?.released == true { self.finishSwipe(direction) }
        }
    }

    private func discardSwipe() {
        swipe?.draft.stop()
        swipe = nil
        swipeFrame = nil
    }

    func cancelDrag() {
        if swipe?.released != true { cancelSwipe() }
    }

    func cancelSwipe() {
        guard swipe != nil else { return }
        discardSwipe()
        startTimer()
    }

    func finishSwipe(_ direction: Int) {
        if let swipe, swipe.released && direction != swipe.direction {
            cancelSwipe() // Reverse a still-loading step back to the visible slide.
            return
        }
        if let swipe, swipe.direction == direction, swipe.draft.loadTask == nil {
            cancelSwipe() // No adjacent slide. Keep the timer and play preference.
            return
        }
        guard let draft = swipe?.draft, swipe?.direction == direction, !draft.isRecovering else {
            // A failed speculative fetch needs the normal retry and recovery path.
            cancelSwipe()
            navigateByDisplayedGroup(direction: direction, gestureDirection: direction)
            return
        }
        guard let frame = swipeFrame else {
            swipe?.released = true
            return
        }
        loadTask?.cancel()
        companionRetryTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        copyRoute(from: draft)
        currentMediaDuration = draft.currentMediaDuration
        displayedImageIsPreview = false
        elapsed = 0
        progress = 0
        overlayCaption = nil
        overlayPlaceName = nil
        errorMessage = nil
        displayedFrame = frame
        if settings.queueMode == .shuffle { cycleStore?.save(shuffleCycle) }
        discardSwipe()
        prefetchImages?(Array(queue.dropFirst(currentIndex + 1).prefix(4)), CGSize(width: 700, height: 700))
        if needsCompanionRepair { scheduleCompanionRecovery(generation: generation) }
        refreshOverlayMetadata(for: frame.asset, generation: generation)
        startTimer()
    }

    var currentAsset: CanvasMediaItem? { displayedFrame?.asset }
    var currentImage: UIImage? { displayedFrame?.image }
    var layoutImages: [UIImage] { displayedFrame?.layoutImages ?? [] }
    var layoutAssets: [CanvasMediaItem] { displayedFrame?.layoutAssets ?? [] }

    var auditEligibleBySource: [PhotoSource: Int] {
        availableItems.values.reduce(into: [:]) { $0[$1.source, default: 0] += 1 }
    }

    var auditSourcesResolved: Bool { libraryIsComplete?(settings) ?? true }

    /// Count what the selected providers can actually enumerate, with no media
    /// filters. This uses metadata only and does not reconfigure playback.
    func auditInventory(photosAccess: PhotoAuthorizationState) -> PlaybackAuditInventory? {
        guard let mediaItems else { return nil }
        var comparison = settings
        comparison.filters = CanvasFilters()
        comparison.filters.includeVideos = true
        comparison.filters.includeScreenshots = true
        comparison.filters.includeHidden = true
        let readable = Set(mediaItems(comparison).map(\.id)).count
        let counts = settings.selectedAlbums.enumerated().map { index, album in
            var raw = comparison
            var filtered = settings
            raw.selectedAlbums = [album]
            filtered.selectedAlbums = [album]
            return PlaybackAuditInventory.AlbumCount(number: index + 1, source: album.source.rawValue,
                readable: Set(mediaItems(raw).map(\.id)).count,
                eligible: Set(mediaItems(filtered).map(\.id)).count)
        }
        let access: String
        switch photosAccess {
        case .notDetermined: access = "Not requested"
        case .limited: access = "Limited"
        case .authorized: access = "Full"
        case .denied: access = "Off"
        case .restricted: access = "Restricted"
        }
        return PlaybackAuditInventory(readableBeforeFilters: readable,
            eligibleBySource: Dictionary(uniqueKeysWithValues: auditEligibleBySource.map { ($0.key.rawValue, $0.value) }),
            selectedSources: Set(settings.selectedAlbums.map { $0.source.rawValue }).sorted(),
            photosAccess: access, sourcesResolved: auditSourcesResolved, albums: counts)
    }

    init(
        settings: CanvasSettings = .init(),
        mediaItems: ((CanvasSettings) -> [CanvasMediaItem])? = nil,
        imageLoader: ((CanvasMediaItem, CGSize) async -> UIImage?)? = nil,
        localAspectProbe: ((CanvasMediaItem) async -> CGSize?)? = nil,
        previewImageLoader: ((CanvasMediaItem, CGSize, @escaping (UIImage) -> Void) async -> UIImage?)? = nil,
        overlayMetadataLoader: ((CanvasMediaItem) async -> (caption: String?, placeName: String?))? = nil,
        recoveryDelay: Duration = .seconds(30),
        shuffleTailTimeout: Duration = .seconds(12),
        shuffleSeed: @escaping () -> Int = { Int.random(in: Int.min...Int.max) },
        cycleStore: ShuffleCycleStore? = nil,
        libraryIsComplete: ((CanvasSettings) -> Bool)? = nil
    ) {
        self.settings = settings
        self.mediaItems = mediaItems
        self.imageLoader = imageLoader
        self.localAspectProbe = localAspectProbe
        self.previewImageLoader = previewImageLoader
        self.overlayMetadataLoader = overlayMetadataLoader
        self.recoveryDelay = recoveryDelay
        self.shuffleTailTimeout = shuffleTailTimeout
        self.shuffleSeed = shuffleSeed
        self.cycleStore = cycleStore
        self.libraryIsComplete = libraryIsComplete
    }

    deinit {
        timerTask?.cancel()
        loadTask?.cancel()
        metadataTask?.cancel()
        reloadTask?.cancel()
        retryTask?.cancel()
        companionRetryTask?.cancel()
    }

    func configure(library: PhotoLibraryService, googlePhotos: GooglePhotosService, loader: AssetImageLoader, settings: CanvasSettings) {
        guard !configured else { return }
        self.settings = settings
        libraryIsComplete = { library.selectionsAreResolved($0.selectedAlbums) }
        if cycleStore == nil { cycleStore = ShuffleCycleStore() }
        mediaItems = { settings in
            MediaIdentityMatcher.deduplicated(
                library.mediaItems(for: settings.selectedAlbums, filters: settings.filters)
                + googlePhotos.items(for: settings.selectedAlbums, filters: settings.filters)
                + BundledPhotoLibrary.items(for: settings.selectedAlbums, filters: settings.filters)
            )
        }
        imageLoader = { [weak self] item, size in
            await loader.image(for: item, service: library, size: size,
                               expectedOrientation: self?.expectedOrientation(for: item) ?? .unknown)
        }
        // If the catalog has no remaining portrait, a local current rendition
        // can still reveal a rotated or edited partner. Never download the
        // intervening landscapes just to classify them.
        localAspectProbe = { item in
            let size = CGSize(width: 160, height: 160)
            if let asset = item.appleAsset {
                guard let result = try? await library.requestImage(for: asset, targetSize: size, localProbe: true),
                      !result.isDegraded else { return nil }
                return result.image.canvasDisplaySize
            }
            return await loader.image(for: item, service: library, size: size)?.canvasDisplaySize
        }
        previewImageLoader = { [weak self] item, size, onPreview in
            await loader.image(for: item, service: library, size: size,
                               expectedOrientation: self?.expectedOrientation(for: item) ?? .unknown, onPreview: onPreview)
        }
#if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade") {
            if SimulatorCrossfadeMedia.shuffleBoundary { shuffleSeed = { 73 } }
            if SimulatorCrossfadeMedia.mixedAspects {
                mediaItems = { _ in SimulatorCrossfadeMedia.items }
            }
            previewImageLoader = { item, _, onPreview in
                await SimulatorCrossfadeMedia.shared.image(for: item.id, preview: onPreview)
            }
            imageLoader = { item, _ in
                // On rollover the rotated Live still becomes the companion.
                if SimulatorCrossfadeMedia.shuffleBoundary && item.id == "rotated" {
                    try? await Task.sleep(for: .milliseconds(650))
                }
                return await SimulatorCrossfadeMedia.shared.image(for: item.id, preview: { _ in })
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-simulator-portrait-pairing"),
           let realItems = mediaItems {
            mediaItems = { realItems($0).map(SimulatorAlbumScenario.missingDimensions) }
            previewImageLoader = { item, size, onPreview in
                if let preview = await loader.image(for: item, service: library, size: CGSize(width: 120, height: 120)) { onPreview(preview) }
                try? await Task.sleep(for: .milliseconds(300))
                return await loader.image(for: item, service: library, size: size)
            }
        }
#endif
        overlayMetadataLoader = { item in
            if let asset = item.appleAsset {
                return await library.overlayMetadata(for: asset)
            }
            if let url = item.localURL, item.kind != .video {
                return library.overlayMetadata(at: url)
            }
            return (nil, nil)
        }
        prefetchImages = { items, size in loader.prefetch(items, service: library, size: size) }
        configured = true
        sessionActive = true
        reloadTask = Task { [weak self] in await self?.reload() }
    }

    /// End the owning presentation, including work that is waiting on a provider.
    /// A late provider callback cannot publish into a closed slideshow.
    func stop() {
        cancelSwipe()
        sessionActive = false
        playbackAllowed = false
        loadGeneration &+= 1
        cancelTimer()
        loadTask?.cancel()
        loadTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        retryTask?.cancel()
        retryTask = nil
        companionRetryTask?.cancel()
        companionRetryTask = nil
        needsCompanionRepair = false
        resumeCompanionSearch = nil
        decodedImageSizes = [:]
        orderedDisplayed.removeAll()
        deferredIDs.removeAll()
        pendingReload = false
        pendingSettings = nil
        pendingQueueRebuild = false
        pendingLayoutRefresh = false
        pendingFrameReload = false
        displayedFrame = nil
        queue = []
        futureQueue = []
        queueCount = 0
        navigationHistory = PlaybackNavigationHistory()
        availableItems = [:]
        pendingNavigationDirection = nil
        unpublishedRetryPosition = nil
        mediaItems = nil
        libraryIsComplete = nil
        imageLoader = nil
        previewImageLoader = nil
        overlayMetadataLoader = nil
        overlayCaption = nil
        overlayPlaceName = nil
        displayedImageIsPreview = false
        prefetchImages = nil
        configured = false
    }

    func refreshLibrary() async {
        await reload()
    }

    /// Coalesces provider/settings notifications while the current frame is
    /// loading. Photos can report several changes during startup; each
    /// notification must not cancel and restart the same first frame.
    func reload(settings updatedSettings: CanvasSettings? = nil, rebuildQueue: Bool = false) async {
        cancelSwipe()
        guard sessionActive else { return }
        if reloadInFlight {
            pendingReload = true
            if let updatedSettings { pendingSettings = updatedSettings }
            pendingQueueRebuild = pendingQueueRebuild || rebuildQueue
            return
        }

        reloadInFlight = true
        defer {
            reloadInFlight = false
            if !pendingReload || Task.isCancelled || !sessionActive {
                pendingReload = false
                pendingSettings = nil
                pendingQueueRebuild = false
            } else {
                let nextSettings = pendingSettings
                let nextQueueRebuild = pendingQueueRebuild
                pendingReload = false
                pendingSettings = nil
                pendingQueueRebuild = false
                reloadTask = Task { [weak self] in
                    await self?.reload(settings: nextSettings, rebuildQueue: nextQueueRebuild)
                }
            }
        }

        await performReload(settings: updatedSettings, rebuildQueue: rebuildQueue)
    }

    private func performReload(settings updatedSettings: CanvasSettings?, rebuildQueue: Bool) async {
        guard let mediaItems, sessionActive else { return }
        let previousMode = settings.queueMode
        if let updatedSettings { settings = updatedSettings }
        if settings.queueMode == .shuffle && !restoredCycle {
            shuffleCycle = cycleStore?.load() ?? ShuffleCycle()
            restoredCycle = true
        }
        if previousMode != settings.queueMode && settings.queueMode == .shuffle {
            shuffleCycle = ShuffleCycle()
        }

        let historicalTargetID = replayingHistory ? navigationHistory.current.map { $0.queue[$0.currentIndex].id } : nil
        let assets = mediaItems(settings)
        availableItems = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if rebuildQueue {
            orderedDisplayed.removeAll()
            deferredIDs.removeAll()
            navigationHistory = PlaybackNavigationHistory()
            pendingNavigationDirection = nil
            unpublishedRetryPosition = nil
            replayingHistory = false
        } else {
            navigationHistory.retainAvailableItems(Set(availableItems.keys))
            if let historicalTargetID, availableItems[historicalTargetID] == nil { replayingHistory = false }
        }
        if let position = unpublishedRetryPosition, availableItems[position.queue[position.currentIndex].id] == nil {
            unpublishedRetryPosition = nil
        }
        let queueCurrentAssetID = queue.indices.contains(currentIndex) ? queue[currentIndex].id : nil
        let displayedAssetID = displayedFrame?.asset.id
        let identityToPreserve = queueCurrentAssetID ?? displayedAssetID
        let candidateQueue: [CanvasMediaItem]
        if settings.queueMode == .shuffle {
            let ordered = QueueBuilder.build(assets, mode: .shuffle, repeatEnabled: true,
                                             shuffleSeed: Int.random(in: Int.min...Int.max))
            shuffleCycle.reconcile(ordered)
            let byID = Dictionary(ordered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // A completed saved cycle may start a new one on reopening.
            let retainsCurrent = identityToPreserve.map { byID[$0] != nil } ?? false
            // While albums resolve on launch the queue can have an index
            // even though no visit has been displayed to resume.
            if (!retainsCurrent || (waitingForAlbums && displayedFrame == nil)),
               !ordered.isEmpty && shuffleCycle.pendingIDs().isEmpty
                && (libraryIsComplete?(settings) ?? true) {
                beginShuffleCycle()
            }
            candidateQueue = shuffleCycle.orderedIDs.compactMap { byID[$0] }
            cycleStore?.save(shuffleCycle)
        } else if rebuildQueue {
            candidateQueue = QueueBuilder.build(
                assets,
                mode: settings.queueMode,
                repeatEnabled: settings.repeatEnabled,
                previousIDs: previousIDs,
                recentAvoidance: settings.recentAvoidance,
                shuffleSeed: Int.random(in: Int.min...Int.max)
            )
        } else {
            candidateQueue = QueueBuilder.refresh(
                queue,
                with: assets,
                mode: settings.queueMode,
                repeatEnabled: settings.repeatEnabled,
                previousIDs: previousIDs,
                recentAvoidance: settings.recentAvoidance,
                shuffleSeed: Int.random(in: Int.min...Int.max)
            )
        }
        let preservedID = identityToPreserve.flatMap { id in candidateQueue.contains { $0.id == id } ? id : nil }
        let resumeID = replayingHistory ? historicalTargetID : settings.queueMode == .shuffle
            ? ((isRecovering || (waitingForAlbums && displayedFrame == nil) ? nil : preservedID) ?? shuffleCycle.pendingIDs().first)
            : identityToPreserve
        let candidateIndex = PlaybackQueueIdentity.index(
            for: resumeID,
            in: candidateQueue,
            fallbackIndex: currentIndex
        )
        let canPreserveFrame = PlaybackQueueIdentity.canPreserveDisplayedFrame(
            currentAssetID: displayedAssetID,
            queueCurrentAssetID: queueCurrentAssetID,
            displayedGroupIDs: displayedFrame?.layoutAssets.map(\.id) ?? [],
            candidateQueue: candidateQueue,
            forceReload: rebuildQueue
        )

        let previousGroupIDs = currentGroupIndices.map { queue[$0].id }
        let oldItems = Dictionary(queue.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changedSizes = Set(candidateQueue.compactMap { item -> String? in
            guard let old = oldItems[item.id], old.pixelWidth != item.pixelWidth || old.pixelHeight != item.pixelHeight else { return nil }
            return item.id
        })
        let candidateIDs = Set(candidateQueue.map(\.id))
        decodedImageSizes = decodedImageSizes.filter { candidateIDs.contains($0.key) && !changedSizes.contains($0.key) }
        futureQueue = candidateQueue
        if replayingHistory, let position = navigationHistory.current {
            queue = position.queue.compactMap { availableItems[$0.id] }
            currentIndex = PlaybackQueueIdentity.index(for: resumeID, in: queue, fallbackIndex: position.currentIndex)
        } else {
            queue = candidateQueue
            currentIndex = candidateIndex
        }
        queueCount = availableItems.count
        recoveryStartIndex = nil
        let readableIDs = Set(candidateQueue.map(\.id))
        if displayedFrame?.layoutAssets.contains(where: { !readableIDs.contains($0.id) }) == true {
            // Revoked or removed assets cannot remain visible while another
            // frame is loading, or remain available through navigation history.
            displayedFrame = nil
        }

        if settings.queueMode == .shuffle && shuffleCycle.pendingIDs().isEmpty && !(libraryIsComplete?(settings) ?? true) {
            // A partial library is not a completed cycle. Keep its durable seen
            // set across retries/restarts rather than looping the smaller pool.
            cancelTimer()
            retryTask?.cancel()
            loadTask?.cancel()
            loadGeneration &+= 1
            waitingForAlbums = true
            pendingFrameReload = false
            if !canPreserveFrame { displayedFrame = nil }
            errorMessage = displayedFrame == nil ? "Waiting for selected albums. Your shuffle progress is saved." : nil
            return
        }
        waitingForAlbums = false

        if canPreserveFrame && !isRecovering && !pendingFrameReload,
           (!changedSizes.isEmpty || (pairsPortraits && layoutAssets.count == 1)),
           previousGroupIDs != currentGroupIndices.map({ queue[$0].id }) {
            // The identities survived, but late dimensions changed the group.
            // Reuse the visible primary and repair its companions in place.
            pendingLayoutRefresh = true
            cancelTimer()
            loadTask?.cancel()
            loadGeneration &+= 1
            if playbackAllowed {
                await loadCurrent(generation: loadGeneration, transitionSeed: 1, gestureDirection: 0)
                startTimer()
            }
            return
        }
        if canPreserveFrame && !isRecovering && !pendingLayoutRefresh && !pendingFrameReload {
            if needsCompanionRepair { scheduleCompanionRecovery(generation: loadGeneration) }
            // Keep the current visual frame and its transition route intact;
            // only the future queue may have changed underneath it.
            if navigationHistory.positions.isEmpty { navigationHistory.reset(to: currentPosition) }
            startTimer()
            return
        }

        cancelTimer()
        retryTask?.cancel()
        loadTask?.cancel()
        // A gated reload still invalidates the frame. Keep that obligation
        // separate from rotation, which is allowed to reuse the current image.
        pendingFrameReload = true
        pendingLayoutRefresh = false
        loadGeneration &+= 1
        let generation = loadGeneration

        guard !queue.isEmpty else {
            pendingFrameReload = false
            displayedFrame = nil
            errorMessage = "Choose an album with playable media to start Canvas."
            return
        }

        guard playbackAllowed else { return }
        await loadCurrent(generation: generation, transitionSeed: 1, gestureDirection: 0)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        if displayedFrame != nil, queue.indices.contains(currentIndex), navigationHistory.positions.isEmpty {
            navigationHistory.reset(to: currentPosition)
        }
        startTimer()
    }

    /// Applies a settings edit to an already-presented frame. Duration edits
    /// restart only the current timer. Selection and layout edits reconcile
    /// the shuffle cycle and reload companions without forgetting coverage.
    func updateSettings(_ updatedSettings: CanvasSettings) async {
        cancelSwipe()
        // Photo counts, titles, and cloud mapping refreshes are metadata, not
        // a new user selection. Rebuilding for those changes consumes another
        // frame whenever an album gains a photo. Proven local-ID migrations
        // likewise retain the same effective selection.
        let sameSelection = settings.selectedAlbums.count == updatedSettings.selectedAlbums.count
            && zip(settings.selectedAlbums, updatedSettings.selectedAlbums).allSatisfy { old, new in
                old.source == new.source && (old.id == new.id || new.previousLocalIdentifiers.contains(old.id))
            }
        let requiresReload = !sameSelection
            || !settings.filters.hasSameMembershipFilters(as: updatedSettings.filters)
            || settings.queueMode != updatedSettings.queueMode
            || settings.recentAvoidance != updatedSettings.recentAvoidance
            || settings.layout != updatedSettings.layout
        if requiresReload {
            await reload(settings: updatedSettings, rebuildQueue: true)
        } else {
            settings = updatedSettings
            startTimer()
        }
    }

    /// Schedules and power limits gate the frame without changing the user's
    /// play/pause preference. The timer is cancelled while gated so a hidden
    /// slideshow cannot advance items behind the waiting screen.
    func setPlaybackAllowed(_ allowed: Bool) {
        guard sessionActive else { return }
        if !allowed { cancelSwipe() }
        let changed = playbackAllowed != allowed
        playbackAllowed = allowed
        if allowed {
            if changed && needsFrameLoad {
                scheduleLoad(generation: loadGeneration, transitionSeed: 1, gestureDirection: 0)
            } else {
                startTimer()
                if needsCompanionRepair { scheduleCompanionRecovery(generation: loadGeneration) }
            }
        } else {
            cancelTimer()
            companionRetryTask?.cancel()
            retryTask?.cancel()
            loadTask?.cancel()
            if changed { loadGeneration &+= 1 }
        }
    }

    private var needsFrameLoad: Bool {
        pendingLayoutRefresh || pendingFrameReload || isRecovering || (queue.indices.contains(currentIndex) && queue[currentIndex].id != currentAsset?.id)
    }

    func togglePlaying() {
        guard sessionActive else { return }
        isPlaying.toggle()
        if isPlaying {
            if needsFrameLoad && playbackAllowed {
                scheduleLoad(generation: loadGeneration, transitionSeed: 1, gestureDirection: 0)
            } else {
                startTimer()
                if needsCompanionRepair { scheduleCompanionRecovery(generation: loadGeneration) }
            }
        } else {
            cancelTimer()
            companionRetryTask?.cancel()
            retryTask?.cancel()
        }
    }
    @discardableResult func next() -> Bool { navigateByDisplayedGroup(direction: 1) }
    @discardableResult func previous() -> Bool { navigateByDisplayedGroup(direction: -1) }

    /// Rotation can change the visible companions without moving the primary
    /// photo. Refresh that group before navigation can count its new tiles.
    func updateCanvasSize(_ size: CGSize) {
        guard sessionActive, size.width > 0, size.height > 0, size != canvasSize else { return }
        cancelSwipe()
        let previousGroup = currentGroupIndices
        canvasSize = size
        guard currentGroupIndices != previousGroup else { return }
        pendingLayoutRefresh = true
        cancelTimer()
        retryTask?.cancel()
        loadTask?.cancel()
        loadGeneration &+= 1
        scheduleLoad(generation: loadGeneration, transitionSeed: 1, gestureDirection: 0)
    }

    /// Gestures and timed steps share the same published route.
    @discardableResult
    func navigateByDisplayedGroup(direction: Int, gestureDirection: Int = 0) -> Bool {
        cancelSwipe()
        guard sessionActive, playbackAllowed, !pendingLayoutRefresh, !pendingFrameReload else { return false }
        if let pendingDirection = pendingNavigationDirection {
            // Coalesce repeated input while a new destination loads. Reversing
            // cancels that one outstanding step instead of skipping the visible
            // frame and moving an extra step through committed history.
            guard direction.signum() != pendingDirection, let position = navigationHistory.current else { return false }
            pendingNavigationDirection = nil
            cancelTimer()
            retryTask?.cancel()
            loadTask?.cancel()
            loadGeneration &+= 1
            restoreHistoryPosition(position)
            scheduleLoad(generation: loadGeneration, transitionSeed: UInt64.random(in: UInt64.min...UInt64.max),
                         gestureDirection: gestureDirection)
            return true
        }
        if direction < 0, isRecovering, !navigationHistory.canMove(direction: -1),
           let position = navigationHistory.current {
            // A failed first forward step has no previous published entry.
            // Recover the retained frame, keeping the failed target available
            // for the next forward attempt rather than wrapping to another item.
            cancelTimer()
            retryTask?.cancel()
            loadTask?.cancel()
            loadGeneration &+= 1
            restoreHistoryPosition(position)
            scheduleLoad(generation: loadGeneration, transitionSeed: 1, gestureDirection: gestureDirection)
            return true
        }
        // If the user is moving through frames that were already shown, replay
        // the recorded route before asking the current queue for a new target.
        // This is what keeps Back tied to playback history after a reshuffle.
        if navigationHistory.canMove(direction: direction) {
            return advance(direction: direction, gestureDirection: gestureDirection)
        }

        if direction > 0, settings.queueMode != .shuffle, let position = unpublishedRetryPosition {
            let id = position.queue[position.currentIndex].id
            if let index = futureQueue.firstIndex(where: { $0.id == id }) {
                queue = futureQueue
                return advance(direction: direction, targetIndex: index, gestureDirection: gestureDirection)
            }
        }
        if settings.queueMode == .shuffle && direction > 0 {
            return advanceShuffle(gestureDirection: gestureDirection)
        }

        if direction > 0, settings.layout.supportsPairing {
            queue = futureQueue
            let pending = queue.indices.filter { !orderedDisplayed.contains(queue[$0].id) }
            if let next = pending.first(where: { !deferredIDs.contains(queue[$0].id) }) ?? pending.first {
                return advance(direction: direction, targetIndex: next, gestureDirection: gestureDirection)
            }
            guard settings.repeatEnabled, !queue.isEmpty else {
                isPlaying = false
                cancelTimer()
                return false
            }
            orderedDisplayed.removeAll()
            deferredIDs.removeAll()
            return advance(direction: direction, targetIndex: 0, gestureDirection: gestureDirection)
        }

        if direction < 0, pairsPortraits {
            // Extend the beginning of history from the last unvisited unit.
            // Exclude already paired companions even when they are far away.
            let remaining = queue.indices.filter { !cycleDisplayed.contains(queue[$0].id) }
            let indices = remaining.isEmpty ? Array(queue.indices) : remaining
            let groups = PlaybackGroupResolver.portraitGroups(
                imageSizes: indices.map { imageSize(for: queue[$0]) },
                singleMediaIndices: Set(indices.indices.filter { queue[indices[$0]].kind == .video }))
            guard let start = groups.last?.first else { return false }
            return advance(direction: direction, targetIndex: indices[start], gestureDirection: gestureDirection)
        }

        if direction > 0, settings.queueMode != .shuffle,
           let id = queue.indices.contains(currentIndex) ? queue[currentIndex].id : currentAsset?.id,
           let index = futureQueue.firstIndex(where: { $0.id == id }) {
            queue = futureQueue
            currentIndex = index
        }

        // Even a one-photo frame needs group-aware navigation: its previous
        // queue item may be the second tile of the portrait pair immediately
        // before it. Non-photo media remain single-surface boundaries.
        guard currentAsset?.kind == .photo else {
            return advance(direction: direction, gestureDirection: gestureDirection)
        }
        let imageSizes = queue.map { imageSize(for: $0) }
        let singleMediaIndices = Set(queue.indices.filter { PlaybackMediaSurfacePolicy.usesSingleTile(for: queue[$0].kind) })
        let targetSize = canvasSize.width > 0 && canvasSize.height > 0
            ? canvasSize
            : UIScreen.main.bounds.size
        let destination: Int?
        if direction > 0, let last = currentGroupIndices.last {
            // After rotation the primary can be between the queue's usual
            // group starts (for example [b,c] at index 1). Move beyond the
            // actual group instead of replaying c at the next global start.
            destination = last + 1 < queue.count ? last + 1 : (settings.repeatEnabled ? 0 : nil)
        } else {
            destination = PlaybackAdvancePolicy.destinationIndex(
                imageSizes: imageSizes,
                currentIndex: currentIndex,
                direction: direction,
                layout: settings.layout,
                canvasSize: targetSize,
                repeatEnabled: settings.repeatEnabled,
                usesDisplayedGroup: true,
                singleMediaIndices: singleMediaIndices
            )
        }
        guard let target = destination else {
            // A grouped slideshow has no valid forward destination at the
            // end when repeat is off. Do not fall back to the next raw item;
            // that would expose the second tile of the current group.
            isPlaying = false
            cancelTimer()
            return false
        }
        return advance(direction: direction, targetIndex: target, gestureDirection: gestureDirection)
    }

    @discardableResult
    private func advance(direction: Int, targetIndex: Int? = nil, gestureDirection: Int = 0) -> Bool {
        guard sessionActive, playbackAllowed, !queue.isEmpty else { return false }
        recoveryStartIndex = nil
        cancelTimer()
        retryTask?.cancel()
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        if let currentAsset { previousIDs.append(currentAsset.id); if previousIDs.count > 30 { previousIDs.removeFirst() } }

        if let historicalPosition = navigationHistory.move(direction: direction) {
            restoreHistoryPosition(historicalPosition)
            let transitionSeed = UInt64.random(in: UInt64.min...UInt64.max)
            scheduleLoad(
                generation: generation,
                transitionSeed: transitionSeed,
                gestureDirection: gestureDirection
            )
            return true
        }

        let nextIndex: Int?
        if let targetIndex, queue.indices.contains(targetIndex) {
            nextIndex = targetIndex
        } else {
            nextIndex = PlaybackIndexResolver.nextIndex(current: currentIndex, count: queue.count, direction: direction, repeatEnabled: settings.repeatEnabled)
        }
        guard let nextIndex else {
            isPlaying = false
            cancelTimer()
            return false
        }
        let recentlyDisplayedIDs = displayedFrame?.layoutAssets.map(\.id) ?? currentAsset.map { [$0.id] } ?? []
        let transitionSeed = UInt64.random(in: UInt64.min...UInt64.max)
        currentIndex = nextIndex
        if (!settings.layout.supportsPairing || orderedDisplayed.isEmpty), PlaybackAdvancePolicy.shouldShuffleAfterAdvance(
            direction: direction,
            targetIndex: targetIndex,
            currentIndex: currentIndex,
            shuffleEachLoop: settings.shuffleEachLoop
        ) {
            queue = QueueBuilder.buildNextCycle(
                queue,
                mode: settings.queueMode,
                previousIDs: recentlyDisplayedIDs,
                shuffleSeed: Int.random(in: Int.min...Int.max)
            )
            currentIndex = 0
        }
        futureQueue = queue
        replayingHistory = false
        pendingNavigationDirection = direction.signum()
        scheduleLoad(
            generation: generation,
            transitionSeed: transitionSeed,
            gestureDirection: gestureDirection
        )
        return true
    }

    private func beginShuffleCycle(deferring failed: Set<String> = []) {
        let previous = shuffleCycle.orderedIDs.compactMap { availableItems[$0] }
        let outgoing = Set(shuffleCycle.lastGroupIDs)
        var next = QueueBuilder.buildNextCycle(previous, mode: .shuffle,
            previousIDs: shuffleCycle.lastGroupIDs, shuffleSeed: shuffleSeed())
        // Keep failures eligible, but give a different playable photo the
        // first turn. A coincidentally identical shuffle can also be changed
        // without moving the outgoing slide back to the front.
        if !failed.isEmpty {
            // Retry before the outgoing group when possible. Always putting a
            // slow asset last would subject it to the short deadline forever.
            let playable = next.filter { !failed.contains($0.id) }
            let retry = next.filter { failed.contains($0.id) }
            let split = max(1, playable.firstIndex { outgoing.contains($0.id) } ?? playable.count)
            next = Array(playable.prefix(split)) + retry + playable.dropFirst(split)
        }
        if next.count > 1, next.map(\.id) == shuffleCycle.orderedIDs {
            if !outgoing.contains(next[1].id), !failed.contains(next[1].id) {
                next.swapAt(0, 1)
            } else if next.count > 2 {
                next.swapAt(next.count - 2, next.count - 1)
            }
        }
        deferredIDs = failed
        shuffleCycle.beginNextCycle(next)
    }

    private func advanceShuffle(gestureDirection: Int) -> Bool {
        let byID = availableItems
        var pending = shuffleCycle.pendingIDs()
        if pending.isEmpty {
            guard libraryIsComplete?(settings) ?? true else {
                waitingForAlbums = true
                cancelTimer()
                errorMessage = displayedFrame == nil ? "Waiting for selected albums. Your shuffle progress is saved." : nil
                return false
            }
            beginShuffleCycle()
            pending = shuffleCycle.pendingIDs()
        }
        queue = shuffleCycle.orderedIDs.compactMap { byID[$0] }
        queueCount = queue.count
        guard let id = pending.first, let index = queue.firstIndex(where: { $0.id == id }) else { return false }
        replayingHistory = false
        pendingNavigationDirection = 1
        recoveryStartIndex = nil
        cancelTimer()
        retryTask?.cancel()
        loadTask?.cancel()
        loadGeneration &+= 1
        currentIndex = index
        cycleStore?.save(shuffleCycle)
        // Record history only after a frame is actually published. A failed
        // destination must not become a replayable forward-history entry.
        scheduleLoad(generation: loadGeneration, transitionSeed: UInt64.random(in: UInt64.min...UInt64.max),
                     gestureDirection: gestureDirection)
        return true
    }

    private func restoreHistoryPosition(_ position: PlaybackHistoryPosition) {
        let id = position.queue[position.currentIndex].id
        replayingHistory = true
        recoveryStartIndex = nil
        queue = position.queue.compactMap { availableItems[$0.id] }
        queueCount = availableItems.count
        currentIndex = queue.firstIndex(where: { $0.id == id }) ?? 0
    }

    private var currentPosition: PlaybackHistoryPosition {
        PlaybackHistoryPosition(portraitPartnerID: pairsPortraits ? layoutAssets.dropFirst().first?.id : nil,
                                queue: queue, currentIndex: currentIndex)
    }

    private func scheduleLoad(generation: Int, transitionSeed: UInt64, gestureDirection: Int) {
        guard sessionActive, playbackAllowed else { return }
        retryTask?.cancel()
        companionRetryTask?.cancel()
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.loadCurrent(
                generation: generation,
                transitionSeed: transitionSeed,
                gestureDirection: gestureDirection
            )
            guard !Task.isCancelled, self.loadGeneration == generation else { return }
            self.startTimer()
        }
    }

    private func loadCurrent(generation: Int, transitionSeed: UInt64, gestureDirection: Int) async {
        // Visit each available item at most once in a recovery pass. Keep the
        // last good frame visible while skipping unavailable primary images.
        if let recoveryStartIndex, queue.indices.contains(recoveryStartIndex) {
            currentIndex = recoveryStartIndex
        }
        var firstAttemptIndex = currentIndex
        var attempted = 0
        var attemptedIDs = Set<String>()
        while attempted < queue.count {
            if queue.indices.contains(currentIndex) { attemptedIDs.insert(queue[currentIndex].id) }
            guard sessionActive, playbackAllowed, !Task.isCancelled, loadGeneration == generation else { return }
            if await loadFrame(generation: generation, transitionSeed: transitionSeed, gestureDirection: gestureDirection) {
                guard sessionActive, playbackAllowed, !Task.isCancelled, loadGeneration == generation else { return }
                isRecovering = false
                recoveryStartIndex = nil
                errorMessage = nil
                return
            }
            guard sessionActive, playbackAllowed, !Task.isCancelled, loadGeneration == generation else { return }
            if recordsPlaybackAudit { auditFailures += 1 }
            // Historical destinations are exact. A temporary download failure
            // must not silently substitute another photo and destroy the route.
            if replayingHistory { break }
            attempted += 1
            guard attempted < queue.count else { break }
            if settings.queueMode == .shuffle {
                if let next = queue.firstIndex(where: {
                    !shuffleCycle.displayedIDs.contains($0.id) && !attemptedIDs.contains($0.id)
                }) {
                    currentIndex = next
                } else {
                    // Only failed items remain. Never count them as displayed.
                    // Cross once into a full cycle if another previously shown
                    // photo can replace this slide. An empty new seen set and
                    // the per-pass attempt limit prevent an all-failed loop.
                    guard pendingNavigationDirection == 1 || displayedFrame == nil || isRecovering,
                          libraryIsComplete?(settings) ?? true,
                          queue.contains(where: { shuffleCycle.displayedIDs.contains($0.id)
                              && (displayedFrame == nil || $0.id != currentAsset?.id) }) else { break }
                    beginShuffleCycle(deferring: attemptedIDs)
                    queue = shuffleCycle.orderedIDs.compactMap { availableItems[$0] }
                    currentIndex = 0
                    firstAttemptIndex = 0
                }
            } else if settings.layout.supportsPairing {
                deferredIDs.insert(queue[currentIndex].id)
                guard let next = queue.firstIndex(where: {
                    !orderedDisplayed.contains($0.id) && !attemptedIDs.contains($0.id)
                }) else { break }
                currentIndex = next
            } else {
                guard let next = PlaybackIndexResolver.nextIndex(current: currentIndex, count: queue.count,
                    direction: 1, repeatEnabled: settings.repeatEnabled) else { break }
                currentIndex = next
            }
        }
        guard sessionActive, !Task.isCancelled, loadGeneration == generation else { return }
        if !replayingHistory, pendingNavigationDirection != nil, queue.indices.contains(firstAttemptIndex) {
            unpublishedRetryPosition = PlaybackHistoryPosition(queue: queue, currentIndex: firstAttemptIndex)
        }
        if let currentAsset, let retainedIndex = queue.firstIndex(where: { $0.id == currentAsset.id }) {
            currentIndex = retainedIndex
        }
        recoveryStartIndex = firstAttemptIndex
        pendingLayoutRefresh = false
        pendingFrameReload = false
        isRecovering = true
        pendingNavigationDirection = nil
        errorMessage = "Photos are temporarily unavailable. Canvas will try again shortly."
        scheduleRecovery(generation: generation, gestureDirection: gestureDirection)
    }

    private func scheduleRecovery(generation: Int, gestureDirection: Int) {
        retryTask?.cancel()
        guard sessionActive, playbackAllowed, isPlaying, !queue.isEmpty else { return }
        let delay = recoveryDelay
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.sessionActive, self.playbackAllowed, self.isPlaying,
                  self.loadGeneration == generation else { return }
            self.scheduleLoad(generation: generation, transitionSeed: 1, gestureDirection: gestureDirection)
        }
    }

    // A stalled final download must yield even if the provider ignores
    // cancellation. Reuse the same single-completion gate as PhotoKit so a
    // late result cannot publish into the next cycle or resume twice.
    private func loadImage(bounded: Bool, fetch: @escaping @MainActor () async -> UIImage?) async -> UIImage? {
        guard bounded else { return await fetch() }
        let request = PhotoImageRequest()
        let load = Task {
            if let image = await fetch() { request.finish(.success(image)) }
            else { request.finish(.failure(PhotoLibraryError.imageUnavailable)) }
        }
        let timeout = Task { [shuffleTailTimeout] in
            do { try await Task.sleep(for: shuffleTailTimeout) } catch { return }
            request.finish(.failure(PhotoLibraryError.imageUnavailable))
        }
        defer { load.cancel(); timeout.cancel() }
        return try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { request.install($0) }
        } onCancel: {
            request.finish(.failure(CancellationError()))
        }
    }

    private func loadFrame(generation: Int, transitionSeed: UInt64, gestureDirection: Int, repairing: Bool = false) async -> Bool {
        guard !Task.isCancelled, loadGeneration == generation else { return false }
        guard let asset = queue.indices.contains(currentIndex) ? queue[currentIndex] : nil else { return false }
        guard previewImageLoader != nil || imageLoader != nil else { return false }
        let retainedFrame = (pendingLayoutRefresh || repairing) && !pendingFrameReload && !isRecovering && displayedFrame?.asset.id == asset.id ? displayedFrame : nil
        if repairing && retainedFrame == nil { return false }
        if retainedFrame == nil {
            elapsed = 0
            progress = 0
        }
        errorMessage = nil
        if displayedFrame?.asset.id != asset.id {
            overlayCaption = nil
            overlayPlaceName = nil
        }
        currentMediaDuration = asset.appleAsset?.duration ?? 0
        if currentMediaDuration <= 0, asset.kind == .video, let url = asset.localURL {
            if let time = try? await AVURLAsset(url: url).load(.duration), time.isNumeric {
                currentMediaDuration = time.seconds
            }
        }
        guard !Task.isCancelled, loadGeneration == generation else { return false }
        let expectedID = asset.id
        let advancingShuffle = settings.queueMode == .shuffle && !replayingHistory
            && (pendingNavigationDirection == 1 || displayedFrame == nil || isRecovering)
        // Only distinguish the final one or two items. Avoid allocating a
        // second full pending queue for every photo in a large album.
        let seen = shuffleCycle.displayedIDs
        let remaining = advancingShuffle
            ? shuffleCycle.orderedIDs.lazy.filter { !seen.contains($0) }.prefix(3).count : 0
        let boundTail = remaining == 1 && !shuffleCycle.displayedIDs.isEmpty
        let image: UIImage?
        if let retainedFrame {
            image = retainedFrame.image
        } else if let previewImageLoader {
            // A preview can be queued on the main actor after the final
            // rendition arrives, while a companion is still loading. The
            // navigation generation alone cannot distinguish those callbacks.
            let request = UUID()
            activePreviewRequest = request
            let onPreview: (UIImage) -> Void = { [weak self] preview in
                Task { @MainActor in
                    guard let self, self.activePreviewRequest == request else { return }
                    let currentID = self.queue.indices.contains(self.currentIndex) ? self.queue[self.currentIndex].id : ""
                    guard !PhotoImageProgressPolicy.shouldIgnoreStale(
                        expectedID: expectedID,
                        incomingID: currentID,
                        generation: generation,
                        incomingGeneration: self.loadGeneration
                    ) else { return }
                    guard self.sessionActive else { return }
                    guard self.displayedFrame?.asset.id != expectedID || self.displayedImageIsPreview else { return }
                    // A transient thumbnail can disagree with the catalog or
                    // a previous decode. Keep the visible slide until the
                    // current rendition resolves that ambiguity. The final
                    // image (including an edit) always supplies its own aspect.
                    if self.displayedFrame != nil {
                        let known = PairLayoutResolver.orientation(for: self.imageSize(for: asset))
                        guard known == .unknown || known == PairLayoutResolver.orientation(for: preview.canvasDisplaySize) else { return }
                    }
                    // A wide preview alone cannot distinguish a thumbnail
                    // crop from a real landscape in the portrait-pair path.
                    if self.pairsPortraits && asset.kind != .video &&
                        PairLayoutResolver.orientation(for: preview.canvasDisplaySize) != .portrait { return }
                    self.rememberImageSize(preview, for: asset)
                    // Publish pairs/collages atomically. A primary-only preview
                    // otherwise renders as a zoomed single before its companion.
                    guard self.companionCandidates().isEmpty else { return }
                    self.commitDisplayedFrame(
                        asset: asset,
                        images: [preview],
                        assets: [asset],
                        transitionSeed: transitionSeed,
                        gestureDirection: gestureDirection,
                        isLayoutRefresh: self.displayedFrame?.asset.id == expectedID,
                        isPreview: true
                    )
                }
            }
            image = await loadImage(bounded: boundTail) {
                await previewImageLoader(asset, CGSize(width: 1800, height: 1800), onPreview)
            }
            if activePreviewRequest == request { activePreviewRequest = nil }
        } else if let imageLoader {
            image = await loadImage(bounded: boundTail) {
                await imageLoader(asset, CGSize(width: 1800, height: 1800))
            }
        } else {
            return false
        }
        guard !Task.isCancelled, loadGeneration == generation else { return false }
        if let image {
            rememberImageSize(image, for: asset)
            // Resolve grouping from decoded display sizes before the first
            // publication; provider dimensions can be missing or stale.
            var loadedImages = [image]
            var loadedAssets = [asset]
            var companions = companionCandidates()
            let horizontal = pairsPortraits
            // Continue a bounded search where it stopped, so an unavailable
            // prefix cannot starve a later partner on every repair attempt.
            if horizontal, let resume = resumeCompanionSearch, resume.primary == asset.id,
               let index = companions.firstIndex(where: { $0.id == resume.candidate }) {
                companions = Array(companions[index...]) + companions[..<index]
            }
            resumeCompanionSearch = nil
            var missingCompanion = false
            // Bound serial work on a cloud-heavy album. A final shuffle
            // companion also has a delivery deadline. Further attempts can
            // resume during recovery.
            let deadline = ContinuousClock.now + .seconds(4)
            for companion in companions {
                guard !Task.isCancelled, loadGeneration == generation else { return false }
                if horizontal && ContinuousClock.now >= deadline {
                    resumeCompanionSearch = (asset.id, companion.id)
                    missingCompanion = true
                    break
                }
                if horizontal, !replayingHistory, PairLayoutResolver.orientation(for: imageSize(for: companion)) == .landscape,
                   let localAspectProbe {
                    let size = await localAspectProbe(companion)
                    guard !Task.isCancelled, loadGeneration == generation else { return false }
                    guard let size, size.width > 0, size.height > 0 else { continue }
                    decodedImageSizes[companion.id] = size
                    guard PairLayoutResolver.orientation(for: size) == .portrait else { continue }
                }
                let companionImage: UIImage?
                if let retainedFrame,
                   let index = retainedFrame.layoutAssets.firstIndex(where: { $0.id == companion.id }),
                   retainedFrame.layoutImages.indices.contains(index) {
                    companionImage = retainedFrame.layoutImages[index]
                } else {
                    companionImage = await loadImage(bounded: horizontal && remaining == 2) { [imageLoader, previewImageLoader] in
                        let size = CGSize(width: 1000, height: 1000)
                        if let imageLoader { return await imageLoader(companion, size) }
                        return await previewImageLoader?(companion, size) { _ in }
                    }
                }
                if let companionImage {
                    guard !Task.isCancelled, loadGeneration == generation else { return false }
                    rememberImageSize(companionImage, for: companion)
                    if horizontal && PairLayoutResolver.orientation(for: imageSize(for: companion)) != .portrait {
                        // An edit can invalidate the catalog dimensions. Leave
                        // this landscape pending for its own turn.
                        continue
                    }
                    loadedImages.append(companionImage)
                    loadedAssets.append(companion)
                    if horizontal {
                        missingCompanion = false
                        break
                    }
                } else {
                    guard !Task.isCancelled, loadGeneration == generation else { return false }
                    if horizontal && replayingHistory && !pendingLayoutRefresh { return false }
                    if horizontal { deferredIDs.insert(companion.id) }
                    missingCompanion = true
                }
            }
            guard !Task.isCancelled, loadGeneration == generation else { return false }
            if !horizontal {
                let selectedIDs = Set(currentGroupIndices.map { queue[$0].id })
                let selected = zip(loadedAssets, loadedImages).filter { selectedIDs.contains($0.0.id) }
                loadedAssets = selected.map(\.0)
                loadedImages = selected.map(\.1)
            }
            if repairing {
                // A drag may already have staged a different route, or a
                // refresh may have removed the candidate during the download.
                guard swipe == nil, displayedFrame?.id == retainedFrame?.id,
                      loadedAssets.allSatisfy({ availableItems[$0.id] != nil }) else { return false }
            }
            needsCompanionRepair = missingCompanion
            // A failed probe is still the same visit. Leave the pixels,
            // audit, route and running timer alone.
            if repairing && loadedAssets.map(\.id) == layoutAssets.map(\.id) { return false }
            commitDisplayedFrame(
                asset: asset,
                images: loadedImages,
                assets: loadedAssets,
                transitionSeed: transitionSeed,
                gestureDirection: gestureDirection,
                isLayoutRefresh: retainedFrame != nil || displayedFrame?.asset.id == expectedID,
                isPreview: false,
                preservesIncompletePair: missingCompanion && loadedAssets.count == 1 && settings.layout.supportsPairing
            )
            if repairing { return true }
            if missingCompanion { scheduleCompanionRecovery(generation: generation) }
            else { companionRetryTask?.cancel() }
            refreshOverlayMetadata(for: asset, generation: generation)
            return true
        }
        // A preview already on this same item can stand in when HQ is missing.
        // Reusing a last-good still after a failed load is not a successful
        // recovery; skip/recovery must keep walking the queue.
        if displayedFrame?.asset.id == expectedID, displayedImageIsPreview, !isRecovering, !pendingFrameReload {
            refreshOverlayMetadata(for: asset, generation: generation)
            return true
        }
        return false
    }

    private func commitDisplayedFrame(
        asset: CanvasMediaItem,
        images: [UIImage],
        assets: [CanvasMediaItem],
        transitionSeed: UInt64,
        gestureDirection: Int,
        isLayoutRefresh: Bool,
        isPreview: Bool,
        preservesIncompletePair: Bool = false
    ) {
        cancelSwipe()
        var audit: PlaybackAuditContext?
        if recordsPlaybackAudit {
            let inShuffle = settings.queueMode == .shuffle
            if inShuffle, shuffleCycle.playbackAuditID == nil { shuffleCycle.playbackAuditID = UUID() }
            let alreadyCounted = inShuffle ? assets.filter { shuffleCycle.displayedIDs.contains($0.id) }.map(\.id) : []
            let eligible = inShuffle ? shuffleCycle.orderedIDs.count : availableItems.count
            let enginePending = inShuffle ? shuffleCycle.pendingIDs().count : nil
            audit = PlaybackAuditContext(
                cycleID: inShuffle ? shuffleCycle.playbackAuditID : nil,
                kind: replayingHistory || pendingNavigationDirection == -1 ? .history
                    : (isLayoutRefresh || displayedFrame == nil ? .refresh : .forward),
                eligible: eligible, pendingBeforeFrame: enginePending,
                previouslyCountedIDs: alreadyCounted, failedLoadsSinceLastFrame: auditFailures,
                sourcesResolved: auditSourcesResolved
            )
            auditFailures = 0
        }
        displayedFrame = DisplayedFrame(
            asset: asset,
            image: images[0],
            layoutImages: images,
            layoutAssets: assets,
            transitionSeed: transitionSeed,
            gestureDirection: gestureDirection,
            isLayoutRefresh: isLayoutRefresh,
            preservesIncompletePair: preservesIncompletePair,
            audit: audit
        )
        displayedImageIsPreview = isPreview
        if !replayingHistory {
            let current = navigationHistory.current
            let sameDestination = current.map { $0.queue[$0.currentIndex].id == asset.id } ?? false
            if !sameDestination {
                if pendingNavigationDirection == -1 { navigationHistory.prepend(currentPosition) }
                else { navigationHistory.append(currentPosition) }
            }
        }
        if pairsPortraits {
            navigationHistory.updatePortraitPartner(assets.dropFirst().first?.id)
        }
        if !replayingHistory, pendingNavigationDirection != nil { unpublishedRetryPosition = nil }
        pendingNavigationDirection = nil
        if !replayingHistory {
            let ids = assets.map(\.id)
            deferredIDs.subtract(ids)
            if settings.queueMode == .shuffle {
                shuffleCycle.recordDisplayed(ids)
                cycleStore?.save(shuffleCycle)
            } else {
                orderedDisplayed.formUnion(ids)
            }
        }
        pendingLayoutRefresh = false
        pendingFrameReload = false
        if !isPreview {
            prefetchImages?(Array(queue.dropFirst(currentIndex + 1).prefix(4)), CGSize(width: 700, height: 700))
        }
    }

    private func refreshOverlayMetadata(for asset: CanvasMediaItem, generation: Int) {
        metadataTask?.cancel()
        guard let overlayMetadataLoader else {
            overlayCaption = nil
            overlayPlaceName = nil
            return
        }
        // Optional captions must never hold the slideshow timer behind a
        // separate Photos data request. Only the latest request may label it.
        metadataTask = Task { [weak self] in
            let fields = await overlayMetadataLoader(asset)
            guard let self, !Task.isCancelled, self.sessionActive, self.loadGeneration == generation,
                  self.displayedFrame?.asset.id == asset.id else { return }
            self.overlayCaption = fields.caption
            self.overlayPlaceName = fields.placeName
        }
    }

    private var targetCanvasSize: CGSize {
        canvasSize.width > 0 && canvasSize.height > 0 ? canvasSize : UIScreen.main.bounds.size
    }

    private func imageSize(for item: CanvasMediaItem) -> CGSize {
        decodedImageSizes[item.id] ?? CGSize(width: item.pixelWidth, height: item.pixelHeight)
    }

    private func rememberImageSize(_ image: UIImage, for item: CanvasMediaItem) {
        let size = image.canvasDisplaySize
        if size.width > 0 && size.height > 0 { decodedImageSizes[item.id] = size }
    }

    private var pairsPortraits: Bool { settings.layout.pairsPortraits(in: targetCanvasSize) }

    private func expectedOrientation(for item: CanvasMediaItem) -> PairMediaOrientation {
        pairsPortraits ? PairLayoutResolver.orientation(for: imageSize(for: item)) : .unknown
    }

    private var cycleDisplayed: Set<String> {
        settings.queueMode == .shuffle ? shuffleCycle.displayedIDs : orderedDisplayed
    }

    /// Lazily fill the open half in stable cycle order. Only publication
    /// consumes a candidate. Each possible partner is tried once per pass,
    /// and failed candidates remain eligible for recovery or their own turn.
    private func portraitCandidates() -> [CanvasMediaItem] {
        guard queue.indices.contains(currentIndex) else { return [] }
        let primary = queue[currentIndex]
        guard primary.kind != .video, PairLayoutResolver.orientation(for: imageSize(for: primary)) == .portrait else { return [] }
        if pendingNavigationDirection == nil, let position = navigationHistory.current,
           position.queue[position.currentIndex].id == primary.id {
            if let id = position.portraitPartnerID, let partner = availableItems[id] {
                return [partner]
            }
            if replayingHistory { return [] }
        }
        var seen = cycleDisplayed
        if settings.queueMode == .shuffle && seen.isEmpty {
            // A separated partner can otherwise pull the outgoing portrait
            // straight back into the first slide despite the queue ordering.
            seen.formUnion(deferredIDs)
            if !shuffleCycle.lastGroupIDs.contains(primary.id) {
                seen.formUnion(shuffleCycle.lastGroupIDs)
            }
        }
        // Extending Back selects the last planned group. Its partner can
        // only follow its start, even when an earlier pair is still unseen.
        let extendingBack = pendingNavigationDirection == -1
        let wrappingBack = extendingBack && seen.contains(primary.id)
        let start = extendingBack ? currentIndex + 1 : 0
        var candidates: [CanvasMediaItem] = []
        var unverified: [CanvasMediaItem] = []
        for candidate in queue.dropFirst(start) where candidate.id != primary.id
            && candidate.kind != .video && (wrappingBack || !seen.contains(candidate.id)) {
            if PairLayoutResolver.orientation(for: imageSize(for: candidate)) != .landscape {
                candidates.append(candidate)
            } else if localAspectProbe != nil && decodedImageSizes[candidate.id] == nil {
                unverified.append(candidate)
            }
        }
        return candidates + unverified
    }

    private func companionCandidates() -> [CanvasMediaItem] {
        if pairsPortraits { return portraitCandidates() }
        guard queue.indices.contains(currentIndex), PlaybackMediaSurfacePolicy.allowsCompanions(for: queue[currentIndex].kind) else { return [] }
        if settings.layout.supportsPairing {
            let next = currentIndex + 1
            guard queue.indices.contains(next), PlaybackMediaSurfacePolicy.allowsCompanions(for: queue[next].kind) else { return [] }
            let primarySize = imageSize(for: queue[currentIndex])
            // Vertical pairing retains its adjacent landscape rule.
            let possiblePair = PairLayoutResolver.selection(imageSizes: [primarySize, primarySize],
                canvasSize: targetCanvasSize, requestedLayout: settings.layout)
            guard possiblePair.indices.count == 2 else { return [] }
            let nextOrientation = PairLayoutResolver.orientation(for: imageSize(for: queue[next]))
            guard nextOrientation == .unknown || nextOrientation == PairLayoutResolver.targetOrientation(canvasSize: targetCanvasSize) else { return [] }
            if !replayingHistory && cycleDisplayed.contains(queue[next].id)
                && !(displayedFrame?.asset.id == queue[currentIndex].id && layoutAssets.contains { $0.id == queue[next].id }) { return [] }
            return [queue[next]]
        }
        return currentGroupIndices.dropFirst().map { queue[$0] }
    }

    private func scheduleCompanionRecovery(generation: Int) {
        // Frequent Photos refreshes must not keep postponing a healthy retry.
        if let companionRetryTask, !companionRetryTask.isCancelled, companionRetryGeneration == generation { return }
        companionRetryTask?.cancel()
        guard sessionActive, playbackAllowed, isPlaying, needsCompanionRepair,
              let id = displayedFrame?.asset.id else { return }
        companionRetryGeneration = generation
        companionRetryTask = Task { [weak self, recoveryDelay] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: recoveryDelay) } catch { return }
                guard let self, self.sessionActive, self.playbackAllowed, self.isPlaying,
                      self.needsCompanionRepair, self.loadGeneration == generation, self.currentAsset?.id == id,
                      self.queue.indices.contains(self.currentIndex), self.queue[self.currentIndex].id == id else { return }
                // Repair is optional. Unlike rotation it must not lock manual
                // navigation or suspend autoplay while iCloud responds.
                guard self.swipe == nil else { continue }
                let changed = await self.loadFrame(generation: generation, transitionSeed: 1,
                                                   gestureDirection: 0, repairing: true)
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                if changed { self.startTimer() }
                if !self.needsCompanionRepair { return }
            }
        }
    }

    private var currentGroupIndices: [Int] {
        guard queue.indices.contains(currentIndex) else { return [] }
        if pairsPortraits {
            guard let partner = portraitCandidates().first,
                  let index = queue.firstIndex(where: { $0.id == partner.id }) else { return [currentIndex] }
            return [currentIndex, index]
        }
        let imageSizes = queue.map { imageSize(for: $0) }
        let singleMediaIndices = Set(queue.indices.filter { PlaybackMediaSurfacePolicy.usesSingleTile(for: queue[$0].kind) })
        let targetSize = canvasSize.width > 0 && canvasSize.height > 0
            ? canvasSize
            : UIScreen.main.bounds.size
        let group = PlaybackGroupResolver.selection(
            imageSizes: imageSizes,
            currentIndex: currentIndex,
            layout: settings.layout,
            canvasSize: targetSize,
            singleMediaIndices: singleMediaIndices
        )
        guard (settings.queueMode == .shuffle || settings.layout.supportsPairing) && !replayingHistory else { return group.indices }
        let retainedIDs = Set(displayedFrame?.layoutAssets.map(\.id) ?? [])
        return group.indices.filter { index in
            index == currentIndex || !cycleDisplayed.contains(queue[index].id)
                || (displayedFrame?.asset.id == queue[currentIndex].id && retainedIDs.contains(queue[index].id))
        }
    }

    private func startTimer() {
        cancelTimer()
        guard swipe == nil, sessionActive, playbackAllowed, isPlaying, !waitingForAlbums, !isRecovering, !pendingLayoutRefresh, !pendingFrameReload, !queue.isEmpty,
              let frame = displayedFrame,
              let currentAsset else { return }

        let duration = PlaybackTimingPolicy.duration(
            for: currentAsset.kind,
            settings: settings,
            mediaDuration: currentMediaDuration
        )
        let generation = loadGeneration
        let frameID = frame.id
        let token = timerToken
        let initialElapsed = min(max(elapsed, 0), duration)
        let startedAt = Date()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.sessionActive, !Task.isCancelled,
                      self.timerToken == token,
                      self.loadGeneration == generation,
                      self.displayedFrame?.id == frameID,
                      self.playbackAllowed,
                      self.isPlaying else { return }

                let elapsed = min(duration, initialElapsed + Date().timeIntervalSince(startedAt))
                self.elapsed = elapsed
                self.progress = min(elapsed / duration, 1)
                guard elapsed >= duration else { continue }

                // Timed transitions must replace the displayed group as a
                // whole, just like a swipe, rather than advancing one tile.
                self.navigateByDisplayedGroup(direction: 1)
                return
            }
        }
    }

    private func cancelTimer() {
        timerToken &+= 1
        timerTask?.cancel()
        timerTask = nil
    }
}
