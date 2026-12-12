import SwiftUI
import Photos
import AVKit

struct PlayerView: View {
    var onClose: (() -> Void)? = nil
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = PlaybackViewModel()
    @StateObject private var playbackAudit = PlaybackAuditStore()
    @StateObject private var scheduleMonitor = ScheduleMonitor()
    @StateObject private var nightDimmingMonitor = NightDimmingMonitor()
    @State private var controlsVisible = true
    @GestureState private var gestureZoom: CGFloat = InteractivePhotoZoomPolicy.restingScale
    @State private var hideTask: Task<Void, Never>?
    @State private var isLocked = false
    @State private var modelLockSetting = false
    @State private var showDetails = false
    @State private var confirmClearPlaybackLog = false
    @State private var playbackInventory: PlaybackAuditInventory?
    @GestureState private var dragging = false
    @State private var trackingSwipe = false
    @State private var dragX: CGFloat = 0
    @State private var pageWidth: CGFloat = 0
    @State private var returningFrame: PlaybackViewModel.DisplayedFrame?
    private var neighbor: PlaybackViewModel.DisplayedFrame? { reduceMotion ? nil : (returningFrame ?? model.swipeFrame) }
    // A presentation survives preview upgrades and the move from foreground
    // to background. A second visit to the same asset gets a fresh identity.
    private struct Surface: Identifiable {
        var id = UUID()
        var frame: PlaybackViewModel.DisplayedFrame
        var fade: FrameTiming?
    }
    @State private var surfaces: [Surface] = []
    private var presentedFrame: PlaybackViewModel.DisplayedFrame? { surfaces.last?.frame }
    @State private var activeTransitionStyle: TransitionStyle = .cut
    private struct SlideMotion {
        let destination: UUID
        let timing: FrameTiming
        let initial: CGFloat

        func progress(at time: CFTimeInterval) -> CGFloat {
            initial + (1 - initial) * timing.fraction(at: time)
        }
    }
    @State private var slideMotion: SlideMotion?

    @State private var layoutDraft: OverlayLayouts?
    @State private var selectedOverlay: OverlayBlock = .clock
    @State private var resolvedOverlayDefaults: [OverlayBlock: OverlayPlacement] = [:]
#if DEBUG && targetEnvironment(simulator)
    @State private var fixtureFirstGroupCount = 0
#endif
    @State private var itemActionMessage: String?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @State private var choosing: TileAction?
    @State private var pendingHide: String?
    @State private var mediaSize = CGSize.zero
    @State private var showRecoveryAlbums = false
    @State private var showRecoverySettings = false
    private enum TileAction { case exclude, favorite }
    private var requiresVisibleControls: Bool { voiceOver || switchControl || !model.isPlaying }
    private var canFavorite: Bool {
        presentedFrame?.layoutAssets.contains { $0.source == .applePhotos } == true
    }
    private var isEditingLayout: Bool { layoutDraft != nil }

    private var playbackStatusMessage: String? {
        PlaybackStatusPresentation.message(hasFrame: presentedFrame != nil,
            selectionWarning: store.library.playbackSelectionWarning(for: store.settings.selectedAlbums),
            mediaError: model.errorMessage)
    }

    private var isItemActionAlertPresented: Binding<Bool> {
        Binding(
            get: { itemActionMessage != nil },
            set: { presented in
                if !presented { itemActionMessage = nil }
            }
        )
    }

    var body: some View {
        playerWithLifecycle
#if DEBUG && targetEnvironment(simulator)
            .onReceive(model.$displayedFrame) { frame in
                if fixtureFirstGroupCount == 0, let frame { fixtureFirstGroupCount = frame.layoutAssets.count }
            }
            .overlay(alignment: .top) {
                if ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade-manual") {
                    SimulatorCrossfadeControls(currentID: model.currentAsset?.id)
                }
            }
            .overlay(alignment: .bottom) {
                if ProcessInfo.processInfo.arguments.contains("--canvas-simulator-album-additions")
                    || ProcessInfo.processInfo.arguments.contains("--canvas-ui-navigation")
                    || ProcessInfo.processInfo.arguments.contains("--canvas-ui-crossfade") {
                    Text("asset=\(model.currentAsset?.id ?? "none");firstGroup=\(fixtureFirstGroupCount);settled=\(surfaces.count == 1 && presentedFrame?.id == model.displayedFrame?.id && neighbor == nil ? 1 : 0);group=\(model.layoutAssets.count);index=\(model.currentIndex);queue=\(model.queueCount);frame=\(model.displayedFrame?.id.uuidString ?? "none");seen=\(ShuffleCycleStore().load()?.displayedIDs.count ?? 0);warning=\(playbackStatusMessage == nil ? 0 : 1);checking=\(store.library.checkingAlbums ? 1 : 0);resolved=\(store.library.selectionsAreResolved(store.settings.selectedAlbums) ? 1 : 0);settingsWarning=\(store.library.selectionWarning(for: store.settings.selectedAlbums) == nil ? 0 : 1)")
                        .font(.caption2).padding().background(.white).foregroundStyle(.black)
                        .accessibilityIdentifier("fixture-player-state")
                        .padding(.bottom, ProcessInfo.processInfo.arguments.contains("--canvas-ui-mixed-aspects") ? 110 : 0)
                }
            }
#endif
    }

    private var settledAuditFrameID: UUID? {
        guard playbackAudit.enabled, surfaces.count == 1, playbackGateAllows,
              !showDetails, !isWeatherFramePreview else { return nil }
        return presentedFrame?.id
    }

    private var playerChrome: some View {
        playerSurface
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // Photo surfaces ignore the safe area so the frame can fill the
            // display. Overlay chrome stays inside the safe area so compact
            // widths keep controls out of the status region and home indicator.
            .canvasPlaybackSystemChrome()
            .sheet(isPresented: $showDetails) { detailsSheet }
            .sheet(isPresented: $showRecoveryAlbums) { AlbumPickerView(isOnboarding: false) }
            .sheet(isPresented: $showRecoverySettings) { SettingsView() }
            .alert("Favorite unavailable", isPresented: isItemActionAlertPresented) {
                Button("OK", role: .cancel) { itemActionMessage = nil }
            } message: {
                Text(itemActionMessage ?? "")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Canvas slideshow")
            .accessibilityHint("Swipe left or right to change photos. Playback controls include previous, next, exclude, and favorite.")
    }

    private var playerWithPlaybackObservers: some View {
        playerChrome
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in store.power.refresh(); updatePowerState() }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in store.power.refresh(); updatePowerState() }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in scheduleHide() }
            .onChange(of: store.library.libraryRevision) { _, _ in Task { await model.refreshLibrary() } }
            .onChange(of: settledAuditFrameID, initial: true) { _, frameID in
                guard let frameID, let frame = presentedFrame, let context = frame.audit else { return }
                let ids = frame.layoutAssets.map(\.id)
                playbackAudit.record(frameID: frameID, mediaIDs: frame.carriesPreviousPortrait ? Array(ids.dropFirst()) : ids,
                                     context: context, outgoingID: frame.asset.id, outgoingContext: frame.outgoingAudit)
            }
            .onChange(of: model.currentAsset?.id) { _, _ in scheduleHide() }
            .onChange(of: requiresVisibleControls) { _, required in
                if required { controlsVisible = true }
                scheduleHide()
            }
            .onChange(of: controlsVisible, initial: true) { _, visible in model.showsProgress = visible && !isLocked }
            .onChange(of: isLocked) { _, locked in model.showsProgress = controlsVisible && !locked }
            .onChange(of: model.isPlaying) { _, playing in
                store.audio.setPlaybackAllowed(playbackGateAllows && playing)
                if playing { store.audio.start() } else { store.audio.pause() }
                scheduleHide()
            }
    }

    private var playerWithSettingsObservers: some View {
        playerWithPlaybackObservers
            .onChange(of: store.settings.overlays.showWeather) { _, _ in updateWeather() }
            .onChange(of: store.settings.effectiveWeatherSource) { _, _ in updateWeather() }
            .onChange(of: store.settings) { _, updated in
                Task {
                    await model.updateSettings(updated)
                    if model.queueCount == 0 && !hidesControlsForStoreCapture && !isWeatherFramePreview { closePlayer() }
                }
                store.audio.update(updated)
                if updated.lockControls != modelLockSetting { isLocked = updated.lockControls; modelLockSetting = updated.lockControls }
                updateNightDimmingSchedule(settings: updated)
                scheduleHide()
            }
            .onChange(of: store.googlePhotos.albums) { _, _ in
                Task {
                    await model.refreshLibrary()
                    if model.queueCount == 0 && !hidesControlsForStoreCapture && !isWeatherFramePreview { closePlayer() }
                }
            }
            .onChange(of: powerAllowsPlayback) { _, _ in updatePowerState() }
            .onChange(of: store.settings.schedules) { _, rules in scheduleMonitor.start(rules: rules) }
            .onChange(of: store.settings.keepAwake) { _, _ in updatePowerState() }
            .onChange(of: playbackGateAllows) { _, allowed in
                model.setPlaybackAllowed(allowed)
                store.audio.setPlaybackAllowed(allowed && model.isPlaying)
                if allowed { scheduleHide() }
                else { hideTask?.cancel(); controlsVisible = true }
            }
            .onChange(of: scenePhase) { _, phase in
                store.weather.setActive(phase == .active)
                if phase == .active {
                    // Re-evaluate immediately after foregrounding so a frame that
                    // crossed a night boundary while suspended never waits for
                    // the monitor's next periodic tick.
                    updateNightDimmingSchedule()
                } else {
                    resetDrag()
                    model.cancelSwipe()
                    finishFrameTransition()
                    playbackAudit.flush()
                }
            }
    }

    private var playerWithLifecycle: some View {
        playerWithSettingsObservers
            .task {
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                store.weather.setActive(true)
                if isWeatherFramePreview || hidesControlsForStoreCapture { controlsVisible = false }
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--canvas-ui-showcase") {
                    for _ in 0..<48 {
                        if !store.settings.selectedAlbums.isEmpty { break }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
#endif
                guard !Task.isCancelled else { return }
                isLocked = store.settings.lockControls
                modelLockSetting = isLocked
                scheduleMonitor.start(rules: store.settings.schedules)
                updateNightDimmingSchedule()
                model.recordsPlaybackAudit = playbackAudit.enabled
                model.configure(library: store.library, googlePhotos: store.googlePhotos, loader: store.loader, settings: store.settings)
                model.setPlaybackAllowed(playbackGateAllows)
                store.audio.configure(store.settings)
                store.audio.setPlaybackAllowed(playbackGateAllows && model.isPlaying)
                store.audio.start()
                updateWeather()
                scheduleHide()
            }
            .onDisappear {
                commitExclusion()
                playbackAudit.flush()
                model.stop()
                scheduleMonitor.stop()
                store.audio.setPlaybackAllowed(false)
                hideTask?.cancel()
                finishFrameTransition()
                nightDimmingMonitor.stop()
                UIDevice.current.endGeneratingDeviceOrientationNotifications()
                store.power.endPlayback(); store.audio.stop(); store.weather.clear()
            }
            .onAppear {
                store.power.refresh()
                if powerAllowsPlayback { store.power.beginPlayback(keepAwake: store.settings.keepAwake) }
                store.settingsStore.frameWasPlaying = true
                scheduleHide()
            }
    }

    private var playerSurface: some View {
        ZStack {
            // Media gestures belong below the controls. A button tap must not
            // also toggle away the control layer before its action completes.
            ZStack {
                Color.black.ignoresSafeArea()
                if isWeatherFramePreview || !powerAllowsPlayback ||
                    (!store.settings.schedules.isEmpty && !scheduleMonitor.isPlaybackAllowed) {
                    inactiveFrame
                } else { nightDimmedMedia }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(swipeGesture)
            .onChange(of: dragging) { _, active in
                // System cancellation resets GestureState without calling onEnded.
                if !active && trackingSwipe { endDrag(direction: nil) }
            }
            .simultaneousGesture(magnifyGesture)
            .onLongPressGesture(minimumDuration: 0.55) { if !isEditingLayout { if isLocked { unlock() } else { showDetails = true } } }
            GeometryReader { proxy in
                let canvasSize = CGSize(width: min(proxy.size.width, layoutPreviewWidth ?? proxy.size.width), height: proxy.size.height)
                let portrait = canvasSize.height > canvasSize.width
                if (isWeatherFramePreview || (powerAllowsPlayback && scheduleMonitor.isPlaybackAllowed))
                    && (isEditingLayout || portrait || store.settings.overlays.layouts?.layout(portrait: portrait) != nil) {
                    movableOverlays(size: canvasSize, insets: proxy.safeAreaInsets)
                        .colorMultiply(isNightDimActive && !isWeatherFramePreview && !isEditingLayout
                            ? Color(white: 1 - NightDimmingPolicy.overlayOpacity) : .white)
                }
                if isEditingLayout { layoutEditorToolbar(portrait: portrait) }
            }
            if controlsVisible && !isLocked && !isEditingLayout && choosing == nil { controls }
            if isLocked { lockBadge }
            if !isLocked && !isEditingLayout && choosing == nil { keyboardShortcuts }
            if let choosing { tileChooser(choosing) }
            if let pendingHide, choosing == nil {
                HStack(spacing: 20) {
                    Text("Hidden from Canvas").foregroundStyle(.white)
                    Button("Undo") { self.pendingHide = nil }
                        .font(.headline).foregroundStyle(.white).underline().frame(minHeight: 44)
                }
                .padding(.horizontal, 20).background(.black.opacity(0.85), in: Capsule())
                .task(id: pendingHide) {
                    try? await Task.sleep(for: .seconds(voiceOver || switchControl ? 12 : 5))
                    guard !Task.isCancelled, self.pendingHide == pendingHide else { return }
                    commitExclusion()
                }
            }
        }
    }

    private func closePlayer() {
        store.settingsStore.frameWasPlaying = false
        // Let the presenter own its navigation state. The dismissal environment
        // can lose the active cover context across full-screen scene updates.
        if let onClose { onClose() } else { dismiss() }
    }

    private var overlayCaptionText: String? {
        PhotoOverlayTextPolicy.caption(
            photoCaption: model.overlayCaption,
            filename: model.currentAsset?.filename,
            showPhotoCaption: store.settings.overlays.showCaption,
            showFilename: store.settings.overlays.effectiveShowFilename
        )
    }

    private var overlayLocationText: String? {
        let coordinate = model.currentAsset?.appleAsset?.location.map {
            PhotoOverlayTextPolicy.coordinateText(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
        }
        return PhotoOverlayTextPolicy.location(
            placeName: model.overlayPlaceName,
            coordinateText: coordinate,
            showPlace: store.settings.overlays.showLocation,
            showCoordinates: store.settings.overlays.effectiveShowCoordinates
        )
    }

    private var tiles: [CaptureDateOverlayGeometry.TileFrame] {
        guard let frame = presentedFrame else { return [] }
        return CaptureDateOverlayGeometry.tileFrames(imageSizes: frame.layoutImages.map(\.canvasDisplaySize),
            style: fullscreenLayout, canvasSize: mediaSize, spacing: CGFloat(store.settings.spacing))
    }

    private func requestAction(_ action: TileAction) {
        guard let frame = presentedFrame, !trackingSwipe, !isLocked else { return }
        finishFrameTransition()
        if frame.layoutAssets.count > 1 {
            choosing = action
        } else { perform(action, on: frame.asset) }
    }

    private func tileChooser(_ action: TileAction) -> some View {
        ZStack {
            Color.black.opacity(0.25)
            if let frame = presentedFrame {
                ForEach(tiles, id: \.index) { tile in
                    if frame.layoutAssets.indices.contains(tile.index) {
                        let item = frame.layoutAssets[tile.index]
                        let label = SlideshowItemActionPolicy.position(tile.frame, in: mediaSize, count: tiles.count)
                        Button { perform(action, on: item) } label: {
                            Text(label).font(.headline).padding(16)
                                .foregroundStyle(.black).background(.white, in: Capsule())
                                .frame(width: tile.frame.width, height: tile.frame.height)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(action == .favorite && item.source != .applePhotos)
                        .accessibilityLabel("\(label) photo, \(action == .exclude ? "hide from Canvas" : item.isFavorite ? "remove favorite" : "add favorite")")
                        .accessibilityIdentifier("tile-action-\(tile.index)")
                        .position(x: tile.frame.midX, y: tile.frame.midY)
                    }
                }
            }
            VStack {
                Text(action == .exclude ? "Which photo should Canvas hide?" : "Choose an Apple photo")
                    .font(.headline).padding(12).background(.black.opacity(0.8), in: Capsule())
                Spacer()
                Button("Cancel") { choosing = nil }
                    .font(.headline).padding(14).background(.black.opacity(0.8), in: Capsule())
            }
            .foregroundStyle(.white).padding(.vertical, 36)
        }
        .ignoresSafeArea()
        .accessibilityAddTraits(.isModal)
    }

    private func commitExclusion() {
        guard let id = pendingHide else { return }
        pendingHide = nil
        store.settingsStore.update {
            $0.filters.excludedAssetIDs = SlideshowItemActionPolicy.excluding(id, from: $0.filters.excludedAssetIDs)
        }
    }

    private func perform(_ action: TileAction, on item: CanvasMediaItem) {
        choosing = nil
        guard presentedFrame?.layoutAssets.contains(where: { $0.id == item.id }) == true else { return }
        if action == .exclude {
            commitExclusion()
            pendingHide = item.id
            UIAccessibility.post(notification: .announcement, argument: "Photo hidden from Canvas. Undo available.")
            scheduleHide()
            return
        }
        switch SlideshowItemActionPolicy.favoriteAvailability(source: item.source, authorization: store.library.authorization) {
        case .allowed:
            guard let asset = item.appleAsset else { return }
            Task {
                if await store.library.toggleFavorite(asset) {
                    UIAccessibility.post(notification: .announcement, argument: item.isFavorite ? "Favorite removed" : "Added to favorites")
                } else { itemActionMessage = "Apple Photos couldn’t update this favorite. Try again." }
            }
        case .needsFullAccess:
            itemActionMessage = "Allow full Photos access in Settings to change favorites."
        case .notApplePhoto:
            itemActionMessage = "Only Apple Photos items can be marked as favorites."
        }
    }

    private var keyboardShortcuts: some View {
        VStack {
            Button("Previous photo") { model.previous(); scheduleHide() }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Next photo") { model.next(); scheduleHide() }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button(model.isPlaying ? "Pause slideshow" : "Resume slideshow") { model.togglePlaying(); scheduleHide() }
                .keyboardShortcut(.space, modifiers: [])
            Button("Close slideshow") { closePlayer() }
                .keyboardShortcut(.escape, modifiers: [])
            Button("Exclude from Canvas") { requestAction(.exclude) }
                .keyboardShortcut("e", modifiers: [.command])
        }
        .opacity(0.001)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var layoutPreviewWidth: CGFloat? {
#if DEBUG
        if isWeatherFramePreview && ProcessInfo.processInfo.arguments.contains("--canvas-ui-layout-narrow") { return 320 }
#endif
        return nil
    }

    private var isWeatherFramePreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--canvas-ui-weather-frame")
#else
        false
#endif
    }

    private var hidesControlsForStoreCapture: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--canvas-ui-play")
#else
        false
#endif
    }

    // These states bypass media, but must still let people reveal Close and Settings.
    private var inactiveFrame: some View {
        ZStack {
            Color.clear
            if isWeatherFramePreview {
                weatherFramePreview
            } else if !powerAllowsPlayback {
                VStack(spacing: 14) { Image(systemName: "bolt.fill").font(.largeTitle); Text("Canvas is waiting for power") .font(.headline); Text("Charging-only mode or the low-battery limit is enabled in Power & Display.").font(.subheadline).foregroundStyle(.white.opacity(0.65)) }.foregroundStyle(.white.opacity(0.85)).padding(28).multilineTextAlignment(.center)
            } else if !store.settings.schedules.isEmpty && !scheduleMonitor.isPlaybackAllowed {
                if store.settings.schedules.contains(where: \.blackSleepScreen) {
                    Color.black.ignoresSafeArea()
                } else {
                    VStack(spacing: 14) { Image(systemName: "moon.stars.fill").font(.largeTitle); Text("Canvas is resting until the next schedule").font(.headline); Text("You can close this frame or adjust Schedules in Settings.").font(.subheadline).foregroundStyle(.white.opacity(0.65)) }.foregroundStyle(.white.opacity(0.85)).padding(28).multilineTextAlignment(.center)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { toggleControls() }
    }

    private var weatherFramePreview: some View {
        GeometryReader { proxy in
            ZStack {
                Color(red: 0.075, green: 0.09, blue: 0.11)
                legacyOverlayIfNeeded(in: proxy.size)
            }
        }
        .ignoresSafeArea()
    }

    private var media: some View {
        GeometryReader { proxy in
            ZStack {
                // A single from portrait device orientation may still be
                // mounted while rotation resolves its landscape companion.
                let visible = (surfaces + (neighbor.map { [Surface(id: $0.id, frame: $0)] } ?? []))
                    .filter { $0.frame.fitsPortraitPairLayout(fullscreenLayout, size: proxy.size) }
                // Both edges use the very same display tick. The outgoing
                // slide stays mounted until the incoming one fills the viewport.
                TimelineView(.animation(paused: slideMotion == nil)) { _ in
                    let progress = slideMotion?.progress(at: CACurrentMediaTime()) ?? 1
                    ZStack {
                        ForEach(visible) { surface in
                            frameLayer(surface.frame, foreground: surface.id == surfaces.last?.id,
                                       progress: progress, in: proxy.size)
                                .modifier(FrameFadeModifier(fade: surface.fade) {
                                    finishFade(surface.id)
                                })
                        }
                    }
                    .onChange(of: progress >= 1 ? slideMotion?.destination : nil, initial: true) { _, id in
                        guard let id, slideMotion?.destination == id, surfaces.last?.id == id else { return }
                        finishFrameTransition()
                    }
                }
                if visible.isEmpty {
                    if let message = playbackStatusMessage {
                        VStack(spacing: 16) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.largeTitle)
                                .accessibilityHidden(true)
                            Text(message)
                                .font(.title3.weight(.medium))
                                .multilineTextAlignment(.center)
                            Button("Choose more photos") { showRecoveryAlbums = true }.buttonStyle(.primaryCanvas)
                            Button("Change layout or filters") { showRecoverySettings = true }.buttonStyle(.bordered)
                        }
                        .foregroundStyle(.white)
                        .padding(28)
                        .frame(maxWidth: 480)
                        .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 20))
                        .padding()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .transition(.opacity)
                        .accessibilityIdentifier("playback-status")
                    } else {
                        ProgressView().tint(.white)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                }
                legacyOverlayIfNeeded(in: proxy.size)
#if DEBUG
                // A uniform media surface lets UI tests measure the real
                // dimming layer at display edges without private photo data.
                if ProcessInfo.processInfo.arguments.contains("--canvas-ui-dimming-edges") {
                    Color.white
                }
#endif
            }
            .clipped()
            .background(Color.black)
            .coordinateSpace(name: "frame-media")
            .simultaneousGesture(tapGesture)
            .onAppear {
                mediaSize = proxy.size
                pageWidth = proxy.size.width
                model.updateCanvasSize(proxy.size)
                present(model.displayedFrame)
            }
            .onChange(of: model.displayedFrame?.id) { _, _ in
                if model.displayedFrame == nil { choosing = nil }
                present(model.displayedFrame)
            }
            .onChange(of: proxy.size) { _, size in
                resetDrag()
                mediaSize = size
                choosing = nil
                pageWidth = size.width
                model.updateCanvasSize(size)
            }
        }
        // The media/backdrop surface owns the full display. Controls remain
        // in the parent safe-area layout, so a home-indicator inset cannot
        // leave a black strip below the photo while chrome stays reachable.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
    }

    // Keep the decoded poster visible while the video surface prepares.
    private func videoPoster(for frame: PlaybackViewModel.DisplayedFrame) -> some View {
        let framing = store.settings.effectiveFramingMode
        return LayoutCanvas(images: [frame.image], style: .single, fit: framing.preservesEntireImage,
            background: MediaBackdropView.neutralFallback, blurredBackground: store.settings.blurBackground,
            spacing: 0, cornerRadius: 0, framingMode: framing)
    }

    private var fullscreenLayout: LayoutStyle {
        switch store.settings.layout {
        case .fitBlurred, .intelligentFill, .solidBackground: .single
        default: store.settings.layout
        }
    }

    private func frameLayer(
        _ frame: PlaybackViewModel.DisplayedFrame,
        foreground: Bool,
        progress: CGFloat,
        in size: CGSize
    ) -> some View {
        let direction = neighbor?.gestureDirection ?? 0
        let paging = direction != 0
        let incoming = paging ? !foreground : foreground
        let visualState = CanvasFrameTransitionGeometry.state(
            style: paging ? (direction > 0 ? .slideLeft : .slideRight) : activeTransitionStyle,
            role: incoming ? .incoming : .outgoing,
            progress: paging ? SwipeNavigation.progress(translation: dragX, direction: direction, width: size.width) : progress,
            canvasSize: size
        )
        return frameSurface(
            frame,
            in: size,
            playsMedia: foreground && model.isPlaying,
            gestureScale: foreground ? gestureZoom : InteractivePhotoZoomPolicy.restingScale
        )
        // Give every frame a non-negotiable viewport before applying visual
        // effects. A transition can move this layer, but it can never feed a
        // partial proposal back into the pair's HStack geometry.
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // Fade the completed photo + backdrop as one surface. Distributing
        // opacity to their individual children lets the dark backdrop show
        // through the photo even over an opaque outgoing frame.
        .clipped()
        .compositingGroup()
        .modifier(CanvasTransitionModifier(state: visualState))
        .transition(.identity)
    }

    @ViewBuilder
    private func frameSurface(
        _ frame: PlaybackViewModel.DisplayedFrame,
        in size: CGSize,
        playsMedia: Bool,
        gestureScale: CGFloat
    ) -> some View {
        let item = frame.asset
        let framing = frame.preservesIncompletePair ? MediaFramingMode.fitWithBorder : store.settings.effectiveFramingMode
        let portraitTiles = fullscreenLayout.pairsPortraits(in: size)
            && PairLayoutResolver.orientation(for: frame.image.canvasDisplaySize) == .portrait
        if item.kind == .video, let asset = item.appleAsset {
            ZStack {
                videoPoster(for: frame)
                VideoAssetView(
                    asset: asset,
                    isPlaying: playsMedia,
                    muted: store.settings.videoMuted,
                    volume: store.settings.videoVolume,
                    framingMode: store.settings.effectiveFramingMode
                )
                singleSurfaceCaptureDate(for: frame, in: size)
            }
        } else if item.kind == .video, let url = item.localURL {
            ZStack {
                videoPoster(for: frame)
                LocalVideoView(
                    url: url,
                    isPlaying: playsMedia,
                    muted: store.settings.videoMuted,
                    volume: store.settings.videoVolume,
                    framingMode: store.settings.effectiveFramingMode
                )
                singleSurfaceCaptureDate(for: frame, in: size)
            }
        } else if !portraitTiles, item.kind == .livePhoto, store.settings.filters.animateLivePhotos, let asset = item.appleAsset {
            ZStack {
                // Motion loads independently. The decoded still remains a
                // complete surface on slow, failed or cancelled Live requests.
                LayoutCanvas(images: [frame.image], style: .single, fit: framing.preservesEntireImage,
                    background: MediaBackdropView.neutralFallback, blurredBackground: store.settings.blurBackground,
                    spacing: 0, cornerRadius: 0, framingMode: framing)
                LivePhotoAssetView(
                    asset: asset,
                    isPlaying: playsMedia,
                    loop: store.settings.loopLivePhotos,
                    muted: store.settings.videoMuted,
                    framingMode: framing
                )
                .id(asset.localIdentifier)
                .frame(width: size.width, height: size.height)
                singleSurfaceCaptureDate(for: frame, in: size)
            }
        } else {
            let stillLayout: LayoutStyle = item.kind == .livePhoto && !portraitTiles ? .single : fullscreenLayout
            ZStack(alignment: .topLeading) {
                LayoutCanvas(
                    images: frame.layoutImages,
                    style: stillLayout,
                    fit: framing.preservesEntireImage,
                    background: MediaBackdropView.neutralFallback,
                    blurredBackground: store.settings.blurBackground,
                    spacing: CGFloat(store.settings.spacing),
                    cornerRadius: CGFloat(store.settings.cornerRadius),
                    captureDates: frame.layoutAssets.map(\.creationDate),
                    showCaptureDates: false,
                    captureDateStyle: store.settings.overlays.captureDateStyle ?? .darkBadgeLightText,
                    framingMode: framing,
                    overlaySettings: store.settings.overlays
                )
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .overlay(alignment: .topLeading) {
                    if portraitTiles && store.settings.filters.animateLivePhotos {
                        let tiles = CaptureDateOverlayGeometry.tileFrames(
                            imageSizes: frame.layoutImages.map(\.canvasDisplaySize), style: stillLayout,
                            canvasSize: size, spacing: CGFloat(store.settings.spacing))
                        ForEach(tiles, id: \.index) { tile in
                            if frame.layoutAssets[tile.index].kind == .livePhoto,
                               let asset = frame.layoutAssets[tile.index].appleAsset {
                                // Match the still beneath the motion layer when it becomes ready.
                                let mode = MediaFramingGeometry.portraitTileMode(
                                    imageSize: frame.layoutImages[tile.index].canvasDisplaySize,
                                    viewportSize: tile.frame.size, paired: tiles.count == 2)
                                LivePhotoAssetView(asset: asset, isPlaying: playsMedia,
                                    loop: store.settings.loopLivePhotos, muted: store.settings.videoMuted,
                                    framingMode: mode)
                                    .id(asset.localIdentifier)
                                    .frame(width: tile.frame.width, height: tile.frame.height)
                                    .offset(x: tile.frame.minX, y: tile.frame.minY)
                            }
                        }
                    }
                }
                .scaleEffect(gestureScale)
                // Capture dates live in final device/tile coordinates and are
                // never scaled by a pinch gesture.
                if store.settings.overlays.showCaptureDate {
                    CaptureDateOverlayLayer(
                        imageSizes: frame.layoutImages.map(\.canvasDisplaySize),
                        captureDates: frame.layoutAssets.map(\.creationDate),
                        style: stillLayout,
                        canvasSize: size,
                        spacing: CGFloat(store.settings.spacing),
                        badgeStyle: store.settings.overlays.captureDateStyle ?? .darkBadgeLightText,
                        overlaySettings: store.settings.overlays
                    )
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func singleSurfaceCaptureDate(
        for frame: PlaybackViewModel.DisplayedFrame,
        in size: CGSize
    ) -> some View {
        if store.settings.overlays.showCaptureDate {
            CaptureDateOverlayLayer(
                imageSizes: [frame.image.canvasDisplaySize],
                captureDates: [frame.asset.creationDate],
                style: .single,
                canvasSize: size,
                spacing: 0,
                badgeStyle: store.settings.overlays.captureDateStyle ?? .darkBadgeLightText,
                overlaySettings: store.settings.overlays
            )
        }
    }

    private func present(_ frame: PlaybackViewModel.DisplayedFrame?) {
        guard frame?.id != presentedFrame?.id else { return }
        returningFrame = nil

        guard let frame else {
            finishFrameTransition()
            surfaces.removeAll()
            return
        }
        guard let current = surfaces.last else {
            surfaces = [Surface(frame: frame)]
            return
        }
        if frame.isLayoutRefresh && current.frame.asset.id == frame.asset.id {
            // Keep both the mounted view and any in-flight fade on HQ delivery.
            // A regroup after rotation can settle immediately.
            if current.frame.layoutAssets.map(\.id) != frame.layoutAssets.map(\.id) {
                finishFrameTransition()
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { surfaces[surfaces.count - 1].frame = frame }
            return
        }

        // Resolve the complete transition once and keep it stable until the
        // compositor's completion boundary. Random settings, reduce motion,
        // or another view update cannot mutate an animation in flight.
        let style = TransitionEngine.resolvedStyle(
            preferred: store.settings.transition,
            random: store.settings.randomTransitions,
            excluded: store.settings.excludedTransitions,
            reduceMotion: reduceMotion,
            seed: frame.transitionSeed,
            gestureDirection: frame.gestureDirection
        )
        // During overlapping fades the previous foreground may still be
        // translucent. Keep its opaque backing until that fade completes.
        if style != .crossfade || activeTransitionStyle != .crossfade {
            var backing = current
            backing.fade = nil
            surfaces = style == .cut ? [] : [backing]
        }
        activeTransitionStyle = style
        if style == .crossfade {
            // A fade belongs to its visit, including when another slide starts
            // before it finishes. The shared gesture progress stays settled.
            slideMotion = nil
            let duration = PlaybackTimingPolicy.normalizedTransitionDuration(store.settings.transitionDuration)
            let fade = FrameTiming(start: CACurrentMediaTime(), duration: duration)
            surfaces.append(Surface(frame: frame, fade: fade))
        } else {
            let destination = Surface(frame: frame)
            surfaces.append(destination)
            beginMotion(to: destination, from: 0)
        }
    }

    private func finishFade(_ id: UUID) {
        guard let index = surfaces.firstIndex(where: { $0.id == id }),
              surfaces[index].fade != nil else { return }
        // Only the layers behind this now-opaque visit may be retired.
        surfaces[index].fade = nil
        surfaces.removeFirst(index)
    }

    private func beginMotion(to destination: Surface, from initial: CGFloat) {
        guard activeTransitionStyle != .cut else { slideMotion = nil; return }
        var duration = PlaybackTimingPolicy.normalizedTransitionDuration(store.settings.transitionDuration)
        if destination.frame.gestureDirection != 0 && !reduceMotion {
            duration = 0.26
#if DEBUG && targetEnvironment(simulator)
            // Give screenshot-based UI tests time to sample a delayed release.
            if ProcessInfo.processInfo.arguments.contains("--canvas-ui-slow-fade") { duration = 2 }
#endif
        }
        slideMotion = SlideMotion(destination: destination.id,
                                  timing: FrameTiming(start: CACurrentMediaTime(), duration: duration),
                                  initial: initial)
    }

    private func finishFrameTransition() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            slideMotion = nil
            if var last = surfaces.last {
                last.fade = nil
                surfaces = [last]
            }
        }
    }

    private var controls: some View {
        VStack {
            HStack {
                Button { closePlayer() } label: { Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("Close slideshow").accessibilityIdentifier("close-slideshow").background(.ultraThinMaterial, in: Circle())
                Spacer(minLength: 8)
                Button { beginLayoutEditing() } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Edit Layout", systemImage: "rectangle.3.group")
                        Label("Layout", systemImage: "rectangle.3.group")
                        Image(systemName: "rectangle.3.group")
                    }
                    .font(.subheadline.weight(.semibold)).padding(12).contentShape(Rectangle())
                    .background(.ultraThinMaterial, in: Capsule())
                }.accessibilityIdentifier("edit-overlay-layout")
                Spacer(minLength: 8)
                Button { showDetails = true } label: {
                    Image(systemName: "info.circle").font(.headline).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).background(.ultraThinMaterial, in: Circle())
                .accessibilityLabel("Photo details and playback log")
                Button { isLocked = true } label: { Image(systemName: "lock.open").font(.headline).frame(width: 44, height: 44) }.buttonStyle(.plain).background(.ultraThinMaterial, in: Circle()).accessibilityLabel("Lock controls")
            }
            .padding(.horizontal, 16).padding(.top, 8)
            Spacer()
            VStack(spacing: 14) {
                ProgressView(value: model.progress).tint(.white).padding(.horizontal, 16)
                HStack(spacing: 34) {
                    Button { model.previous(); scheduleHide() } label: { Image(systemName: "backward.fill").font(.title2).frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .accessibilityLabel("Previous photo")
                        .accessibilityIdentifier("previous-slideshow-item")
                    Button { model.togglePlaying(); scheduleHide() } label: { Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.title).frame(width: 64, height: 64).background(.white, in: Circle()).foregroundStyle(.black) }
                        .accessibilityLabel(model.isPlaying ? "Pause slideshow" : "Resume slideshow")
                        .accessibilityIdentifier("toggle-slideshow-playback")
                    Button { model.next(); scheduleHide() } label: { Image(systemName: "forward.fill").font(.title2).frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .accessibilityLabel("Next photo")
                        .accessibilityIdentifier("next-slideshow-item")
                }.foregroundStyle(.white)
                HStack(spacing: 20) {
                    Button { requestAction(.exclude) } label: {
                        Label("Exclude", systemImage: "eye.slash")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("Exclude from Canvas")
                    .accessibilityHint("Hides this item from future slideshows. Originals are not deleted.")
                    .accessibilityIdentifier("exclude-slideshow-item")
                    if canFavorite {
                    Button { requestAction(.favorite) } label: {
                        Label(
                            presentedFrame?.layoutAssets.count == 1 && model.currentAsset?.isFavorite == true ? "Favorited" : "Favorite",
                            systemImage: presentedFrame?.layoutAssets.count == 1 && model.currentAsset?.isFavorite == true ? "heart.fill" : "heart"
                        )
                        .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel(presentedFrame?.layoutAssets.count == 1 && model.currentAsset?.isFavorite == true ? "Remove favorite" : "Favorite")
                    .accessibilityHint("Choose which Apple photo to update.")
                    .accessibilityIdentifier("favorite-slideshow-item")
                    }
                }
                .foregroundStyle(.white)
                HStack { Label("\(model.currentIndex + 1) of \(model.queueCount)", systemImage: "photo").font(.caption); Spacer(); if presentedFrame?.layoutAssets.count == 1 && model.currentAsset?.isFavorite == true { Image(systemName: "heart.fill") } }
                    .foregroundStyle(.white.opacity(0.8)).padding(.horizontal, 16)
            }.padding(.bottom, 8).background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
        }.foregroundStyle(.white).transition(.opacity)
    }

    @ViewBuilder
    private func legacyOverlayIfNeeded(in size: CGSize) -> some View {
        if !isEditingLayout && size.width >= size.height && store.settings.overlays.layouts?.landscape == nil {
            overlay(in: size)
        }
    }

    private func overlay(in size: CGSize) -> some View {
        let settings = store.settings.overlays
        let opacity = OverlayOpacityPolicy.values(backgroundOpacity: settings.opacity, clockOpacity: settings.clockOpacity)
        let items = overlayItems(for: settings)
        let pairsClockAndWeather = WeatherClockLayoutPolicy.pairsClockAndWeather(
            showTime: settings.showTime,
            showWeather: settings.showWeather
        )
        let date = StoreCaptureClock.date
        return ZStack {
            if !items.isEmpty {
                Group {
                    if pairsClockAndWeather {
                        clockAndWeatherRow(items: items, date: date, settings: settings, textOpacity: opacity.text, canvasSize: size)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(items) { item in
                                overlayItem(item, date: date, settings: settings, textOpacity: opacity.text)
                            }
                        }
                    }
                }.foregroundStyle(.white.opacity(opacity.text)).padding(14).background {
                    // Keep one neutral backing style; continuous controls in
                    // Settings own its opacity/transparency.
                    OverlayMaterial.ultraThin.backgroundView(
                        cornerRadius: 14,
                        opacity: opacity.background,
                        transparency: settings.backgroundTransparency ?? OverlayBackgroundPolicy.defaultTransparency
                    )
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(for: settings.position)).padding(24)
            }
            if settings.effectiveWeatherShowDewPointScale {
                WeatherScaleView(
                    metric: settings.effectiveWeatherScaleMetric,
                    snapshot: store.weather.snapshot,
                    textOpacity: opacity.text
                )
                .frame(height: DewPointScalePolicy.displayHeight(forCanvasHeight: size.height))
                .padding(.trailing, 10)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
            if CaptureDateOverlayPolicy.showsStandaloneDate(
                enabled: settings.showCaptureDate,
                kind: model.currentAsset?.kind,
                layoutImagesEmpty: model.layoutImages.isEmpty
            ),
               let date = model.currentAsset?.creationDate {
                CaptureDateBadge(
                    date: date,
                    image: model.currentImage,
                    textStrokeSettings: settings
                )
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
    }

    private func clockAndWeatherRow(
        items: [OverlayStackItem],
        date: Date,
        settings: OverlaySettings,
        textOpacity: Double,
        canvasSize: CGSize
    ) -> some View {
        WeatherClockRow(
            clock: {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(items.filter { $0 != .weather }) { item in
                        overlayItem(item, date: date, settings: settings, textOpacity: textOpacity)
                    }
                }
            },
            settings: settings,
            weather: WeatherOverlayWidget(
                snapshot: store.weather.snapshot,
                status: store.weather.status,
                settings: settings,
                mediaImage: model.currentImage,
                textOpacity: textOpacity,
                weatherSource: store.settings.effectiveWeatherSource,
                weatherAttributionURL: store.weather.attributionURL
            ),
            canvasSize: canvasSize
        )
    }

    private func beginLayoutEditing() {
        layoutDraft = store.settings.overlays.layouts ?? OverlayLayouts()
        selectedOverlay = store.settings.overlays.showTime ? .clock : .weather
        hideTask?.cancel()
        controlsVisible = true
    }

    private func placeOverlay(_ block: OverlayBlock, placement: OverlayPlacement, portrait: Bool) {
        guard var draft = layoutDraft else { return }
        var orientation = draft.layout(portrait: portrait) ?? OverlayOrientationLayout()
        orientation[block] = placement
        draft.set(orientation, portrait: portrait)
        layoutDraft = draft
    }

    private func layoutEditorToolbar(portrait: Bool) -> some View {
        VStack(spacing: 10) {
            HStack {
                Button("Cancel") { layoutDraft = nil; scheduleHide() }
                    .accessibilityIdentifier("layout-cancel")
                Spacer()
                Button("Done") {
                    if let draft = layoutDraft { store.settingsStore.update { $0.overlays.layouts = draft } }
                    layoutDraft = nil
                    scheduleHide()
                }.fontWeight(.semibold).accessibilityIdentifier("layout-done")
            }
            Text(portrait ? "Portrait layout" : "Landscape layout")
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            HStack {
                Menu {
                    ForEach(OverlayTextAlignment.allCases) { alignment in
                        Button(alignment.title) {
                            var placement = layoutDraft?.layout(portrait: portrait)?[selectedOverlay] ?? resolvedOverlayDefaults[selectedOverlay] ?? OverlayPlacement(x: 0, y: 1)
                            placement.alignment = alignment
                            placeOverlay(selectedOverlay, placement: placement, portrait: portrait)
                        }.accessibilityIdentifier("layout-align-\(alignment.rawValue)")
                    }
                } label: { Label("Alignment", systemImage: "text.alignleft") }
                .accessibilityIdentifier("layout-alignment")
                Spacer()
                Button { layoutDraft?.snapping.toggle() } label: {
                    Label("Snap", systemImage: layoutDraft?.snapping == true ? "checkmark.square.fill" : "square")
                }.accessibilityIdentifier("layout-snap")
                Button("Reset") { layoutDraft?.set(nil, portrait: portrait) }
                    .accessibilityIdentifier("layout-reset")
            }.font(.subheadline)
            Text("Drag a block · \(selectedOverlay.title) selected")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        }
        .buttonStyle(.bordered)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 16).padding(.top, 8)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("layout-editor")
    }

    private func movableOverlays(size: CGSize, insets: EdgeInsets) -> some View {
        let settings = store.settings.overlays
        let opacity = OverlayOpacityPolicy.values(backgroundOpacity: settings.opacity, clockOpacity: settings.clockOpacity)
        let items = overlayItems(for: settings).filter { $0 != .weather }
        var blocks: [OverlayBlock] = []
        if !items.isEmpty { blocks.append(.clock) }
        if settings.showWeather { blocks.append(.weather) }
        if settings.effectiveWeatherShowDewPointScale, settings.effectiveWeatherScaleMetric.fahrenheit(in: store.weather.snapshot) != nil { blocks.append(.scale) }
        if CaptureDateOverlayPolicy.showsStandaloneDate(enabled: settings.showCaptureDate, kind: model.currentAsset?.kind, layoutImagesEmpty: model.layoutImages.isEmpty), model.currentAsset?.creationDate != nil { blocks.append(.captureDate) }
        return MovableOverlayCanvas(size: size, insets: insets, blocks: blocks,
            layouts: layoutDraft ?? settings.layouts ?? OverlayLayouts(), legacyPosition: settings.position,
            editing: isEditingLayout, selected: $selectedOverlay,
            onPlace: { placeOverlay($0, placement: $1, portrait: size.height > size.width) },
            onResolve: { resolvedOverlayDefaults = $0 }) { block, trailing in
                Group {
                    switch block {
                    case .clock:
                        VStack(alignment: trailing ? .trailing : .leading, spacing: 3) {
                            ForEach(items) { item in overlayItem(item, date: StoreCaptureClock.date, settings: settings, textOpacity: opacity.text) }
                        }
                        .multilineTextAlignment(trailing ? .trailing : .leading)
                        .foregroundStyle(.white.opacity(opacity.text))
                        .padding(14).background {
                            OverlayMaterial.ultraThin.backgroundView(cornerRadius: 14, opacity: opacity.background, transparency: settings.backgroundTransparency ?? OverlayBackgroundPolicy.defaultTransparency)
                        }
                    case .weather:
                        WeatherOverlayWidget(snapshot: store.weather.snapshot, status: store.weather.status, settings: settings,
                            mediaImage: model.currentImage, textOpacity: opacity.text, weatherSource: store.settings.effectiveWeatherSource,
                            weatherAttributionURL: store.weather.attributionURL, trailingAlignment: trailing)
                            .padding(14).background {
                                OverlayMaterial.ultraThin.backgroundView(cornerRadius: 14, opacity: opacity.background, transparency: settings.backgroundTransparency ?? OverlayBackgroundPolicy.defaultTransparency)
                            }
                    case .scale:
                        WeatherScaleView(metric: settings.effectiveWeatherScaleMetric, snapshot: store.weather.snapshot, textOpacity: opacity.text)
                            .frame(height: DewPointScalePolicy.displayHeight(forCanvasHeight: size.height))
                    case .captureDate:
                        if let date = model.currentAsset?.creationDate {
                            CaptureDateBadge(date: date, image: model.currentImage, textStrokeSettings: settings).padding(12)
                        }
                    }
                }
            }
    }

    private func overlayItems(for settings: OverlaySettings) -> [OverlayStackItem] {
        OverlayStackOrder.items(
            position: settings.position,
            showTime: settings.showTime,
            showDate: settings.showDate,
            showAlbum: settings.showAlbum && model.currentAsset?.albumTitle != nil,
            showWeekday: settings.showWeekday,
            showLocation: overlayLocationText != nil,
            showCaption: overlayCaptionText != nil,
            showItemCount: settings.showItemCount,
            showBattery: settings.showBattery,
            showWeather: settings.showWeather
        )
    }

    @ViewBuilder
    private func overlayItem(
        _ item: OverlayStackItem,
        date: Date,
        settings: OverlaySettings,
        textOpacity: Double
    ) -> some View {
        switch item {
        case .clock:
            ClockOverlayView(date: date, settings: settings, mediaImage: model.currentImage)
                .accessibilityIdentifier("canvas.clock.overlay")
        case .date:
            Text(settings.effectiveDateFormat.string(from: date))
                .font(.system(size: settings.fontSize * 0.64, weight: settings.effectiveTextWeight.fontWeight, design: .rounded))
                .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
                .accessibilityIdentifier("canvas.date.overlay")
        case .album:
            if let title = model.currentAsset?.albumTitle {
                Text(title)
                    .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight))
                    .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
            }
        case .weekday:
            Text(date, format: .dateTime.weekday(.wide))
                .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight))
                .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
        case .location:
            if let overlayLocationText {
                Text(overlayLocationText)
                    .font(.system(size: settings.fontSize * 0.54, weight: settings.effectiveTextWeight.fontWeight))
                    .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
            }
        case .caption:
            if let overlayCaptionText {
                Text(overlayCaptionText)
                    .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight))
                    .lineLimit(2)
                    .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
            }
        case .itemCount:
            Text("\(model.currentIndex + 1) / \(model.queueCount)")
                .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight, design: .monospaced))
                .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
        case .battery:
            Label(
                BatteryOverlayPolicy.label(for: store.power.batteryLevel),
                systemImage: BatteryOverlayPolicy.symbol(for: store.power.batteryLevel, isCharging: store.power.isCharging)
            )
            .font(.system(size: settings.fontSize * 0.54, weight: settings.effectiveTextWeight.fontWeight))
            .overlayTextStroke(settings: settings, mediaImage: model.currentImage, opacity: textOpacity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("canvas.battery.overlay")
        case .weather:
            weatherWidget(settings: settings, textOpacity: textOpacity)
        }
    }

    private func weatherWidget(settings: OverlaySettings, textOpacity: Double) -> some View {
        WeatherOverlayWidget(
            snapshot: store.weather.snapshot,
            status: store.weather.status,
            settings: settings,
            mediaImage: model.currentImage,
            textOpacity: textOpacity,
            weatherSource: store.settings.effectiveWeatherSource,
            weatherAttributionURL: store.weather.attributionURL
        )
    }
    private func alignment(for position: OverlayPosition) -> Alignment { switch position { case .topLeading: .topLeading; case .topTrailing: .topTrailing; case .bottomLeading: .bottomLeading; case .bottomTrailing: .bottomTrailing; case .center: .center } }
    private func updateWeather() {
        let showWeather = store.settings.overlays.showWeather
        store.weather.update(showWeather: showWeather)
    }
    private var isNightDimActive: Bool {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--canvas-ui-dimming-edges") {
            return ProcessInfo.processInfo.arguments.contains("--canvas-ui-night")
        }
#endif
        return nightDimmingMonitor.isActive || scheduleMonitor.activeRule?.dimsAtNight == true
    }
    private var nightDimmedMedia: some View {
        media
            .overlay {
                Color.black
                    .opacity(isNightDimActive ? NightDimmingPolicy.overlayOpacity : 0)
                    // Match the full-bleed media, including the home-indicator area.
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 1.2), value: isNightDimActive)
    }
    private func updateNightDimmingSchedule(settings: CanvasSettings? = nil) {
        let settings = settings ?? store.settings
        nightDimmingMonitor.start(
            enabled: settings.effectiveAutomaticNightDimmingEnabled,
            startMinutes: settings.effectiveNightDimmingStartMinutes,
            stopMinutes: settings.effectiveNightDimmingStopMinutes
        )
    }
    private var lockBadge: some View {
        VStack {
            Spacer()
            Label("Locked · Touch and hold to unlock", systemImage: "lock.fill")
                .font(.footnote).foregroundStyle(.white).padding(12)
                .background(.black.opacity(0.7), in: Capsule()).padding(.bottom, 8)
                .accessibilityLabel("Controls locked")
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Double tap to unlock")
                .accessibilityAction { unlock() }
                .accessibilityAction(named: "Unlock controls") { unlock() }
        }
    }
    private func unlock() {
        isLocked = false
        controlsVisible = true
        scheduleHide()
    }

    private var tapGesture: some Gesture {
        SpatialTapGesture(count: 2, coordinateSpace: .named("frame-media"))
            .onEnded { tap in
                guard !isLocked, !isEditingLayout, choosing == nil, let frame = presentedFrame else { return }
                guard canFavorite else { controlsVisible = true; scheduleHide(); return }
                guard let tile = tiles.first(where: { $0.frame.contains(tap.location) }),
                      frame.layoutAssets.indices.contains(tile.index) else { return }
                perform(.favorite, on: frame.layoutAssets[tile.index])
            }
            .exclusively(before: TapGesture(count: 1).onEnded { toggleControls() })
    }

    private func toggleControls() {
        guard !isLocked, !isEditingLayout, choosing == nil else { return }
        controlsVisible.toggle()
        scheduleHide()
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard !isLocked, !isEditingLayout, !showDetails, playbackGateAllows,
                      let direction = SwipeNavigation.direction(for: value.translation, minimumDistance: 8) else { return }
                if !trackingSwipe {
                    finishFrameTransition()
                    returningFrame = nil
                    trackingSwipe = true
                }
                dragX = value.translation.width
                model.prepareSwipe(direction)
            }
            .onEnded { value in
                if trackingSwipe {
                    let direction = SwipeNavigation.release(value.translation,
                        predicted: value.predictedEndTranslation, width: pageWidth)
                    endDrag(direction: isLocked || isEditingLayout || showDetails ? nil : direction)
                }
                if !isLocked && !isEditingLayout && abs(value.translation.width) < value.translation.height,
                   value.translation.height > 80 { closePlayer() }
                scheduleHide()
            }
    }

    private func resetDrag() {
        trackingSwipe = false
        returningFrame = nil
        dragX = 0
    }

    private func endDrag(direction: Int?) {
        trackingSwipe = false
        let prepared = model.swipeFrame
        guard let direction else {
            returningFrame = prepared
            model.cancelDrag()
            withAnimation(.easeOut(duration: 0.2), completionCriteria: .removed) {
                dragX = 0
            } completion: {
                if returningFrame?.id == prepared?.id { returningFrame = nil }
            }
            return
        }
        model.finishSwipe(direction)
        if !reduceMotion, let prepared, model.displayedFrame?.id == prepared.id {
            // Promote the mounted neighbor in place. Both full viewports
            // continue from the finger's last position with identical timing.
            activeTransitionStyle = direction > 0 ? .slideLeft : .slideRight
            let destination = Surface(id: prepared.id, frame: prepared)
            surfaces.append(destination)
            beginMotion(to: destination, from: SwipeNavigation.progress(
                translation: dragX, direction: direction, width: pageWidth))
        }
        resetDrag()
    }
    private var magnifyGesture: some Gesture {
        MagnifyGesture().updating($gestureZoom) { value, state, _ in
            if !isEditingLayout { state = InteractivePhotoZoomPolicy.scale(for: value.magnification) }
        }
    }
    private func scheduleHide() {
        hideTask?.cancel()
        guard !isEditingLayout, !requiresVisibleControls else { return }
        let delay = store.settings.controlAutoHide
        guard ControlsAutoHidePolicy.shouldSchedule(
            alwaysVisible: store.settings.overlays.alwaysVisible,
            playbackAllowed: playbackGateAllows,
            delay: delay
        ) else { return }
        let startedAt = Date()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled,
                  ControlsAutoHidePolicy.isExpired(now: Date(), startedAt: startedAt, delay: delay),
                  playbackGateAllows,
                  !requiresVisibleControls, !store.settings.overlays.alwaysVisible else { return }
            controlsVisible = false
        }
    }
    private var detailsSheet: some View {
        NavigationStack {
            List {
                NavigationLink {
                    playbackLogView
                } label: {
                    Label("Playback log", systemImage: "list.bullet.rectangle")
                }
                .accessibilityIdentifier("open-playback-log")
                if let item = model.currentAsset {
                    if let first = tiles.first, tiles.count > 1 {
                        LabeledContent("Showing details for", value: SlideshowItemActionPolicy.position(first.frame, in: mediaSize, count: tiles.count) + " photo")
                    }
                    LabeledContent("Source", value: item.source.title)
                    if playbackAudit.enabled {
                        LabeledContent("Playback log label", value: String(playbackAudit.mediaToken(item.id).prefix(8)))
                    }
                    LabeledContent("Media", value: item.kind == .video ? "Video" : (item.kind == .livePhoto ? "Live Photo" : "Photo"))
                    if let date = item.creationDate { LabeledContent("Captured", value: date.formatted(date: .long, time: .shortened)) }
                    LabeledContent("Dimensions", value: "\(item.pixelWidth) × \(item.pixelHeight)")
                    LabeledContent("Favorite", value: item.isFavorite ? "Yes" : "No")
                    if let asset = item.appleAsset {
                        Button { showDetails = false; requestAction(.favorite) } label: { Label(asset.isFavorite ? "Remove favorite" : "Favorite", systemImage: asset.isFavorite ? "heart.slash" : "heart") }
                        Button { UIApplication.shared.open(URL(string: "photos-redirect://")!) } label: { Label("Open Photos", systemImage: "photo.on.rectangle") }
                    }
                    Button {
                        requestAction(.exclude)
                        showDetails = false
                    } label: { Label("Exclude from Canvas", systemImage: "eye.slash") }
                    if let url = item.localURL { ShareLink(item: url) { Label("Share item", systemImage: "square.and.arrow.up") } }
                }
            }.navigationTitle("Photo details").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showDetails = false } } }
        }.presentationDetents([.medium, .large])
    }

    private var playbackLogView: some View {
        List {
            Section {
                Toggle("Record playback", isOn: Binding(
                    get: { playbackAudit.enabled },
                    set: { enabled in
                        model.recordsPlaybackAudit = enabled
                        playbackAudit.setEnabled(enabled)
                    }
                ))
                .accessibilityIdentifier("record-playback-log")
                if playbackAudit.storageError {
                    Label("The saved log could not be updated.", systemImage: "exclamationmark.triangle")
                }
            } footer: {
                Text("Counts photos that settle on screen, including both tiles of a pair. Close this panel and let the slideshow run. The log stays on this device unless you share it. It contains anonymous labels, not photos, names or locations.")
            }
            Section("Current selection") {
                let eligible = model.auditEligibleBySource
                if let playbackInventory {
                    LabeledContent("Readable before filters", value: playbackInventory.readableBeforeFilters.formatted())
                    ForEach(playbackInventory.albums) { count in
                        LabeledContent("Album \(count.number)", value: "\(count.eligible.formatted()) of \(count.readable.formatted()) readable")
                    }
                    if playbackInventory.selectedSources.contains(PhotoSource.applePhotos.rawValue) {
                        LabeledContent("Apple Photos access", value: playbackInventory.photosAccess)
                    }
                }
                LabeledContent("Eligible media", value: eligible.values.reduce(0, +).formatted())
                ForEach(PhotoSource.allCases) { source in
                    if let count = eligible[source] {
                        LabeledContent(source.title, value: count.formatted())
                    }
                }
                if !model.auditSourcesResolved {
                    Label("Some albums are still resolving", systemImage: "exclamationmark.circle")
                }
                Text("Albums are listed in selection order. The overall count removes duplicates across albums. A Google import counts local copies, not the whole Google album.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                if let coverage = playbackAudit.trail.latestCoverage {
                    LabeledContent("Unique media logged", value: (coverage.observedUnique ?? 0).formatted())
                    LabeledContent("Forward repeats logged", value: playbackAudit.trail.latestCycleRepeats.formatted())
                    if let pending = coverage.pendingBeforeFrame {
                        LabeledContent("Engine pending before last frame", value: pending.formatted())
                    }
                } else {
                    Text("No shuffled playback recorded yet.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Latest shuffle cycle")
            } footer: {
                Text("Back and forward through history are intentional replays. A log started mid-cycle only measures the part recorded. A cycle can change as photos arrive or are removed.")
            }
            Section("Recent frames") {
                if playbackAudit.trail.entries.isEmpty {
                    Text("No frames logged yet.").foregroundStyle(.secondary)
                }
                ForEach(Array(playbackAudit.trail.entries.suffix(30).reversed())) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.media.map { String($0.prefix(8)) }.joined(separator: " · ")).font(.body.monospaced())
                        HStack {
                            Text(entry.date, format: .dateTime.month().day().hour().minute().second())
                            Spacer()
                            Text(entry.kind == .history ? "History replay" : (entry.kind == .refresh ? "Refresh / resume" : "Forward"))
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        if entry.unexpectedRepeats > 0 { Text("Repeated within this shuffle cycle").font(.caption) }
                        if entry.failedLoads > 0 { Text("Load failures before this frame: \(entry.failedLoads)").font(.caption) }
                    }
                }
            }
            if !playbackAudit.trail.entries.isEmpty {
                Section {
                    ShareLink(item: playbackAudit.makeExport(inventory: playbackInventory), preview: SharePreview("Canvas playback log")) { Label("Share playback log", systemImage: "square.and.arrow.up") }
                    Button("Clear playback log", role: .destructive) { confirmClearPlaybackLog = true }
                }
            }
        }
        .task(id: model.queueCount) { playbackInventory = model.auditInventory(photosAccess: store.library.authorization) }
        .navigationTitle("Playback log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showDetails = false } } }
        .confirmationDialog("Clear the saved playback log?", isPresented: $confirmClearPlaybackLog, titleVisibility: .visible) {
            Button("Clear log", role: .destructive) { playbackAudit.clear() }
        } message: {
            Text("This only clears the log. Your photos and shuffle progress are unchanged.")
        }
    }

    private var powerAllowsPlayback: Bool {
        let settings = store.settings
        let chargingOkay = !settings.chargingOnly || store.power.isCharging
        let batteryOkay = store.power.batteryLevel < 0 || store.power.batteryLevel * 100 >= Float(settings.lowBatteryStop)
        return chargingOkay && batteryOkay
    }

    private var playbackGateAllows: Bool {
        powerAllowsPlayback && scheduleMonitor.isPlaybackAllowed && scenePhase == .active && !isEditingLayout && choosing == nil && !showRecoveryAlbums && !showRecoverySettings
    }

    private func updatePowerState() {
        if powerAllowsPlayback {
            store.power.beginPlayback(keepAwake: store.settings.keepAwake)
        } else {
            store.power.endPlayback()
        }
    }
}

/// Rendering and retirement use the same monotonic clock. A SwiftUI
/// animation completion issued while mounting a layer can run before its
/// first opaque frame. Driving just this layer keeps its backing visible.
struct FrameTiming {
    let start: CFTimeInterval
    let duration: TimeInterval

    func fraction(at time: CFTimeInterval) -> Double {
        guard duration > 0 else { return 1 }
        let t = min(1, max(0, (time - start) / duration))
        return t * t * (3 - 2 * t)
    }
}

private struct FrameFadeModifier: ViewModifier {
    let fade: FrameTiming?
    let completed: () -> Void

    func body(content: Content) -> some View {
        // Mask the whole slide once. SwiftUI can distribute an opacity
        // modifier over the photo and its dark backdrop independently.
        // A mask also keeps UIKit video and Live Photo views compositable.
        content.mask {
            if let fade {
                TimelineView(.animation) { _ in
                    let opacity = fade.fraction(at: CACurrentMediaTime())
                    Rectangle()
                        .fill(.white.opacity(opacity))
                        .onChange(of: opacity == 1, initial: true) { _, opaque in
                            if opaque { completed() }
                        }
                }
            } else {
                Rectangle().fill(.white)
            }
        }
    }
}

/// Shared visual state for the non-geometric transition styles. Keeping the
/// modifier value-type and pure lets SwiftUI interpolate every property during
/// the same transition animation.
struct CanvasTransitionModifier: ViewModifier {
    let state: CanvasFrameTransitionState

    private var anchor: UnitPoint {
        switch state.anchor {
        case .center: .center
        case .leading: .leading
        case .trailing: .trailing
        }
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(state.scale, anchor: anchor)
            .blur(radius: state.blur)
            .opacity(state.opacity)
            .offset(state.offset)
            .rotation3DEffect(
                .degrees(state.rotationDegrees),
                axis: (x: 0, y: 1, z: 0),
                anchor: anchor,
                perspective: state.perspective
            )
    }
}

extension View {
    /// Hide the status bar and home indicator on a physical device so the
    /// frame can fill the display. The iOS 26 Simulator loads
    /// XCTAutomationSupport into SpringBoard; that session nil-dereferences
    /// if those overlays are gone.
    @ViewBuilder
    func canvasPlaybackSystemChrome() -> some View {
        #if targetEnvironment(simulator)
        self
        #else
        self
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
        #endif
    }
}
