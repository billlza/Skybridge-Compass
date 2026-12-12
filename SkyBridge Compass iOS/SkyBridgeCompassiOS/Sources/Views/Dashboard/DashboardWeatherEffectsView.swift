import SwiftUI
import SkyBridgeWeatherRendering

@available(iOS 17.0, *)
struct DashboardWeatherEffectsBackgroundLayer: View {
    @ObservedObject private var weatherManager = WeatherManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var thermal = ProcessInfo.processInfo.thermalState
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    let isActive: Bool
    let glassRegions: [WeatherGlassRegion]
    let rainScene: WeatherRainScene?
    let interaction: InteractiveClearManager

    var body: some View {
        let shouldRender = isActive && scenePhase == .active
        Group {
            if shouldRender, let weather = weatherManager.currentWeather, weather.condition != .unknown {
                DashboardWeatherEffectsContent(weather: weather, interaction: interaction,
                    isAnimating: !reduceMotion && !reduceTransparency && !differentiateWithoutColor && !lowPower &&
                        thermal != .serious && thermal != .critical,
                    fullQuality: !lowPower && thermal == .nominal, allowsLightning: !differentiateWithoutColor,
                    glassRegions: glassRegions, rainScene: rainScene)
                    .id(weather.condition)
            }
        }
        .animation(shouldRender && !reduceMotion && !reduceTransparency ? .easeInOut(duration: 1.5) : nil,
                   value: weatherManager.currentWeather?.condition)
        .task(id: shouldRender) {
            guard shouldRender, !weatherManager.isInitialized else { return }
            await weatherManager.start()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermal = ProcessInfo.processInfo.thermalState
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

@available(iOS 17.0, *)
struct DashboardWeatherEffectsContent: View {
    let weather: WeatherInfo
    @ObservedObject var interaction: InteractiveClearManager
    let isAnimating: Bool
    let fullQuality: Bool
    let allowsLightning: Bool
    let glassRegions: [WeatherGlassRegion]
    let rainScene: WeatherRainScene?

    var body: some View {
        let zones = interaction.clearZones.map(\.weatherRenderZone)
        let fps = fullQuality ? 60 : 30
        ZStack {
            if weather.condition == .foggy {
                WeatherFogBackdrop(framesPerSecond: fps, isAnimating: isAnimating,
                                   globalOpacity: interaction.globalOpacity, clearing: zones.last)
            }
            DashboardWeatherScene(condition: weather.condition, windSpeed: weather.windSpeed,
                                  aqi: weather.aqi ?? DashboardAirQuality.visibilityEstimate(kilometers: weather.visibility),
                                  framesPerSecond: fps, fullQuality: fullQuality, isAnimating: isAnimating,
                                  allowsLightning: allowsLightning, globalOpacity: interaction.globalOpacity,
                                  clearZones: zones, glassRegions: glassRegions, rainScene: rainScene)
        }
        .onAppear {
            interaction.resetDisperseState(for: weather.condition)
            if isAnimating { interaction.start() }
        }
        .onChange(of: isAnimating) { _, active in
            if active { interaction.start() } else { interaction.stop() }
        }
        .onDisappear { interaction.stop() }
    }
}
