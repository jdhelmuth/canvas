import SwiftUI
import SafariServices
import UIKit

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var startAfterSetup = false

    var body: some View {
        Group {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--canvas-live-photo-check") {
                LivePhotoDiagnosticView()
            } else if ProcessInfo.processInfo.arguments.contains("--canvas-ui-weather-frame")
                || ProcessInfo.processInfo.arguments.contains("--canvas-ui-play") {
                LibraryHomeView(startAfterSetup: $startAfterSetup)
            } else if store.settings.hasCompletedOnboarding {
                LibraryHomeView(startAfterSetup: $startAfterSetup)
            } else {
                OnboardingView(startAfterSetup: $startAfterSetup)
            }
#else
            if store.settings.hasCompletedOnboarding { LibraryHomeView(startAfterSetup: $startAfterSetup) }
            else { OnboardingView(startAfterSetup: $startAfterSetup) }
#endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Saved setup recovery", isPresented: Binding(
            get: { store.settingsStore.recoveryMessage != nil },
            set: { if !$0 { store.settingsStore.dismissRecoveryNotice() } }
        )) {
            Button("OK", role: .cancel) { store.settingsStore.dismissRecoveryNotice() }
        } message: {
            Text(store.settingsStore.recoveryMessage ?? "")
        }
#if DEBUG
        .task(id: "canvas-album-diagnostics") {
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--canvas-repair-album-ids"), arguments.indices.contains(index + 1) {
                do {
                    let mapping = try JSONDecoder().decode([String: String].self, from: Data(arguments[index + 1].utf8))
                    let repaired = try AlbumSelectionResolution.repairing(store.settings.selectedAlbums, mapping: mapping,
                        available: store.library.albums, authorization: store.library.authorization)
                    store.settingsStore.update { $0.selectedAlbums = repaired }
                    store.reconcileAlbumSelections()
                } catch { print("Canvas album repair refused: \(error)") }
            }
            if arguments.contains("--canvas-album-diagnostics") {
                store.library.writeAlbumDiagnostics(settings: store.settings)
            }
        }
        .task(id: "canvas-ui-showcase-root") {
            guard ProcessInfo.processInfo.arguments.contains("--canvas-ui-showcase") else { return }
            if ProcessInfo.processInfo.arguments.contains("--canvas-ui-request-photos") {
                await store.library.requestAccess()
            }
            for _ in 0..<40 {
                store.library.refreshAuthorization()
                if store.library.authorization.canRead { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            let showcase = ProcessInfo.processInfo.arguments.contains("--canvas-ui-newest-only")
                ? await store.library.prepareNewestShowcase()
                : await store.library.prepareStoreShowcase()
            guard !showcase.isEmpty else { return }
            store.settingsStore.update { $0.selectedAlbums = showcase }
        }
#endif
        .onChange(of: scenePhase) { _, phase in
            store.weather.setActive(phase == .active)
            store.library.setRecoveryActive(phase == .active)
            if phase == .active {
                store.googlePhotos.handleAppReturn()
            }
        }
    }
}

struct OnboardingView: View {
    @EnvironmentObject private var store: AppStore
    @Binding var startAfterSetup: Bool
    @State private var showAlbumPicker = false
    @State private var showGoogle = false
    @State private var applyShelfFrame = false
    @State private var artwork: UIImage?

    private var selection: [AlbumReference] { store.settings.selectedAlbums }

    var body: some View {
        ZStack {
            CanvasBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: CanvasStyle.gutter) {
                    HStack {
                        AppMark(size: 40)
                        Text("Canvas").font(.title2.bold())
                    }
                    .padding(.bottom, 8)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(selection.isEmpty ? "Choose your first album" : "Ready for your frame")
                            .font(.largeTitle.bold()).fontDesign(.rounded)
                        Text(selection.isEmpty ? "Try an included collection or use your own photos." : "Review your selection before starting the slideshow.")
                            .foregroundStyle(.secondary)
                    }
                    if selection.isEmpty { firstAlbum } else { review }
                }
                .frame(maxWidth: CanvasStyle.contentWidth, alignment: .leading)
                .padding(CanvasStyle.gutter)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("onboarding-albums")
        }
        .sheet(isPresented: $showAlbumPicker) { AlbumPickerView(isOnboarding: true) }
        .sheet(isPresented: $showGoogle) { GooglePhotosImportView() }
        .task {
            if let url = BundledPhotoLibrary.url(for: "glacier-sunset.jpg") {
                artwork = UIImage(contentsOfFile: url.path)
            }
        }
    }

    private var firstAlbum: some View {
        VStack(alignment: .leading, spacing: 16) {
            Color.clear.aspectRatio(2.1, contentMode: .fit)
                .background(.quaternary)
                .overlay {
                    if let artwork { Image(uiImage: artwork).resizable().scaledToFill() }
                }
                .clipShape(RoundedRectangle(cornerRadius: CanvasStyle.radius))
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack { landscapeLabel.fixedSize(); Spacer(); playDemo.fixedSize() }
                VStack(alignment: .leading, spacing: 12) { landscapeLabel; playDemo }
            }
            Button("All included albums") { showAlbumPicker = true }
                .font(.headline).frame(minHeight: 44)
            VStack(spacing: 0) {
                AppleSourceRow { showAlbumPicker = true }
                Divider()
                Button { showGoogle = true } label: {
                    sourceLabel("Google Photos", "Save selected photos here. Add more manually.", "Import")
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 18)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: CanvasStyle.radius))
        }
    }

    private var landscapeLabel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Landscapes").font(.title2.bold())
            Text("\(BundledPhotoLibrary.landscapesPhotos.count) photos · No access needed")
                .foregroundStyle(.secondary)
        }
    }

    private var playDemo: some View {
        Button("Play Landscapes") { start(demo: true) }.buttonStyle(.primaryCanvas)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(selection) { album in
                Label(album.title, systemImage: album.source.symbolName).font(.headline)
            }
            Button("Select albums") { showAlbumPicker = true }.buttonStyle(.secondaryCanvas)
            if selection.contains(where: { $0.source != .bundled }) {
                Toggle("Include screenshots", isOn: filterBinding(\.includeScreenshots))
                    .accessibilityIdentifier("onboarding-include-screenshots")
                Toggle("Include videos", isOn: filterBinding(\.includeVideos))
                    .accessibilityIdentifier("onboarding-include-videos")
            }
            Toggle("Set up as a shelf display", isOn: $applyShelfFrame)
                .accessibilityIdentifier("onboarding-shelf-frame")
            Text("Show the clock and weather and keep the screen awake. Local weather uses your location only with permission.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Start your frame") { start(demo: false) }.buttonStyle(.primaryCanvas)
        }
        .padding(CanvasStyle.gutter)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: CanvasStyle.radius))
    }

    private func filterBinding(_ keyPath: WritableKeyPath<CanvasFilters, Bool>) -> Binding<Bool> {
        Binding(get: { store.settings.filters[keyPath: keyPath] },
                set: { value in store.settingsStore.update { $0.filters[keyPath: keyPath] = value } })
    }

    private func start(demo: Bool) {
        guard demo || !selection.isEmpty else { return }
        startAfterSetup = true
        store.settingsStore.update { settings in
            if demo { settings.selectedAlbums = [BundledPhotoLibrary.landscapesAlbum] }
            settings.hasCompletedOnboarding = true
            if applyShelfFrame && !demo { settings = ShelfFrameSetup.applying(to: settings) }
        }
        if applyShelfFrame && !demo { store.weather.update(showWeather: true) }
    }
}

private func sourceLabel(_ title: String, _ detail: String, _ action: String) -> some View {
    let heading = VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline).foregroundStyle(.primary)
        Text(detail).font(.subheadline).foregroundStyle(.secondary)
    }
    let link = Text(action).font(.headline).foregroundStyle(Color.accentColor)
    return ViewThatFits(in: .horizontal) {
        HStack(spacing: 16) { heading.fixedSize(); Spacer(); link.fixedSize() }
        VStack(alignment: .leading, spacing: 8) { heading; link }
    }
    .padding(.vertical, 16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
}

private struct AppleSourceRow: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openURL) private var openURL
    var choose: (() -> Void)? = nil

    var body: some View {
        switch store.library.authorization {
        case .notDetermined:
            Button {
                Task {
                    await store.library.requestAccess()
                    if store.library.authorization.canRead { choose?() }
                }
            } label: {
                sourceLabel("Apple Photos", "Choose albums that stay up to date.", "Allow access")
            }
        case .authorized:
            if let choose {
                Button(action: choose) { sourceLabel("Apple Photos", "Choose albums that stay up to date.", "Choose") }
            }
        case .denied, .limited:
            let limited = store.library.authorization == .limited
            if limited, let choose {
                Button(action: choose) { sourceLabel("Apple Photos", "Using selected photos.", "Choose") }
            }
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                sourceLabel(limited ? "Limited access" : "Photos access is off",
                            limited ? "Change which photos Canvas can use." : "Allow access to choose Apple albums.", "Open Settings")
            }
        case .restricted:
            Text("Apple Photos is restricted on this device. Choose an included album or import from Google Photos.")
                .foregroundStyle(.secondary).padding(.vertical)
        }
    }
}

struct LibraryHomeView: View {
    @Binding var startAfterSetup: Bool
    @EnvironmentObject private var store: AppStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showAlbumPicker = false
    @State private var showSettings = false
    @State private var showPlayer = false
#if DEBUG
    @State private var didProcessPlaybackLaunch = false
#endif
    @State private var previewImages: [UIImage] = []
    @State private var isStartingFrame = false
    @State private var showStartRecovery = false
    @State private var showGoogleImport = false
    @State private var googleAlbumNameToRefresh = "Google Photos"
    @State private var didAttemptFrameResume = false
    @AppStorage("canvas.home.preview.seed") private var previewSeed = 0
    @Environment(\.canvasWindowSize) private var windowSize

    var body: some View {
        NavigationStack {
            ZStack {
                CanvasBackground()
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 26) {
                            if let warning = store.library.selectionWarning(for: store.settings.selectedAlbums) {
                                Label(warning, systemImage: "exclamationmark.triangle")
                                    .font(.callout).foregroundStyle(.orange)
                            }
                            content(albumAreaHeight: HomeContentGeometry.albumAreaHeight(
                                viewportHeight: viewport.size.height,
                                fixedContentHeight: 250,
                                minimumHeight: minimumAlbumGridHeight,
                                bottomExtension: HomeContentGeometry.bottomEdgeExtension(reportedSafeAreaBottom: viewport.safeAreaInsets.bottom)
                            ))
                        }
                        .padding(.horizontal, CanvasLayoutMetrics.horizontalInset(sizeClass: horizontalSizeClass))
                        .padding(.bottom, 0)
                        .frame(minHeight: viewport.size.height, alignment: .top)
                    }
                }
            }
            .navigationBarHidden(true)
            // Keep the toolbar out of the scrolling/clipped content layer.
            // This prevents the portrait layout's album grid or safe-area
            // adjustment from covering the two top-right hit regions.
            .safeAreaInset(edge: .top, spacing: 0) {
                header
                    .padding(.horizontal, CanvasLayoutMetrics.horizontalInset(sizeClass: horizontalSizeClass))
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(.regularMaterial)
                    .contentShape(Rectangle())
                    .zIndex(10)
            }
            .sheet(isPresented: $showAlbumPicker) { AlbumPickerView(isOnboarding: false) }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(isPresented: $showGoogleImport) {
                GooglePhotosImportView(initialAlbumName: googleAlbumNameToRefresh)
            }
            .fullScreenCover(isPresented: $showPlayer) { PlayerView(onClose: { showPlayer = false }) }
#if DEBUG
            .task {
                // Diagnostic launches use the same dismissible presentation as
                // Start your frame. Consume once so returning home or editing
                // settings cannot reopen the slideshow.
                guard !didProcessPlaybackLaunch else { return }
                didProcessPlaybackLaunch = true
                let arguments = ProcessInfo.processInfo.arguments
                if arguments.contains("--canvas-ui-play") || arguments.contains("--canvas-ui-weather-frame") {
                    showPlayer = true
                }
            }
#endif
            .alert("Choose photos to start", isPresented: $showStartRecovery) {
                Button("Manage albums") { showAlbumPicker = true }
                Button("Review filters") { showSettings = true }
                Button("Try again") { startFrame() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text(startRecoveryMessage)
            }
            .onAppear {
                previewSeed += 1
                if startAfterSetup {
                    startAfterSetup = false
                    didAttemptFrameResume = true
                    startFrame()
                } else { tryResumeFrameIfNeeded() }
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--canvas-ui-settings") {
                    showSettings = true
                }
                if ProcessInfo.processInfo.arguments.contains("--canvas-ui-request-photos") {
                    Task { await store.library.requestAccess() }
                }
#endif
            }
#if DEBUG
            .task(id: "canvas-ui-showcase") {
                guard ProcessInfo.processInfo.arguments.contains("--canvas-ui-showcase") else { return }
                for _ in 0..<40 {
                    store.library.refreshAuthorization()
                    if store.library.authorization.canRead { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                let showcase = ProcessInfo.processInfo.arguments.contains("--canvas-ui-newest-only")
                    ? await store.library.prepareNewestShowcase()
                    : await store.library.prepareStoreShowcase()
                guard !showcase.isEmpty else { return }
                store.settingsStore.update { $0.selectedAlbums = showcase }
            }
#endif
            .task(id: "\(previewKey)#\(previewSeed)") { await loadPreviewImages() }
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            HStack(spacing: 12) {
                AppMark(size: CanvasLayoutMetrics.homeMarkSize(sizeClass: horizontalSizeClass))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Canvas").font(horizontalSizeClass == .compact ? .title2.weight(.bold) : .title.weight(.bold))
                    Text("Your quiet gallery")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 12) {
                Button { showAlbumPicker = true } label: { Image(systemName: "rectangle.stack.badge.plus").font(.title3).frame(width: 46, height: 46) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Manage albums")
                    .accessibilityIdentifier("manage-albums")
                    .background(.thinMaterial, in: Circle())
                Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 46, height: 46) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("settings")
                    .background(.thinMaterial, in: Circle())
            }
        }
        .frame(minHeight: 70)
        .allowsHitTesting(true)
    }

    private func content(albumAreaHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if store.settings.selectedAlbums.isEmpty { emptyState(minimumHeight: albumAreaHeight) }
            else {
                Button { startFrame() } label: {
                    playbackCard
                        .frame(maxWidth: .infinity, minHeight: horizontalSizeClass == .compact ? 120 : 148, alignment: .leading)
                }
                    .buttonStyle(.plain)
                    .disabled(isStartingFrame)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("start-your-frame")
                    .accessibilityLabel("Start your frame")
                    .accessibilityValue("\(playbackDetails). \(HomePlaybackSummary.label(queueMode: store.settings.queueMode, transition: store.settings.transition, random: store.settings.randomTransitions))")
                    .accessibilityHint("Starts the slideshow using the selected albums, or explains how to choose playable media.")
                Text("Selected albums").font(.title3.weight(.semibold))
                if store.settings.selectedAlbums.contains(where: { $0.source == .googlePhotos }) {
                    Text("Google copies live on this device (\(store.googlePhotos.formattedLocalStorage)). Adding photos is always a manual Picker session, not an automatic shared-album sync.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("google-local-storage-summary")
                }
                selectedAlbumGrid(height: albumAreaHeight)
            }
        }
    }

    private func selectedAlbumGrid(height: CGFloat) -> some View {
        GeometryReader { proxy in
            let count = store.settings.selectedAlbums.count
            let columns = HomeAlbumGridPolicy.columns(count: count, size: proxy.size)
            let rows = max(1, Int(ceil(Double(count) / Double(columns))))
            let gridHeight = max(height, CGFloat(rows) * 190 + CGFloat(max(0, rows - 1)) * 14)
            let tileHeight = (gridHeight - CGFloat(max(0, rows - 1)) * 14) / CGFloat(rows)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: columns), spacing: 14) {
                ForEach(store.settings.selectedAlbums) { album in
                    albumCard(album).frame(height: tileHeight)
                }
            }
        }
        .frame(height: max(height, minimumAlbumGridHeight))
    }

    private var minimumAlbumGridHeight: CGFloat {
        let count = store.settings.selectedAlbums.count
        let rows = count <= 1 ? 1 : (count <= 4 ? 2 : Int(ceil(Double(count) / 2.0)))
        return CGFloat(rows) * 190 + CGFloat(max(0, rows - 1)) * 14
    }

    private func emptyState(minimumHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            EmptyAlbumsArtwork()
                .frame(width: 230, height: 188)
                .padding(.bottom, 30)

            Text("Bring your favorite moments into view")
                .font(.title.weight(.bold))
                .fontDesign(.rounded)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 12)

            Text("Choose albums from Apple Photos, Google Photos, or an included set such as Landscapes, Cityscapes, or Abstract, then Canvas turns them into a calm, always-ready frame.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 540)
                .padding(.bottom, 26)

            Button { showAlbumPicker = true } label: {
                Label("Choose albums", systemImage: "photo.badge.plus")
            }
            .buttonStyle(.primaryCanvas)
            .accessibilityIdentifier("choose-albums-empty-state")
            .padding(.bottom, 18)

            Label("Only the albums you choose appear in Canvas", systemImage: "lock.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, CanvasLayoutMetrics.horizontalInset(sizeClass: horizontalSizeClass))
        .padding(.vertical, horizontalSizeClass == .compact ? 24 : 44)
        .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("empty-albums-state")
    }

    private var playbackDetails: String {
        "\(store.settings.selectedAlbums.count) album\(store.settings.selectedAlbums.count == 1 ? "" : "s")  ·  \(store.settings.photoDuration.cleanSeconds) per photo"
    }

    private var playbackCard: some View {
        let thumb = CanvasLayoutMetrics.playbackThumbSize(sizeClass: horizontalSizeClass)
        return HStack(spacing: 16) {
            ZStack {
                if previewImages.isEmpty {
                    RoundedRectangle(cornerRadius: 18).fill(.quaternary)
                    Image(systemName: "photo.on.rectangle").font(.largeTitle).foregroundStyle(.secondary)
                } else if let image = previewImages.first {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: thumb, height: thumb)
                        .clipped()
                }
                Image(systemName: "play.fill").font(.title).foregroundStyle(.white).padding(20).background(.black.opacity(0.22), in: Circle())
            }
            .frame(width: thumb, height: thumb)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            VStack(alignment: .leading, spacing: 7) {
                Text("Start your frame")
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(playbackDetails)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label(
                    HomePlaybackSummary.label(queueMode: store.settings.queueMode, transition: store.settings.transition, random: store.settings.randomTransitions),
                    systemImage: store.settings.queueMode == .shuffle ? "shuffle" : "list.number"
                )
                .font(.subheadline)
                .foregroundStyle(Color.accentColor)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }.padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
    }

    private func startFrame() {
        guard FrameLaunchPolicy.canStart(isPresented: showPlayer, isStarting: isStartingFrame) else { return }
        isStartingFrame = true
        // Resolve the same sources PlaybackViewModel uses, on the button's
        // main-actor action. The old detached Task could leave the button in a
        // busy state or attempt to present a sheet without any visible change.
        // Refreshing first keeps newly-added Apple Photos screenshots visible,
        // while local Google downloads remain available without a network call.
        store.library.refreshAuthorization()
        let playable = CanvasPlaybackMedia.items(
            for: store.settings.selectedAlbums,
            filters: store.settings.filters,
            apple: store.library,
            google: store.googlePhotos
        )
        switch FrameLaunchPolicy.decision(for: playable) {
        case .ready:
            showStartRecovery = false
            store.settingsStore.frameWasPlaying = true
            showPlayer = true
        case .needsSelection:
            store.settingsStore.frameWasPlaying = false
            showStartRecovery = true
        }
        isStartingFrame = false
    }

    private func tryResumeFrameIfNeeded() {
        guard !didAttemptFrameResume else { return }
        didAttemptFrameResume = true
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if !arguments.contains("--canvas-ui-resume-frame") {
            if arguments.contains("--canvas-ui-home")
                || arguments.contains("--canvas-ui-settings")
                || arguments.contains("--canvas-ui-play")
                || arguments.contains("--canvas-ui-weather-frame") {
                return
            }
        }
#endif
        store.library.refreshAuthorization()
        let playable = CanvasPlaybackMedia.items(
            for: store.settings.selectedAlbums,
            filters: store.settings.filters,
            apple: store.library,
            google: store.googlePhotos
        )
        let decision = FrameLaunchPolicy.decision(for: playable)
        let device = FrameResumePolicy.deviceKind(UIDevice.current.userInterfaceIdiom)
        let shouldResume = FrameResumePolicy.shouldPresentOnOpen(
            preference: store.settings.resumeFrameOnOpen,
            device: device,
            frameWasPlaying: store.settingsStore.frameWasPlaying,
            playable: decision,
            isPlayerPresented: showPlayer,
            isStarting: isStartingFrame
        )
        if shouldResume {
            showPlayer = true
        } else if store.settingsStore.frameWasPlaying, decision != .ready {
            store.settingsStore.frameWasPlaying = false
        }
    }

    private var startRecoveryMessage: String {
        if store.settings.selectedAlbums.isEmpty {
            return "Select at least one album. Landscapes, Cityscapes, and Abstract are included with Canvas and do not need Photos access."
        }
        if store.settings.selectedAlbums.contains(where: { $0.source == .applePhotos }), !store.library.authorization.canRead {
            return "Canvas cannot read the selected Apple Photos album yet. Allow Photos access, choose an included album, or pick a saved Google Photos album with downloaded items."
        }
        let filters = store.settings.filters
        if filters != CanvasFilters() {
            return "No photos match your current selection. Review Albums & Filters or choose another album."
        }
        if store.settings.selectedAlbums.allSatisfy({ $0.source == .googlePhotos }) {
            return "No Google photos are available on this device. Add or refresh photos in Manage albums."
        }
        return "There are no playable photos in these albums yet. Try again or choose another album."
    }

    private func albumCard(_ album: AlbumReference) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Cropped decorative images must not intercept Start taps outside
            // their visible tile bounds (clipping does not clip hit testing).
            Button { startFrame() } label: {
                AlbumThumbnail(album: album, previewSeed: previewSeed, isLandscapeDevice: deviceIsLandscape)
                    .allowsHitTesting(false)
                    .overlay(alignment: .bottomLeading) {
                        Image(systemName: "play.fill").foregroundStyle(.white).padding(14)
                            .background(.black.opacity(0.5), in: Circle()).padding(14)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
            .accessibilityLabel("Play all selected albums")
            .accessibilityHint("Preview of \(album.title)")
            Text(album.title).font(.headline).lineLimit(1)
            Text(albumCardDetail(album)).font(.caption).foregroundStyle(.secondary)
            if album.source == .googlePhotos {
                Button {
                    googleAlbumNameToRefresh = album.title
                    showGoogleImport = true
                } label: {
                    Label("Add or refresh photos", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .accessibilityIdentifier("refresh-google-album-\(album.id)")
            }
        }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private func albumCardDetail(_ album: AlbumReference) -> String {
        if album.source == .googlePhotos, let record = store.googlePhotos.album(id: album.id) {
            return "\(record.items.count) items · Updated \(record.updatedAt.formatted(date: .abbreviated, time: .shortened))"
        }
        return "\(album.estimatedCount) items · \(album.source.title)"
    }

    private var deviceIsLandscape: Bool? {
        guard windowSize.width > 1, windowSize.height > 1 else { return nil }
        return windowSize.width > windowSize.height
    }

    private var previewKey: String {
        let albums = store.settings.selectedAlbums.map(\.id).joined(separator: "|")
        let google = store.googlePhotos.albums.map { "\($0.id):\($0.updatedAt.timeIntervalSince1970)" }.joined(separator: "|")
        let filters = store.settings.filters
        let filterKey = [
            filters.includePhotos,
            filters.includeVideos,
            filters.includeHidden,
            filters.includeScreenshots,
            filters.includeBursts,
            filters.locationTaggedOnly,
            filters.favoritesOnly
        ].map(String.init).joined(separator: ",")
        let dateKey = "\(filters.startDate?.timeIntervalSince1970 ?? 0):\(filters.endDate?.timeIntervalSince1970 ?? 0)"
        return "\(albums)#\(store.library.libraryRevision)#\(google)#\(filterKey)#\(dateKey)"
    }

    private func loadPreviewImages() async {
        let apple = store.library.mediaItems(for: store.settings.selectedAlbums, filters: store.settings.filters)
        let google = store.googlePhotos.items(for: store.settings.selectedAlbums, filters: store.settings.filters)
        let bundled = BundledPhotoLibrary.items(for: store.settings.selectedAlbums, filters: store.settings.filters)
        let items = HomePreviewSelection.representativeItems(
            from: MediaIdentityMatcher.deduplicated(apple + google + bundled),
            limit: 2,
            seed: previewSeed,
            albumID: "home"
        )
        var loaded: [UIImage] = []
        for item in items {
            guard !Task.isCancelled else { return }
            if let image = await store.loader.image(for: item, service: store.library, size: CGSize(width: 600, height: 600)) { loaded.append(image) }
        }
        guard !Task.isCancelled else { return }
        previewImages = loaded
    }
}

private struct EmptyAlbumsArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasAppeared = false

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.orange.opacity(0.24), .pink.opacity(0.11), .clear],
                        center: .center,
                        startRadius: 12,
                        endRadius: 112
                    )
                )
                .frame(width: 224, height: 224)
                .blur(radius: 5)

            photoTile(colors: [.indigo.opacity(0.90), .blue.opacity(0.62)])
                .rotationEffect(.degrees(hasAppeared ? -9 : -2))
                .offset(x: -28, y: 6)

            photoTile(colors: [.pink.opacity(0.82), .orange.opacity(0.82)])
                .rotationEffect(.degrees(hasAppeared ? 9 : 2))
                .offset(x: 28, y: 6)

            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.regularMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(.primary.opacity(0.09), lineWidth: 1)
                }
                .overlay {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [.orange.opacity(0.95), .pink.opacity(0.78)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 54, weight: .medium))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                    }
                    .padding(15)
                }
                .frame(width: 154, height: 128)
                .shadow(color: .black.opacity(0.16), radius: 18, y: 10)
                .scaleEffect(hasAppeared ? 1 : 0.94)
        }
        .opacity(hasAppeared ? 1 : 0)
        .onAppear {
            if reduceMotion {
                hasAppeared = true
            } else {
                withAnimation(.spring(response: 0.62, dampingFraction: 0.76)) {
                    hasAppeared = true
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func photoTile(colors: [Color]) -> some View {
        RoundedRectangle(cornerRadius: 26, style: .continuous)
            .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(.white.opacity(0.24), lineWidth: 1)
            }
            .frame(width: 142, height: 118)
            .shadow(color: .black.opacity(0.12), radius: 14, y: 8)
    }
}

private struct AlbumThumbnail: View {
    @EnvironmentObject private var store: AppStore
    let album: AlbumReference
    let previewSeed: Int
    let isLandscapeDevice: Bool?
    @State private var images: [UIImage] = []

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottomLeading) {
                if !images.isEmpty {
                    collage(in: proxy.size)
                    Color.black.opacity(0.12)
                } else {
                    Color.secondary.opacity(0.12)
                    Image(systemName: album.source.thumbnailSymbolName)
                        .font(.title2).foregroundStyle(.secondary).padding(14)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .clipped()
        .task(id: "\(album.id)#\(previewSeed)#\(store.library.libraryRevision)#\(store.googlePhotos.albums.first(where: { $0.id == album.id })?.updatedAt.timeIntervalSince1970 ?? 0)") {
            let filters = store.settings.filters
            let items = CanvasPlaybackMedia.items(for: [album], filters: filters, apple: store.library, google: store.googlePhotos)
            var loaded: [UIImage] = []
            let representatives = HomePreviewSelection.representativeItems(from: items, limit: 4, seed: previewSeed, albumID: album.id)
            for item in representatives {
                guard !Task.isCancelled else { return }
                if let image = await store.loader.image(for: item, service: store.library, size: CGSize(width: 700, height: 500)) {
                    loaded.append(image)
                }
            }
            guard !Task.isCancelled else { return }
            images = loaded
        }
    }

    @ViewBuilder
    private func collage(in size: CGSize) -> some View {
        let selection = HomePreviewLayoutResolver.selection(imageSizes: images.map(\.size), canvasSize: size, isLandscapeDevice: isLandscapeDevice)
        switch selection.style {
        case .single:
            tile(images[selection.indices.first ?? 0], width: size.width, height: size.height)
        case .pairHorizontal:
            HStack(spacing: 2) {
                tile(images[selection.indices[0]], width: (size.width - 2) / 2, height: size.height)
                tile(images[selection.indices[1]], width: (size.width - 2) / 2, height: size.height)
            }
        case .pairVertical:
            VStack(spacing: 2) {
                tile(images[selection.indices[0]], width: size.width, height: (size.height - 2) / 2)
                tile(images[selection.indices[1]], width: size.width, height: (size.height - 2) / 2)
            }
        }
    }

    private func tile(_ image: UIImage, width: CGFloat, height: CGFloat) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: max(0, width), height: max(0, height))
            .clipped()
    }
}

struct AlbumPickerView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let isOnboarding: Bool
    @State private var selection: Set<String> = []
    @State private var search = ""
    @State private var showGoogleImport = false
    @State private var knownGoogleAlbumIDs: Set<String> = []
    @State private var showEmptyAlbums = false
    @State private var reconnectingAlbum: AlbumReference?

    private var unavailableAlbums: [AlbumReference] {
        store.library.unavailableSelections(store.settings.selectedAlbums)
    }

    private func appleAlbums(in category: AppleAlbumCategory) -> [AlbumReference] {
        filtered(AppleAlbumCategory.albums(from: store.library.albums, in: category))
    }
    private var googleAlbums: [AlbumReference] { filtered(store.googlePhotos.albumReferences) }
    private var bundledAlbums: [AlbumReference] { filtered(BundledPhotoLibrary.albums) }
    private var availableAlbums: [AlbumReference] {
        BundledPhotoLibrary.albums + store.library.albums + store.googlePhotos.albumReferences
    }
    private var appleCategoryOrder: [AppleAlbumCategory] {
        AppleAlbumCategoryOrdering.categories(from: store.settings.albumCategoryOrder)
    }
    var body: some View {
        NavigationStack {
            List {
                if !unavailableAlbums.isEmpty {
                    Section("Unavailable selections") {
                        Text(store.library.authorization.explanation ?? "These selections are saved. Retry after Photos finishes syncing, or reconnect a selection to an album you recognize. Uncheck a row only to remove it.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Retry Photos") { store.library.refreshAuthorization() }
                        ForEach(unavailableAlbums) { album in
                            albumChoice(album)
                            if store.library.authorization == .authorized {
                                Button("Reconnect \(album.title)") { reconnectingAlbum = album }
                            }
                        }
                    }
                }
                Section("Album visibility") {
                    Toggle("Show albums with 0 photos", isOn: $showEmptyAlbums)
                        .onChange(of: showEmptyAlbums) { _, value in
                            store.settingsStore.update { $0.showEmptyAlbums = value }
                        }
                    Text("When off, empty albums are hidden from Apple Photos and Google Photos. Existing selections are kept.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Included with Canvas") {
                    ForEach(bundledAlbums) { album in albumChoice(album) }
                    Text("Public-domain Landscapes, Cityscapes, and Abstract sets from U.S. National Park Service and NASA photography. Ready without Photos access.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if store.library.authorization != .authorized {
                    Section("Apple Photos") { AppleSourceRow() }
                }
                if store.library.authorization.canRead {
                    if store.library.albums.isEmpty {
                        Section("Apple Photos") {
                            Text(store.library.checkingAlbums ? "Checking for albums…" : "No albums found. Choose another source or try again.")
                            Button("Try again") { store.library.refreshAuthorization() }
                        }
                    } else {
                        ForEach(appleCategoryOrder) { category in
                            albumCategorySection(category)
                        }
                        .onMove(perform: moveAppleCategory)
                    }
                }
                Section("Google Photos") {
                    Button { showGoogleImport = true } label: {
                        Label("Add or refresh a Google album", systemImage: "photo.badge.plus")
                    }
                    Text("Save photos on this device. Add or refresh selections manually.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if googleAlbums.isEmpty {
                        Text("No Google albums saved yet.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(googleAlbums) { album in albumChoice(album) }
                    }
                }
                Section {
                    Text("Canvas reads only the albums you select. The included Landscapes, Cityscapes, and Abstract albums are always available. Apple shared and smart albums appear when Photos makes them available.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .searchable(text: $search, prompt: "Find an album")
            .navigationTitle("Choose albums")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton().accessibilityLabel("Reorder album sections") }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { commit() }.fontWeight(.semibold) }
            }
            .onAppear {
                selection = Set(store.settings.selectedAlbums.map(\.id))
                showEmptyAlbums = store.settings.effectiveShowEmptyAlbums
                knownGoogleAlbumIDs = Set(store.googlePhotos.albumReferences.map(\.id))
                store.library.refreshAlbums()
            }
            .onChange(of: store.googlePhotos.albums) { _, _ in
                let current = Set(store.googlePhotos.albumReferences.map(\.id))
                selection.subtract(knownGoogleAlbumIDs.subtracting(current))
                selection.formUnion(current.subtracting(knownGoogleAlbumIDs))
                knownGoogleAlbumIDs = current
            }
            .onChange(of: store.settings.selectedAlbums) { old, references in
                selection = AlbumSelectionResolution.updatingDraft(selection, from: old, to: references)
            }
            .onChange(of: store.googlePhotos.lastSyncedAlbumID) { _, id in
                if let id, !id.isEmpty { selection.insert(id) }
            }
            .sheet(isPresented: $showGoogleImport) { GooglePhotosImportView() }
            .sheet(item: $reconnectingAlbum) { original in
                NavigationStack {
                    List {
                        Section {
                            Text("Choose the album that should replace \(original.title). Photos and album contents will not be changed.")
                            ForEach(store.library.albums.filter { $0.isSmart == original.isSmart && $0.isShared == original.isShared && $0.subtype == original.subtype }) { candidate in
                                Button("\(candidate.title) · \(candidate.estimatedCount) items") {
                                    guard store.library.authorization == .authorized else { return }
                                    var replacement = AlbumSelectionResolution.retainingIdentity(candidate, from: original)
                                    replacement.cloudIdentifier = candidate.cloudIdentifier
                                    store.settingsStore.update { settings in
                                        settings.selectedAlbums = settings.selectedAlbums.map { $0.id == original.id ? replacement : $0 }
                                    }
                                    store.reconcileAlbumSelections()
                                    reconnectingAlbum = nil
                                }
                            }
                        }
                    }
                    .navigationTitle("Reconnect album")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { reconnectingAlbum = nil } } }
                }
            }
        }
    }
    private func moveAppleCategory(from offsets: IndexSet, to destination: Int) {
        let order = AppleAlbumCategoryOrdering.moving(
            fromOffsets: offsets,
            toOffset: destination,
            in: store.settings.albumCategoryOrder
        )
        store.settingsStore.update { $0.albumCategoryOrder = order }
    }
    private func filtered(_ albums: [AlbumReference]) -> [AlbumReference] {
        AlbumVisibilityPolicy.visible(albums, showEmptyAlbums: showEmptyAlbums)
            .filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    @ViewBuilder
    private func albumCategorySection(_ category: AppleAlbumCategory) -> some View {
        let albums = appleAlbums(in: category)
        Section("Apple Photos · \(category.title)") {
            if albums.isEmpty {
                Text(search.isEmpty ? "No albums in this section." : "No matching albums.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(albums) { album in albumChoice(album) }
            }
        }
    }
    private func albumChoice(_ album: AlbumReference) -> some View {
        Button {
            if selection.contains(album.id) { selection.remove(album.id) } else { selection.insert(album.id) }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: selection.contains(album.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(album.id) ? Color.accentColor : .secondary).font(.title3)
                VStack(alignment: .leading) {
                    Text(album.title).foregroundStyle(.primary)
                    Text("\(album.estimatedCount) items\(album.isSmart ? " · Smart" : "")").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityIdentifier("album-choice-\(album.id)")
            .accessibilityValue(selection.contains(album.id) ? "Selected" : "Not selected")
    }
    private func commit() {
        store.settingsStore.update {
            $0.selectedAlbums = AlbumSelectionResolution.committing(selectedIDs: selection, saved: $0.selectedAlbums, available: availableAlbums)
        }
        store.reconcileAlbumSelections()
        dismiss()
    }
}

struct GooglePhotosImportView: View {
    var initialAlbumName: String = "Google Photos"
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var albumName = "Google Photos"
    @State private var pickerTask: Task<Void, Never>?
    @State private var albumToDelete: GoogleAlbumRecord?
    @State private var safariFallback: SafariFallbackRequest?

    var body: some View {
        NavigationStack {
            Form {
                Section("Import from Google Photos") {
                    connectionStatus
                    if let lastSync = store.googlePhotos.lastSyncDate {
                        Text("Last import or update \(lastSync.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("google-last-import")
                    }
                    Text("Choose photos to save on this device. Add more manually. Canvas uses \(store.googlePhotos.formattedLocalStorage) here.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("google-storage-use")
                    if store.googlePhotos.configurationAvailable && !isFailure {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Canvas album name").font(.subheadline.bold())
                            TextField("Canvas album name", text: $albumName).textFieldStyle(.roundedBorder)
                            Text("Use the same name to add to a saved album. Earlier selections stay.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Label(store.library.authorization == .authorized
                              ? "Full access is on. Copies will also appear in an Apple Photos album and All Photos."
                              : "Saved in Canvas only. Apple Photos copies stay pending until you allow full access and retry.",
                              systemImage: "photo.on.rectangle")
                            .font(.subheadline)
                        Button { choosePhotos() } label: {
                            Label("Open Google Photos", systemImage: "photo.badge.plus")
                        }
                        .disabled(isBusy)
                        Text("Search for an album, select up to 2,000 items and tap Done.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let persistenceError = store.googlePhotos.albumPersistenceError {
                        Text(persistenceError.localizedDescription)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("google-album-persistence-error")
                    }
                }
                if let summary = store.googlePhotos.lastImportSummary {
                    Section(summary.isPartial ? "Import finished with issues" : "Imported successfully") {
                        Label(summary.statusTitle, systemImage: summary.isPartial ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(summary.isPartial ? .orange : .green)
                        Text(summary.message)
                        if !summary.failureSummaries.isEmpty {
                            ForEach(summary.failureSummaries) { failure in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(failure.category.title): \(failure.count) item\(failure.count == 1 ? "" : "s")")
                                        .font(.subheadline.weight(.semibold))
                                    Text(failure.category.guidance)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let example = failure.example, !example.isEmpty {
                                        Text("Observed: \(example)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        if summary.canRetryFailedItems {
                            Button("Retry unavailable items (\(summary.skippedCount))") { retryFailedDownloads() }
                                .disabled(isBusy)
                            Text("Canvas will retry only these items while the current Google Picker session is still available; it will not ask you to select the whole album again.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if summary.failureSummaries.contains(where: { $0.category == .authorization }) {
                                Button("Reconnect Google Photos") { reconnectGooglePhotos() }
                                    .disabled(isBusy)
                                Text("Reconnect first if Google authorization expired during the download. The saved failures remain available for a retry.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if summary.canRetryApplePhotosMirror {
                            Button("Retry Apple Photos album") { retryApplePhotosMirror(summary.albumID) }
                                .disabled(isBusy)
                            Text("This retry uses Canvas’s already-downloaded files and does not reopen Google’s Picker. If Photos access is Limited or off, choose Full Access in Settings first.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !summary.canRetryFailedItems && !summary.canRetryApplePhotosMirror {
                            Text(summary.isPartial ? "This Picker session has been closed. Start a new Google selection to try the remaining items; everything already saved stays available." : "Canvas selected this saved album for your next frame. Tap Done to return to the album list, or start another Picker session with the same name to add or refresh more items.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    DisclosureGroup("Shared albums and contributions") {
                    Text("Google’s Picker does not tell Canvas the source album, owner, or contributor. If a shared album contains photos added by someone else that Google does not return, open it in Google Photos while signed in to this account and choose Save all to library. Saving only the album to Albums does not save its contents.")
                        .accessibilityIdentifier("google-shared-contributor-guidance")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Return to Canvas and start a new Picker session. Each session adds new items and refreshes matching Google IDs while previously saved Canvas items stay. Canvas cannot automatically follow later Google album changes, and Google limits a Picker session to 2,000 items.")
                        .accessibilityIdentifier("google-additive-picker-guidance")
                        .font(.footnote).foregroundStyle(.secondary)
                    Link("Google shared-album help", destination: URL(string: "https://support.google.com/photos/answer/6131416")!)
                }
                    DisclosureGroup("Apple Photos copy") {
                    Text("After Canvas saves a Google selection locally, Full Photos access lets it add non-duplicate copies to one verified Canvas-owned Apple Photos album with the saved name. Canvas never adopts an unverified user album just because its title matches. Apple Photos necessarily shows those same assets in All Photos too. Canvas never deletes or replaces Apple Photos assets, even if you delete the saved Canvas album or disconnect Google.")
                        .accessibilityIdentifier("google-apple-photos-mirror-guidance")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Limited or denied Photos access keeps the local Google import intact but leaves Apple mirroring pending. In Settings, open Canvas → Photos → Full Access, then use Retry Apple Photos album—no new Google selection is needed.")
                        .accessibilityIdentifier("google-apple-full-access-guidance")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Open Photos Settings") { openPhotosSettings() }
                        .accessibilityIdentifier("open-photos-settings")
                    }
                }
                if !store.googlePhotos.configurationAvailable {
                    Section("One-time developer setup") {
                        LabeledContent("OAuth client type", value: "iOS")
                        LabeledContent("Bundle ID", value: "com.johnhelmuth.canvas")
                        Button("Copy bundle ID") { UIPasteboard.general.string = "com.johnhelmuth.canvas" }
                        Link("Enable Google Photos Picker API", destination: URL(string: "https://console.cloud.google.com/apis/library/photospicker.googleapis.com")!)
                        Link("Create the OAuth client", destination: URL(string: "https://console.cloud.google.com/apis/credentials")!)
                        Text("After Google creates the client, set GOOGLE_PHOTOS_CLIENT_ID to its client ID and GOOGLE_PHOTOS_CALLBACK_SCHEME to that client ID in reverse-DNS form, then rebuild and reinstall Canvas. No client secret is needed or safe in the app.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !store.googlePhotos.albums.isEmpty {
                    Section("Saved Google albums") {
                        ForEach(store.googlePhotos.albums) { album in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(album.title)
                                    Text("\(album.items.count) items · Updated \(album.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(store.googlePhotosMirror.statusDescription(for: album.id))
                                        .font(.caption2).foregroundStyle(.secondary)
                                    if store.googlePhotosMirror.shouldOfferRetry(
                                        for: album.id,
                                        expectedItemCount: album.items.count
                                    ) {
                                        Button("Retry Apple Photos album") {
                                            retryApplePhotosMirror(album.id)
                                        }
                                        .font(.caption)
                                        .disabled(isBusy)
                                    }
                                }
                                Spacer()
                                Button { albumToDelete = album } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                                .accessibilityLabel("Delete saved Canvas copy of \(album.title)")
                                .disabled(isBusy)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Google Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { finish() } } }
            .interactiveDismissDisabled(isBusy)
            .onAppear { albumName = initialAlbumName }
            .onChange(of: store.googlePhotos.pickerHandoff) { _, handoff in
                if handoff == .browserFallback, let url = store.googlePhotos.pickerBrowserURL {
                    safariFallback = SafariFallbackRequest(url: url)
                }
            }
            .sheet(item: $safariFallback) { request in
                SafariFallbackView(url: request.url)
                    .ignoresSafeArea()
            }
            .confirmationDialog("Delete saved Canvas copy?", isPresented: Binding(
                get: { albumToDelete != nil },
                set: { if !$0 { albumToDelete = nil } }
            )) {
                Button("Delete saved copy", role: .destructive) {
                    if let album = albumToDelete { store.deleteGoogleAlbum(album.id) }
                    albumToDelete = nil
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Delete \(albumToDelete?.title ?? "this album") from Canvas only. Nothing will be deleted from Google Photos or Apple Photos; the Apple album and its copies remain.")
            }
        }
    }

    @ViewBuilder private var connectionStatus: some View {
        switch store.googlePhotos.state {
        case .unavailable(let message): Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .disconnected: Label("Not connected", systemImage: "link.badge.plus")
        case .connecting: Label("Connecting…", systemImage: "person.crop.circle")
        case .authorizationSaved: Label("Google access is saved. Canvas will verify it when you choose photos.", systemImage: "key.fill").foregroundStyle(.secondary)
        case .connected:
            if store.googlePhotos.lastImportSummary?.isPartial == true {
                Label("Google Photos connected, import incomplete", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Label("Google Photos is connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .selecting:
            VStack(alignment: .leading, spacing: 10) {
                Label("Waiting for your Google Photos selection…", systemImage: "photo.on.rectangle")
                switch store.googlePhotos.pickerHandoff {
                case .nativeApp:
                    Text("Canvas handed the session to the Google Photos app. Return here after selecting items and tapping Done.")
                case .browserFallback:
                    Text("iOS did not resolve the Google Photos app link, so Canvas opened the supported Safari fallback. Return here after selecting items and tapping Done.")
                case nil:
                    Text("Opening the Google Photos picker…")
                }
                Text("The Picker starts with recent media. Search for the album title, select up to 2,000 photos or videos, and finish. Another session with the same saved album name adds another batch without removing earlier items.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Open Picker again") { reopenPicker() }
                    .disabled(!isBusy)
                if store.googlePhotos.pickerHandoff == .nativeApp {
                    Button("Open Picker in Safari instead") { openPickerInBrowser() }
                        .disabled(!isBusy)
                        .font(.subheadline)
                }
                if let url = store.googlePhotos.pickerBrowserURL {
                    Button {
                        UIPasteboard.general.string = url.absoluteString
                    } label: {
                        Label("Copy Safari fallback link", systemImage: "doc.on.doc")
                    }
                    Text("If the browser tab keeps loading, copy this link and open it in Safari after signing in to the same Google account.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Cancel Google Photos selection", role: .cancel) { cancelPicker() }
            }
        case .syncing(let completed, let total): VStack(alignment: .leading) { Text("Saving \(completed) of \(total)…"); ProgressView(value: Double(completed), total: Double(max(1, total))) }
        case .retrying(let completed, let total): VStack(alignment: .leading) { Text("Retrying \(completed) of \(total) unavailable items…"); ProgressView(value: Double(completed), total: Double(max(1, total))) }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Button("Retry Google Photos selection") { retrySelection() }
                if let url = store.googlePhotos.pickerBrowserURL {
                    Button {
                        UIPasteboard.general.string = url.absoluteString
                    } label: {
                        Label("Copy Safari fallback link", systemImage: "doc.on.doc")
                    }
                    Text("The previous session may have expired; try again in Canvas to create a fresh link.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private func choosePhotos() {
        let title = albumName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = title.isEmpty ? "Google Photos" : title
        albumName = resolvedTitle
        pickerTask?.cancel()
        pickerTask = Task { @MainActor in
            await store.googlePhotos.syncAlbum(
                named: resolvedTitle,
                matchingWith: store.library,
                mirrorWith: store.googlePhotosMirror
            )
            if let summary = store.googlePhotos.lastImportSummary {
                selectImportedAlbum(summary.albumID)
            }
            pickerTask = nil
        }
    }

    private func selectImportedAlbum(_ id: String) {
        guard let album = store.googlePhotos.albumReferences.first(where: { $0.id == id }) else { return }
        var updated = store.settings
        if let index = updated.selectedAlbums.firstIndex(where: { $0.id == id }) {
            updated.selectedAlbums[index] = album
        } else {
            updated.selectedAlbums.append(album)
        }
        store.settingsStore.settings = updated
    }

    private func finish() {
        if isBusy { cancelPicker() }
        else { store.googlePhotos.discardPendingImport() }
        dismiss()
    }
    private func retrySelection() {
        store.googlePhotos.retryAfterError()
        choosePhotos()
    }
    private func retryFailedDownloads() {
        pickerTask?.cancel()
        pickerTask = Task { @MainActor in
            await store.googlePhotos.retryFailedDownloads(
                mirroringWith: store.googlePhotosMirror,
                photoLibrary: store.library
            )
            if let summary = store.googlePhotos.lastImportSummary, !summary.albumID.isEmpty {
                selectImportedAlbum(summary.albumID)
            }
            pickerTask = nil
        }
    }
    private func retryApplePhotosMirror(_ albumID: String) {
        pickerTask?.cancel()
        pickerTask = Task { @MainActor in
            await store.googlePhotos.retryApplePhotosMirror(
                albumID: albumID,
                with: store.googlePhotosMirror,
                photoLibrary: store.library
            )
            pickerTask = nil
        }
    }

    private func reconnectGooglePhotos() {
        pickerTask?.cancel()
        pickerTask = Task { @MainActor in
            await store.googlePhotos.connect()
            pickerTask = nil
        }
    }
    private func openPhotosSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
    private func cancelPicker() {
        pickerTask?.cancel()
        pickerTask = nil
        store.googlePhotos.cancelPicker()
    }
    private func reopenPicker() {
        Task { @MainActor in
            await store.googlePhotos.reopenPicker()
            // If the same session is reopened after a previous Safari sheet
            // was dismissed, pickerHandoff may remain `.browserFallback` and
            // SwiftUI will not emit an onChange event for the equal value.
            // Present the existing documented URL explicitly in that case so
            // “Open Picker again” always performs a visible action.
            if store.googlePhotos.pickerHandoff == .browserFallback,
               let url = store.googlePhotos.pickerBrowserURL {
                safariFallback = SafariFallbackRequest(url: url)
            }
        }
    }
    private func openPickerInBrowser() {
        if let url = store.googlePhotos.useBrowserFallback() {
            safariFallback = SafariFallbackRequest(url: url)
        }
    }
    private var isBusy: Bool { switch store.googlePhotos.state { case .connecting, .selecting, .syncing, .retrying: true; default: false } }
    private var isFailure: Bool { if case .failed = store.googlePhotos.state { return true }; return false }
}

private struct SafariFallbackRequest: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private struct SafariFallbackView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .close
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
