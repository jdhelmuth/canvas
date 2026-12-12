import SwiftUI

@main
struct CanvasApp: App {
    @StateObject private var store = AppStore()

    @ViewBuilder private var appRoot: some View {
#if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--canvas-simulator-album-additions")
            || ProcessInfo.processInfo.arguments.contains("--canvas-simulator-cleanup") {
            SimulatorAlbumScenario()
        } else { RootView() }
#else
        RootView()
#endif
    }

    var body: some Scene {
        WindowGroup {
            GeometryReader { window in
                appRoot.environment(\.canvasWindowSize, window.size)
            }
                .environmentObject(store)
                .preferredColorScheme(store.settings.appearanceMode.colorScheme)
        }
    }
}

private struct CanvasWindowSizeKey: EnvironmentKey {
    static let defaultValue = CGSize(width: 1, height: 1)
}

extension EnvironmentValues {
    var canvasWindowSize: CGSize {
        get { self[CanvasWindowSizeKey.self] }
        set { self[CanvasWindowSizeKey.self] = newValue }
    }
}
