#if os(macOS)
import SwiftUI
import SkyBridgeWeatherRendering

public typealias CinematicFogConfiguration = SkyBridgeWeatherRendering.CinematicFogConfiguration
public typealias VolumetricFogSampler = SkyBridgeWeatherRendering.VolumetricFogSampler
public typealias FogParticle = SkyBridgeWeatherRendering.FogParticle
public typealias FogParticleSystem = SkyBridgeWeatherRendering.FogParticleSystem
public typealias FullScreenFogRenderer = SkyBridgeWeatherRendering.FullScreenFogRenderer
public typealias FogStreamLine = SkyBridgeWeatherRendering.FogStreamLine
public typealias FogStreamSystem = SkyBridgeWeatherRendering.FogStreamSystem

extension CinematicFogConfiguration {
    public init(performanceMode: PerformanceConfiguration, intensity: Float = 0.6) {
        self.init(targetFPS: performanceMode.targetFrameRate, maxParticles: performanceMode.maxParticles, intensity: intensity)
    }
}

extension FullScreenFogRenderer {
    public func render(context: inout GraphicsContext, in size: CGSize, clearZones: [ClearZone]) {
        render(context: &context, in: size, clearZones: clearZones.map {
            WeatherRainClearZone(center: $0.center, radius: $0.radius, strength: 1, createdAt: $0.timestamp)
        })
    }
}

public struct CinematicFogView: View {
    private let config: CinematicFogConfiguration
    private let zones: [ClearZone]

    public init(config: PerformanceConfiguration, intensity: Float = 0.6, clearZones: [ClearZone] = []) {
        self.config = CinematicFogConfiguration(performanceMode: config, intensity: intensity)
        self.zones = clearZones
    }

    public var body: some View {
        CinematicFogVolume(config: config, isAnimating: true, clearZones: zones.map {
            WeatherRainClearZone(center: $0.center, radius: $0.radius, strength: 1, createdAt: $0.timestamp)
        })
    }
}
#endif
