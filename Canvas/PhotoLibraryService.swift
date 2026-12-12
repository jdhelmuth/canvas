import Foundation
import Photos
import UIKit
import AVFoundation
import ImageIO

enum PhotoAuthorizationState: Equatable {
    case notDetermined, limited, authorized, denied, restricted
    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .limited: self = .limited
        case .authorized: self = .authorized
        case .denied: self = .denied
        case .restricted: self = .restricted
        @unknown default: self = .denied
        }
    }
    var canRead: Bool { self == .authorized || self == .limited }
    /// Full read/write access is required to create, re-fetch, and verify a
    /// dedicated user album without risking duplicate or misplaced copies.
    var canManageGoogleMirrorAlbums: Bool { self == .authorized }
    var explanation: String? {
        switch self {
        case .limited: "Photos access is limited. Canvas can browse the items you selected in Photos, but Full Access is required to create or reuse the dedicated Apple Photos album for a Google import."
        case .denied: "Photos access is off. Enable it in Settings to choose albums or mirror a saved Google import into its dedicated Apple Photos album."
        case .restricted: "Photos access is restricted by this device or account."
        default: nil
        }
    }
}

/// Collection identifiers, not names or cached counts, define a selection.
/// Missing selections remain saved until the user explicitly repairs them.
enum AlbumSelectionResolution {
    enum RepairError: Error { case fullAccessRequired, invalidMapping, ambiguousReplacement }

    static func missing(_ selected: [AlbumReference], available: [AlbumReference]) -> [AlbumReference] {
        let ids = Set(available.filter { $0.source == .applePhotos }.map(\.id))
        return selected.filter { $0.source == .applePhotos && !ids.contains($0.id) }
    }

    static func warning(selected: [AlbumReference], available: [AlbumReference], authorization: PhotoAuthorizationState, checking: Bool = false) -> String? {
        guard selected.contains(where: { $0.source == .applePhotos }) else { return nil }
        guard authorization.canRead else { return "Selected Apple Photos albums are unavailable. Review Photos access in Settings." }
        let unavailable = missing(selected, available: available)
        guard !unavailable.isEmpty else { return nil }
        let names = unavailable.map(\.title).joined(separator: ", ")
        if authorization == .limited { return "Some selected albums are unavailable with Limited Photos access: \(names). Your selections are saved. Review Photos access or reconnect in Selected albums." }
        if checking { return "Checking selected albums: \(names). Your selections are saved; Canvas retries automatically." }
        return "Selected albums are not currently available to Canvas: \(names). Your selections are saved and Canvas will retry automatically. Check that these albums are visible in Photos on this device."
    }

    /// Only an explicit old-ID/new-ID mapping may repair a selection. A title
    /// alone never triggers automatic substitution, including after sync.
    static func repairing(_ selected: [AlbumReference], mapping: [String: String], available: [AlbumReference], authorization: PhotoAuthorizationState) throws -> [AlbumReference] {
        guard authorization == .authorized else { throw RepairError.fullAccessRequired }
        let unresolved = missing(selected, available: available)
        guard !mapping.isEmpty, Set(mapping.keys).isSubset(of: Set(unresolved.map(\.id))) else { throw RepairError.invalidMapping }
        return try selected.map { original in
            guard let replacementID = mapping[original.id] else { return original }
            let candidates = available.filter {
                $0.source == original.source && $0.title == original.title && $0.subtype == original.subtype
                    && $0.isSmart == original.isSmart && $0.isShared == original.isShared
            }
            guard candidates.count == 1, candidates[0].id == replacementID else { throw RepairError.ambiguousReplacement }
            var replacement = retainingIdentity(candidates[0], from: original)
            replacement.cloudIdentifier = candidates[0].cloudIdentifier
            return replacement
        }
    }

    static func retainingIdentity(_ replacement: AlbumReference, from original: AlbumReference) -> AlbumReference {
        var result = replacement
        result.cloudIdentifier = replacement.cloudIdentifier ?? original.cloudIdentifier
        result.previousLocalIdentifiers = Array(Set(original.previousLocalIdentifiers + replacement.previousLocalIdentifiers
            + (original.id == replacement.id ? [] : [original.id]))).filter { $0 != replacement.id }.sorted()
        return result
    }

    /// Commit against both saved and available rows. A missing row is removed
    /// only when its checkbox was explicitly cleared, never by catalog absence.
    static func committing(selectedIDs: Set<String>, saved: [AlbumReference], available: [AlbumReference]) -> [AlbumReference] {
        var seen = Set<String>()
        let current = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return (saved.map { original in current[original.id].map { retainingIdentity($0, from: original) } ?? original } + available)
            .filter { selectedIDs.contains($0.id) && seen.insert($0.id).inserted }
    }

    /// A refresh may rename/reidentify saved rows while the picker is open.
    /// Carry those identities across without undoing uncommitted checkbox edits.
    static func updatingDraft(_ draft: Set<String>, from old: [AlbumReference], to new: [AlbumReference]) -> Set<String> {
        let oldIDs = Set(old.map(\.id))
        let newIDs = Set(new.map(\.id))
        var result = draft.subtracting(oldIDs.subtracting(newIDs))
        for reference in new where !oldIDs.contains(reference.id) {
            let predecessors = Set(reference.previousLocalIdentifiers).intersection(oldIDs)
            if predecessors.isEmpty || !predecessors.isDisjoint(with: draft) { result.insert(reference.id) }
        }
        return result
    }
}

/// Foreground recovery continues at a capped rate even when Photos sends no
/// change notification. Only the initial short burst is a "checking" phase.
enum AlbumRecoverySchedule {
    static func delay(after attempt: Int) -> TimeInterval {
        let delays: [TimeInterval] = [1, 3, 8, 30, 60, 120, 300]
        return delays[min(max(0, attempt), delays.count - 1)]
    }
}

@MainActor
final class AlbumRecoveryRunner {
    private var task: Task<Void, Never>?
    private let sleep: (TimeInterval) async throws -> Void
    private let refresh: () -> Bool
    private let checking: (Bool) -> Void

    init(sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         refresh: @escaping () -> Bool, checking: @escaping (Bool) -> Void) {
        self.sleep = sleep; self.refresh = refresh; self.checking = checking
    }

    func start() {
        guard task == nil else { return }
        checking(true)
        task = Task { @MainActor [weak self, sleep] in
            var attempt = 0
            while !Task.isCancelled {
                do { try await sleep(AlbumRecoverySchedule.delay(after: attempt)) } catch { return }
                guard let runner = self, !Task.isCancelled else { return }
                let needsRecovery = runner.refresh()
                attempt += 1
                if attempt >= 3 || !needsRecovery { runner.checking(false) }
                if !needsRecovery { runner.task = nil; return }
            }
        }
    }

    func stop() { task?.cancel(); task = nil; checking(false) }
    deinit { task?.cancel() }
}

/// Classifies a Photos notification without treating asset membership as an
/// identity failure. 1.0.9 already retries a full catalog rebuild; photo-add
/// events need this split so a still-playable selection is not dropped.
enum AlbumRefreshKind: Equatable {
    case none
    case contentOnly
    case identityAndContent
}

struct PhotoLibraryChangeSummary: Equatable {
    var collectionIdentityChanged = false
    var collectionsWereRefetchedWithoutIncrementalDetails = false
    var collectionMetadataChanged = false
}

enum AlbumObservationPolicy {
    static func incorporateIncrementalChange(
        hasDetails: Bool,
        hasIncrementalChanges: Bool,
        insertedCount: Int,
        removedCount: Int,
        changedCount: Int,
        into summary: inout PhotoLibraryChangeSummary
    ) {
        guard hasDetails else { return }
        if !hasIncrementalChanges {
            summary.collectionsWereRefetchedWithoutIncrementalDetails = true
            return
        }
        if insertedCount > 0 || removedCount > 0 {
            summary.collectionIdentityChanged = true
        }
        if changedCount > 0 {
            summary.collectionMetadataChanged = true
        }
    }

    static func refreshKind(_ summary: PhotoLibraryChangeSummary, hasTrackedAlbums: Bool) -> AlbumRefreshKind {
        if summary.collectionsWereRefetchedWithoutIncrementalDetails || summary.collectionIdentityChanged {
            return .identityAndContent
        }
        if summary.collectionMetadataChanged || hasTrackedAlbums {
            return .contentOnly
        }
        return .none
    }
}

enum AlbumRefreshApplicationPolicy {
    /// Membership-only updates normally skip identity rebuild. Unresolved
    /// selections still need another identifier pass so a later catalog/cloud
    /// proof can clear the warning without waiting for the recovery timer.
    static func rebuildsIdentity(
        kind: AlbumRefreshKind,
        authorizationChanged: Bool,
        canRead: Bool,
        hasUnresolvedAlbums: Bool
    ) -> Bool {
        switch kind {
        case .none:
            return false
        case .identityAndContent:
            return true
        case .contentOnly:
            return authorizationChanged || !canRead || hasUnresolvedAlbums
        }
    }
}

enum AlbumChangeCoalescePolicy {
    static let interval: TimeInterval = 0.35

    static func merge(_ current: AlbumRefreshKind, incoming: AlbumRefreshKind) -> AlbumRefreshKind {
        switch (current, incoming) {
        case (.identityAndContent, _), (_, .identityAndContent): return .identityAndContent
        case (.contentOnly, _), (_, .contentOnly): return .contentOnly
        default: return .none
        }
    }
}

/// Playback may keep fetching a last-good collection while live identity
/// resolution is still failing. A last-good ID that PhotoKit still returns is
/// live availability, not a fake healthy state.
enum AlbumPlaybackIdentityPolicy {
    static func collection(
        selected: AlbumReference,
        liveResolved: AlbumReference?,
        lastPlayable: AlbumReference?,
        isTracked: Bool,
        catalog: AlbumReference?
    ) -> AlbumReference? {
        if let liveResolved { return liveResolved }
        if isTracked { return lastPlayable }
        return catalog
    }
}

enum AlbumTransientRetentionPolicy {
    static func retainedPlayable(
        previous: AlbumReference?,
        live: AlbumReference?,
        authorization: PhotoAuthorizationState
    ) -> AlbumReference? {
        if let live { return live }
        guard authorization.canRead else { return nil }
        return previous
    }
}

/// One resolution policy for warnings, playback, saved selections and presets.
/// Failed/ambiguous cloud mappings return nil. Names never establish identity.
enum AlbumIdentityResolver {
    static func resolve(_ original: AlbumReference, known: [AlbumReference], authorization: PhotoAuthorizationState,
                        lookup: (String) -> AlbumReference?, cloudID: (String) -> String?, localID: (String) -> String?,
                        catalog: [AlbumReference] = [], retained: AlbumReference? = nil) -> AlbumReference? {
        guard original.source == .applePhotos, authorization.canRead else { return nil }
        let allSuccessors = known.filter { $0.source == .applePhotos && $0.previousLocalIdentifiers.contains(original.id) }
        let successors = allSuccessors.filter { candidate in
            !allSuccessors.contains { $0.id != candidate.id && $0.previousLocalIdentifiers.contains(candidate.id) }
        }
        let successorIDs = Set(successors.map(\.id))
        guard successorIDs.count <= 1 else { return nil }
        let saved = known.filter { $0.source == .applePhotos && $0.id == original.id }
        let savedClouds = Set((saved + [original]).compactMap(\.cloudIdentifier))
        var identity = successors.first ?? original
        if successors.isEmpty {
            if savedClouds.count > 1 {
                // The same still-readable local object can prove which archived
                // cloud identity is current. Without that proof, keep ambiguity.
                guard let local = lookup(original.id), local.id == original.id else { return nil }
                // The existing local collection proves continuity even when
                // Photos returns a third cloud identity, newer than both the
                // saved selection and an old preset. Requiring the new value
                // to be in savedClouds incorrectly hides a readable album.
                // A missing cloud mapping cannot invalidate the exact local
                // collection. Keep its saved mapping until Photos supplies a
                // fresh one; never use conflicting clouds to choose another ID.
                identity.cloudIdentifier = (authorization == .authorized ? cloudID(local.id) : nil)
                    ?? original.cloudIdentifier
            } else { identity.cloudIdentifier = original.cloudIdentifier ?? savedClouds.first }
        }
        func finish(_ found: AlbumReference, requireCompatibleKind: Bool = true) -> AlbumReference? {
            guard found.source == .applePhotos else { return nil }
            // Same local identifier is the collection, even if Photos flickers
            // shared/regular subtype while iCloud commits a member. Smart vs
            // user album remains a different object and cannot be rebound.
            if requireCompatibleKind {
                guard found.isSmart == identity.isSmart else { return nil }
                if found.isSmart, found.subtype != identity.subtype { return nil }
            }
            var result = AlbumSelectionResolution.retainingIdentity(found, from: identity)
            result = AlbumSelectionResolution.retainingIdentity(result, from: original)
            // Keep the durable identity when available; capture legacy identities
            // only while their local collection still resolves under Full Access.
            // A successful local lookup establishes continuity even if Photos
            // revises its cloud mapping. Refresh it while that proof exists;
            // retaining a stale cloud ID forever defeats later local-ID recovery.
            result.cloudIdentifier = (authorization == .authorized ? cloudID(found.id) : nil) ?? identity.cloudIdentifier
            return result
        }
        if let found = lookup(identity.id) {
            return finish(found, requireCompatibleKind: found.id != identity.id)
        }
        // A last-good local identifier that PhotoKit still returns is the same
        // collection. Catalog enumeration may omit it while fetch-by-id works.
        if let retained, retained.id != identity.id, let found = lookup(retained.id) {
            return finish(found)
        }
        guard authorization == .authorized, let cloud = identity.cloudIdentifier else { return nil }
        if let mapped = localID(cloud), let found = lookup(mapped) { return finish(found) }
        let aliases = Set(identity.previousLocalIdentifiers + original.previousLocalIdentifiers)
        let candidates = aliases.compactMap { id -> AlbumReference? in
            guard let found = lookup(id), cloudID(id) == cloud else { return nil }
            return finish(found)
        }
        let uniqueAliasIDs = Set(candidates.map(\.id))
        if uniqueAliasIDs.count == 1 { return candidates.first }
        if uniqueAliasIDs.count > 1 { return nil }
        // TestFlight 1.0.10 (78) showed the settled unavailable banner for
        // Joey — Canvas after this reverse-mapping miss (not the Checking copy,
        // Limited copy, or denied copy). Catalog rows were not consulted for a
        // unique cloud identity. Titles still never bind.
        let catalogMatches = catalog.compactMap { candidate -> AlbumReference? in
            guard candidate.source == .applePhotos, cloudID(candidate.id) == cloud else { return nil }
            guard let found = lookup(candidate.id) else { return nil }
            return finish(found)
        }
        guard Set(catalogMatches.map(\.id)).count == 1 else { return nil }
        return catalogMatches.first
    }
}

/// Local recovery history lets an old preset find an explicitly repaired
/// identity even after that album was deselected and the app restarted.
struct AlbumIdentityHistory: Codable, Equatable {
    var records: [AlbumReference] = []

    mutating func record(_ reference: AlbumReference) {
        guard reference.source == .applePhotos else { return }
        var merged = reference
        let related = records.filter {
            $0.id == reference.id || reference.previousLocalIdentifiers.contains($0.id)
                || (reference.cloudIdentifier != nil && $0.cloudIdentifier == reference.cloudIdentifier)
        }
        for old in related { merged = AlbumSelectionResolution.retainingIdentity(merged, from: old) }
        merged.cloudIdentifier = reference.cloudIdentifier
        let replacedIDs = Set(related.map(\.id))
        records.removeAll { replacedIDs.contains($0.id) }
        records.append(merged)
        records.sort { $0.id < $1.id }
    }
}

struct GoogleApplePhotosMirrorResult: Equatable {
    let albumID: String
    let assetIDsByGoogleID: [String: String]
    let tombstoneGoogleIDs: Set<String>
    let addedCount: Int
    let alreadyMirroredCount: Int
    let failedGoogleIDs: Set<String>
}

enum GooglePhotosMirrorAssetState: String, Codable, Equatable {
    case active
    case removedByUser
}

struct GooglePhotosMirrorAssetEntry: Codable, Equatable {
    var contentHash: String
    var appleAssetID: String
    var markerFilename: String
    var state: GooglePhotosMirrorAssetState
    var lastVerifiedAt: Date
}

struct GooglePhotosMirrorAlbumEntry: Codable, Equatable {
    var title: String
    var appleAlbumID: String
    var albumRemovedByUser: Bool
    var pendingReason: String?
    var assetsByGoogleID: [String: GooglePhotosMirrorAssetEntry]
    var updatedAt: Date
}

struct GooglePhotosMirrorIndex: Codable, Equatable {
    static let currentSchemaVersion = 1
    var schemaVersion = currentSchemaVersion
    var albumsByCanvasID: [String: GooglePhotosMirrorAlbumEntry] = [:]
}

enum GooglePhotosMirrorIndexError: LocalizedError {
    case unsupportedSchema(Int)
    case couldNotPersist

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            "Canvas found a newer Apple Photos mirror index (schema \(version)) and stopped rather than overwrite it."
        case .couldNotPersist:
            "Canvas could not durably save the Apple Photos mirror mapping. The photos already added to Apple Photos were left untouched."
        }
    }
}

enum GooglePhotosMirrorAuthorizationPolicy {
    static func permitsNamedAlbumMirroring(_ status: PHAuthorizationStatus) -> Bool {
        status == .authorized
    }
}

enum GooglePhotosMirrorRetryPolicy {
    static func shouldOfferRetry(
        entry: GooglePhotosMirrorAlbumEntry?,
        expectedItemCount: Int,
        indexLoadFailed: Bool
    ) -> Bool {
        guard !indexLoadFailed else { return false }
        guard let entry else { return expectedItemCount > 0 }
        guard !entry.albumRemovedByUser else { return false }
        if entry.pendingReason != nil { return true }
        return entry.assetsByGoogleID.count < expectedItemCount
    }
}

enum GooglePhotosMirrorAlbumResolution: Equatable {
    case reuse(String)
    case create
    case failRemoved
    case failAmbiguous
    case failOwnershipUnverified
}

enum GooglePhotosMirrorAlbumResolutionPolicy {
    static func resolve(
        persistedAlbumID: String?,
        persistedAlbumRemoved: Bool,
        persistedAlbumAccessible: Bool,
        markerVerifiedAlbumIDs: [String],
        exactEditableAlbumIDs: [String],
        creationReceiptAlbumID: String? = nil,
        creationReceiptAlbumAccessible: Bool = false
    ) -> GooglePhotosMirrorAlbumResolution {
        if persistedAlbumRemoved { return .failRemoved }
        if let persistedAlbumID, !persistedAlbumID.isEmpty {
            if persistedAlbumAccessible { return .reuse(persistedAlbumID) }
            return .failRemoved
        }
        // Assets can belong to several albums. Their resource markers never
        // establish ownership of the collection that happens to contain them.
        // Only an exact collection ID recorded during our own creation can
        // recover the interval before the main mirror index was committed.
        if let creationReceiptAlbumID {
            return creationReceiptAlbumAccessible ? .reuse(creationReceiptAlbumID) : .failRemoved
        }
        if !markerVerifiedAlbumIDs.isEmpty || !exactEditableAlbumIDs.isEmpty { return .failOwnershipUnverified }
        return .create
    }
}

struct GooglePhotosMirrorAssetReconciliation {
    let entriesByGoogleID: [String: GooglePhotosMirrorAssetEntry]
    let recordsNeedingCreationByHash: [String: [GoogleMediaRecord]]
    /// Existing PHAssets found in another Canvas-owned mirror can be added to
    /// the current album. The Google ID mapping is retained so a failed
    /// membership write can remain pending without creating a duplicate asset.
    let assetIDsToAddToTargetByGoogleID: [String: String]
    let alreadyMirroredCount: Int
}

enum GooglePhotosMirrorAssetReconciliationPolicy {
    static func reconcile(
        records: [GoogleMediaRecord],
        persistedEntries: [String: GooglePhotosMirrorAssetEntry],
        accessibleAssetIDs: Set<String>,
        recoveredAssetIDsByContentHash: [String: String],
        sharedAssetIDsByGoogleID: [String: String] = [:],
        sharedAssetIDsByContentHash: [String: String] = [:],
        assetIDsInTargetAlbum: Set<String>? = nil,
        assetIDsAlreadyInTargetAlbum: Set<String> = [],
        verifiedAt: Date
    ) -> GooglePhotosMirrorAssetReconciliation {
        let recordIDs = Set(records.map(\.googleID))
        var entries = persistedEntries
        let recoveredAssetIDs = Set(recoveredAssetIDsByContentHash.values)
        let verifiedAssetIDs = accessibleAssetIDs.union(recoveredAssetIDs)
        for googleID in Array(entries.keys) where recordIDs.contains(googleID) {
            guard var entry = entries[googleID], entry.state == .active else { continue }
            if entry.appleAssetID.isEmpty || !accessibleAssetIDs.contains(entry.appleAssetID) {
                let hash = GoogleApplePhotosMirrorIdentity.canonicalContentHash(entry.contentHash)
                if let recoveredID = recoveredAssetIDsByContentHash[hash] {
                    entry.appleAssetID = recoveredID
                } else {
                    entry.state = .removedByUser
                }
            } else if let assetIDsInTargetAlbum,
                      !assetIDsInTargetAlbum.contains(entry.appleAssetID) {
                // The PHAsset still exists in All Photos, but the person
                // removed it from this Canvas-managed album. Preserve that
                // intent so a new Google ID with the same bytes cannot add it
                // back through cross-album deduplication.
                entry.state = .removedByUser
            }
            entry.lastVerifiedAt = verifiedAt
            entries[googleID] = entry
        }

        var assetIDByHash = recoveredAssetIDsByContentHash
        for entry in entries.values
        where entry.state == .active && verifiedAssetIDs.contains(entry.appleAssetID) {
            assetIDByHash[GoogleApplePhotosMirrorIdentity.canonicalContentHash(entry.contentHash)] = entry.appleAssetID
        }
        let tombstonedHashes = Set(entries.values.compactMap {
            $0.state == .removedByUser ? GoogleApplePhotosMirrorIdentity.canonicalContentHash($0.contentHash) : nil
        })

        var alreadyMirroredCount = 0
        var needsCreation: [String: [GoogleMediaRecord]] = [:]
        var assetIDsToAddToTargetByGoogleID: [String: String] = [:]
        for record in records {
            if let persisted = entries[record.googleID] {
                if persisted.state == .active { alreadyMirroredCount += 1 }
                continue
            }
            let hash = GoogleApplePhotosMirrorIdentity.canonicalContentHash(record.contentHash)
            let marker = GoogleApplePhotosMirrorIdentity.markerFilename(
                contentHash: hash,
                originalFilename: record.filename
            )
            if tombstonedHashes.contains(hash) {
                entries[record.googleID] = GooglePhotosMirrorAssetEntry(
                    contentHash: hash,
                    appleAssetID: "",
                    markerFilename: marker,
                    state: .removedByUser,
                    lastVerifiedAt: verifiedAt
                )
            } else if let assetID = sharedAssetIDsByGoogleID[record.googleID]
                        ?? assetIDByHash[hash]
                        ?? sharedAssetIDsByContentHash[hash] {
                entries[record.googleID] = GooglePhotosMirrorAssetEntry(
                    contentHash: hash,
                    appleAssetID: assetID,
                    markerFilename: marker,
                    state: .active,
                    lastVerifiedAt: verifiedAt
                )
                alreadyMirroredCount += 1
                if !assetIDsAlreadyInTargetAlbum.contains(assetID) {
                    assetIDsToAddToTargetByGoogleID[record.googleID] = assetID
                }
            } else {
                needsCreation[hash, default: []].append(record)
            }
        }
        return GooglePhotosMirrorAssetReconciliation(
            entriesByGoogleID: entries,
            recordsNeedingCreationByHash: needsCreation,
            assetIDsToAddToTargetByGoogleID: assetIDsToAddToTargetByGoogleID,
            alreadyMirroredCount: alreadyMirroredCount
        )
    }
}

/// Written from the PhotoKit creation block before it can commit. Unlike an
/// asset filename, this receipt identifies the collection Canvas created even
/// when every member is shared with another album. Missing collections are
/// never recreated from a receipt, preserving deletion intent after a crash.
final class GooglePhotosMirrorCreationReceiptStore: @unchecked Sendable {
    private struct Receipt: Codable {
        let canvasAlbumID: String
        let appleAlbumID: String
    }
    private let directory: URL

    init(directory: URL) { self.directory = directory }

    private func url(for canvasAlbumID: String) -> URL {
        directory.appendingPathComponent(GoogleApplePhotosMirrorIdentity.ownerToken(for: canvasAlbumID) + ".json")
    }

    func albumID(for canvasAlbumID: String) throws -> String? {
        let receiptURL = url(for: canvasAlbumID)
        guard FileManager.default.fileExists(atPath: receiptURL.path) else { return nil }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL))
        guard receipt.canvasAlbumID == canvasAlbumID, !receipt.appleAlbumID.isEmpty else {
            throw GooglePhotosMirrorIndexError.couldNotPersist
        }
        return receipt.appleAlbumID
    }

    func discardFailedCreation(canvasAlbumID: String, appleAlbumID: String) throws {
        guard try albumID(for: canvasAlbumID) == appleAlbumID else { return }
        try FileManager.default.removeItem(at: url(for: canvasAlbumID))
    }

    func record(canvasAlbumID: String, appleAlbumID: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Receipt(canvasAlbumID: canvasAlbumID, appleAlbumID: appleAlbumID))
        try data.write(to: url(for: canvasAlbumID), options: .atomic)
    }
}

final class GooglePhotosMirrorIndexStore {
    private let fileManager: FileManager
    let url: URL
    private(set) var index: GooglePhotosMirrorIndex
    private(set) var loadError: Error?

    init(fileManager: FileManager = .default, url: URL? = nil) {
        self.fileManager = fileManager
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Canvas", isDirectory: true)
        self.url = url ?? applicationSupport.appendingPathComponent("google-photos-mirror-index.json")
        do {
            let data = try Data(contentsOf: self.url)
            let decoded = try JSONDecoder().decode(GooglePhotosMirrorIndex.self, from: data)
            guard decoded.schemaVersion <= GooglePhotosMirrorIndex.currentSchemaVersion else {
                throw GooglePhotosMirrorIndexError.unsupportedSchema(decoded.schemaVersion)
            }
            index = decoded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            index = GooglePhotosMirrorIndex()
        } catch {
            index = GooglePhotosMirrorIndex()
            loadError = error
        }
    }

    func persist(_ updated: GooglePhotosMirrorIndex) throws {
        if let loadError { throw loadError }
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(updated)
            try data.write(to: url, options: .atomic)
            index = updated
        } catch {
            throw GooglePhotosMirrorIndexError.couldNotPersist
        }
    }
}

enum GoogleApplePhotosMirrorError: LocalizedError {
    case fullAccessRequired
    case managedAlbumRemoved
    case ambiguousRecovery
    case ownershipUnverified
    case albumCreationFailed
    case photoLibraryChangeFailed(String)

    var errorDescription: String? {
        switch self {
        case .fullAccessRequired:
            "Full Photos access is required to safely create and reuse a named Apple Photos album. In Settings, open Canvas → Photos and choose Full Access, then retry the Apple Photos album."
        case .managedAlbumRemoved:
            "The Apple Photos album previously created by Canvas was removed. Canvas preserved that deletion and did not create another album automatically."
        case .ambiguousRecovery:
            "Canvas found more than one editable Apple Photos album with the saved name and stopped rather than choosing a destination incorrectly. Rename or remove the extra album, then retry."
        case .ownershipUnverified:
            "Canvas found an Apple Photos album with the saved name, but it was not created by Canvas. Canvas did not adopt it or add anything to it; rename that album or choose a different Canvas album name, then retry."
        case .albumCreationFailed:
            "Apple Photos did not create the dedicated album. No existing user album was changed."
        case .photoLibraryChangeFailed(let message):
            "Apple Photos could not save this batch: \(message)"
        }
    }
}

private struct GoogleApplePhotosMirrorCandidate {
    let record: GoogleMediaRecord
    let sourceURL: URL
    let markerFilename: String
}

private final class PhotoKitPlaceholderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var albumIdentifier: String?
    private var assetIdentifiers: [String: String] = [:]
    private var creationReceiptError: Error?

    func setCreationReceiptError(_ error: Error) {
        lock.lock()
        creationReceiptError = error
        lock.unlock()
    }

    func setAlbumIdentifier(_ identifier: String) {
        lock.lock()
        albumIdentifier = identifier
        lock.unlock()
    }

    func setAssetIdentifier(_ identifier: String, for googleID: String) {
        lock.lock()
        assetIdentifiers[googleID] = identifier
        lock.unlock()
    }

    var snapshot: (albumID: String?, assets: [String: String], receiptError: Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (albumIdentifier, assetIdentifiers, creationReceiptError)
    }
}

/// PhotoKit must return an uncropped source for every Canvas media surface.
/// The foreground view is the single owner of the user's fit/fill choice; if
/// the request also uses aspect fill, Live Photos and stills can be cropped
/// once by PhotoKit and then cropped again by the renderer.
enum PhotoKitSourceFramingPolicy {
    nonisolated static let contentMode: PHImageContentMode = .aspectFit
}

/// Injectable read boundary used by simulator regressions. Production always
/// uses PhotoKit; this boundary has no write or permission-request operations.
@MainActor
final class PhotoLibraryReadAccess {
    var authorization: () -> PHAuthorizationStatus = { PHPhotoLibrary.authorizationStatus(for: .readWrite) }
    var cloudIdentity: (String) -> String? = { id in
        guard case .success(let cloud)? = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [id])[id] else { return nil }
        return cloud.stringValue
    }
    var localIdentity: (String) -> String? = { archived in
#if DEBUG && targetEnvironment(simulator)
        // Synthetic cloud strings belong only to the disposable recovery
        // fixture, including its next launch/cleanup. Never pass them to
        // PhotoKit, which requires its opaque archived identifier format.
        if archived.hasPrefix("fixture-") { return nil }
#endif
        let cloud = PHCloudIdentifier(stringValue: archived)
        guard case .success(let id)? = PHPhotoLibrary.shared().localIdentifierMappings(for: [cloud])[cloud] else { return nil }
        return id
    }
    var catalog: (PHFetchResult<PHAssetCollection>) -> [PHAssetCollection] = { fetch in
        var values: [PHAssetCollection] = []
        fetch.enumerateObjects { value, _, _ in values.append(value) }
        return values
    }
    var collection: (String) -> PHAssetCollection? = {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [$0], options: nil).firstObject
    }
    var assets: ([String]) -> PHFetchResult<PHAsset> = {
        PHAsset.fetchAssets(withLocalIdentifiers: $0, options: PhotoLibraryService.assetFetchOptions(includeHidden: true))
    }
    var members: (PHAssetCollection) -> PHFetchResult<PHAsset> = {
        PHAsset.fetchAssets(in: $0, options: PhotoLibraryService.assetFetchOptions(includeHidden: true))
    }
}

@MainActor
final class PhotoLibraryService: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    /// Canvas applies its own fit/fill decision after the image is loaded.
    /// Requesting aspectFill here would crop the source photo to the square
    /// thumbnail bounds before LayoutCanvas can calculate the correct crop.
    nonisolated static let displayImageContentMode = PhotoKitSourceFramingPolicy.contentMode

    @Published private(set) var authorization: PhotoAuthorizationState
    @Published private(set) var albums: [AlbumReference] = []
    @Published private(set) var libraryRevision = 0
    private let imageManager = PHCachingImageManager()
    private let defaults: UserDefaults
#if DEBUG && targetEnvironment(simulator)
    var simulatorReadAccess: PhotoLibraryReadAccess { readAccess }
#endif
    private let readAccess: PhotoLibraryReadAccess
    private var membership = AlbumMembershipSnapshot()
    private var memberFetches: [String: PHFetchResult<PHAsset>] = [:]
    private var collections: [String: PHAssetCollection] = [:]
    private var retainedAssets: [String: PHAsset] = [:]
    private var membershipGeneration: UInt64 = 0
    private var canSaveMembership = true
    private let membershipKey = "canvas.album-membership.v1"
    nonisolated private let notificationLock = NSLock()
    private var trackedReferences: [AlbumReference] = []
    private var resolvedReferences: [String: AlbumReference] = [:]
    private var lastPlayableReferences: [String: AlbumReference] = [:]
    private var cloudIdentities = AlbumCloudIdentityCache()
    private var identityHistory = AlbumIdentityHistory()
    private var canSaveIdentityHistory = true
    private let identityHistoryKey = "canvas.album-identities.v1"
    private var userAlbumFetch: PHFetchResult<PHAssetCollection>?
    private var smartAlbumFetch: PHFetchResult<PHAssetCollection>?
    private var pendingRefreshKind: AlbumRefreshKind = .none
    private var coalesceTask: Task<Void, Never>?
    private var snapshotGeneration: UInt64 = 0
    private lazy var recoveryRunner = AlbumRecoveryRunner(refresh: { [weak self] in
        guard let self, self.recoveryActive else { return false }
        self.refreshAlbumSnapshot(forceRevision: false)
        return self.authorization.canRead && self.needsRecovery
    }, checking: { [weak self] in self?.checkingAlbums = $0 })
    @Published private(set) var checkingAlbums = false
    private var recoveryActive = true

    /// Track saved selections and preset selections, without changing the user's
    /// choice. Reconciliation also seeds cloud identities for still-valid IDs.
    func track(_ references: [AlbumReference]) {
        let apple = references.filter { $0.source == .applePhotos }
        guard apple != trackedReferences else { return }
        trackedReferences = apple
        refreshAlbums()
    }

    func reconciled(_ references: [AlbumReference]) -> [AlbumReference] {
        var seen = Set<String>()
        return references.map { resolvedReferences[$0.id] ?? $0 }
            .filter { seen.insert($0.id).inserted }
    }

    private func reference(for collection: PHAssetCollection) -> AlbumReference {
        AlbumReference(id: collection.localIdentifier, title: collection.localizedTitle?.isEmpty == false ? collection.localizedTitle! : "Untitled album",
                       subtype: collection.assetCollectionSubtype.rawValue,
                       estimatedCount: PHAsset.fetchAssets(in: collection, options: nil).count,
                       isSmart: collection.assetCollectionType == .smartAlbum,
                       isShared: collection.assetCollectionSubtype == .albumCloudShared)
    }

    private func cloudIdentity(for id: String) -> String? {
        cloudIdentities.identityForSnapshot(id) { id in
            self.readAccess.cloudIdentity(id)
        }
    }

    private func localIdentity(for archived: String) -> String? {
        // The read boundary returns only successful unique mappings, never an
        // arbitrary identifier from an ambiguity error's userInfo.
        readAccess.localIdentity(archived)
    }


    override convenience init() { self.init(defaults: .standard, readAccess: PhotoLibraryReadAccess()) }

    init(defaults: UserDefaults, readAccess: PhotoLibraryReadAccess) {
        self.defaults = defaults
        self.readAccess = readAccess
        authorization = PhotoAuthorizationState(readAccess.authorization())
        super.init()
        if let data = defaults.data(forKey: identityHistoryKey) {
            if let decoded = try? JSONDecoder().decode(AlbumIdentityHistory.self, from: data) { identityHistory = decoded }
            else { canSaveIdentityHistory = false } // Preserve an unreadable recovery file.
        }
        if authorization == .authorized, let data = defaults.data(forKey: membershipKey) {
            if let saved = try? JSONDecoder().decode(AlbumMembershipSnapshot.self, from: data) {
                membership = saved
                membership.beginSession()
                let ids = Array(Set(saved.records.values.flatMap(\.assetIDs)))
                readAccess.assets(ids)
                    .enumerateObjects { asset, _, _ in self.retainedAssets[asset.localIdentifier] = asset }
                var aliases: [String: [AlbumReference]] = [:]
                for record in saved.records.values where !record.deleted {
                    lastPlayableReferences[record.reference.id] = record.reference
                    for alias in record.reference.previousLocalIdentifiers {
                        aliases[alias, default: []].append(record.reference)
                    }
                }
                for (alias, candidates) in aliases where lastPlayableReferences[alias] == nil {
                    // Only a unique, already-proven alias may restore playback.
                    if Set(candidates.map(\.id)).count == 1 { lastPlayableReferences[alias] = candidates.first }
                }
            } else { canSaveMembership = false }
        }
        if authorization.canRead { refreshAlbums() }
    }

    private var observingPhotos = false

    deinit {
        if observingPhotos { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    private func observePhotosIfAuthorized() {
        guard observingPhotos != authorization.canRead else { return }
        observingPhotos = authorization.canRead
        if observingPhotos {
            PHPhotoLibrary.shared().register(self)
        } else {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    func requestAccess() async {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        refreshAlbums()
    }

    func refreshAuthorization() {
        // A foreground return or explicit retry must refresh media, not only
        // album names/counts. Edits and equal-count membership replacements
        // while suspended may have no observable AlbumReference difference.
        invalidateCoalescedRefresh()
        refreshAlbums(contentChanged: true)
    }

    func selectionWarning(for selected: [AlbumReference]) -> String? {
        if let warning = AlbumSelectionResolution.warning(selected: reconciled(selected), available: Array(resolvedReferences.values),
                                         authorization: authorization, checking: checkingAlbums) { return warning }
        if selected.contains(where: membershipNeedsRecovery) {
            return "Photos is updating selected album contents. Canvas is keeping the last verified photos and will retry automatically."
        }
        return nil
    }

    /// A catalog gap is recoverable while verified members remain playable.
    /// Settings retains the live-resolution warning; playback reports permission
    /// loss or a confirmed deletion rather than interrupting ordinary additions.
    func playbackSelectionWarning(for selected: [AlbumReference]) -> String? {
        let needsAttention = selected.filter { reference in
            guard reference.source == .applePhotos, authorization == .authorized else { return true }
            let record = membership.records[membershipID(for: reference)]
            return record?.deleted == true || !(record?.assetIDs.contains { retainedAssets[$0] != nil } ?? false)
        }
        return selectionWarning(for: needsAttention)
    }

    func unavailableSelections(_ selected: [AlbumReference]) -> [AlbumReference] {
        selected.filter { $0.source == .applePhotos && resolvedReferences[$0.id] == nil }
    }

    func selectionsAreResolved(_ selected: [AlbumReference]) -> Bool {
        let apple = selected.filter { $0.source == .applePhotos }
        guard !apple.isEmpty else { return true }
        return authorization.canRead && unavailableSelections(apple).isEmpty
            && !apple.contains(where: membershipNeedsRecovery)
    }

    func setRecoveryActive(_ active: Bool) {
        guard recoveryActive != active else { return }
        recoveryActive = active
        if active { refreshAuthorization() }
        else { recoveryRunner.stop() }
    }

    func refreshAlbums(contentChanged: Bool = false) {
        refreshAlbumSnapshot(forceRevision: contentChanged)
        updateRecoveryRunner()
    }

    private func applyRefresh(_ kind: AlbumRefreshKind) {
        guard kind != .none else { return }
        let nextAuthorization = PhotoAuthorizationState(readAccess.authorization())
        if AlbumRefreshApplicationPolicy.rebuildsIdentity(
            kind: kind,
            authorizationChanged: nextAuthorization != authorization,
            canRead: nextAuthorization.canRead,
            hasUnresolvedAlbums: hasUnresolvedAlbums
        ) {
            refreshAlbumSnapshot(forceRevision: true)
            updateRecoveryRunner()
            return
        }
        refreshTrackedMembership()
        libraryRevision += 1
        updateRecoveryRunner()
    }

    private func updateRecoveryRunner() {
        guard recoveryActive, authorization.canRead, needsRecovery else {
            recoveryRunner.stop()
            return
        }
        // Repeated metadata reconciliation must not restart the backoff.
        recoveryRunner.start()
    }

    private func invalidateCoalescedRefresh() {
        snapshotGeneration &+= 1
        coalesceTask?.cancel()
        coalesceTask = nil
        pendingRefreshKind = .none
    }

    private func scheduleRefresh(_ kind: AlbumRefreshKind) {
        let merged = AlbumChangeCoalescePolicy.merge(pendingRefreshKind, incoming: kind)
        guard merged != .none else { return }
        pendingRefreshKind = merged
        guard coalesceTask == nil else { return }
        let generation = snapshotGeneration &+ 1
        snapshotGeneration = generation
        coalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(AlbumChangeCoalescePolicy.interval))
            guard let self else { return }
            guard generation == self.snapshotGeneration else { return }
            self.coalesceTask = nil
            let pending = self.pendingRefreshKind
            self.pendingRefreshKind = .none
            guard !Task.isCancelled, pending != .none else { return }
            self.applyRefresh(pending)
        }
    }

    private var hasUnresolvedAlbums: Bool {
        trackedReferences.contains { resolvedReferences[$0.id] == nil }
    }

    private var needsRecovery: Bool {
        hasUnresolvedAlbums || trackedReferences.contains(where: membershipNeedsRecovery)
    }

    private func membershipNeedsRecovery(_ reference: AlbumReference) -> Bool {
        guard let record = membership.records[membershipID(for: reference)], !record.deleted else { return false }
        return record.pending || (authorization == .authorized && record.assetIDs.contains { retainedAssets[$0] == nil })
    }

    private func membershipID(for reference: AlbumReference) -> String {
        (resolvedReferences[reference.id] ?? lastPlayableReferences[reference.id] ?? reference).id
    }

    private func persistMembership() {
        guard authorization == .authorized, canSaveMembership,
              let data = try? JSONEncoder().encode(membership),
              data != defaults.data(forKey: membershipKey) else { return }
        defaults.set(data, forKey: membershipKey)
    }

    private func acceptMembers(_ fetch: PHFetchResult<PHAsset>, reference: AlbumReference, authoritative: Bool) {
        var ids: [String] = []
        fetch.enumerateObjects { asset, _, _ in
            ids.append(asset.localIdentifier)
            self.retainedAssets[asset.localIdentifier] = asset
        }
        membershipGeneration &+= 1
        membership.observe(reference: reference, ids: ids, authoritative: authoritative, generation: membershipGeneration)
        // Retain the last complete fetch while a partial sample settles. Its
        // incremental change details can still establish actual removals.
        if memberFetches[reference.id] == nil || membership.records[reference.id]?.pending != true {
            memberFetches[reference.id] = fetch
        }
    }

    private func refreshTrackedMembership() {
        for original in trackedReferences {
            let reference = resolvedReferences[original.id] ?? lastPlayableReferences[original.id] ?? original
            guard membership.records[reference.id]?.deleted != true else { continue }
            if let collection = readAccess.collection(reference.id) {
                collections[reference.id] = collection
                acceptMembers(readAccess.members(collection), reference: reference, authoritative: false)
            } else {
                membershipGeneration &+= 1
                membership.observe(reference: reference, ids: nil, authoritative: false, generation: membershipGeneration)
            }
        }
        // A launch-time asset lookup can be partial independently of the album
        // catalog. Retry the saved, proven IDs, not just collection enumeration.
        // Only Full Access may restore this durable cache. Limited Access keeps
        // revalidating its current grant in assets(for:filters:).
        if authorization == .authorized {
            let missing = Set(trackedReferences.flatMap { original -> [String] in
                guard let record = membership.records[membershipID(for: original)], !record.deleted else { return [] }
                return record.assetIDs.filter { retainedAssets[$0] == nil }
            })
            if !missing.isEmpty {
                readAccess.assets(Array(missing)).enumerateObjects { asset, _, _ in
                    if missing.contains(asset.localIdentifier) { self.retainedAssets[asset.localIdentifier] = asset }
                }
            }
        }
        persistMembership()
    }

    private func discardReadableSnapshot() {
        membership = AlbumMembershipSnapshot()
        retainedAssets.removeAll(); collections.removeAll(); memberFetches.removeAll()
        lastPlayableReferences.removeAll()
        imageManager.stopCachingImagesForAllAssets()
        // A later grant must establish a new authorized snapshot, never revive
        // members retained under a previous permission scope.
        if canSaveMembership { defaults.removeObject(forKey: membershipKey) }
    }

    private func refreshAlbumSnapshot(forceRevision: Bool) {
        cloudIdentities.beginIdentitySnapshot()
        let previousAuthorization = authorization
        authorization = PhotoAuthorizationState(readAccess.authorization())
        observePhotosIfAuthorized()
        if previousAuthorization != authorization || authorization != .authorized { discardReadableSnapshot() }
        let previousMembership = membership
        let previousReadableIDs = Set(retainedAssets.keys)
        let previousAlbums = albums
        let previousResolved = resolvedReferences
        var result: [AlbumReference] = []
        var resolved: [String: AlbumReference] = [:]
        if authorization.canRead {
            let userFetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            let smartFetch = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
            userAlbumFetch = userFetch
            smartAlbumFetch = smartFetch
            for fetch in [userFetch, smartFetch] {
                result.append(contentsOf: readAccess.catalog(fetch).map { self.reference(for: $0) })
            }
            var direct = Dictionary(result.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for original in trackedReferences {
                let known = identityHistory.records + trackedReferences
                let found = AlbumIdentityResolver.resolve(original, known: known, authorization: authorization,
                    lookup: { id in
                        // A direct lookup can succeed even when catalog enumeration
                        // has not yet included this selected collection.
                        if let cached = direct[id] { return cached }
                        guard let collection = self.readAccess.collection(id) else { return nil }
                        let reference = self.reference(for: collection)
                        direct[id] = reference
                        return reference
                    },
                    cloudID: { self.cloudIdentity(for: $0) },
                    localID: { self.localIdentity(for: $0) },
                    catalog: result,
                    retained: previousResolved[original.id] ?? lastPlayableReferences[original.id])
                if var found, membership.records[found.id]?.deleted != true {
                    // Selected albums precede preset snapshots in track(). If
                    // cloud lookup is unavailable, an older preset must not
                    // overwrite the current selection's saved cloud identity.
                    if let current = resolved[found.id] {
                        found = AlbumSelectionResolution.retainingIdentity(current, from: found)
                    }
                    resolved[original.id] = found
                    resolved[found.id] = found
                    direct[found.id] = found
                    membership.reidentify(from: original.id, to: found)
                    identityHistory.record(found)
                    lastPlayableReferences[original.id] = found
                    lastPlayableReferences[found.id] = found
                } else if let playable = AlbumTransientRetentionPolicy.retainedPlayable(
                    previous: previousResolved[original.id] ?? lastPlayableReferences[original.id],
                    live: nil,
                    authorization: authorization
                ) {
                    lastPlayableReferences[original.id] = playable
                }
            }
            result = Array(direct.values)
        } else {
            // Do not retain readable snapshots or image caches after revocation.
            imageManager.stopCachingImagesForAllAssets()
            cloudIdentities.removeAll()
            lastPlayableReferences.removeAll()
            userAlbumFetch = nil
            smartAlbumFetch = nil
        }
        resolvedReferences = resolved
        if authorization.canRead { refreshTrackedMembership() }
        if canSaveIdentityHistory, let data = try? JSONEncoder().encode(identityHistory),
           data != defaults.data(forKey: identityHistoryKey) {
            defaults.set(data, forKey: identityHistoryKey)
        }
        albums = result.sorted { $0.title == $1.title ? $0.id < $1.id : $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        if forceRevision || previousAuthorization != authorization || previousAlbums != albums || previousResolved != resolvedReferences || previousMembership != membership || previousReadableIDs != Set(retainedAssets.keys) {
            libraryRevision += 1
        }
    }

#if DEBUG
    /// Opt-in, metadata-only support report. Never requests Photos access or
    /// downloads image data, and never changes saved album selections.
    func writeAlbumDiagnostics(settings: CanvasSettings) {
        var unique: [String: PHAsset] = [:]
        var selected: [[String: Any]] = []
        for reference in settings.selectedAlbums where reference.source == .applePhotos {
            let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [reference.id], options: nil).firstObject
            let fetch = collection.map { PHAsset.fetchAssets(in: $0, options: Self.assetFetchOptions(includeHidden: true)) }
            fetch?.enumerateObjects { asset, _, _ in unique[asset.localIdentifier] = asset }
            selected.append(["id": reference.id, "title": reference.title,
                "resolved": collection != nil, "rawCount": fetch?.count ?? 0,
                "eligibleCount": assets(for: [reference], filters: settings.filters).count])
        }
        let matching = albums.filter { candidate in
            settings.selectedAlbums.contains { $0.source == .applePhotos && $0.title == candidate.title }
        }
        var allMatching: [String: PHAsset] = [:]
        let candidates: [[String: Any]] = matching.map { reference in
            if let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [reference.id], options: nil).firstObject {
                PHAsset.fetchAssets(in: collection, options: Self.assetFetchOptions(includeHidden: true))
                    .enumerateObjects { asset, _, _ in allMatching[asset.localIdentifier] = asset }
            }
            return ["id": reference.id, "title": reference.title, "subtype": reference.subtype,
                "isSmart": reference.isSmart, "isShared": reference.isShared,
                "rawCount": reference.estimatedCount,
                "eligibleCount": assets(for: [reference], filters: settings.filters).count]
        }
        func breakdown(_ values: [String: PHAsset]) -> [String: Any] {
            var kinds: [String: Int] = [:]
            var reasons: [String: Int] = [:]
            for asset in values.values {
                let kind: MediaKind = asset.mediaType == .video ? .video : (asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .photo)
                kinds[kind.rawValue, default: 0] += 1
                let descriptor = descriptors(for: [asset])[0]
                let reason: String
                if asset.isHidden && !settings.filters.includeHidden { reason = "hidden" }
                else if kind == .video && !settings.filters.includeVideos { reason = "video" }
                else if kind != .video && !settings.filters.includePhotos { reason = "photo" }
                else if descriptor.isScreenshot && !settings.filters.includeScreenshots { reason = "screenshot" }
                else if descriptor.isBurst && !settings.filters.includeBursts { reason = "burst" }
                else if !settings.filters.accepts(descriptor) { reason = "otherFilter" }
                else { reason = "eligible" }
                reasons[reason, default: 0] += 1
            }
            return ["uniqueCount": values.count, "mediaKinds": kinds, "exclusiveFilterOutcomes": reasons]
        }
        let report: [String: Any] = ["authorizationRawValue": PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue,
            "capturedAt": ISO8601DateFormatter().string(from: Date()),
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "resolvedSelectionCount": settings.selectedAlbums.filter { $0.source == .applePhotos && resolvedReferences[$0.id] != nil }.count,
            "durableIdentityCount": settings.selectedAlbums.filter { $0.source == .applePhotos && $0.cloudIdentifier != nil }.count,
            "selectionWarning": (selectionWarning(for: settings.selectedAlbums) as Any?) ?? NSNull(),
            "selected": selected, "selectedUnion": breakdown(unique),
            "sameNamedCandidates": candidates, "candidateUnion": breakdown(allMatching)]
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("canvas-album-diagnostics.json")
            try data.write(to: url, options: .atomic)
        } catch { print("Canvas album diagnostics could not be saved: \(error.localizedDescription)") }
    }

    func prepareStoreShowcase() async -> [AlbumReference] {
        refreshAuthorization()
        guard authorization.canManageGoogleMirrorAlbums else { return [] }
        let recents = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum,
            subtype: .smartAlbumUserLibrary,
            options: nil
        ).firstObject
        guard let recents else { return [] }
        let fetch = PHAsset.fetchAssets(in: recents, options: nil)
        var photos: [PHAsset] = []
        fetch.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image else { return }
            photos.append(asset)
        }
        photos.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        guard photos.count >= 2 else { return [] }
        // One recent photo per album so the home tiles are visually distinct
        // instead of two Recents collages of the same library. Never delete
        // existing albums — iOS prompts, which ruins a screenshot capture.
        let groups: [(String, [PHAsset])] = [
            ("Coast", [photos[0]]),
            ("Woods", [photos[1]])
        ]
        var created: [PHAssetCollection] = []
        for (title, assets) in groups where !assets.isEmpty {
            var existing: PHAssetCollection?
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { collection, _, stop in
                if collection.localizedTitle == title {
                    existing = collection
                    stop.pointee = true
                }
            }
            if let existing {
                created.append(existing)
                continue
            }
            var albumID: String?
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    request.addAssets(assets as NSArray)
                    albumID = request.placeholderForCreatedAssetCollection.localIdentifier
                }
            } catch {
                continue
            }
            if let albumID,
               let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject {
                created.append(album)
            }
        }
        refreshAlbums()
        return created.compactMap { collection in
            albums.first { $0.id == collection.localIdentifier }
        }
    }

    func prepareNewestShowcase() async -> [AlbumReference] {
        refreshAuthorization()
        guard authorization.canManageGoogleMirrorAlbums else { return [] }
        let recents = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum,
            subtype: .smartAlbumUserLibrary,
            options: nil
        ).firstObject
        guard let recents else { return [] }
        let fetch = PHAsset.fetchAssets(in: recents, options: nil)
        var photos: [PHAsset] = []
        fetch.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image else { return }
            photos.append(asset)
        }
        photos.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        guard let newest = photos.first else { return [] }
        let title = "Cove"
        var existing: PHAssetCollection?
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { collection, _, stop in
            if collection.localizedTitle == title {
                existing = collection
                stop.pointee = true
            }
        }
        if let existing {
            try? await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: existing)?.addAssets([newest] as NSArray)
            }
            refreshAlbums()
            return albums.filter { $0.id == existing.localIdentifier }
        }
        var albumID: String?
        try? await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            request.addAssets([newest] as NSArray)
            albumID = request.placeholderForCreatedAssetCollection.localIdentifier
        }
        refreshAlbums()
        guard let albumID else { return [] }
        return albums.filter { $0.id == albumID }
    }
#endif

    static func assetFetchOptions(includeHidden: Bool) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = includeHidden
        // Zero means the entire album, including assets whose image data is
        // only in iCloud. Image cache/prefetch limits never limit membership.
        options.fetchLimit = 0
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        return options
    }

    func assets(for references: [AlbumReference], filters: CanvasFilters) -> [PHAsset] {
        guard authorization.canRead else { return [] }
        var output: [PHAsset] = []
        var seen = Set<String>()
        for reference in references where reference.source == .applePhotos {
            // Prefer live resolution, including identifier-proven recovery of a
            // last-good collection PhotoKit still returns. Playback may keep a
            // last-good ID only while that fetch still succeeds.
            let isTracked = trackedReferences.contains { $0.id == reference.id || membershipID(for: $0) == reference.id }
            let resolved = AlbumPlaybackIdentityPolicy.collection(
                selected: reference,
                liveResolved: resolvedReferences[reference.id],
                lastPlayable: lastPlayableReferences[reference.id],
                isTracked: isTracked,
                catalog: albums.first(where: { $0.id == reference.id })
            )
            guard let resolved else { continue }
            let values: [PHAsset]
            if isTracked, let record = membership.records[resolved.id] {
                if record.deleted { values = [] }
                else if authorization == .limited {
                    // Limited selection edits need not change authorization's
                    // enum value. Revalidate IDs against the current grant.
                    let granted = PHAsset.fetchAssets(withLocalIdentifiers: record.assetIDs, options: Self.assetFetchOptions(includeHidden: true))
                    values = (0..<granted.count).map { granted.object(at: $0) }
                } else { values = record.assetIDs.compactMap { retainedAssets[$0] } }
            } else if let collection = readAccess.collection(resolved.id) {
                let fetch = readAccess.members(collection)
                values = (0..<fetch.count).map { fetch.object(at: $0) }
            } else { values = [] }
            for asset in values {
                guard seen.insert(asset.localIdentifier).inserted else { continue }
                guard filters.includeHidden || !asset.isHidden else { continue }
                let kind: MediaKind = asset.mediaType == .video ? .video : (asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .photo)
                let descriptor = MediaDescriptor(id: asset.localIdentifier, kind: kind, creationDate: asset.creationDate, modificationDate: asset.modificationDate, filename: asset.value(forKey: "filename") as? String ?? "", isFavorite: asset.isFavorite, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, albumTitles: [reference.title], isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot), isBurst: asset.burstIdentifier != nil || asset.representsBurst, hasLocation: asset.location != nil)
                if filters.accepts(descriptor) { output.append(asset) }
            }
        }
        return output
    }

    func mediaItems(for references: [AlbumReference], filters: CanvasFilters) -> [CanvasMediaItem] {
        guard authorization.canRead else { return [] }
        let appleReferences = references.filter { $0.source == .applePhotos }
        var output: [CanvasMediaItem] = []
        var seen = Set<String>()
        output.reserveCapacity(appleReferences.reduce(into: 0) { $0 += max(0, $1.estimatedCount) })

        // Build items album-by-album so the queue can balance the complete
        // selected-library pool. A media asset shared by multiple selected
        // albums remains one queue item, attributed to its first selected
        // album, preserving the existing duplicate-suppression behavior.
        for reference in appleReferences {
            for asset in assets(for: [reference], filters: filters) {
                guard seen.insert(asset.localIdentifier).inserted else { continue }
                let kind: MediaKind = asset.mediaType == .video ? .video : (asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .photo)
                output.append(CanvasMediaItem(id: "apple:\(asset.localIdentifier)", source: .applePhotos, kind: kind, creationDate: asset.creationDate, filename: asset.value(forKey: "filename") as? String ?? "", isFavorite: asset.isFavorite, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, albumTitle: reference.title, appleAsset: asset, localURL: nil, contentHash: nil, libraryID: reference.id))
            }
        }
        return output
    }

    func descriptors(for assets: [PHAsset], albumTitle: String? = nil) -> [MediaDescriptor] {
        assets.map { asset in
            let kind: MediaKind = asset.mediaType == .video ? .video : (asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .photo)
            return MediaDescriptor(id: asset.localIdentifier, kind: kind, creationDate: asset.creationDate, modificationDate: asset.modificationDate, filename: asset.value(forKey: "filename") as? String ?? "", isFavorite: asset.isFavorite, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, albumTitles: albumTitle.map { [$0] } ?? [], isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot), isBurst: asset.burstIdentifier != nil || asset.representsBurst, hasLocation: asset.location != nil)
        }
    }

    func requestImage(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode = PhotoLibraryService.displayImageContentMode,
        localProbe: Bool = false,
        onPreview: ((UIImage) -> Void)? = nil
    ) async throws -> PhotoImageResult {
        let request = PhotoImageRequest()
        if let onPreview { request.installPreviewHandler(onPreview) }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(localProbe ? 1 : 60)) } catch { return }
            request.finishUsingPreviewIfNeeded()
        }
        defer { timeout.cancel() }
        let manager = imageManager
        let image: UIImage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.install(continuation)
                guard !Task.isCancelled else {
                    request.finish(.failure(CancellationError()))
                    return
                }
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = !localProbe
                let requestID = manager.requestImage(for: asset, targetSize: targetSize, contentMode: contentMode, options: options) { image, info in
                    if info?[PHImageCancelledKey] as? Bool == true {
                        request.finish(.failure(CancellationError()))
                    } else if let error = info?[PHImageErrorKey] as? Error {
                        request.finish(error, preservingPreview: true)
                    } else if let image {
                        let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
                        if degraded {
                            request.deliverPreview(image)
                        } else {
                            request.finish(.success(image))
                        }
                    } else if info?[PHImageResultIsDegradedKey] as? Bool != true {
                        request.finishUsingPreviewIfNeeded()
                    }
                }
                request.installCancellation { manager.cancelImageRequest(requestID) }
            }
        } onCancel: {
            request.finish(.failure(CancellationError()))
        }
        return PhotoImageResult(image: image, isDegraded: request.isDegraded)
    }

    func overlayMetadata(for asset: PHAsset) async -> (caption: String?, placeName: String?) {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.isNetworkAccessAllowed = false
            options.isSynchronous = false
            imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard let data else {
                    continuation.resume(returning: (nil, nil))
                    return
                }
                continuation.resume(returning: PhotoMetadataParser.overlayFields(from: data))
            }
        }
    }

    func overlayMetadata(at url: URL) -> (caption: String?, placeName: String?) {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return (nil, nil) }
        return PhotoMetadataParser.overlayFields(from: data)
    }

    @discardableResult func toggleFavorite(_ asset: PHAsset) async -> Bool {
        guard authorization == .authorized else { return false }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest(for: asset).isFavorite = !asset.isFavorite }) { success, _ in continuation.resume(returning: success) }
        }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        // Preserve callback arrival order on the main queue. Independent Tasks
        // could process later change details against an older fetch snapshot.
        notificationLock.lock()
        DispatchQueue.main.async { [weak self] in self?.noteLibraryChange(changeInstance) }
        notificationLock.unlock()
    }

    private func noteLibraryChange(_ change: PHChange) {
        guard PhotoAuthorizationState(readAccess.authorization()) == authorization else {
            refreshAuthorization()
            return
        }
        for (id, collection) in collections {
            if let details = change.changeDetails(for: collection) {
                if details.objectWasDeleted, let reference = membership.records[id]?.reference {
                    membershipGeneration &+= 1
                    membership.confirmDeleted(reference, generation: membershipGeneration)
                    collections.removeValue(forKey: id); memberFetches.removeValue(forKey: id)
                    resolvedReferences = resolvedReferences.filter { $0.value.id != id }
                    continue
                }
                if let updated = details.objectAfterChanges { collections[id] = updated }
            }
            if let fetch = memberFetches[id], let details = change.changeDetails(for: fetch),
               let reference = membership.records[id]?.reference {
                acceptMembers(details.fetchResultAfterChanges, reference: reference, authoritative: details.hasIncrementalChanges)
            }
        }
        var deletedAssets = Set<String>()
        for (id, asset) in retainedAssets {
            if let details = change.changeDetails(for: asset) {
                if details.objectWasDeleted { deletedAssets.insert(id) }
                else if let updated = details.objectAfterChanges { retainedAssets[id] = updated }
            }
        }
        membership.removeAssets(deletedAssets)
        for id in deletedAssets { retainedAssets.removeValue(forKey: id) }
        persistMembership()
        scheduleRefresh(AlbumObservationPolicy.refreshKind(
            changeSummary(from: change),
            hasTrackedAlbums: !trackedReferences.isEmpty
        ))
    }

    private func changeSummary(from change: PHChange) -> PhotoLibraryChangeSummary {
        var summary = PhotoLibraryChangeSummary()
        if userAlbumFetch == nil && smartAlbumFetch == nil {
            summary.collectionsWereRefetchedWithoutIncrementalDetails = true
            return summary
        }
        if let fetch = userAlbumFetch, let details = change.changeDetails(for: fetch) {
            userAlbumFetch = details.fetchResultAfterChanges
            AlbumObservationPolicy.incorporateIncrementalChange(
                hasDetails: true,
                hasIncrementalChanges: details.hasIncrementalChanges,
                insertedCount: details.insertedIndexes?.count ?? 0,
                removedCount: details.removedIndexes?.count ?? 0,
                changedCount: details.changedIndexes?.count ?? 0,
                into: &summary
            )
        }
        if let fetch = smartAlbumFetch, let details = change.changeDetails(for: fetch) {
            smartAlbumFetch = details.fetchResultAfterChanges
            AlbumObservationPolicy.incorporateIncrementalChange(
                hasDetails: true,
                hasIncrementalChanges: details.hasIncrementalChanges,
                insertedCount: details.insertedIndexes?.count ?? 0,
                removedCount: details.removedIndexes?.count ?? 0,
                changedCount: details.changedIndexes?.count ?? 0,
                into: &summary
            )
        }
        return summary
    }
}

/// Serializes Google-to-PhotoKit mirroring independently from the Google
/// Picker/download service. The Google album is already committed locally
/// before this service runs, so a Photos permission or write failure never
/// discards provider media. This service intentionally has no delete/remove
/// operation: Canvas cleanup never mutates Apple Photos content.
@MainActor
final class GooglePhotosMirrorSerialQueue {
    private var tail: Task<Void, Never>?

    func run<Value>(
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        let prior = tail
        let task = Task { @MainActor in
            await prior?.value
            return try await operation()
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }
}

@MainActor
final class GooglePhotosMirrorService {
    static let batchSize = 40

    private let indexStore: GooglePhotosMirrorIndexStore
    private let fileManager: FileManager
    private let serialQueue = GooglePhotosMirrorSerialQueue()
    private let creationReceipts: GooglePhotosMirrorCreationReceiptStore

    init(indexStore: GooglePhotosMirrorIndexStore = GooglePhotosMirrorIndexStore(), fileManager: FileManager = .default) {
        self.indexStore = indexStore
        self.fileManager = fileManager
        creationReceipts = GooglePhotosMirrorCreationReceiptStore(
            directory: indexStore.url.deletingLastPathComponent().appendingPathComponent("google-photos-album-creation-receipts", isDirectory: true)
        )
    }

    func statusDescription(for canvasAlbumID: String) -> String {
        if let loadError = indexStore.loadError {
            return "Apple Photos mapping needs attention · \(loadError.localizedDescription)"
        }
        guard let entry = indexStore.index.albumsByCanvasID[canvasAlbumID] else {
            return "Apple Photos copy pending"
        }
        if entry.albumRemovedByUser { return "Apple Photos album was removed; Canvas will not recreate it automatically" }
        if let pendingReason = entry.pendingReason { return "Apple Photos copy pending · \(pendingReason)" }
        if !entry.appleAlbumID.isEmpty {
            let activeCount = entry.assetsByGoogleID.values.filter { $0.state == .active }.count
            return "Apple Photos album linked · \(activeCount) mapped item\(activeCount == 1 ? "" : "s")"
        }
        return "Apple Photos copy pending"
    }

    func shouldOfferRetry(for canvasAlbumID: String, expectedItemCount: Int) -> Bool {
        GooglePhotosMirrorRetryPolicy.shouldOfferRetry(
            entry: indexStore.index.albumsByCanvasID[canvasAlbumID],
            expectedItemCount: expectedItemCount,
            indexLoadFailed: indexStore.loadError != nil
        )
    }

    func mirror(
        canvasAlbumID: String,
        title: String,
        records: [GoogleMediaRecord],
        sourceURLsByGoogleID: [String: URL],
        photoLibrary: PhotoLibraryService
    ) async throws -> GoogleApplePhotosMirrorResult {
        // The index is shared by every imported album. Serialize the complete
        // read/PhotoKit-write/index-commit sequence so concurrent imports of
        // different albums cannot overwrite each other's durable mappings.
        try await serialQueue.run { [self] in
            try await performMirror(
                canvasAlbumID: canvasAlbumID,
                title: title,
                records: records,
                sourceURLsByGoogleID: sourceURLsByGoogleID,
                photoLibrary: photoLibrary
            )
        }
    }

    private func performMirror(
        canvasAlbumID: String,
        title: String,
        records: [GoogleMediaRecord],
        sourceURLsByGoogleID: [String: URL],
        photoLibrary: PhotoLibraryService
    ) async throws -> GoogleApplePhotosMirrorResult {
        if let loadError = indexStore.loadError { throw loadError }
        var index = indexStore.index
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard GooglePhotosMirrorAuthorizationPolicy.permitsNamedAlbumMirroring(status) else {
            var pending = index.albumsByCanvasID[canvasAlbumID] ?? GooglePhotosMirrorAlbumEntry(
                title: title,
                appleAlbumID: "",
                albumRemovedByUser: false,
                pendingReason: "Full Photos access is required.",
                assetsByGoogleID: [:],
                updatedAt: Date()
            )
            pending.title = title
            pending.pendingReason = "Full Photos access is required."
            pending.updatedAt = Date()
            index.albumsByCanvasID[canvasAlbumID] = pending
            try indexStore.persist(index)
            throw GoogleApplePhotosMirrorError.fullAccessRequired
        }

        let now = Date()
        var entry = index.albumsByCanvasID[canvasAlbumID]

        let persistedAlbumID = entry?.appleAlbumID
        let persistedAlbum = persistedAlbumID.flatMap(editableUserAlbum(identifier:))
        let exactMatches = editableUserAlbums(named: title)
        let receiptAlbumID = try creationReceipts.albumID(for: canvasAlbumID)
        let receiptAlbum = receiptAlbumID.flatMap(editableUserAlbum(identifier:))
        let resolution = GooglePhotosMirrorAlbumResolutionPolicy.resolve(
            persistedAlbumID: persistedAlbumID,
            persistedAlbumRemoved: entry?.albumRemovedByUser == true,
            persistedAlbumAccessible: persistedAlbum != nil,
            markerVerifiedAlbumIDs: [],
            exactEditableAlbumIDs: exactMatches.map(\.localIdentifier),
            creationReceiptAlbumID: receiptAlbumID,
            creationReceiptAlbumAccessible: receiptAlbum != nil
        )
        var album: PHAssetCollection?
        switch resolution {
        case .reuse(let identifier):
            album = persistedAlbum?.localIdentifier == identifier
                ? persistedAlbum
                : (receiptAlbum?.localIdentifier == identifier ? receiptAlbum : nil)
            if let album, entry?.appleAlbumID != album.localIdentifier {
                entry = GooglePhotosMirrorAlbumEntry(
                    title: title,
                    appleAlbumID: album.localIdentifier,
                    albumRemovedByUser: false,
                    pendingReason: nil,
                    assetsByGoogleID: entry?.assetsByGoogleID ?? [:],
                    updatedAt: now
                )
            }
        case .create:
            album = nil
        case .failRemoved:
            if var existingEntry = entry {
                existingEntry.albumRemovedByUser = true
                existingEntry.pendingReason = nil
                existingEntry.updatedAt = now
                index.albumsByCanvasID[canvasAlbumID] = existingEntry
                try indexStore.persist(index)
            }
            throw GoogleApplePhotosMirrorError.managedAlbumRemoved
        case .failAmbiguous:
            var ambiguousEntry = entry ?? GooglePhotosMirrorAlbumEntry(
                title: title,
                appleAlbumID: persistedAlbumID ?? "",
                albumRemovedByUser: false,
                pendingReason: nil,
                assetsByGoogleID: [:],
                updatedAt: now
            )
            ambiguousEntry.pendingReason = "More than one editable Apple Photos album has this name."
            ambiguousEntry.updatedAt = now
            index.albumsByCanvasID[canvasAlbumID] = ambiguousEntry
            try indexStore.persist(index)
            throw GoogleApplePhotosMirrorError.ambiguousRecovery
        case .failOwnershipUnverified:
            var unverifiedEntry = entry ?? GooglePhotosMirrorAlbumEntry(
                title: title,
                appleAlbumID: "",
                albumRemovedByUser: false,
                pendingReason: nil,
                assetsByGoogleID: [:],
                updatedAt: now
            )
            unverifiedEntry.pendingReason = "An existing Apple Photos album has this name, but Canvas could not verify that it owns it."
            unverifiedEntry.updatedAt = now
            index.albumsByCanvasID[canvasAlbumID] = unverifiedEntry
            try indexStore.persist(index)
            throw GoogleApplePhotosMirrorError.ownershipUnverified
        }

        var workingEntry = entry ?? GooglePhotosMirrorAlbumEntry(
            title: title,
            appleAlbumID: "",
            albumRemovedByUser: false,
            pendingReason: nil,
            assetsByGoogleID: [:],
            updatedAt: now
        )
        workingEntry.title = title
        workingEntry.pendingReason = nil
        workingEntry.updatedAt = now

        let targetRecoveredAssetIDsByContentHash = album.map(recoveredAssetIDsByContentHash(in:)) ?? [:]
        let allPersistedAssetIDs = Set(index.albumsByCanvasID.values.flatMap { entry in
            entry.assetsByGoogleID.values.compactMap { asset in
                asset.state == .active && !asset.appleAssetID.isEmpty ? asset.appleAssetID : nil
            }
        })
        let accessibleAssetIDs = accessibleAssets(identifiers: allPersistedAssetIDs)
        let sharedMappings = sharedMirrorAssetMappings(
            in: index,
            excludingCanvasAlbumID: canvasAlbumID,
            accessibleAssetIDs: accessibleAssetIDs
        )
        var failedGoogleIDs = Set<String>()
        let reconciliation = GooglePhotosMirrorAssetReconciliationPolicy.reconcile(
            records: records,
            persistedEntries: workingEntry.assetsByGoogleID,
            accessibleAssetIDs: accessibleAssetIDs,
            recoveredAssetIDsByContentHash: targetRecoveredAssetIDsByContentHash,
            sharedAssetIDsByGoogleID: sharedMappings.byGoogleID,
            sharedAssetIDsByContentHash: sharedMappings.byContentHash,
            assetIDsInTargetAlbum: album.map(assetIDs(in:)),
            assetIDsAlreadyInTargetAlbum: Set(targetRecoveredAssetIDsByContentHash.values),
            verifiedAt: now
        )
        workingEntry.assetsByGoogleID = reconciliation.entriesByGoogleID
        let recordsNeedingCreationByHash = reconciliation.recordsNeedingCreationByHash

        var candidates: [GoogleApplePhotosMirrorCandidate] = []
        var googleIDsByCandidateID: [String: [String]] = [:]
        for recordsForHash in recordsNeedingCreationByHash.values {
            guard let sourceRecord = recordsForHash.first(where: {
                sourceURLsByGoogleID[$0.googleID].map { fileManager.fileExists(atPath: $0.path) } == true
            }), let sourceURL = sourceURLsByGoogleID[sourceRecord.googleID] else {
                failedGoogleIDs.formUnion(recordsForHash.map(\.googleID))
                continue
            }
            let candidate = GoogleApplePhotosMirrorCandidate(
                record: sourceRecord,
                sourceURL: sourceURL,
                markerFilename: GoogleApplePhotosMirrorIdentity.markerFilename(
                    contentHash: sourceRecord.contentHash,
                    originalFilename: sourceRecord.filename,
                    canvasAlbumID: canvasAlbumID
                )
            )
            candidates.append(candidate)
            googleIDsByCandidateID[sourceRecord.googleID] = recordsForHash.map(\.googleID)
        }

        var addedAssetIDsByCandidateID: [String: String] = [:]
        var newlyCreatedAppleAssetIDs = Set<String>()
        var sharedAssetIDsAlreadyAddedToAlbum = Set<String>()
        if album == nil {
            // The first valid asset and album are committed together, closing
            // the crash window where an untracked empty album could be created.
            while album == nil, !candidates.isEmpty {
                let candidate = candidates.removeFirst()
                do {
                    let created = try await createAlbum(named: title, canvasAlbumID: canvasAlbumID, with: candidate)
                    album = created.album
                    workingEntry.appleAlbumID = created.album.localIdentifier
                    workingEntry.albumRemovedByUser = false
                    addedAssetIDsByCandidateID.merge(created.assetIDsByGoogleID) { _, new in new }
                    newlyCreatedAppleAssetIDs.formUnion(created.assetIDsByGoogleID.values)
                } catch {
                    // Only a rejected PhotoKit transaction proves that another
                    // candidate can safely attempt creation. If Photos already
                    // committed but refetch/receipt verification failed, stop.
                    guard case GoogleApplePhotosMirrorError.photoLibraryChangeFailed = error else { throw error }
                    failedGoogleIDs.formUnion(googleIDsByCandidateID[candidate.record.googleID] ?? [candidate.record.googleID])
                }
            }
            if album == nil, !reconciliation.assetIDsToAddToTargetByGoogleID.isEmpty {
                let existingIDs = Set(reconciliation.assetIDsToAddToTargetByGoogleID.values)
                let existingAssets = fetchAssets(identifiers: existingIDs)
                guard existingAssets.count == existingIDs.count else {
                    failedGoogleIDs.formUnion(reconciliation.assetIDsToAddToTargetByGoogleID.keys)
                    for googleID in reconciliation.assetIDsToAddToTargetByGoogleID.keys {
                        workingEntry.assetsByGoogleID.removeValue(forKey: googleID)
                    }
                    throw GoogleApplePhotosMirrorError.albumCreationFailed
                }
                do {
                    album = try await createAlbum(named: title, canvasAlbumID: canvasAlbumID, adding: existingAssets)
                    sharedAssetIDsAlreadyAddedToAlbum = existingIDs
                } catch {
                    failedGoogleIDs.formUnion(reconciliation.assetIDsToAddToTargetByGoogleID.keys)
                    for googleID in reconciliation.assetIDsToAddToTargetByGoogleID.keys {
                        workingEntry.assetsByGoogleID.removeValue(forKey: googleID)
                    }
                    throw GoogleApplePhotosMirrorError.albumCreationFailed
                }
            }
            guard let album else { throw GoogleApplePhotosMirrorError.albumCreationFailed }
            workingEntry.appleAlbumID = album.localIdentifier
            applyCreatedMappings(
                addedAssetIDsByCandidateID,
                candidatesToGoogleIDs: googleIDsByCandidateID,
                records: records,
                canvasAlbumID: canvasAlbumID,
                entry: &workingEntry,
                verifiedAt: now
            )
        } else if workingEntry.appleAlbumID.isEmpty, let album {
            workingEntry.appleAlbumID = album.localIdentifier
        }

        guard let resolvedAlbum = album else { throw GoogleApplePhotosMirrorError.albumCreationFailed }
        var alreadyMirroredCount = reconciliation.alreadyMirroredCount
        let sharedMappingsToAdd = reconciliation.assetIDsToAddToTargetByGoogleID
            .filter { !sharedAssetIDsAlreadyAddedToAlbum.contains($0.value) }
        if !sharedMappingsToAdd.isEmpty {
            let membership = await addExistingAssetsResiliently(
                identifiers: Set(sharedMappingsToAdd.values),
                to: resolvedAlbum
            )
            sharedAssetIDsAlreadyAddedToAlbum.formUnion(membership.addedAssetIDs)
            let failedSharedGoogleIDs = Set(sharedMappingsToAdd.compactMap { googleID, assetID in
                membership.failedAssetIDs.contains(assetID) ? googleID : nil
            })
            if !failedSharedGoogleIDs.isEmpty {
                failedGoogleIDs.formUnion(failedSharedGoogleIDs)
                alreadyMirroredCount -= failedSharedGoogleIDs.count
                for googleID in failedSharedGoogleIDs {
                    workingEntry.assetsByGoogleID.removeValue(forKey: googleID)
                }
            }
        }
        index.albumsByCanvasID[canvasAlbumID] = workingEntry
        try indexStore.persist(index)
        for start in stride(from: 0, to: candidates.count, by: Self.batchSize) {
            let end = min(start + Self.batchSize, candidates.count)
            let batch = Array(candidates[start..<end])
            let batchResult = await createResiliently(batch, in: resolvedAlbum)
            failedGoogleIDs.formUnion(batchResult.failedGoogleIDs.flatMap { googleIDsByCandidateID[$0] ?? [$0] })
            newlyCreatedAppleAssetIDs.formUnion(batchResult.assetIDsByGoogleID.values)
            applyCreatedMappings(
                batchResult.assetIDsByGoogleID,
                candidatesToGoogleIDs: googleIDsByCandidateID,
                records: records,
                canvasAlbumID: canvasAlbumID,
                entry: &workingEntry,
                verifiedAt: Date()
            )
            index.albumsByCanvasID[canvasAlbumID] = workingEntry
            try indexStore.persist(index)
        }

        workingEntry.pendingReason = failedGoogleIDs.isEmpty
            ? nil
            : "\(failedGoogleIDs.count) item\(failedGoogleIDs.count == 1 ? "" : "s") still need copying."
        workingEntry.updatedAt = Date()
        index.albumsByCanvasID[canvasAlbumID] = workingEntry
        try indexStore.persist(index)

        photoLibrary.refreshAlbums()
        return GoogleApplePhotosMirrorResult(
            albumID: resolvedAlbum.localIdentifier,
            assetIDsByGoogleID: workingEntry.assetsByGoogleID.compactMapValues {
                $0.state == .active ? $0.appleAssetID : nil
            },
            tombstoneGoogleIDs: Set(workingEntry.assetsByGoogleID.compactMap {
                $0.value.state == .removedByUser ? $0.key : nil
            }),
            addedCount: newlyCreatedAppleAssetIDs.count,
            alreadyMirroredCount: alreadyMirroredCount,
            failedGoogleIDs: failedGoogleIDs
        )
    }

    private func applyCreatedMappings(
        _ created: [String: String],
        candidatesToGoogleIDs: [String: [String]],
        records: [GoogleMediaRecord],
        canvasAlbumID: String,
        entry: inout GooglePhotosMirrorAlbumEntry,
        verifiedAt: Date
    ) {
        let recordsByID = Dictionary(uniqueKeysWithValues: records.map { ($0.googleID, $0) })
        for (candidateGoogleID, appleAssetID) in created {
            for googleID in candidatesToGoogleIDs[candidateGoogleID] ?? [candidateGoogleID] {
                guard let record = recordsByID[googleID] else { continue }
                entry.assetsByGoogleID[googleID] = GooglePhotosMirrorAssetEntry(
                    contentHash: GoogleApplePhotosMirrorIdentity.canonicalContentHash(record.contentHash),
                    appleAssetID: appleAssetID,
                    markerFilename: GoogleApplePhotosMirrorIdentity.markerFilename(
                        contentHash: record.contentHash,
                        originalFilename: record.filename,
                        canvasAlbumID: canvasAlbumID
                    ),
                    state: .active,
                    lastVerifiedAt: verifiedAt
                )
            }
        }
        entry.updatedAt = verifiedAt
    }

    private func sharedMirrorAssetMappings(
        in index: GooglePhotosMirrorIndex,
        excludingCanvasAlbumID: String,
        accessibleAssetIDs: Set<String>
    ) -> (byGoogleID: [String: String], byContentHash: [String: String]) {
        var byGoogleID: [String: String] = [:]
        var byContentHash: [String: String] = [:]
        for (canvasID, albumEntry) in index.albumsByCanvasID where canvasID != excludingCanvasAlbumID {
            for (googleID, assetEntry) in albumEntry.assetsByGoogleID
            where assetEntry.state == .active && accessibleAssetIDs.contains(assetEntry.appleAssetID) {
                byGoogleID[googleID] = assetEntry.appleAssetID
                byContentHash[GoogleApplePhotosMirrorIdentity.canonicalContentHash(assetEntry.contentHash)] = assetEntry.appleAssetID
            }
            guard let album = readableAlbum(identifier: albumEntry.appleAlbumID) else { continue }
            for (hash, assetID) in recoveredAssetIDsByContentHash(in: album) {
                byContentHash[hash] = assetID
            }
        }
        return (byGoogleID, byContentHash)
    }

    private func readableAlbum(identifier: String) -> PHAssetCollection? {
        guard !identifier.isEmpty,
              let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [identifier], options: nil).firstObject,
              album.assetCollectionType == .album,
              album.assetCollectionSubtype != .albumCloudShared else { return nil }
        return album
    }

    private func assetIDs(in album: PHAssetCollection) -> Set<String> {
        let fetch = PHAsset.fetchAssets(in: album, options: nil)
        var result = Set<String>()
        fetch.enumerateObjects { asset, _, _ in result.insert(asset.localIdentifier) }
        return result
    }

    private func fetchAssets(identifiers: Set<String>) -> [PHAsset] {
        guard !identifiers.isEmpty else { return [] }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        var result: [PHAsset] = []
        fetch.enumerateObjects { asset, _, _ in result.append(asset) }
        return result
    }

    private func addExistingAssetsResiliently(
        identifiers: Set<String>,
        to album: PHAssetCollection
    ) async -> (addedAssetIDs: Set<String>, failedAssetIDs: Set<String>) {
        guard !identifiers.isEmpty else { return ([], []) }
        do {
            try await addExistingAssets(identifiers: identifiers, to: album)
            return (identifiers, [])
        } catch {
            guard identifiers.count > 1 else { return ([], identifiers) }
            let values = Array(identifiers)
            let midpoint = values.count / 2
            let first = await addExistingAssetsResiliently(
                identifiers: Set(values[..<midpoint]),
                to: album
            )
            let second = await addExistingAssetsResiliently(
                identifiers: Set(values[midpoint...]),
                to: album
            )
            return (
                first.addedAssetIDs.union(second.addedAssetIDs),
                first.failedAssetIDs.union(second.failedAssetIDs)
            )
        }
    }

    private func addExistingAssets(identifiers: Set<String>, to album: PHAssetCollection) async throws {
        let assets = fetchAssets(identifiers: identifiers)
        guard assets.count == identifiers.count else {
            throw GoogleApplePhotosMirrorError.photoLibraryChangeFailed("One or more existing Apple Photos assets are no longer available.")
        }
        let alreadyMembers = assetIDs(in: album)
        let toAdd = assets.filter { !alreadyMembers.contains($0.localIdentifier) }
        guard !toAdd.isEmpty else { return }
        try await performChanges {
            guard let request = PHAssetCollectionChangeRequest(for: album) else { return }
            request.addAssets(toAdd as NSArray)
        }
    }

    private func editableUserAlbum(identifier: String) -> PHAssetCollection? {
        guard !identifier.isEmpty,
              let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [identifier], options: nil).firstObject,
              album.assetCollectionType == .album,
              album.assetCollectionSubtype != .albumCloudShared,
              album.canPerform(.addContent) else { return nil }
        return album
    }

    private func editableUserAlbums(named title: String) -> [PHAssetCollection] {
        editableUserAlbums().filter { $0.localizedTitle?.googleMirrorTitleKey == title.googleMirrorTitleKey }
    }

    private func editableUserAlbums() -> [PHAssetCollection] {
        let fetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var matches: [PHAssetCollection] = []
        fetch.enumerateObjects { album, _, _ in
            guard album.assetCollectionSubtype != .albumCloudShared,
                  album.canPerform(.addContent) else { return }
            matches.append(album)
        }
        return matches
    }

    private func accessibleAssets(identifiers: Set<String>) -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        var result = Set<String>()
        fetch.enumerateObjects { asset, _, _ in result.insert(asset.localIdentifier) }
        return result
    }

    private func recoveredAssetIDsByContentHash(in album: PHAssetCollection) -> [String: String] {
        let fetch = PHAsset.fetchAssets(in: album, options: nil)
        var result: [String: String] = [:]
        fetch.enumerateObjects { asset, _, _ in
            for resource in PHAssetResource.assetResources(for: asset) {
                guard let hash = GoogleApplePhotosMirrorIdentity.contentHash(fromMarkerFilename: resource.originalFilename) else { continue }
                result[hash] = asset.localIdentifier
            }
        }
        return result
    }

    private func createAlbum(
        named title: String,
        canvasAlbumID: String,
        with candidate: GoogleApplePhotosMirrorCandidate
    ) async throws -> (album: PHAssetCollection, assetIDsByGoogleID: [String: String]) {
        let box = PhotoKitPlaceholderBox()
        let receipts = creationReceipts
        do {
            try await performChanges {
                let albumRequest = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                let placeholder = albumRequest.placeholderForCreatedAssetCollection
                box.setAlbumIdentifier(placeholder.localIdentifier)
                do {
                    try receipts.record(canvasAlbumID: canvasAlbumID, appleAlbumID: placeholder.localIdentifier)
                } catch {
                    box.setCreationReceiptError(error)
                    return
                }
                let assetRequest = Self.assetCreationRequest(for: candidate)
                guard let assetPlaceholder = assetRequest.placeholderForCreatedAsset else { return }
                box.setAssetIdentifier(assetPlaceholder.localIdentifier, for: candidate.record.googleID)
                albumRequest.addAssets([assetPlaceholder] as NSArray)
            }
        } catch {
            if let albumID = box.snapshot.albumID {
                try creationReceipts.discardFailedCreation(canvasAlbumID: canvasAlbumID, appleAlbumID: albumID)
            }
            throw error
        }
        let snapshot = box.snapshot
        if snapshot.receiptError != nil { throw GooglePhotosMirrorIndexError.couldNotPersist }
        guard let albumID = snapshot.albumID,
              let album = editableUserAlbum(identifier: albumID),
              !snapshot.assets.isEmpty else { throw GoogleApplePhotosMirrorError.albumCreationFailed }
        return (album, snapshot.assets)
    }

    private func createAlbum(
        named title: String,
        canvasAlbumID: String,
        adding existingAssets: [PHAsset]
    ) async throws -> PHAssetCollection {
        guard !existingAssets.isEmpty else { throw GoogleApplePhotosMirrorError.albumCreationFailed }
        let box = PhotoKitPlaceholderBox()
        let receipts = creationReceipts
        do {
            try await performChanges {
                let albumRequest = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                let placeholder = albumRequest.placeholderForCreatedAssetCollection
                box.setAlbumIdentifier(placeholder.localIdentifier)
                do {
                    try receipts.record(canvasAlbumID: canvasAlbumID, appleAlbumID: placeholder.localIdentifier)
                } catch {
                    box.setCreationReceiptError(error)
                    return
                }
                albumRequest.addAssets(existingAssets as NSArray)
            }
        } catch {
            if let albumID = box.snapshot.albumID {
                try creationReceipts.discardFailedCreation(canvasAlbumID: canvasAlbumID, appleAlbumID: albumID)
            }
            throw error
        }
        let snapshot = box.snapshot
        if snapshot.receiptError != nil { throw GooglePhotosMirrorIndexError.couldNotPersist }
        guard let albumID = snapshot.albumID,
              let album = editableUserAlbum(identifier: albumID) else {
            throw GoogleApplePhotosMirrorError.albumCreationFailed
        }
        return album
    }

    private func createResiliently(
        _ candidates: [GoogleApplePhotosMirrorCandidate],
        in album: PHAssetCollection
    ) async -> (assetIDsByGoogleID: [String: String], failedGoogleIDs: Set<String>) {
        guard !candidates.isEmpty else { return ([:], []) }
        do {
            return (try await create(candidates, in: album), [])
        } catch {
            guard candidates.count > 1 else { return ([:], [candidates[0].record.googleID]) }
            let midpoint = candidates.count / 2
            let first = await createResiliently(Array(candidates[..<midpoint]), in: album)
            let second = await createResiliently(Array(candidates[midpoint...]), in: album)
            return (
                first.assetIDsByGoogleID.merging(second.assetIDsByGoogleID) { _, new in new },
                first.failedGoogleIDs.union(second.failedGoogleIDs)
            )
        }
    }

    private func create(
        _ candidates: [GoogleApplePhotosMirrorCandidate],
        in album: PHAssetCollection
    ) async throws -> [String: String] {
        let box = PhotoKitPlaceholderBox()
        try await performChanges {
            guard let albumRequest = PHAssetCollectionChangeRequest(for: album) else { return }
            var placeholders: [PHObjectPlaceholder] = []
            for candidate in candidates {
                let assetRequest = Self.assetCreationRequest(for: candidate)
                guard let placeholder = assetRequest.placeholderForCreatedAsset else { continue }
                box.setAssetIdentifier(placeholder.localIdentifier, for: candidate.record.googleID)
                placeholders.append(placeholder)
            }
            albumRequest.addAssets(placeholders as NSArray)
        }
        let created = box.snapshot.assets
        guard created.count == candidates.count else {
            throw GoogleApplePhotosMirrorError.photoLibraryChangeFailed("Photos did not return every created asset identifier.")
        }
        return created
    }

    private nonisolated static func assetCreationRequest(
        for candidate: GoogleApplePhotosMirrorCandidate
    ) -> PHAssetCreationRequest {
        let request = PHAssetCreationRequest.forAsset()
        request.creationDate = candidate.record.creationDate
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = candidate.markerFilename
        options.shouldMoveFile = false
        request.addResource(
            with: candidate.record.kind == .video ? .video : .photo,
            fileURL: candidate.sourceURL,
            options: options
        )
        return request
    }

    private func performChanges(_ changes: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            PHPhotoLibrary.shared().performChanges(changes) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: GoogleApplePhotosMirrorError.photoLibraryChangeFailed(error?.localizedDescription ?? "Unknown Photos error"))
                }
            }
        }
    }
}

private extension String {
    var googleMirrorTitleKey: String {
        precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum PhotoLibraryError: LocalizedError { case imageUnavailable; var errorDescription: String? { "This photo is unavailable right now." } }

/// Decode only the pixels needed by the display surface, retaining the entire
/// image and applying EXIF orientation before Canvas chooses its fit/fill crop.
enum LocalPhotoImageDecoder {
    static func cgImage(at url: URL, maximumSize: CGSize) -> CGImage? {
        let maximumDimension = max(maximumSize.width, maximumSize.height)
        guard maximumDimension.isFinite, maximumDimension > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ceil(maximumDimension),
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

enum AssetImageCacheKey {
    static func apple(identifier: String, modificationDate: Date?, libraryRevision: Int, size: CGSize) -> NSString {
        "apple:\(identifier)|\(modificationDate?.timeIntervalSinceReferenceDate.description ?? "unknown")|\(libraryRevision)|\(Int(size.width))x\(Int(size.height))" as NSString
    }

    static func local(item: CanvasMediaItem, size: CGSize) -> NSString {
        "\(item.id)|\(item.contentHash ?? item.localURL?.absoluteString ?? "unknown")|\(Int(size.width))x\(Int(size.height))" as NSString
    }
}

/// Identity rebuilds must revalidate even a previously resolved local ID.
/// Content-only refreshes never consult this cache or rebuild identities.
struct AlbumCloudIdentityCache {
    private var values: [String: String] = [:]

    mutating func beginIdentitySnapshot() { values.removeAll() }

    mutating func identityForSnapshot(_ id: String, lookup: (String) -> String?) -> String? {
        if let cached = values[id] { return cached }
        values[id] = lookup(id)
        return values[id]
    }

    mutating func removeAll() { values.removeAll() }
}

struct PhotoImageResult {
    let image: UIImage
    let isDegraded: Bool
}

@MainActor
final class AssetImageLoader: ObservableObject {
    // NSCache has no useful default memory budget. A frame can run for days,
    // and retaining every 1,800px image eventually pushes the foreground app
    // into Jetsam territory on an iPad. Keep enough history for smooth
    // transitions while putting a hard upper bound on decoded image memory.
    static let cacheCountLimit = 48
    static let cacheTotalCostLimit = 256 * 1024 * 1024

    @Published private(set) var cache = NSCache<NSString, UIImage>()
    private var prefetchTasks: [Task<Void, Never>] = []
    private var memoryWarningObserver: NSObjectProtocol?

    init() {
        cache.countLimit = Self.cacheCountLimit
        cache.totalCostLimit = Self.cacheTotalCostLimit
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.clear() }
        }
    }

    deinit {
        prefetchTasks.forEach { $0.cancel() }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func image(for asset: PHAsset, service: PhotoLibraryService, size: CGSize, expectedOrientation: PairMediaOrientation = .unknown, onPreview: ((UIImage) -> Void)? = nil) async -> UIImage? {
        let key = AssetImageCacheKey.apple(identifier: asset.localIdentifier, modificationDate: asset.modificationDate, libraryRevision: service.libraryRevision, size: size)
        return await image(forKey: key, expectedOrientation: expectedOrientation) {
            try await service.requestImage(
                for: asset,
                targetSize: size,
                contentMode: PhotoLibraryService.displayImageContentMode,
                onPreview: onPreview
            )
        }
    }

    func image(forKey key: NSString, expectedOrientation: PairMediaOrientation = .unknown, request: () async throws -> PhotoImageResult) async -> UIImage? {
        if let cached = cache.object(forKey: key) { return cached }
        do {
            let result = try await request()
            guard !Task.isCancelled else { return nil }
            // A timeout or error can promote a degraded thumbnail to the
            // terminal result. Never let a conflicting crop replace a known
            // aspect. A final rendition may legitimately reflect an edit.
            if result.isDegraded, expectedOrientation != .unknown,
               PairLayoutResolver.orientation(for: result.image.canvasDisplaySize) != expectedOrientation { return nil }
            // Keep degraded fallback visible, but retry HQ on the next load.
            if !result.isDegraded { store(result.image, forKey: key) }
            return result.image
        } catch { return nil }
    }
    func image(for item: CanvasMediaItem, service: PhotoLibraryService, size: CGSize, expectedOrientation: PairMediaOrientation = .unknown, onPreview: ((UIImage) -> Void)? = nil) async -> UIImage? {
        let key = AssetImageCacheKey.local(item: item, size: size)
        if let cached = cache.object(forKey: key) { return cached }
        var image: UIImage?
        if let asset = item.appleAsset {
            // The asset-keyed path already owns the cache entry. Avoid adding
            // a second key for the same decoded UIImage on every Apple item.
            return await self.image(for: asset, service: service, size: size, expectedOrientation: expectedOrientation, onPreview: onPreview)
        } else if let url = item.localURL, item.kind == .video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = size
            if let frame = try? await generator.image(at: .zero) { image = UIImage(cgImage: frame.image) }
        } else if let url = item.localURL {
            image = LocalPhotoImageDecoder.cgImage(at: url, maximumSize: size).map { UIImage(cgImage: BundledPhotoLibrary.artwork($0, for: item)) }
        } else {
            image = nil
        }
        if let image { store(image, forKey: key) }
        return image
    }

    func clear() {
        prefetchTasks.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        cache.removeAllObjects()
    }

    func prefetch(_ assets: [PHAsset], service: PhotoLibraryService, size: CGSize) {
        prefetchTasks.forEach { $0.cancel() }
        prefetchTasks = assets.prefix(4).map { asset in
            Task { [weak self] in
                guard let self else { return }
                _ = await self.image(for: asset, service: service, size: size)
            }
        }
    }

    func prefetch(_ items: [CanvasMediaItem], service: PhotoLibraryService, size: CGSize) {
        prefetchTasks.forEach { $0.cancel() }
        prefetchTasks = items.prefix(4).map { item in
            Task { [weak self] in
                guard let self else { return }
                _ = await self.image(for: item, service: service, size: size)
            }
        }
    }

    private func store(_ image: UIImage, forKey key: NSString) {
        let cost: Int
        if let cgImage = image.cgImage {
            cost = max(1, cgImage.bytesPerRow * cgImage.height)
        } else {
            let width = max(1, Int(image.size.width * image.scale))
            let height = max(1, Int(image.size.height * image.scale))
            cost = max(1, width * height * 4)
        }
        cache.setObject(image, forKey: key, cost: cost)
    }
}

/// PhotoKit callbacks can race cancellation (including before a request ID is
/// returned). Resume exactly once and cancel the actual request, so cancelled
/// prefetches and stalled iCloud downloads cannot strand playback forever.
final class PhotoImageRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UIImage, Error>?
    private var result: Result<UIImage, Error>?
    private var cancellation: (() -> Void)?
    private var previewHandler: ((UIImage) -> Void)?
    private var previewImage: UIImage?
    private var degradedResult = false
    var isDegraded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return degradedResult
    }

    func install(_ continuation: CheckedContinuation<UIImage, Error>) {
        lock.lock()
        let result = self.result
        if result == nil { self.continuation = continuation }
        lock.unlock()
        if let result { continuation.resume(with: result) }
    }

    func installPreviewHandler(_ handler: @escaping (UIImage) -> Void) {
        lock.lock()
        previewHandler = handler
        let preview = previewImage
        lock.unlock()
        if let preview { handler(preview) }
    }

    func installCancellation(_ cancellation: @escaping () -> Void) {
        lock.lock()
        let finished = result != nil
        if !finished { self.cancellation = cancellation }
        lock.unlock()
        if finished { cancellation() }
    }

    func deliverPreview(_ image: UIImage) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        previewImage = image
        let handler = previewHandler
        lock.unlock()
        handler?(image)
    }

    func finish(_ result: Result<UIImage, Error>) {
        finish(result, preservingPreview: false)
    }

    func finish(_ error: Error, preservingPreview: Bool) {
        if preservingPreview {
            finishUsingPreviewIfNeeded(fallback: error)
        } else {
            finish(.failure(error))
        }
    }

    func finishUsingPreviewIfNeeded(fallback: Error = PhotoLibraryError.imageUnavailable) {
        lock.lock()
        if let previewImage, result == nil {
            lock.unlock()
            finish(.success(previewImage), preservingPreview: false, isDegraded: true)
            return
        }
        lock.unlock()
        finish(.failure(fallback))
    }

    private func finish(_ result: Result<UIImage, Error>, preservingPreview: Bool, isDegraded: Bool = false) {
        if preservingPreview, case .failure = result {
            finishUsingPreviewIfNeeded()
            return
        }
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        degradedResult = isDegraded
        let continuation = self.continuation
        let cancellation = self.cancellation
        self.continuation = nil
        self.cancellation = nil
        previewHandler = nil
        lock.unlock()
        continuation?.resume(with: result)
        cancellation?()
    }
}
