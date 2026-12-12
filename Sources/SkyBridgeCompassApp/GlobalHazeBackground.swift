import SwiftUI
import SkyBridgeCore
import SkyBridgeWeatherRendering

/// Fog has an additional translucent Metal layer behind the volume and dashboard glass.
struct GlobalHazeBackground: View {
    @ObservedObject var clearManager: InteractiveClearManager
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var background = BackgroundControlManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let fps = Int(background.getEffectiveFPS(base: settings.performanceMode.targetFPS))
        WeatherFogBackdrop(framesPerSecond: fps, isAnimating: !background.isPaused && !reduceMotion && scenePhase == .active,
                           globalOpacity: clearManager.globalOpacity, clearing: clearManager.clearZones.last?.weatherRenderZone)
            .opacity(background.backgroundOpacity)
    }
}
