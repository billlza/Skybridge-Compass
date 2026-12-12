// macOS-exclusive: built on macOS-only APIs (AppKit / IOKit / ScreenCaptureKit / CoreWLAN /
// MetalFX / ServiceManagement / ApplicationServices / CoreGraphics display services).
// Excluded from other platforms so SkyBridgeCore can be the single shared core for iOS as
// well. No behaviour changes on macOS.
#if os(macOS)
//
// WeatherEffectView.swift
// SkyBridgeCore
//
// 动态天气效果视图 - 支持鼠标交互
// Created: 2025-10-19
//

import SwiftUI
import SkyBridgeWeatherRendering

/// 天气效果覆盖层（Metal 4高性能渲染）
public struct WeatherEffectView: View {
    let theme: WeatherTheme
    private let glassRegions: [WeatherGlassRegion]
    private let rainScene: WeatherRainScene?
    @StateObject private var interactiveClear: InteractiveClearManager
    @ObservedObject private var performance = PerformanceModeManager.shared
    @ObservedObject private var weather = WeatherIntegrationManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var remoteDesktopActive = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermal = ProcessInfo.processInfo.thermalState

    public init(theme: WeatherTheme, glassRegions: [WeatherGlassRegion] = [], rainScene: WeatherRainScene? = nil,
                clearManager: InteractiveClearManager? = nil) {
        _interactiveClear = StateObject(wrappedValue: clearManager ?? InteractiveClearManager(automaticallyStarts: false))
        self.theme = theme
        self.glassRegions = glassRegions
        self.rainScene = rainScene
    }

    public var body: some View {
        let config = performance.currentConfiguration
        let animate = scenePhase == .active && !reduceMotion && !lowPower &&
            thermal != .serious && thermal != .critical && !remoteDesktopActive
        ZStack {
            DashboardWeatherScene(condition: theme.condition, windSpeed: weather.currentWeather?.windSpeed ?? 0,
                                  themeIntensity: theme.effectIntensity, framesPerSecond: config.targetFrameRate,
                                  maxParticles: config.maxParticles, fullQuality: !lowPower && thermal == .nominal,
                                  isAnimating: animate, particlesVisible: !remoteDesktopActive,
                                  allowsLightning: !differentiateWithoutColor, globalOpacity: interactiveClear.globalOpacity,
                                  clearZones: interactiveClear.clearZones.map(\.weatherRenderZone),
                                  glassRegions: glassRegions, rainScene: rainScene)
            InteractiveMouseTrackingView(
                onMouseExit: { interactiveClear.endPointerInteraction() },
                onWindowActivity: { active in
                    if active { interactiveClear.start() } else { interactiveClear.stop() }
                },
                onMouseSample: { point, timestamp in
                    interactiveClear.start()
                    interactiveClear.handleMouseMove(point, at: timestamp)
                }
            )
        }
        .ignoresSafeArea()
        .onAppear { interactiveClear.resetDisperseState(for: theme.condition) }
        .onChange(of: theme.condition) { _, condition in interactiveClear.resetDisperseState(for: condition) }
        .onReceive(RemoteDesktopManager.shared.metrics) { remoteDesktopActive = $0.activeSessions > 0 }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermal = ProcessInfo.processInfo.thermalState
        }
    }
}

/// 鼠标清除区域
public struct ClearZone: Identifiable {
    public let id = UUID()
    public let center: CGPoint
    public let radius: Double
    public let timestamp: Date

    public init(center: CGPoint, radius: Double, timestamp: Date) {
        self.center = center
        self.radius = radius
        self.timestamp = timestamp
    }

 /// 获取当前衰减半径
    public var currentRadius: Double {
        let elapsed = Date().timeIntervalSince(timestamp)
        let progress = elapsed / 1.0 // 1秒内完全消散
        return radius * (1.0 - progress)
    }
}
#endif
