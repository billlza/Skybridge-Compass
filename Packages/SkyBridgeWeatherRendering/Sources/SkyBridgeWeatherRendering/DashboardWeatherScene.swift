import SwiftUI

struct FogBackdropAppearance: Equatable {
    var position = SIMD2<Float>.zero
    var active = false
    var radius: Float = 0.08
    var strength: Float = 2
    var opacity: Float = 1
}

// Layout matches GlobalHazeUniforms in GlobalHazeShaders.metal.
struct FogBackdropUniforms {
    var resolution: SIMD2<Float>
    var mousePosition: SIMD2<Float>
    var isMouseActive: Int32
    var hazeIntensity: Float = 0.8
    var disperseRadius: Float
    var disperseStrength: Float
    var time: Float
    var globalOpacity: Float

    init(resolution: SIMD2<Float>, appearance: FogBackdropAppearance, time: Float) {
        self.resolution = resolution
        mousePosition = appearance.position
        isMouseActive = appearance.active ? 1 : 0
        disperseRadius = appearance.radius
        disperseStrength = appearance.strength
        self.time = time
        globalOpacity = appearance.opacity
    }
}

extension WeatherRainClearZone {
    /// A deliberate sweep clears local fog for one second, independently of global recovery.
    func fogStrength(at date: Date) -> Float {
        guard let createdAt else { return strength }
        let remaining = 1 - date.timeIntervalSince(createdAt)
        return strength * Float(min(1, max(0, remaining)))
    }
}

public struct WeatherFogBackdrop: View {
    let framesPerSecond: Int
    let isAnimating: Bool
    let globalOpacity: Double
    let location: CGPoint?
    let radius: CGFloat
    let strength: Float

    public init(framesPerSecond: Int, isAnimating: Bool, globalOpacity: Double = 1, location: CGPoint? = nil,
                radius: CGFloat = 0, strength: Float = 2) {
        self.framesPerSecond = framesPerSecond
        self.isAnimating = isAnimating
        self.globalOpacity = globalOpacity
        self.location = location
        self.radius = radius
        self.strength = strength
    }

    public init(framesPerSecond: Int, isAnimating: Bool, globalOpacity: Double, clearing: WeatherRainClearZone?) {
        let strength = clearing?.fogStrength(at: Date()) ?? 0
        self.init(framesPerSecond: framesPerSecond, isAnimating: isAnimating, globalOpacity: globalOpacity,
                  location: strength > 0 ? clearing?.center : nil, radius: clearing?.radius ?? 0, strength: strength)
    }

    public var body: some View {
        GeometryReader { geometry in
            AtmosphereView(kind: .fogBackdrop, framesPerSecond: framesPerSecond, isAnimating: isAnimating,
                           fog: appearance(in: geometry.size))
        }
        .allowsHitTesting(false)
    }

    private func appearance(in size: CGSize) -> FogBackdropAppearance {
        var result = FogBackdropAppearance(opacity: Float(globalOpacity))
        if let location, radius > 0, strength > 0, size.width > 0, size.height > 0 {
            result.position = SIMD2(Float(location.x / size.width), Float(location.y / size.height))
            result.active = true
            result.radius = max(0.00001, Float(radius / max(size.width, size.height)))
            result.strength = strength
        }
        return result
    }
}

/// A single visual route for the weather reported to either dashboard.
/// Platform adapters supply lifecycle, performance settings and pointer/touch coordinates.
public struct DashboardWeatherScene: View {
    private let condition: DashboardWeatherCondition
    private let windSpeed: Double
    private let intensity: Double
    private let framesPerSecond: Int
    private let maxParticles: Int
    private let fullQuality: Bool
    private let isAnimating: Bool
    private let particlesVisible: Bool
    private let allowsLightning: Bool
    private let globalOpacity: Double
    private let clearZones: [WeatherRainClearZone]
    private let glassRegions: [WeatherGlassRegion]
    private let rainScene: WeatherRainScene?

    public init(condition: DashboardWeatherCondition, windSpeed: Double = 0, aqi: Int? = nil,
                themeIntensity: Double? = nil, framesPerSecond: Int = 60, maxParticles: Int = 5000,
                fullQuality: Bool = true, isAnimating: Bool = true, particlesVisible: Bool = true,
                allowsLightning: Bool = true, globalOpacity: Double = 1, clearZones: [WeatherRainClearZone] = [],
                glassRegions: [WeatherGlassRegion] = [], rainScene: WeatherRainScene? = nil) {
        self.condition = condition
        self.windSpeed = windSpeed
        self.intensity = themeIntensity ?? (condition == .haze ? DashboardWeatherCondition.hazeIntensity(aqi: aqi) : 0)
        self.framesPerSecond = max(1, framesPerSecond)
        self.maxParticles = maxParticles
        self.fullQuality = fullQuality
        self.isAnimating = isAnimating
        self.particlesVisible = particlesVisible
        self.allowsLightning = allowsLightning
        self.globalOpacity = globalOpacity
        self.clearZones = clearZones
        self.glassRegions = glassRegions
        self.rainScene = rainScene
    }

    public var body: some View {
        switch condition {
        case .clear:
            CinematicClearSkyView(framesPerSecond: min(60, framesPerSecond), isAnimating: isAnimating,
                                  particlesVisible: particlesVisible, globalOpacity: globalOpacity)
        case .cloudy:
            CinematicCloudView(intensity: Float(max(0.65, intensity)), wind: 0.25,
                               quality: fullQuality && framesPerSecond >= 60 && maxParticles >= 8000 ? 1 : 0.45,
                               framesPerSecond: min(max(30, framesPerSecond), 60), isAnimating: isAnimating)
                .opacity(globalOpacity)
        case .rainy, .stormy:
            let storm = condition == .stormy
            CinematicRainView(intensity: storm ? 0.95 : 0.68, wind: 0.25,
                              quality: fullQuality && framesPerSecond >= 60 ? 1 : 0.45,
                              storm: storm, allowsLightning: allowsLightning,
                              framesPerSecond: min(max(30, framesPerSecond), 60), isAnimating: isAnimating,
                              glassRegions: glassRegions, clearZones: clearZones, scene: rainScene,
                              glassOpacity: rainScene == nil ? 1 : Float(globalOpacity))
                .opacity(globalOpacity)
        case .snowy:
            CinematicSnowView(framesPerSecond: min(60, framesPerSecond), isAnimating: isAnimating,
                              particlesVisible: particlesVisible, globalOpacity: globalOpacity, clearZones: clearZones)
        case .foggy:
            CinematicFogVolume(config: CinematicFogConfiguration(targetFPS: framesPerSecond, maxParticles: maxParticles),
                               isAnimating: isAnimating, clearZones: Array(clearZones.suffix(1)))
                .id(maxParticles)
                .opacity(globalOpacity)
        case .haze:
            CinematicHazeView(intensity: Float(intensity), wind: Float(windSpeed / 60),
                              quality: fullQuality && maxParticles >= 8000 ? 1 : 0.45,
                              framesPerSecond: min(max(24, framesPerSecond), 60), isAnimating: isAnimating)
                .opacity(globalOpacity)
        case .unknown:
            EmptyView()
        }
    }
}
