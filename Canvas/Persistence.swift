import Foundation
import Combine
import CryptoKit
import CoreTransferable
import UniformTypeIdentifiers

enum StoreCaptureClock {
    static var date: Date {
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--canvas-ui-weather-preview")
            || arguments.contains("--canvas-ui-weather-frame")
            || arguments.contains("--canvas-ui-store-weather")
            || arguments.contains("--canvas-ui-store-weather-station") {
            return Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date()) ?? Date()
        }
#endif
        return Date()
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    private static let currentSchema = 5
    @Published var settings: CanvasSettings { didSet { save() } }
    @Published private(set) var recoveryMessage: String?
    private let defaults: UserDefaults
    private let key = "canvas.settings.v1"
    private let schemaKey = "canvas.settings.schema"
    private let framePlayingKey = "canvas.frame-was-playing"
    private var canPersist = true
    static let recoveryDataKey = "canvas.settings.recovery.data"
    private static let recoveryNoticeKey = "canvas.settings.recovery.notice"
    /// Session intent for resume-on-open. Kept out of CanvasSettings so
    /// applying a preset cannot reopen a closed frame.
    @Published var frameWasPlaying: Bool { didSet { defaults.set(frameWasPlaying, forKey: framePlayingKey) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        frameWasPlaying = defaults.bool(forKey: framePlayingKey)
        recoveryMessage = defaults.string(forKey: Self.recoveryNoticeKey)
        if defaults.integer(forKey: schemaKey) > Self.currentSchema {
            settings = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(CanvasSettings.self, from: $0) } ?? CanvasSettings()
            canPersist = false
            recoveryMessage = "Your saved setup belongs to a newer version of Canvas. It has been preserved. Open that version to save changes."
            return
        }
        if let data = defaults.data(forKey: key), var decoded = try? JSONDecoder().decode(CanvasSettings.self, from: data) {
            var migrated = false
            // Migrate the original blue placeholder backdrop to the neutral contextual treatment.
            if decoded.backgroundHex.uppercased() == "#0B1020" {
                decoded.backgroundHex = "#151513"
                migrated = true
            }
            // Retain the original schema migration for users who already ran
            // those builds. The explicit framingMode migration below is the
            // current source of truth and defaults legacy users to no crop.
            if defaults.object(forKey: schemaKey) == nil {
                decoded.fitMode = false
                defaults.set(2, forKey: schemaKey)
                migrated = true
            }
            // The framing choice is explicit in current builds. Older builds
            // only had the ambiguous Fit image toggle (and some persisted
            // settings have no key at all), so migrate those users to the
            // safe no-crop presentation rather than silently cropping media.
            if decoded.framingMode == nil {
                decoded.framingMode = .fitWithBorder
                defaults.set(3, forKey: schemaKey)
                migrated = true
            }
            if decoded.overlays.migrateLegacySharedStroke() {
                migrated = true
            }
            if decoded.overlays.migrateLegacyCaptionAndLocation() {
                migrated = true
            }
            if decoded.normalizePlaybackTiming() {
                migrated = true
            }
            for index in decoded.presets.indices {
                if decoded.presets[index].settings.overlays.migrateLegacySharedStroke() {
                    migrated = true
                }
                if decoded.presets[index].settings.overlays.migrateLegacyCaptionAndLocation() {
                    migrated = true
                }
                if decoded.presets[index].settings.normalizePlaybackTiming() {
                    migrated = true
                }
            }
            // Schema 4 briefly forced every existing device to Fit. Restore
            // Fill / zoom only for devices affected by that migration; other
            // explicit framing choices remain untouched.
            if defaults.integer(forKey: schemaKey) == 4 {
                decoded.framingMode = .fillZoom
                migrated = true
            }
            if defaults.integer(forKey: schemaKey) < Self.currentSchema {
                defaults.set(Self.currentSchema, forKey: schemaKey)
                migrated = true
            }
            settings = decoded
            // Persist migrations immediately so a launch followed by a force
            // quit does not silently rehydrate the old blue/letterboxed state.
            if migrated { save() }
        } else {
            settings = CanvasSettings()
            if let unreadable = defaults.data(forKey: key) {
                // Keep the first recovery copy intact across repeated launches.
                if defaults.data(forKey: Self.recoveryDataKey) == nil {
                    defaults.set(unreadable, forKey: Self.recoveryDataKey)
                    defaults.set(defaults.integer(forKey: schemaKey), forKey: "canvas.settings.recovery.schema")
                }
                recoveryMessage = "Canvas couldn’t read your saved setup. A recovery copy has been kept on this device, and your downloaded photos are unchanged. Default settings are being used."
                defaults.set(recoveryMessage, forKey: Self.recoveryNoticeKey)
            }
            defaults.set(Self.currentSchema, forKey: schemaKey)
        }
    }

    func save() {
        guard canPersist, let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    func saveAlbumRecovery(_ updated: CanvasSettings) {
        guard updated != settings else { return }
        let backupKey = "canvas.album-recovery.original-settings"
        if defaults.data(forKey: backupKey) == nil, let original = try? JSONEncoder().encode(settings) {
            defaults.set(original, forKey: backupKey)
        }
        settings = updated
    }

    func dismissRecoveryNotice() {
        recoveryMessage = nil
        defaults.removeObject(forKey: Self.recoveryNoticeKey)
    }

    /// Applies a settings edit as one value-type replacement. SwiftUI sliders
    /// can mutate nested fields many times per drag; replacing the snapshot
    /// guarantees @Published, AppStore observers, and UserDefaults persistence
    /// all see every intermediate value.
    func update(_ mutate: (inout CanvasSettings) -> Void) {
        var snapshot = settings
        mutate(&snapshot)
        snapshot.normalizePlaybackTiming()
        settings = snapshot
    }
}

@MainActor
final class AppStore: ObservableObject {
    let settingsStore: SettingsStore
    let library: PhotoLibraryService
    let googlePhotosMirror: GooglePhotosMirrorService
    let googlePhotos: GooglePhotosService
    let loader: AssetImageLoader
    let audio: AudioService
    let power: PowerService
    let weather: CanvasWeatherService
    private var settingsSubscription: AnyCancellable?
    private var librarySubscription: AnyCancellable?
    private var googlePhotosSubscription: AnyCancellable?
    private var powerSubscription: AnyCancellable?
    private var weatherSubscription: AnyCancellable?

    var settings: CanvasSettings { settingsStore.settings }
    init() {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-reset") {
            UserDefaults.standard.removeObject(forKey: "canvas.settings.v1")
            UserDefaults.standard.removeObject(forKey: "canvas.settings.schema")
            UserDefaults.standard.removeObject(forKey: "canvas.frame-was-playing")
        }
#endif
        settingsStore = SettingsStore()
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-home") {
            settingsStore.settings.hasCompletedOnboarding = true
        }
#if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade") {
            settingsStore.update {
                $0.photoDuration = ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade-manual") ? 600 : 1.4
                $0.transitionDuration = ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade-overlap") ? 2.5 : 1
                $0.automaticNightDimmingEnabled = false
                $0.controlAutoHide = ProcessInfo.processInfo.arguments.contains("--canvas-ui-action-test") ? 30 : 0.05
                $0.overlays.alwaysVisible = false
                $0.transition = .crossfade; $0.randomTransitions = false
                $0.queueMode = .albumOrder; $0.layout = .single
                $0.framingMode = .fillZoom; $0.blurBackground = false
                if SimulatorCrossfadeMedia.mixedAspects {
                    $0.layout = .automatic
                    $0.filters.animateLivePhotos = false
                    $0.livePhotoDuration = $0.photoDuration
                    $0.transitionDuration = ProcessInfo.processInfo.arguments.contains("--canvas-ui-slow-fade") ? 2 : 1
                }
                if SimulatorCrossfadeMedia.shuffleBoundary {
                    $0.queueMode = .shuffle
                    $0.repeatEnabled = false
                    $0.shuffleEachLoop = false
                    if !ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade-manual") {
                        $0.photoDuration = 4
                        $0.livePhotoDuration = 4
                    }
                    ShuffleCycleStore().save(ShuffleCycle(orderedIDs: SimulatorCrossfadeMedia.items.map(\.id)))
                }
                $0.schedules = []; $0.lockControls = false
            }
        }
#endif
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-navigation") {
            settingsStore.settings.photoDuration = 600
        }
#if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-playback-audit") {
            let audit = PlaybackAuditStore()
            audit.setEnabled(false)
            audit.clear()
            UserDefaults.standard.removeObject(forKey: "canvas.shuffle-cycle.v1")
            settingsStore.update {
                $0.queueMode = .shuffle
                $0.repeatEnabled = true
                $0.shuffleEachLoop = true
                $0.layout = .single
                $0.transition = .crossfade
                $0.randomTransitions = false
                $0.transitionDuration = 0.4
            }
        }
#endif

        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-minute-duration") {
            settingsStore.settings.hasCompletedOnboarding = true
            settingsStore.settings.photoDuration = 60
            settingsStore.settings.selectedAlbums = [AlbumReference(id: "ui-test-album", title: "Family favorites", subtype: 0, estimatedCount: 12, isSmart: false, isShared: false)]
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-onboarding-album") {
            settingsStore.settings.selectedAlbums = [AlbumReference(id: "ui-test-album", title: "Family favorites", subtype: 0, estimatedCount: 12, isSmart: false, isShared: false)]
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-weather-preview")
            || ProcessInfo.processInfo.arguments.contains("--canvas-ui-weather-frame")
            || ProcessInfo.processInfo.arguments.contains("--canvas-ui-store-weather")
            || ProcessInfo.processInfo.arguments.contains("--canvas-ui-store-weather-station") {
            settingsStore.settings.hasCompletedOnboarding = true
            settingsStore.settings.overlays.showTime = true
            settingsStore.settings.overlays.showWeather = true
            settingsStore.settings.overlays.position = .bottomLeading
            settingsStore.settings.overlays.clockSize = 78
            settingsStore.settings.overlays.clockFont = .rounded
            settingsStore.settings.overlays.clockWeight = .medium
            settingsStore.settings.overlays.backgroundTransparency = 0.28
            settingsStore.settings.overlays.alwaysVisible = true
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-store-weather") {
            var overlays = settingsStore.settings.overlays
            overlays.weatherShowConditions = true
            overlays.weatherShowAirQuality = true
            overlays.weatherShowFeelsLike = true
            overlays.weatherShowHumidity = true
            overlays.weatherShowWind = true
            overlays.weatherShowUVIndex = false
            overlays.weatherShowDewPoint = false
            overlays.weatherShowPressure = false
            overlays.weatherShowRainRate = false
            overlays.weatherShowSolarRadiation = false
            overlays.weatherShowPrecipitationChance = false
            overlays.weatherShowRainToday = false
            overlays.weatherShowDailyHighLow = false
            overlays.weatherShowSunriseSunset = false
            overlays.weatherShowNextHour = false
            settingsStore.settings.overlays = overlays
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-store-weather-station") {
            settingsStore.settings.weatherSource = .ambientStation
            settingsStore.settings.ambientDeviceMAC = "00:10:FA:AA:BB:CC"
            var overlays = settingsStore.settings.overlays
            overlays.showTime = true
            overlays.showWeather = true
            overlays.position = .bottomLeading
            overlays.clockSize = 72
            overlays.clockFont = .rounded
            overlays.clockWeight = .medium
            overlays.backgroundTransparency = 0.28
            overlays.alwaysVisible = true
            overlays.weatherShowConditions = true
            overlays.weatherShowAirQuality = true
            overlays.weatherShowFeelsLike = true
            overlays.weatherShowHumidity = true
            overlays.weatherShowWind = true
            overlays.weatherShowUVIndex = true
            overlays.weatherShowDewPoint = true
            overlays.weatherShowPressure = true
            overlays.weatherShowRainRate = true
            overlays.weatherShowSolarRadiation = true
            overlays.weatherShowRainToday = true
            overlays.weatherShowDailyHighLow = true
            overlays.weatherShowPrecipitationChance = false
            overlays.weatherShowSunriseSunset = false
            overlays.weatherShowNextHour = false
            settingsStore.settings.overlays = overlays
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-clock-group") {
            settingsStore.settings.overlays.showBattery = true
            settingsStore.settings.overlays.showDate = true
            settingsStore.settings.overlays.showAlbum = false
            settingsStore.settings.overlays.showWeekday = false
            settingsStore.settings.overlays.showItemCount = false
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-weather-expanded") {
            settingsStore.settings.overlays.weatherShowFeelsLike = true
            settingsStore.settings.overlays.weatherShowHumidity = true
            settingsStore.settings.overlays.weatherShowWind = true
            settingsStore.settings.overlays.weatherShowUVIndex = true
            settingsStore.settings.overlays.weatherShowDewPoint = true
            settingsStore.settings.overlays.weatherShowPressure = true
            settingsStore.settings.overlays.weatherShowRainRate = true
            settingsStore.settings.overlays.weatherShowSolarRadiation = true
            settingsStore.settings.overlays.weatherShowPrecipitationChance = true
            settingsStore.settings.overlays.weatherShowDailyHighLow = true
            settingsStore.settings.overlays.weatherShowSunriseSunset = true
            settingsStore.settings.overlays.weatherShowNextHour = true
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-dew-point-scale") {
            settingsStore.settings.overlays.weatherShowDewPointScale = true
            settingsStore.settings.overlays.weatherScaleMetric = .dewPoint
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-feels-like-scale") {
            settingsStore.settings.overlays.weatherShowDewPointScale = true
            settingsStore.settings.overlays.weatherScaleMetric = .feelsLike
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-single-layout") {
            settingsStore.settings.layout = .single
        }
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-oldest") {
            settingsStore.settings.queueMode = .oldestFirst
        }
#endif
        library = PhotoLibraryService()
        googlePhotosMirror = GooglePhotosMirrorService()
        googlePhotos = GooglePhotosService()
        // Repair selections left by an older build or by deleting a saved
        // Google album while its picker view was not observing the change.
        // Only source-tagged Google references are pruned; Apple references
        // remain independent and are refreshed by PhotoLibraryService.
        let validGoogleAlbumIDs = Set(googlePhotos.albums.map(\.id))
        let cleanedGoogleSelection = AlbumSelectionCleanup.removingMissingGoogleAlbums(
            from: settingsStore.settings.selectedAlbums,
            validIDs: validGoogleAlbumIDs
        )
        if googlePhotos.albumPersistenceError == nil,
           cleanedGoogleSelection != settingsStore.settings.selectedAlbums {
            var repaired = settingsStore.settings
            repaired.selectedAlbums = cleanedGoogleSelection
            settingsStore.settings = repaired
        }
        loader = AssetImageLoader()
        audio = AudioService()
        power = PowerService()
        weather = CanvasWeatherService()
        settingsSubscription = settingsStore.objectWillChange.sink { [weak self] _ in
            // @Published announces before assigning. Forward on the next main-actor turn so
            // views reading AppStore.settings observe the new value, not the previous one.
            Task { @MainActor [weak self] in
                self?.reconcileAlbumSelections()
                self?.objectWillChange.send()
            }
        }
        librarySubscription = library.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileAlbumSelections()
                self?.objectWillChange.send()
            }
        }
        googlePhotosSubscription = googlePhotos.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.objectWillChange.send() }
        }
        powerSubscription = power.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.objectWillChange.send() }
        }
        weatherSubscription = weather.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.objectWillChange.send() }
        }
        reconcileAlbumSelections()
    }

    func reconcileAlbumSelections() {
        let current = settingsStore.settings
        library.track(current.selectedAlbums + current.presets.flatMap { $0.settings.selectedAlbums })
        var updated = current
        updated.selectedAlbums = library.reconciled(current.selectedAlbums)
        for index in updated.presets.indices {
            updated.presets[index].settings.selectedAlbums = library.reconciled(current.presets[index].settings.selectedAlbums)
        }
        // Only identity/album metadata is migrated; filters, timing, overlays,
        // preset choices and all other settings remain untouched.
        if updated != current { settingsStore.saveAlbumRecovery(updated) }
    }

    @discardableResult
    func deleteGoogleAlbum(_ id: String) -> Bool {
        let current = settingsStore.settings.selectedAlbums
        let cleaned = AlbumSelectionCleanup.removingGoogleAlbum(id, from: current)
        if cleaned != current {
            var updated = settingsStore.settings
            updated.selectedAlbums = cleaned
            settingsStore.settings = updated
        }
        guard googlePhotos.deleteAlbum(id) else {
            if cleaned != current {
                var restored = settingsStore.settings
                restored.selectedAlbums = current
                settingsStore.settings = restored
            }
            return false
        }
        // Both the nested service and SettingsStore publish their changes, but
        // send one final app-level update so Home and an open picker converge
        // immediately on the same remaining selections.
        objectWillChange.send()
        return true
    }
}

/// A single checkpoint follows the active selection. Album/filter edits are
/// reconciled against current eligible IDs instead of restarting the cycle.
/// Store IDs only: no image data, credentials, or PhotoKit objects.
@MainActor
final class ShuffleCycleStore {
    private let defaults: UserDefaults
    private let key = "canvas.shuffle-cycle.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> ShuffleCycle? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(ShuffleCycle.self, from: data)
    }

    func save(_ cycle: ShuffleCycle) {
        guard let data = try? JSONEncoder().encode(cycle) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Captured at the engine boundary, consumed only when the player surface has
/// settled. The engine's counted identities and the log's observed identities
/// are intentionally kept distinct.
struct PlaybackAuditContext {
    enum Kind: String, Codable, Sendable { case forward, history, refresh }
    let cycleID: UUID?
    let kind: Kind
    let eligible: Int
    let pendingBeforeFrame: Int?
    let previouslyCountedIDs: [String]
    let failedLoadsSinceLastFrame: Int
    let sourcesResolved: Bool
}

struct PlaybackAuditTrail: Codable {
    struct Entry: Codable, Identifiable, Sendable {
        var id: Int { sequence }
        let sequence: Int
        let date: Date
        let cycleID: UUID?
        let kind: PlaybackAuditContext.Kind
        let media: [String]
        let eligible: Int
        let pendingBeforeFrame: Int?
        let engineAlreadyCounted: Int
        let failedLoads: Int
        let sourcesResolved: Bool
        let observedUnique: Int?
        let unexpectedRepeats: Int
    }

    static let limit = 6_000
    private(set) var entries: [Entry] = []
    private(set) var sequence = 0
    private var visibleCycle: UUID?
    private var visibleIDs: Set<String> = []
    private var currentCycle: UUID?
    private var observedIDs: Set<String> = []
    private var repeatsInCycle = 0

    var latestCoverage: Entry? { entries.last { $0.cycleID != nil && $0.kind != .history } }
    var latestCycleRepeats: Int { repeatsInCycle }
    var omittedEntries: Int { sequence - entries.count }

    mutating func record(tokens: [String], context: PlaybackAuditContext, date: Date = Date()) {
        let all = Set(tokens)
        guard !all.isEmpty else { return }
        if context.kind != .history, currentCycle != context.cycleID {
            currentCycle = context.cycleID
            observedIDs.removeAll()
            repeatsInCycle = 0
        }
        let continuous = visibleCycle == context.cycleID && context.kind == .refresh
            ? visibleIDs : []
        visibleCycle = context.cycleID
        visibleIDs = all
        let changed = all.subtracting(continuous)
        // Adjacent preview/final decodes or rotations that keep the same tiles
        // visible are not another playback. New tiles in a regroup still count.
        guard !changed.isEmpty else { return }
        var repeats = 0
        if context.cycleID != nil, context.kind != .history {
            if context.kind == .forward { repeats = changed.intersection(observedIDs).count }
            observedIDs.formUnion(changed)
            repeatsInCycle += repeats
        }
        sequence += 1
        entries.append(Entry(sequence: sequence, date: date, cycleID: context.cycleID,
            kind: context.kind, media: tokens.filter(changed.contains), eligible: context.eligible,
            pendingBeforeFrame: context.pendingBeforeFrame,
            engineAlreadyCounted: context.previouslyCountedIDs.count,
            failedLoads: context.failedLoadsSinceLastFrame, sourcesResolved: context.sourcesResolved,
            observedUnique: context.cycleID == nil || context.kind == .history ? nil : observedIDs.count,
            unexpectedRepeats: repeats))
        // Trim in chunks so steady playback does not repeatedly shift the full array.
        if entries.count > Self.limit { entries.removeFirst(250) }
    }

    mutating func resetVisibleFrame() {
        visibleCycle = nil
        visibleIDs.removeAll()
    }
}

@MainActor
final class PlaybackAuditStore: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var trail: PlaybackAuditTrail
    @Published private(set) var storageError = false
    private let defaults: UserDefaults
    private let file: URL
    private var salt: String
    private var pendingWrites = 0
    private var lastFrame: UUID?
    private static let prefix = "canvas.playback-audit.v1."
    private static let enabledKey = prefix + "enabled"
    private struct Checkpoint: Codable {
        let salt: String
        let trail: PlaybackAuditTrail
    }

    init(defaults: UserDefaults = .standard, file: URL? = nil) {
        self.defaults = defaults
        let destination = file ?? URL.applicationSupportDirectory
            .appending(path: "CanvasPlaybackLog", directoryHint: .isDirectory)
            .appending(path: "playback-v1.json")
        self.file = destination
        enabled = defaults.bool(forKey: Self.enabledKey)
        let saved = (try? Data(contentsOf: destination))
            .flatMap { try? JSONDecoder().decode(Checkpoint.self, from: $0) }
        trail = saved?.trail ?? PlaybackAuditTrail()
        salt = saved?.salt ?? UUID().uuidString
        trail.resetVisibleFrame()
    }

    func setEnabled(_ value: Bool) {
        if !value { flush() }
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
    }

    func clear() {
        salt = UUID().uuidString
        trail = PlaybackAuditTrail()
        lastFrame = nil
        pendingWrites = 0
        if FileManager.default.fileExists(atPath: file.path) {
            do { try FileManager.default.removeItem(at: file); storageError = false }
            catch { storageError = true }
        } else { storageError = false }
    }

    func record(frameID: UUID, mediaIDs: [String], context: PlaybackAuditContext,
                outgoingID: String? = nil, outgoingContext: PlaybackAuditContext? = nil) {
        guard enabled, frameID != lastFrame else { return }
        lastFrame = frameID
        if let outgoingID, let outgoingContext {
            trail.record(tokens: [mediaToken(outgoingID)], context: outgoingContext)
        }
        let tokens = mediaIDs.map(mediaToken)
        trail.record(tokens: tokens, context: context)
        pendingWrites += 1
        if pendingWrites >= 12 || trail.sequence == 1 { flush() }
    }

    func mediaToken(_ id: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(id.utf8),
            using: SymmetricKey(data: Data(salt.utf8)))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func flush() {
        guard pendingWrites > 0 else { return }
        do {
            var directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var privacy = URLResourceValues()
            privacy.isExcludedFromBackup = true
            try directory.setResourceValues(privacy)
            let data = try JSONEncoder().encode(Checkpoint(salt: salt, trail: trail))
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            pendingWrites = 0
            storageError = false
        } catch { storageError = true }
    }

    func makeExport(inventory: PlaybackAuditInventory? = nil) -> PlaybackLogExport {
        PlaybackLogExport(entries: trail.entries, omitted: trail.omittedEntries,
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            inventory: inventory)
    }
}

struct PlaybackAuditInventory: Codable, Sendable {
    struct AlbumCount: Codable, Identifiable, Sendable {
        var id: Int { number }
        let number: Int
        let source: String
        let readable: Int
        let eligible: Int
    }
    let readableBeforeFilters: Int
    let eligibleBySource: [String: Int]
    let selectedSources: [String]
    let photosAccess: String
    let sourcesResolved: Bool
    let albums: [AlbumCount]
}

struct PlaybackLogExport: Transferable, Sendable {
    let entries: [PlaybackAuditTrail.Entry]
    let omitted: Int
    let build: String
    let inventory: PlaybackAuditInventory?

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { log in try log.data() }
            .suggestedFileName("Canvas-playback-log")
    }

    func data() throws -> Data {
        struct Report: Encodable {
            let build: String
            let earlierEntriesOmitted: Int
            let frames: [PlaybackAuditTrail.Entry]
            let inventory: PlaybackAuditInventory?
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Report(build: build, earlierEntriesOmitted: omitted, frames: entries, inventory: inventory))
    }
}
