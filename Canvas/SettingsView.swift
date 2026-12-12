import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showAlbumPicker = false
    @State private var newPresetName = ""
    @State private var showPresetPrompt = false
    @State private var presetNameError: String?
    @State private var showAudioImporter = false
    @State private var audioImportInProgress = false
    @State private var audioImportError: String?
    @State private var ambientAPIKey = CanvasAmbientCredentialStore.loadAPIKey() ?? ""
    @State private var ambientStations: [CanvasAmbientDevice] = []
    @State private var ambientStationsLoading = false
    @State private var ambientStationsError: String?
    @State private var expandedOverlayGroups: Set<OverlaySettingsGroup> = [.visibility]
    @State private var path = NavigationPath()

    private enum OverlaySettingsGroup: String, Hashable {
        case visibility
        case placement
        case supportingText
        case clock
        case stroke
        case weather

        var title: String {
            switch self {
            case .visibility: "Visibility"
            case .placement: "Placement & Background"
            case .supportingText: "Supporting Text"
            case .clock: "Clock"
            case .stroke: "Stroke"
            case .weather: "Weather & Visibility"
            }
        }

    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                settingsLink("Albums & Filters", icon: "photo.on.rectangle", summary: "\(store.settings.selectedAlbums.count) selected") { Form { albumsFiltersSection } }
                settingsLink("Playback & Timing", icon: "play.circle", summary: store.settings.photoDuration.cleanSeconds) { Form { playbackSection; timingSection } }
                settingsLink("Transitions & Layout", icon: "rectangle.3.group", summary: store.settings.layout.title) { Form { transitionSection; layoutSection } }
                NavigationLink(value: "overlays") {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Clock & Overlays")
                            Text(store.settings.overlays.showTime ? "Clock shown" : "Clock hidden")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "clock").foregroundStyle(Color.accentColor) }
                }
                settingsLink("Schedule & Power", icon: "bolt", summary: store.settings.keepAwake ? "Keep awake" : "System managed") { Form { scheduleSection; powerSection } }
                settingsLink("Audio", icon: "speaker.wave.2", summary: store.settings.videoMuted ? "All playback muted" : "Playback audio on") { Form { audioSection } }
                settingsLink("Accessibility & Privacy", icon: "hand.raised", summary: store.settings.appearanceMode.title) { Form { accessibilitySection; privacySection } }
                settingsLink("Presets", icon: "slider.horizontal.2.square", summary: "\(store.settings.presets.count) saved") { Form { presetsSection } }
            }
            .navigationTitle("Canvas settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { _ in
                clockOverlaysPage
                    .navigationTitle("Clock & Overlays")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.fontWeight(.semibold) } }
            .sheet(isPresented: $showAlbumPicker) { AlbumPickerView(isOnboarding: false) }
            .sheet(isPresented: $showPresetPrompt) { presetSaveSheet }
            .fileImporter(isPresented: $showAudioImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
                importAudio(result)
            }
            .alert("Audio import incomplete", isPresented: Binding(
                get: { audioImportError != nil }, set: { if !$0 { audioImportError = nil } }
            )) { Button("OK", role: .cancel) { audioImportError = nil } } message: {
                Text(audioImportError ?? "")
            }
            .onChange(of: scenePhase) { _, phase in
                store.weather.setActive(phase == .active)
                if phase == .active, store.settings.overlays.showWeather {
                    store.weather.refreshAuthorization()
                }
            }
#if DEBUG
            .onAppear {
                if ProcessInfo.processInfo.arguments.contains("--canvas-ui-settings-overlays"), path.isEmpty {
                    expandedOverlayGroups = [.visibility, .weather]
                    path.append("overlays")
                }
            }
#endif
        }
    }

    private func settingsLink<Destination: View>(_ title: String, icon: String, summary: String, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination().navigationTitle(title).navigationBarTitleDisplayMode(.inline)) {
            Label {
                VStack(alignment: .leading, spacing: 3) { Text(title); Text(summary).font(.caption).foregroundStyle(.secondary) }
            } icon: { Image(systemName: icon).foregroundStyle(Color.accentColor) }
        }
    }

    /// Keeps the live composition visible while the controls below it scroll.
    /// The preview is intentionally outside the Form so it cannot scroll away
    /// during a long overlay-settings edit session.
    private var clockOverlaysPage: some View {
        VStack(spacing: 0) {
            ClockOverlayPreview()
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
                .zIndex(1)
            Divider()
            Form { overlaysSection }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .onAppear {
            ambientAPIKey = CanvasAmbientCredentialStore.loadAPIKey() ?? ""
            if store.settings.overlays.showWeather {
                store.weather.update(showWeather: true)
            }
            if store.settings.effectiveWeatherSource == .ambientStation {
                Task { @MainActor in await loadAmbientStations() }
            }
        }
        .onChange(of: store.settings.effectiveWeatherSource) { _, source in
            if source == .ambientStation {
                Task { @MainActor in await loadAmbientStations() }
            } else {
                ambientStations = []
                ambientStationsError = nil
            }
            if store.settings.overlays.showWeather {
                store.weather.update(showWeather: true)
            }
        }
    }

    private var albumsFiltersSection: some View {
        Section("Albums & Filters") {
            if let warning = store.library.selectionWarning(for: store.settings.selectedAlbums) {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Button { showAlbumPicker = true } label: { Label("Selected albums", systemImage: "rectangle.stack") ; Spacer(); Text("\(store.settings.selectedAlbums.count)").foregroundStyle(.secondary) }
            Toggle("Include photos", isOn: filterBinding(\.includePhotos))
            Toggle("Favorites only", isOn: binding(\.filters.favoritesOnly))
            Toggle("Include videos", isOn: binding(\.filters.includeVideos))
            Text("New setups leave screenshots and videos off so Recents does not surprise a first frame. Existing saved choices are kept.")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Include hidden items", isOn: binding(\.filters.includeHidden))
            Toggle("Include screenshots", isOn: filterBinding(\.includeScreenshots))
            Toggle("Include burst sequences", isOn: filterBinding(\.includeBursts))
            Toggle("Location-tagged only", isOn: filterBinding(\.locationTaggedOnly))
            if store.settings.filters.startDate != nil || store.settings.filters.endDate != nil {
                DatePicker("From", selection: optionalDateBinding(\.startDate, fallback: Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()), displayedComponents: .date)
                DatePicker("Through", selection: optionalDateBinding(\.endDate, fallback: Date()), displayedComponents: .date)
                Text("Includes both selected days. Photos without a capture date are excluded while a date range is active.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Clear date range", role: .destructive) { store.settingsStore.settings.filters.startDate = nil; store.settingsStore.settings.filters.endDate = nil }
            } else {
                Button { store.settingsStore.settings.filters.startDate = Calendar.current.date(byAdding: .year, value: -1, to: Date()); store.settingsStore.settings.filters.endDate = Date() } label: { Label("Add date range", systemImage: "calendar") }
            }
            Text("Screenshots appear only when included. Canvas checks for duplicates across Apple and Google Photos.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var playbackSection: some View {
        Section("Playback") {
            Picker("Queue", selection: binding(\.queueMode)) { ForEach(QueueMode.allCases) { Text($0.title).tag($0) } }
            Toggle("Animate Live Photos", isOn: binding(\.filters.animateLivePhotos))
                .accessibilityIdentifier("animate-live-photos")
            Text("When off, Live Photos stay in the slideshow as still images and use the Live Photo duration.")
                .font(.footnote).foregroundStyle(.secondary)
            if store.settings.queueMode == .shuffle {
                Text("Shuffle plays continuously in a new order each cycle. Unavailable photos stay eligible for later cycles.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Toggle("Repeat", isOn: binding(\.repeatEnabled))
                Toggle("Reshuffle each loop", isOn: binding(\.shuffleEachLoop))
            }
        }
    }

    @ViewBuilder private var timingSection: some View {
        Section("Timing") {
            DurationSlider(title: "Photo duration", value: binding(\.photoDuration), range: 1...3600)
            DurationSlider(title: "Live Photo duration", value: binding(\.livePhotoDuration), range: 1...3600)
            DurationSlider(title: "Video maximum", value: binding(\.videoDuration), range: 1...3600, allowsUnlimited: true)
            Toggle("Play full videos", isOn: binding(\.playFullVideo))
            if store.settings.filters.animateLivePhotos {
                Toggle("Loop Live Photos", isOn: binding(\.loopLivePhotos))
            }
            Toggle("Mute all playback audio", isOn: binding(\.videoMuted))
            if !store.settings.videoMuted {
                InlineSliderRow(
                    title: "Media volume",
                    value: binding(\.videoVolume),
                    range: 0...1,
                    step: 0.01,
                    valueText: { "\(Int(($0 * 100).rounded()))%" }
                )
            }
        }
        Section("Playback controls") {
            Toggle("Keep controls visible", isOn: binding(\.overlays.alwaysVisible))
            if !store.settings.overlays.alwaysVisible {
                InlineSliderRow(title: "Hide controls after", value: binding(\.controlAutoHide),
                                range: 1...30, valueText: { $0.cleanSeconds })
            }
            Text("Tap the frame to show controls. Touch and hold to unlock.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
    private var transitionSection: some View {
        Section("Transitions") {
            Picker("Style", selection: binding(\.transition)) { ForEach(TransitionStyle.allCases) { Text($0.title).tag($0) } }
            InlineSliderRow(
                title: "Transition duration",
                value: binding(\.transitionDuration),
                range: 0...5,
                step: 0.1,
                valueText: { String(format: "%.1f sec", $0) }
            )
            Toggle("Random style", isOn: binding(\.randomTransitions))
            TransitionSample(settings: store.settings)
            Text("Automatic playback uses this transition. Swipes move the whole slide in the direction you drag. Reduce Motion softens movement.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
    private var layoutSection: some View {
        Section("Layout") {
            Picker("Layout", selection: binding(\.layout)) { ForEach(LayoutStyle.allCases) { Text($0.title).tag($0) } }
            Picker("Image framing", selection: Binding(
                get: { store.settings.effectiveFramingMode },
                set: { value in store.settingsStore.update { $0.framingMode = value } }
            )) {
                ForEach(MediaFramingMode.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityHint("Fit with border preserves the entire original image; Fill / zoom may crop to fill the tile.")
            if [.automatic, .pairHorizontal, .portraitPair].contains(store.settings.layout) {
                Text("In landscape, portraits appear together at full height. Wider portraits may be trimmed at the sides, even with Fit selected.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Blurred background", isOn: binding(\.blurBackground))
            InlineSliderRow(
                title: "Spacing",
                value: binding(\.spacing),
                range: 0...40,
                valueText: { "\(Int($0.rounded())) pt" }
            )
            InlineSliderRow(
                title: "Corners",
                value: binding(\.cornerRadius),
                range: 0...48,
                valueText: { "\(Int($0.rounded())) pt" }
            )
        }
    }
    private var overlaysSection: some View {
        Section("Overlays") {
            DisclosureGroup(isExpanded: overlayGroupBinding(.visibility)) {
                Toggle("Time", isOn: binding(\.overlays.showTime))
                Toggle("Date", isOn: binding(\.overlays.showDate))
                Toggle("Weekday", isOn: binding(\.overlays.showWeekday))
                Toggle("Capture date", isOn: binding(\.overlays.showCaptureDate))
                Toggle("Album", isOn: binding(\.overlays.showAlbum))
                Toggle("Item count", isOn: binding(\.overlays.showItemCount))
                Toggle("Battery", isOn: binding(\.overlays.showBattery))
                Toggle("Location", isOn: binding(\.overlays.showLocation))
                Toggle("Coordinates", isOn: optionalOverlayBinding(\.showCoordinates, default: false))
                Toggle("Photo caption", isOn: binding(\.overlays.showCaption))
                Toggle("Filename", isOn: optionalOverlayBinding(\.showFilename, default: false))
                Text("Caption and location use text stored in the photo file on this device. Canvas does not reverse-geocode coordinates over the network. Filename and coordinates stay off unless you choose them.")
                    .font(.footnote).foregroundStyle(.secondary)
            } label: {
                Text(OverlaySettingsGroup.visibility.title)
            }

            DisclosureGroup(isExpanded: overlayGroupBinding(.placement)) {
                Picker("Capture date badge", selection: optionalOverlayBinding(\.captureDateStyle, default: .darkBadgeLightText)) {
                    ForEach(CaptureDateBadgeStyle.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityHint("Use one consistent badge and text treatment for every capture date.")
                Picker("Date format", selection: optionalOverlayBinding(\.dateFormat, default: .long)) {
                    ForEach(OverlayDateFormat.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityHint("Choose how the current date appears in the overlay.")
                Picker("Landscape default", selection: binding(\.overlays.position)) {
                    ForEach(OverlayPosition.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                Text("To move whole blocks, open the slideshow and tap Edit Layout. Portrait and landscape layouts are saved separately.")
                    .font(.footnote).foregroundStyle(.secondary)
                InlineSliderRow(
                    title: "Overlay opacity (background)",
                    value: binding(\.overlays.opacity),
                    range: 0...1,
                    step: 0.01,
                    valueText: { "\(Int(($0 * 100).rounded()))%" }
                )
                InlineSliderRow(
                    title: "Glass effect",
                    value: optionalOverlayBinding(\.backgroundTransparency, default: OverlayBackgroundPolicy.defaultTransparency),
                    range: 0...1,
                    step: 0.01,
                    valueText: { "\(Int(($0 * 100).rounded()))%" }
                )
            } label: {
                Text(OverlaySettingsGroup.placement.title)
            }

            DisclosureGroup(isExpanded: overlayGroupBinding(.supportingText)) {
                InlineSliderRow(
                    title: "Text size",
                    value: binding(\.overlays.fontSize),
                    range: 12...48,
                    valueText: { "\(Int($0.rounded())) pt" }
                )
                Picker("Text weight", selection: optionalOverlayBinding(\.textWeight, default: .regular)) {
                    ForEach(ClockWeight.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                Text(OverlaySettingsGroup.supportingText.title)
            }

            DisclosureGroup(isExpanded: overlayGroupBinding(.clock)) {
                Picker("Clock weight", selection: optionalOverlayBinding(\.clockWeight, default: .semibold)) {
                    ForEach(ClockWeight.allCases) { Text($0.title).tag($0) }
                }
                Picker("Clock width", selection: optionalOverlayBinding(\.clockWidth, default: .standard)) {
                    ForEach(ClockWidth.allCases) { Text($0.title).tag($0) }
                }
                Picker("Clock style", selection: optionalOverlayBinding(\.clockStyle, default: .digital)) {
                    ForEach(ClockStyle.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityHint("Choose a digital or analog clock face")
                if (store.settings.overlays.clockStyle ?? .digital) == .analog {
                    Picker("Analog clock face", selection: optionalOverlayBinding(\.analogClockFace, default: .arabic)) {
                        ForEach(AnalogClockFace.allCases) { Text($0.title).tag($0) }
                    }
                    .accessibilityHint("Choose Arabic numerals, Roman numerals, or dash markers")
                }
                InlineSliderRow(
                    title: "Clock size",
                    value: optionalOverlayBinding(\.clockSize, default: 72),
                    range: 28...180,
                    valueText: { "\(Int($0.rounded())) pt" }
                )
                InlineSliderRow(
                    title: "Clock opacity",
                    value: optionalOverlayBinding(\.clockOpacity, default: 0.95),
                    range: 0.2...1,
                    step: 0.01,
                    valueText: { "\(Int(($0 * 100).rounded()))%" }
                )
                Picker("Clock font", selection: optionalOverlayBinding(\.clockFont, default: .system)) {
                    ForEach(ClockFont.allCases) { Text($0.title).tag($0) }
                }
                Picker("Clock color", selection: optionalOverlayBinding(\.clockColor, default: .white)) {
                    ForEach(ClockColor.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                Text(OverlaySettingsGroup.clock.title)
            }

            DisclosureGroup(isExpanded: overlayGroupBinding(.stroke)) {
                Toggle(
                    "Clock stroke",
                    isOn: optionalOverlayBinding(
                        \.clockStrokeEnabled,
                        default: store.settings.overlays.effectiveClockStrokeEnabled
                    )
                )
                .accessibilityIdentifier("clock-stroke-toggle")
                if store.settings.overlays.effectiveClockStrokeEnabled {
                    Picker(
                        "Clock stroke color",
                        selection: optionalOverlayBinding(
                            \.clockStrokeColor,
                            default: store.settings.overlays.effectiveClockStrokeColor
                        )
                    ) {
                        ForEach(ClockColor.allCases) { Text($0.title).tag($0) }
                    }
                    InlineSliderRow(
                        title: "Clock stroke thickness",
                        value: optionalOverlayBinding(
                            \.clockStrokeWidth,
                            default: store.settings.overlays.effectiveClockStrokeWidth
                        ),
                        range: OverlayTextStrokePolicy.minimumWidth...OverlayTextStrokePolicy.maximumWidth,
                        step: 0.5,
                        valueText: { String(format: "%.1f pt", $0) }
                    )
                }
                Toggle("Text stroke", isOn: optionalOverlayBinding(\.textStrokeEnabled, default: false))
                    .accessibilityIdentifier("text-stroke-toggle")
                if store.settings.overlays.textStrokeEnabled ?? false {
                    Picker("Stroke color", selection: optionalOverlayBinding(\.textStrokeColor, default: .black)) {
                        ForEach(ClockColor.allCases) { Text($0.title).tag($0) }
                    }
                    InlineSliderRow(
                        title: "Stroke thickness",
                        value: optionalOverlayBinding(\.textStrokeWidth, default: OverlayTextStrokePolicy.defaultWidth),
                        range: OverlayTextStrokePolicy.minimumWidth...OverlayTextStrokePolicy.maximumWidth,
                        step: 0.5,
                        valueText: { String(format: "%.1f pt", $0) }
                    )
                }
            } label: {
                Text(OverlaySettingsGroup.stroke.title)
            }

            DisclosureGroup(isExpanded: overlayGroupBinding(.weather)) {
                Toggle("Current weather (opt-in)", isOn: binding(\.overlays.showWeather))
                if store.settings.overlays.showWeather {
                    if store.settings.effectiveAmbientDeviceMAC != nil {
                        LabeledContent("Weather source", value: "Ambient station")
                    } else {
                        Picker("Weather source", selection: weatherSourceBinding) {
                            ForEach(CanvasWeatherSource.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    if store.settings.effectiveWeatherSource == .ambientStation {
                        VStack(alignment: .leading, spacing: 8) {
                            SecureField("Ambient personal API key", text: $ambientAPIKey)
                                .textContentType(.password)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .accessibilityIdentifier("ambient-api-key-field")
                            if ambientStationsLoading {
                                ProgressView("Finding your stations…")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if !ambientStations.isEmpty {
                                Picker("Station", selection: ambientStationBinding) {
                                    ForEach(Array(ambientStations.enumerated()), id: \.element.macAddress) { index, station in
                                        Text(ambientStationLabel(station, index: index))
                                            .tag(station.macAddress)
                                    }
                                }
                                if ambientStations.count > 1 {
                                    Text("Choose which Ambient station supplies Canvas. You can change this anytime.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text("ClimateIQ supplies its shared Ambient application key through the existing secure proxy. Canvas stores only your personal key in Keychain. Save your key to load the stations linked to your Ambient account.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if let ambientStationsError {
                                Text(ambientStationsError)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                            }
                            HStack {
                                Button("Save & find stations") { saveAmbientConnection() }
                                    .buttonStyle(.borderedProminent)
                                    .accessibilityIdentifier("save-ambient-connection")
                                if CanvasAmbientCredentialStore.loadAPIKey() != nil || store.settings.effectiveAmbientDeviceMAC != nil {
                                    Button("Disconnect station", role: .destructive) {
                                        ambientAPIKey = ""
                                        CanvasAmbientCredentialStore.clearAPIKey()
                                        ambientStations = []
                                        ambientStationsError = nil
                                        store.settingsStore.update {
                                            $0.ambientDeviceMAC = nil
                                            $0.weatherSource = .weatherKit
                                        }
                                        CanvasWeatherConfiguration.clearDiscoveredAmbientDevice()
                                        store.weather.update(showWeather: true)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    weatherStatusRow
                    Text("A connected Ambient station supplies the weather. Apple Weather is used only when no station is connected. Air quality is measured near this device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Toggle(
                        "Condition & temperature",
                        isOn: optionalOverlayBinding(\.weatherShowConditions, default: true)
                    )
                    .accessibilityIdentifier("weather-condition-toggle")
                    Toggle(
                        "Air quality index",
                        isOn: optionalOverlayBinding(\.weatherShowAirQuality, default: true)
                    )
                    .accessibilityLabel("Air quality index")
                    .accessibilityIdentifier("weather-air-quality-toggle")
                    Toggle("Feels like", isOn: optionalOverlayBinding(\.weatherShowFeelsLike, default: false))
                    Toggle("Humidity", isOn: optionalOverlayBinding(\.weatherShowHumidity, default: false))
                    Toggle("Wind", isOn: optionalOverlayBinding(\.weatherShowWind, default: false))
                    Toggle("UV index", isOn: optionalOverlayBinding(\.weatherShowUVIndex, default: false))
                    Toggle("Dew point", isOn: optionalOverlayBinding(\.weatherShowDewPoint, default: false))
                    Toggle(
                        "Right-side weather scale",
                        isOn: optionalOverlayBinding(\.weatherShowDewPointScale, default: false)
                    )
                    .accessibilityIdentifier("weather-scale-toggle")
                    .accessibilityHint("Show one weather scale on the right edge of the canvas.")
                    if store.settings.overlays.effectiveWeatherShowDewPointScale {
                        Picker("Scale reading", selection: optionalOverlayBinding(\.weatherScaleMetric, default: store.settings.overlays.effectiveWeatherScaleMetric)) {
                            ForEach(WeatherScaleMetric.allCases) { metric in
                                Text(metric.title).tag(metric)
                            }
                        }
                        .accessibilityIdentifier("weather-scale-metric")
                        .accessibilityValue(store.settings.overlays.effectiveWeatherScaleMetric.title)
                    }
                    Text("Choose dew point, temperature, or feels like. The scale stays hidden when that reading is unavailable. Precipitation stays with the weather details.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if store.settings.effectiveWeatherSource == .ambientStation {
                        Toggle("Pressure", isOn: optionalOverlayBinding(\.weatherShowPressure, default: false))
                        Toggle("Rain rate", isOn: optionalOverlayBinding(\.weatherShowRainRate, default: false))
                        Toggle("Solar radiation", isOn: optionalOverlayBinding(\.weatherShowSolarRadiation, default: false))
                        Toggle("Rain today", isOn: optionalOverlayBinding(\.weatherShowRainToday, default: false))
                    }
                    Toggle("Precipitation chance", isOn: optionalOverlayBinding(\.weatherShowPrecipitationChance, default: false))
                    Toggle("Today's high & low", isOn: optionalOverlayBinding(\.weatherShowDailyHighLow, default: false))
                    Toggle("Sunrise & sunset", isOn: optionalOverlayBinding(\.weatherShowSunriseSunset, default: false))
                    Toggle("Next-hour outlook", isOn: optionalOverlayBinding(\.weatherShowNextHour, default: false))
                    InlineSliderRow(
                        title: "Weather size",
                        value: optionalOverlayBinding(
                            \.weatherSize,
                            default: store.settings.overlays.effectiveWeatherSize
                        ),
                        range: 12...48,
                        valueText: { "\(Int($0.rounded())) pt" }
                    )
                    .accessibilityHint("Adjust weather independently from the clock and date text.")
                    WeatherDataAttributionView(
                        weatherDestination: store.weather.attributionURL,
                        weatherSource: store.settings.effectiveWeatherSource,
                        showsAirQuality: store.settings.overlays.effectiveWeatherShowAirQuality
                    )
                }

            } label: {
                Text(OverlaySettingsGroup.weather.title)
            }
        }
    }

    private func overlayGroupBinding(_ group: OverlaySettingsGroup) -> Binding<Bool> {
        Binding(
            get: { expandedOverlayGroups.contains(group) },
            set: { isExpanded in
                if isExpanded {
                    expandedOverlayGroups.insert(group)
                } else {
                    expandedOverlayGroups.remove(group)
                }
            }
        )
    }

    private var weatherStatusRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(store.weather.status.title, systemImage: store.weather.status.systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(store.weather.status == .live ? .green : .secondary)
                .accessibilityLabel("Weather status: \(store.weather.status.title)")
                .accessibilityIdentifier("canvas.weather.status")
            Text(store.weather.status.message)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let snapshot = store.weather.snapshot {
                if let freshness = CanvasWeatherFreshnessPolicy.label(
                    snapshot: snapshot, source: store.settings.effectiveWeatherSource,
                    status: store.weather.status, at: Date()
                ) {
                    Text(freshness).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("canvas.weather.freshness")
                }
                HStack(spacing: 8) {
                    WeatherConditionGlyph(symbolName: snapshot.symbolName, diameter: 30)
                    Text(snapshot.displayText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if store.weather.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading current weather")
            }
            switch store.weather.status {
            case .needsLocationPermission:
                Button("Allow Location") { store.weather.update(showWeather: true) }
                    .buttonStyle(.bordered)
            case .locationDenied, .locationRestricted:
                Button("Open Location Settings") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
                .buttonStyle(.bordered)
            case .networkUnavailable, .serviceUnavailable, .authorizationUnavailable, .entitlementMissing, .locationUnavailable, .ambientUnavailable:
                Button("Retry weather") { store.weather.update(showWeather: true) }
                    .buttonStyle(.bordered)
            case .disabled, .requestingLocation, .locating, .fetching, .live, .ambientConfigurationMissing:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
    private var scheduleSection: some View {
        Section("Schedule") {
            Label("Schedules are local and evaluated while Canvas is active.", systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            NavigationLink("Manage schedules") { ScheduleView() }
        }
    }
    private var powerSection: some View {
        Section("Power & Display") {
            Toggle("Keep awake while playing", isOn: binding(\.keepAwake))
            Toggle(
                "Resume last frame when Canvas opens",
                isOn: Binding(
                    get: {
                        store.settings.effectiveResumeFrameOnOpen(
                            device: FrameResumePolicy.deviceKind(UIDevice.current.userInterfaceIdiom)
                        )
                    },
                    set: { enabled in
                        store.settingsStore.update { $0.resumeFrameOnOpen = enabled }
                    }
                )
            )
            .accessibilityIdentifier("resume-frame-on-open-toggle")
            Text("On iPad this starts on so a docked frame can return to the same slideshow. Closing Home always returns here. Canvas will not reopen an empty or blocked library.")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Charging-only operation", isOn: binding(\.chargingOnly))
            Stepper("Stop below \(store.settings.lowBatteryStop)%", value: binding(\.lowBatteryStop), in: 0...50)
            Toggle(
                "Automatic night dimming",
                isOn: optionalSettingsBinding(\.automaticNightDimmingEnabled, default: true)
            )
            .accessibilityIdentifier("automatic-night-dimming-toggle")
            if store.settings.effectiveAutomaticNightDimmingEnabled {
                DatePicker(
                    "Dim from",
                    selection: minutesBinding(\.nightDimmingStartMinutes, default: 22 * 60),
                    displayedComponents: .hourAndMinute
                )
                DatePicker(
                    "Return to normal",
                    selection: minutesBinding(\.nightDimmingStopMinutes, default: 7 * 60),
                    displayedComponents: .hourAndMinute
                )
                Text("While a Canvas frame is open, the picture and overlays use a low-light treatment during these hours and return to normal automatically. Device brightness and other apps are not changed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
    private var audioSection: some View {
        Section("Audio") {
            Picker("Background audio", selection: binding(\.backgroundAudio)) { ForEach(BackgroundAudioMode.allCases) { Text($0.title).tag($0) } }
            if store.settings.backgroundAudio == .localFiles {
                Button { showAudioImporter = true } label: { Label("Add local audio", systemImage: "plus.circle") }
                    .disabled(audioImportInProgress)
                if audioImportInProgress { ProgressView("Importing audio…") }
                Text("\(store.settings.audioFileURLs.count) file\(store.settings.audioFileURLs.count == 1 ? "" : "s") added").font(.footnote).foregroundStyle(.secondary)
                InlineSliderRow(
                    title: "Audio volume",
                    value: binding(\.audioVolume),
                    range: 0...1,
                    step: 0.01,
                    valueText: { "\(Int(($0 * 100).rounded()))%" }
                )
                Toggle("Shuffle", isOn: binding(\.audioShuffle))
                Toggle("Repeat", isOn: binding(\.audioRepeat))
            }
            Text("Apple Music playback is not enabled because iOS media-library access and subscription policy require a separate user-authorized integration. Local audio works without a subscription.").font(.footnote).foregroundStyle(.secondary)
        }
    }
    private var accessibilitySection: some View {
        Section("Accessibility") {
            Toggle("Lock controls in slideshow", isOn: binding(\.lockControls))
            Picker("Appearance", selection: binding(\.appearanceMode)) { ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) } }
            Text("Canvas follows Dynamic Type, VoiceOver, and Reduce Motion. While a slideshow is open, a hardware keyboard can use Left/Right to skip, Space to pause, Escape to close, and Command-E to exclude. Pointer clicks use the on-screen buttons. Locking controls disables those shortcuts.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
    private var presetsSection: some View {
        Section("Presets") {
            if store.settings.presets.isEmpty { Text("Save complete setups for different rooms or seasons.").font(.footnote).foregroundStyle(.secondary) }
            ForEach(store.settings.presets) { preset in
                HStack {
                    Text(preset.name)
                    Spacer()
                    Button {
                        store.settingsStore.settings = PresetApplication.settings(for: preset, preserving: store.settings.presets)
                    } label: {
                        Image(systemName: "arrow.down.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Apply \(preset.name)")
                    Button(role: .destructive) { store.settingsStore.settings.presets.removeAll { $0.id == preset.id } } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                }
            }
            Button {
                store.settingsStore.update { settings in
                    settings = ShelfFrameSetup.applying(to: settings)
                    if case .success(let presets) = ShelfFrameSetup.savingPreset(from: settings) {
                        settings.presets = presets
                    }
                }
                store.weather.update(showWeather: true)
            } label: {
                Label("Use shelf frame setup", systemImage: "display")
            }
            .accessibilityIdentifier("apply-shelf-frame")
            Text("Turns on clock, weather, and keep-awake using your current albums. Weather asks for location if it is not already allowed. Existing installs are unchanged until you choose this.")
                .font(.footnote).foregroundStyle(.secondary)
            Button {
                newPresetName = ""
                presetNameError = nil
                showPresetPrompt = true
            } label: {
                Label("Save current setup", systemImage: "plus")
            }
            .accessibilityIdentifier("save-current-setup")
        }
    }
    private var privacySection: some View {
        Section("Storage & Privacy") {
            Label("Private by default", systemImage: "lock.shield.fill")
            Text("Canvas stores preferences and exclusions locally. The included Landscapes, Cityscapes, and Abstract albums are bundled with the app and never leave this device. Google Photos access is opt-in; selected files are downloaded to this device for reliable playback and OAuth tokens stay in Keychain. With Full Photos access, Canvas makes non-destructive Apple Photos copies only in a verified Canvas-owned album; those assets also appear in All Photos. Canvas never adopts an unverified same-title album, deletes Apple Photos assets, or deletes Apple Photos albums. WeatherKit sends location to Apple for current conditions; Ambient sends your personal API key and station identifier to ClimateIQ's secure proxy, while the shared application key stays server-side. AQI sends an approximate location to ClimateIQ so it can select the nearest preliminary AirNow monitoring site. Canvas has no analytics, ads, or tracking.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var presetSaveSheet: some View {
        NavigationStack {
            Form {
                Section("Preset name") {
                    TextField("Name", text: $newPresetName)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("preset-name-field")
                    if let presetNameError {
                        Text(presetNameError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("preset-name-error")
                    }
                }
            }
            .navigationTitle("Save preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showPresetPrompt = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { savePreset() }
                        .accessibilityIdentifier("confirm-save-preset")
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func savePreset() {
        var snapshot = store.settings
        snapshot.presets = []
        switch PresetSavePolicy.append(name: newPresetName, snapshot: snapshot, to: store.settings.presets) {
        case .success(let presets):
            store.settingsStore.update { $0.presets = presets }
            presetNameError = nil
            showPresetPrompt = false
        case .failure(.emptyName):
            presetNameError = "Enter a name for this preset."
        case .failure(.duplicateName):
            presetNameError = "A preset with this name already exists."
        }
    }
    private func importAudio(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else {
            if case .failure(let error) = result { audioImportError = error.localizedDescription }
            return
        }
        guard !audioImportInProgress else { return }
        audioImportInProgress = true
        Task { @MainActor in
            let imported = await Task.detached(priority: .userInitiated) {
                CanvasAudioFileStore().importFiles(urls)
            }.value
            store.settingsStore.update { $0.audioFileURLs.append(contentsOf: imported.references) }
            audioImportInProgress = false
            if !imported.failedFilenames.isEmpty {
                audioImportError = "Couldn’t import: " + imported.failedFilenames.joined(separator: ", ") + ". Existing tracks were kept. Try a readable audio file."
            }
        }
    }

    private var weatherSourceBinding: Binding<CanvasWeatherSource> {
        Binding(
            get: { store.settings.effectiveWeatherSource },
            set: { value in
                store.settingsStore.update { $0.weatherSource = value }
            }
        )
    }

    private var ambientStationBinding: Binding<String> {
        Binding(
            get: { store.settings.effectiveAmbientDeviceMAC ?? ambientStations.first?.macAddress ?? "" },
            set: { value in
                store.settingsStore.update { $0.ambientDeviceMAC = value.isEmpty ? nil : value }
                CanvasWeatherConfiguration.clearDiscoveredAmbientDevice()
                if store.settings.overlays.showWeather {
                    store.weather.update(showWeather: true)
                }
            }
        )
    }

    private func ambientStationLabel(_ station: CanvasAmbientDevice, index: Int) -> String {
        station.displayName == "Ambient station" ? "Ambient station \(index + 1)" : station.displayName
    }

    private func saveAmbientConnection() {
        CanvasAmbientCredentialStore.saveAPIKey(ambientAPIKey)
        store.settingsStore.update {
            $0.ambientDeviceMAC = nil
            $0.weatherSource = .ambientStation
        }
        CanvasWeatherConfiguration.clearDiscoveredAmbientDevice()
        ambientStations = []
        ambientStationsError = nil
        Task { @MainActor in
            await loadAmbientStations()
            store.weather.update(showWeather: store.settings.overlays.showWeather)
        }
    }

    @MainActor
    private func loadAmbientStations() async {
        guard store.settings.effectiveWeatherSource == .ambientStation else { return }
        let key = ambientAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            ambientStations = []
            ambientStationsError = nil
            ambientStationsLoading = false
            return
        }

        ambientStationsLoading = true
        ambientStationsError = nil
        defer { ambientStationsLoading = false }
        do {
            let devices = try await AmbientWeatherCanvasProvider(apiKey: key).availableDevices()
            guard !Task.isCancelled else { return }
            ambientStations = devices
            let current = store.settings.effectiveAmbientDeviceMAC
            let selected = current.flatMap { current in devices.contains(where: { $0.macAddress == current }) ? current : nil }
                ?? devices.first?.macAddress
            if selected != current {
                store.settingsStore.update { $0.ambientDeviceMAC = selected }
                CanvasWeatherConfiguration.clearDiscoveredAmbientDevice()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            ambientStations = []
            ambientStationsError = "Couldn’t load your stations. Check the key and try again."
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<CanvasSettings, T>) -> Binding<T> {
        Binding(
            get: { store.settings[keyPath: keyPath] },
            set: { value in
                store.settingsStore.update { $0[keyPath: keyPath] = value }
            }
        )
    }

    private func filterBinding<T>(_ keyPath: WritableKeyPath<CanvasFilters, T>) -> Binding<T> {
        Binding(
            get: { store.settings.filters[keyPath: keyPath] },
            set: { value in
                store.settingsStore.update { $0.filters[keyPath: keyPath] = value }
            }
        )
    }

    private func optionalDateBinding(_ keyPath: WritableKeyPath<CanvasFilters, Date?>, fallback: Date) -> Binding<Date> {
        Binding(
            get: { store.settings.filters[keyPath: keyPath] ?? fallback },
            set: { value in
                store.settingsStore.update { $0.filters[keyPath: keyPath] = Calendar.current.startOfDay(for: value) }
            }
        )
    }

    private func optionalOverlayBinding<T>(_ keyPath: WritableKeyPath<OverlaySettings, T?>, default defaultValue: T) -> Binding<T> {
        Binding(
            get: { store.settings.overlays[keyPath: keyPath] ?? defaultValue },
            set: { value in
                store.settingsStore.update { $0.overlays[keyPath: keyPath] = value }
            }
        )
    }

    private func optionalSettingsBinding<T>(_ keyPath: WritableKeyPath<CanvasSettings, T?>, default defaultValue: T) -> Binding<T> {
        Binding(
            get: { store.settings[keyPath: keyPath] ?? defaultValue },
            set: { value in
                store.settingsStore.update { $0[keyPath: keyPath] = value }
            }
        )
    }

    private func minutesBinding(_ keyPath: WritableKeyPath<CanvasSettings, Int?>, default defaultValue: Int) -> Binding<Date> {
        Binding(
            get: {
                let minutes = store.settings[keyPath: keyPath] ?? defaultValue
                return Calendar.current.date(
                    bySettingHour: minutes / 60,
                    minute: minutes % 60,
                    second: 0,
                    of: Date()
                ) ?? Date()
            },
            set: { value in
                let components = Calendar.current.dateComponents([.hour, .minute], from: value)
                let minutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
                store.settingsStore.update { $0[keyPath: keyPath] = minutes }
            }
        )
    }
}

/// Shows the same overlay controls over a representative selected Canvas
/// image. It observes AppStore settings directly, so slider drags, toggles,
/// pickers, and weather/cache updates are visible before leaving Settings.
private struct ClockOverlayPreview: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var previewImages: [UIImage] = []
    @State private var previewItems: [CanvasMediaItem] = []
    @Environment(\.canvasWindowSize) private var windowSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Live preview", systemImage: "eye")
                .font(.subheadline.weight(.semibold))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                GeometryReader { proxy in
                    let canvasSize = OverlayPreviewGeometry.normalizedCanvasSize(
                        screenSize: windowSize
                    )
                    let scale = OverlayPreviewGeometry.scale(containerSize: proxy.size, canvasSize: canvasSize)
                    ZStack {
                        ZStack {
                            if !previewImages.isEmpty {
                                LayoutCanvas(
                                    images: previewImages,
                                    style: store.settings.layout,
                                    fit: store.settings.effectiveFramingMode.preservesEntireImage,
                                    background: MediaBackdropView.neutralFallback,
                                    blurredBackground: store.settings.blurBackground,
                                    spacing: CGFloat(store.settings.spacing),
                                    cornerRadius: 18,
                                    captureDates: previewItems.map(\.creationDate),
                                    showCaptureDates: store.settings.overlays.showCaptureDate,
                                    captureDateStyle: store.settings.overlays.captureDateStyle ?? .darkBadgeLightText,
                                    framingMode: store.settings.effectiveFramingMode,
                                    overlaySettings: store.settings.overlays
                                )
                            } else {
                                MediaBackdropView(images: [], mode: .neutral, fallback: MediaBackdropView.neutralFallback)
                                VStack(spacing: 8) {
                                    Image(systemName: "photo.on.rectangle")
                                        .font(.title2)
                                    Text("Choose an album to preview its media")
                                        .font(.caption)
                                }
                                .foregroundStyle(.white.opacity(0.75))
                            }
                            previewOverlay(date: StoreCaptureClock.date, size: canvasSize)
                        }
                        .frame(width: canvasSize.width, height: canvasSize.height)
                        .scaleEffect(scale)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .clipped()
                }
                .frame(height: min(horizontalSizeClass == .compact ? 168 : 230, max(84, windowSize.height * 0.26)))
            }
            Text("Changes are saved automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live clock and overlay preview")
        .task(id: previewKey) { await loadPreviewImage() }
        .onChange(of: store.settings.overlays.showWeather) { _, enabled in
            store.weather.update(showWeather: enabled)
        }
    }

    private var previewKey: String {
        let albums = store.settings.selectedAlbums.map(\.id).joined(separator: "|")
        let google = store.googlePhotos.albums.map { "\($0.id):\($0.updatedAt.timeIntervalSince1970)" }.joined(separator: "|")
        return "\(albums)#\(store.library.libraryRevision)#\(google)"
    }

    @MainActor
    private func loadPreviewImage() async {
        previewImages = []
        previewItems = []
        let apple = store.library.mediaItems(for: store.settings.selectedAlbums, filters: store.settings.filters)
        let google = store.googlePhotos.items(for: store.settings.selectedAlbums, filters: store.settings.filters)
        let bundled = BundledPhotoLibrary.items(for: store.settings.selectedAlbums, filters: store.settings.filters)
        let items = MediaIdentityMatcher.deduplicated(apple + google + bundled)
        let candidates = HomePreviewSelection.representativeItems(from: items, limit: 2, seed: 0, albumID: "clock-preview")
        for item in candidates {
            guard !Task.isCancelled else { return }
            if let image = await store.loader.image(for: item, service: store.library, size: CGSize(width: 1400, height: 1000)) {
                previewItems.append(item)
                previewImages.append(image)
            }
        }
    }

    @ViewBuilder
    private func previewOverlay(date: Date, size: CGSize) -> some View {
        if size.height > size.width || store.settings.overlays.layouts?.layout(portrait: size.height > size.width) != nil {
            movablePreviewOverlay(date: date, size: size)
        } else {
        let settings = store.settings.overlays
        let opacity = OverlayOpacityPolicy.values(backgroundOpacity: settings.opacity, clockOpacity: settings.clockOpacity)
        let items = OverlayStackOrder.items(
            position: settings.position,
            showTime: settings.showTime,
            showDate: settings.showDate,
            showAlbum: settings.showAlbum,
            showWeekday: settings.showWeekday,
            showLocation: false,
            showCaption: false,
            showItemCount: settings.showItemCount,
            showBattery: settings.showBattery,
            showWeather: settings.showWeather
        )
        let pairsClockAndWeather = WeatherClockLayoutPolicy.pairsClockAndWeather(
            showTime: settings.showTime,
            showWeather: settings.showWeather
        )
        ZStack {
            if !items.isEmpty {
                Group {
                    if pairsClockAndWeather {
                        previewClockAndWeatherRow(items: items, date: date, settings: settings, textOpacity: opacity.text, canvasSize: size)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(items) { item in
                                previewOverlayItem(item, date: date, settings: settings, textOpacity: opacity.text)
                            }
                        }
                    }
                }
                .foregroundStyle(.white.opacity(opacity.text))
                .padding(14)
                .background {
                    OverlayMaterial.ultraThin.backgroundView(
                        cornerRadius: 14,
                        opacity: opacity.background,
                        transparency: settings.backgroundTransparency ?? OverlayBackgroundPolicy.defaultTransparency
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(for: settings.position))
                // Match PlayerView.overlay(in:) exactly; the whole simulated
                // canvas is then uniformly scaled into this preview card.
                .padding(24)
            } else if settings.showCaptureDate {
                if previewImages.isEmpty {
                    Text("Choose media to preview capture dates")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(for: settings.position))
                        .padding(24)
                } else {
                    Color.clear
                }
            } else {
                Text("Enable an overlay to preview it here")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        }
        }
    }

    private func movablePreviewOverlay(date: Date, size: CGSize) -> some View {
        let settings = store.settings.overlays
        let opacity = OverlayOpacityPolicy.values(backgroundOpacity: settings.opacity, clockOpacity: settings.clockOpacity)
        let items = OverlayStackOrder.items(position: settings.position, showTime: settings.showTime,
            showDate: settings.showDate, showAlbum: settings.showAlbum, showWeekday: settings.showWeekday,
            showLocation: false, showCaption: false, showItemCount: settings.showItemCount,
            showBattery: settings.showBattery, showWeather: false)
        let blocks: [OverlayBlock] = (items.isEmpty ? [] : [.clock]) + (settings.showWeather ? [.weather] : [])
            + (settings.effectiveWeatherShowDewPointScale && settings.effectiveWeatherScaleMetric.fahrenheit(in: store.weather.snapshot) != nil ? [.scale] : [])
        return MovableOverlayCanvas(size: size, insets: EdgeInsets(), blocks: blocks,
            layouts: settings.layouts ?? OverlayLayouts(), legacyPosition: settings.position,
            editing: false, selected: .constant(.clock), onPlace: { _, _ in }, onResolve: { _ in }) { block, trailing in
                Group {
                    if block == .scale {
                        WeatherScaleView(metric: settings.effectiveWeatherScaleMetric, snapshot: store.weather.snapshot, textOpacity: opacity.text)
                            .frame(height: DewPointScalePolicy.displayHeight(forCanvasHeight: size.height))
                    } else {
                        Group {
                            if block == .clock {
                                VStack(alignment: trailing ? .trailing : .leading, spacing: 3) {
                                    ForEach(items) { item in previewOverlayItem(item, date: date, settings: settings, textOpacity: opacity.text) }
                                }.multilineTextAlignment(trailing ? .trailing : .leading)
                            } else {
                                WeatherOverlayWidget(snapshot: store.weather.snapshot, status: store.weather.status, settings: settings,
                                    mediaImage: previewImages.first, textOpacity: opacity.text, weatherSource: store.settings.effectiveWeatherSource,
                                    weatherAttributionURL: store.weather.attributionURL, trailingAlignment: trailing)
                            }
                        }.foregroundStyle(.white.opacity(opacity.text)).padding(14).background {
                            OverlayMaterial.ultraThin.backgroundView(cornerRadius: 14, opacity: opacity.background,
                                transparency: settings.backgroundTransparency ?? OverlayBackgroundPolicy.defaultTransparency)
                        }
                    }
                }
            }
    }

    private func previewClockAndWeatherRow(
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
                        previewOverlayItem(item, date: date, settings: settings, textOpacity: textOpacity)
                    }
                }
            },
            settings: settings,
            weather: WeatherOverlayWidget(
                snapshot: store.weather.snapshot,
                status: store.weather.status,
                settings: settings,
                mediaImage: previewImages.first,
                textOpacity: textOpacity,
                weatherSource: store.settings.effectiveWeatherSource,
                weatherAttributionURL: store.weather.attributionURL
            ),
            canvasSize: canvasSize
        )
    }

    @ViewBuilder
    private func previewOverlayItem(
        _ item: OverlayStackItem,
        date: Date,
        settings: OverlaySettings,
        textOpacity: Double
    ) -> some View {
        switch item {
        case .clock:
            ClockOverlayView(date: date, settings: settings, mediaImage: previewImages.first)
                .accessibilityIdentifier("canvas.clock.overlay")
        case .date:
            Text(settings.effectiveDateFormat.string(from: date))
                .font(.system(size: settings.fontSize * 0.64, weight: settings.effectiveTextWeight.fontWeight, design: .rounded))
                .overlayTextStroke(settings: settings, mediaImage: previewImages.first, opacity: textOpacity)
                .accessibilityIdentifier("canvas.date.overlay")
        case .weekday:
            Text(date, format: .dateTime.weekday(.wide))
                .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight))
                .overlayTextStroke(settings: settings, mediaImage: previewImages.first, opacity: textOpacity)
        case .album:
            Text("Selected album")
                .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight))
                .overlayTextStroke(settings: settings, mediaImage: previewImages.first, opacity: textOpacity)
        case .itemCount:
            Text("1 / 12")
                .font(.system(size: settings.fontSize * 0.62, weight: settings.effectiveTextWeight.fontWeight, design: .monospaced))
                .overlayTextStroke(settings: settings, mediaImage: previewImages.first, opacity: textOpacity)
        case .battery:
            Label("91%", systemImage: "battery.75percent")
                .font(.system(size: settings.fontSize * 0.54, weight: settings.effectiveTextWeight.fontWeight))
                .overlayTextStroke(settings: settings, mediaImage: previewImages.first, opacity: textOpacity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("canvas.battery.overlay")
        case .weather:
            previewWeatherWidget(settings: settings, textOpacity: textOpacity)
        case .location, .caption:
            EmptyView()
        }
    }

    private func previewWeatherWidget(settings: OverlaySettings, textOpacity: Double) -> some View {
        WeatherOverlayWidget(
            snapshot: store.weather.snapshot,
            status: store.weather.status,
            settings: settings,
            mediaImage: previewImages.first,
            textOpacity: textOpacity,
            weatherSource: store.settings.effectiveWeatherSource,
            weatherAttributionURL: store.weather.attributionURL
        )
    }

    private func alignment(for position: OverlayPosition) -> Alignment {
        switch position {
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        case .center: .center
        }
    }
}

/// Keeps a slider, its descriptive label, and its live formatted value in one
/// row. The value remains visible while dragging, while the slider itself keeps
/// the control's semantic label/value for VoiceOver and UI automation.
struct InlineSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let valueText: (Double) -> String

    init(title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double = 1, valueText: @escaping (Double) -> String) {
        self.title = title
        _value = value
        self.range = range
        self.step = step
        self.valueText = valueText
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Slider(value: $value, in: range, step: step)
                    .accessibilityLabel(title)
                    .accessibilityValue(valueText(value))
                    .accessibilityIdentifier("\(title)-slider")
                Text(valueText(value))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .trailing)
                    .accessibilityIdentifier("\(title)-value")
            }
        } label: {
            Text(title)
        }
    }
}

struct DurationSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let allowsUnlimited: Bool
    @State private var liveValue: Double
    @State private var typedValue: String
    @FocusState private var editing: Bool

    init(title: String, value: Binding<Double>, range: ClosedRange<Double>, allowsUnlimited: Bool = false) {
        self.title = title
        _value = value
        self.range = range
        self.allowsUnlimited = allowsUnlimited
        _liveValue = State(initialValue: value.wrappedValue)
        _typedValue = State(initialValue: value.wrappedValue <= 0 ? "" : String(Int(value.wrappedValue)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title); Spacer()
                Menu {
                    if allowsUnlimited { Button("Unlimited") { setValue(0) } }
                    ForEach([1.0, 5, 10, 30, 60, 300, 900, 1800, 3600], id: \.self) { seconds in
                        Button(seconds.cleanSeconds) { setValue(seconds) }
                    }
                } label: {
                    Text(displayText)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("\(title)-value")
                }
            }
            HStack {
                Slider(value: Binding(get: { sqrt(max(range.lowerBound, liveValue)) },
                                      set: { setValue(min(range.upperBound, max(range.lowerBound, ($0 * $0).rounded()))) }),
                       in: sqrt(range.lowerBound)...sqrt(range.upperBound))
                .accessibilityLabel(title)
                .accessibilityValue(displayText)
                .accessibilityIdentifier("\(title)-slider")
                TextField("Seconds", text: $typedValue)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 78)
                    .accessibilityLabel("\(title) seconds")
                    .focused($editing)
                    .onChange(of: typedValue) { _, text in
                        guard editing, let number = Double(text), number.rounded() == number, range.contains(number) else { return }
                        liveValue = number
                        value = number
                    }
                    .onChange(of: editing) { _, focused in
                        if !focused { syncFromBinding(value) }
                    }
            }
            if editing && (Double(typedValue).map { !range.contains($0) || $0.rounded() != $0 } ?? true) {
                Text("Enter 1–3,600 whole seconds. The last valid time is still saved.")
                    .font(.footnote).foregroundStyle(.red)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach([5.0, 10, 15, 30, 60], id: \.self) { seconds in
                        Button(seconds.cleanSeconds) { setValue(seconds) }
                            .font(.subheadline.weight(.medium))
                            .buttonStyle(.bordered)
                            .tint(liveValue == seconds ? Color.accentColor : .secondary)
                            .accessibilityLabel("\(title), \(seconds.cleanSeconds)")
                            .accessibilityAddTraits(liveValue == seconds ? .isSelected : [])
                    }
                }
            }
        }
        .onAppear { syncFromBinding(value) }
        .onChange(of: value) { _, newValue in if !editing { syncFromBinding(newValue) } }
    }

    private var displayText: String { allowsUnlimited && liveValue <= 0 ? "Unlimited" : liveValue.cleanSeconds }

    private func syncFromBinding(_ newValue: Double) {
        liveValue = newValue
        typedValue = newValue <= 0 ? "" : String(Int(newValue))
    }

    private func setValue(_ newValue: Double) {
        liveValue = newValue
        value = newValue
        typedValue = newValue <= 0 ? "" : String(Int(newValue))
    }
}

struct ScheduleView: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        List {
            Section { Text("iOS may pause apps in the background and cannot guarantee wake or unlock. Canvas applies schedules while running and shows the next event here.").font(.footnote).foregroundStyle(.secondary) }
            ForEach(Array(store.settings.schedules.enumerated()), id: \.element.id) { index, rule in
                NavigationLink { ScheduleEditor(rule: Binding(get: { store.settings.schedules[index] }, set: { store.settingsStore.settings.schedules[index] = $0 })) } label: {
                    VStack(alignment: .leading) { Text(rule.name).font(.headline); Text("\(rule.startMinutes / 60):\(String(format: "%02d", rule.startMinutes % 60)) to \(rule.stopMinutes / 60):\(String(format: "%02d", rule.stopMinutes % 60))").font(.caption).foregroundStyle(.secondary) }
                }
            }.onDelete { offsets in store.settingsStore.settings.schedules.remove(atOffsets: offsets) }
            Button { store.settingsStore.settings.schedules.append(ScheduleRule()) } label: { Label("Add schedule", systemImage: "plus") }
        }.navigationTitle("Schedules").toolbar { EditButton() }
    }
}

struct ScheduleEditor: View {
    @Binding var rule: ScheduleRule
    var body: some View {
        Form {
            TextField("Name", text: $rule.name)
            DatePicker("Start", selection: minutesBinding($rule.startMinutes), displayedComponents: .hourAndMinute)
            DatePicker("Stop", selection: minutesBinding($rule.stopMinutes), displayedComponents: .hourAndMinute)
            Toggle("Dim at night", isOn: $rule.dimsAtNight)
            Toggle("Black sleep screen", isOn: $rule.blackSleepScreen)
            Section("Weekdays") {
                ForEach(1...7, id: \.self) { day in Toggle(Calendar.current.weekdaySymbols[day - 1], isOn: Binding(get: { rule.weekdays.contains(day) }, set: { enabled in if enabled { rule.weekdays.insert(day) } else { rule.weekdays.remove(day) } })) }
            }
        }.navigationTitle("Edit schedule")
    }
    private func minutesBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date() }, set: { value in let components = Calendar.current.dateComponents([.hour, .minute], from: value); minutes.wrappedValue = (components.hour ?? 0) * 60 + (components.minute ?? 0) })
    }
}

private struct TransitionSample: View {
    let settings: CanvasSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0
    @State private var style: TransitionStyle = .crossfade
    @State private var running = false

    var body: some View {
        Button {
            guard !running else { return }
            style = TransitionEngine.resolvedStyle(preferred: settings.transition,
                random: settings.randomTransitions, excluded: settings.excludedTransitions,
                reduceMotion: reduceMotion, seed: .random(in: 0...UInt64.max), gestureDirection: 0)
            progress = 0
            running = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                withAnimation(.easeInOut(duration: style == .cut ? 0 : settings.transitionDuration)) {
                    progress = 1
                } completion: { running = false }
            }
        } label: {
            HStack {
                ZStack {
                    tile("mountain.2.fill", .indigo, .outgoing)
                    tile("sun.max.fill", CanvasStyle.primaryFill, .incoming)
                }
                .frame(width: 96, height: 60).clipShape(RoundedRectangle(cornerRadius: 10))
                Label("Preview transition", systemImage: "play.fill")
            }
        }
        .buttonStyle(.borderless)
    }

    private func tile(_ icon: String, _ color: Color, _ role: CanvasFrameTransitionRole) -> some View {
        color.overlay(Image(systemName: icon).font(.title2).foregroundStyle(.white))
            .modifier(CanvasTransitionModifier(state: CanvasFrameTransitionGeometry.state(
                style: style, role: role, progress: progress, canvasSize: CGSize(width: 96, height: 60))))
    }
}
