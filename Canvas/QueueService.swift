import Foundation

struct QueueBuilder {
    static func build(_ assets: [CanvasMediaItem], mode: QueueMode, repeatEnabled: Bool, previousIDs: [String] = [], recentAvoidance: Int = 0, shuffleSeed: Int = 0) -> [CanvasMediaItem] {
        let uniqueAssets = deduplicatedByID(assets)
        guard !uniqueAssets.isEmpty else { return [] }
        var output: [CanvasMediaItem]
        switch mode {
        case .shuffle:
            var generator = SeededGenerator(seed: UInt64(bitPattern: Int64(shuffleSeed)) ^ UInt64(uniqueAssets.count))
            output = shuffledAcrossLibraries(uniqueAssets, using: &generator)
        case .albumOrder: output = uniqueAssets
        case .oldestFirst: output = uniqueAssets.sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
        case .newestFirst: output = uniqueAssets.sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        case .filename: output = uniqueAssets.sorted { $0.filename.localizedCaseInsensitiveCompare($1.filename) == .orderedAscending }
        case .favoritesFirst: output = uniqueAssets.sorted { $0.isFavorite && !$1.isFavorite }
        }
        if recentAvoidance > 0 && output.count > recentAvoidance {
            let recent = Set(previousIDs.suffix(recentAvoidance))
            let preferred = output.filter { !recent.contains($0.id) }
            let held = output.filter { recent.contains($0.id) }
            output = preferred + held
        }
        return repeatEnabled ? output : Array(output.prefix(output.count))
    }

    /// Builds the next complete playback cycle. A cycle always contains each
    /// available media identifier exactly once; reshuffling changes only the
    /// order between cycles, never the number of times an item appears inside
    /// one cycle. The recently displayed group is moved away from the cycle
    /// boundary when there are enough other items to do so.
    static func buildNextCycle(
        _ assets: [CanvasMediaItem],
        mode: QueueMode,
        previousIDs: [String] = [],
        shuffleSeed: Int = 0
    ) -> [CanvasMediaItem] {
        let next = build(
            assets,
            mode: mode,
            repeatEnabled: true,
            shuffleSeed: shuffleSeed
        )
        guard next.count > 1, !previousIDs.isEmpty else { return next }

        let previous = Set(previousIDs)
        let other = next.filter { !previous.contains($0.id) }
        // Partition the whole outgoing group, even when the existing order is
        // reused. After download recovery its tiles may be scattered through
        // that order; a rotation alone could immediately repeat a companion.
        if !other.isEmpty { return other + next.filter { previous.contains($0.id) } }

        // Every available item may have been in the outgoing displayed group
        // for a very small library. A repeat is unavoidable in that case, but
        // still avoid repeating the last tile when another choice exists.
        if let lastID = previousIDs.last,
           let firstDifferentIndex = next.firstIndex(where: { $0.id != lastID }) {
            return rotated(next, startingAt: firstDifferentIndex)
        }
        return next
    }

    /// Refreshes the media backing a queue without treating a provider
    /// notification as a new slideshow session. Existing identifiers keep
    /// their playback order; newly discovered media is appended in the
    /// configured order. A settings-driven rebuild should continue to call
    /// `build` so an intentional shuffle or filter change can take effect.
    static func refresh(
        _ existingQueue: [CanvasMediaItem],
        with assets: [CanvasMediaItem],
        mode: QueueMode,
        repeatEnabled: Bool,
        previousIDs: [String] = [],
        recentAvoidance: Int = 0,
        shuffleSeed: Int = 0
    ) -> [CanvasMediaItem] {
        guard !assets.isEmpty else { return [] }
        guard !existingQueue.isEmpty else {
            return build(
                assets,
                mode: mode,
                repeatEnabled: repeatEnabled,
                previousIDs: previousIDs,
                recentAvoidance: recentAvoidance,
                shuffleSeed: shuffleSeed
            )
        }

        var latestByID: [String: CanvasMediaItem] = [:]
        latestByID.reserveCapacity(assets.count)
        for asset in assets {
            latestByID[asset.id] = asset
        }

        let surviving = deduplicatedByID(existingQueue.compactMap { latestByID[$0.id] })
        guard !surviving.isEmpty else {
            return build(
                assets,
                mode: mode,
                repeatEnabled: repeatEnabled,
                previousIDs: previousIDs,
                recentAvoidance: recentAvoidance,
                shuffleSeed: shuffleSeed
            )
        }

        let survivingIDs = Set(surviving.map(\.id))
        let additions = assets.filter { !survivingIDs.contains($0.id) }
        guard !additions.isEmpty else { return surviving }

        return surviving + build(
            additions,
            mode: mode,
            repeatEnabled: true,
            previousIDs: previousIDs,
            recentAvoidance: recentAvoidance,
            shuffleSeed: shuffleSeed
        )
    }

    /// Shuffle the complete selected-media pool while preventing a large
    /// album from crowding out smaller selected albums. Each library bucket
    /// contributes randomized items in small orientation runs, and the run
    /// order changes every round. Keeping runs short makes a same-orientation
    /// pair available without putting the entire slideshow into one portrait
    /// or landscape band.
    private static func shuffledAcrossLibraries(
        _ assets: [CanvasMediaItem],
        using generator: inout SeededGenerator
    ) -> [CanvasMediaItem] {
        let bands = Dictionary(grouping: assets, by: orientationKey)
        var bandKeys = bands.keys.sorted()
        var shuffledBands: [String: [CanvasMediaItem]] = [:]
        var positions: [String: Int] = [:]
        for key in bandKeys {
            guard let band = bands[key] else { continue }
            shuffledBands[key] = shuffledLibraryBuckets(band, using: &generator)
            positions[key] = 0
        }

        var output: [CanvasMediaItem] = []
        output.reserveCapacity(assets.count)
        while !bandKeys.isEmpty {
            bandKeys.shuffle(using: &generator)
            var nextKeys: [String] = []
            nextKeys.reserveCapacity(bandKeys.count)
            for key in bandKeys {
                guard let band = shuffledBands[key], let start = positions[key], start < band.count else { continue }
                let end = min(start + 2, band.count)
                output.append(contentsOf: band[start..<end])
                positions[key] = end
                if end < band.count { nextKeys.append(key) }
            }
            bandKeys = nextKeys
        }
        return output
    }

    private static func shuffledLibraryBuckets(
        _ assets: [CanvasMediaItem],
        using generator: inout SeededGenerator
    ) -> [CanvasMediaItem] {
        var buckets = Dictionary(grouping: assets, by: libraryKey)
        var activeKeys = buckets.keys.sorted()
        for key in activeKeys {
            buckets[key]?.shuffle(using: &generator)
        }

        var output: [CanvasMediaItem] = []
        output.reserveCapacity(assets.count)
        // Keep shuffled buckets immutable. Copying a bucket on every pop
        // made a single large album quadratic. Preserve the original RNG order.
        var remaining = buckets.mapValues(\.count)
        while !activeKeys.isEmpty {
            activeKeys.shuffle(using: &generator)
            var nextKeys: [String] = []
            nextKeys.reserveCapacity(activeKeys.count)
            for key in activeKeys {
                guard let count = remaining[key], count > 0, let bucket = buckets[key] else { continue }
                output.append(bucket[count - 1])
                remaining[key] = count - 1
                if count > 1 { nextKeys.append(key) }
            }
            activeKeys = nextKeys
        }
        return output
    }

    private static func orientationKey(for asset: CanvasMediaItem) -> String {
        guard asset.pixelWidth > 0, asset.pixelHeight > 0 else { return "unknown" }
        return asset.pixelHeight > asset.pixelWidth ? "portrait" : "landscape"
    }

    private static func libraryKey(for asset: CanvasMediaItem) -> String {
        "\(asset.source.rawValue)|\(asset.libraryID ?? asset.albumTitle)"
    }

    private static func deduplicatedByID(_ assets: [CanvasMediaItem]) -> [CanvasMediaItem] {
        var seen = Set<String>()
        return assets.filter { seen.insert($0.id).inserted }
    }

    private static func rotated(_ assets: [CanvasMediaItem], startingAt index: Int) -> [CanvasMediaItem] {
        guard assets.indices.contains(index), index > 0 else { return assets }
        return Array(assets[index...]) + Array(assets[..<index])
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0xA5A5A5A5 : seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// Durable shuffle bookkeeping uses identities, never a cache size or queue
/// index. Only committed visible tiles are consumed; failed downloads remain
/// pending until they load or leave the eligible selection.
struct ShuffleCycle: Codable {
    var orderedIDs: [String] = []
    var displayedIDs: Set<String> = []
    var lastGroupIDs: [String] = []
    // Optional so checkpoints from older releases keep their order and progress.
    var playbackAuditID: UUID?

    mutating func reconcile(_ orderedAssets: [CanvasMediaItem]) {
        let eligible = Set(orderedAssets.map(\.id))
        var known = Set<String>()
        orderedIDs = orderedIDs.filter { eligible.contains($0) && known.insert($0).inserted }
        orderedIDs += orderedAssets.map(\.id).filter { known.insert($0).inserted }
    }

    func pendingIDs() -> [String] {
        orderedIDs.filter { !displayedIDs.contains($0) }
    }

    mutating func recordDisplayed(_ ids: [String]) {
        displayedIDs.formUnion(ids)
        lastGroupIDs = ids
    }

    mutating func beginNextCycle(_ orderedAssets: [CanvasMediaItem]) {
        playbackAuditID = nil
        orderedIDs = []
        displayedIDs = []
        reconcile(orderedAssets)
    }
}
