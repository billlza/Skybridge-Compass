import SwiftUI
import simd
import os

// MARK: - 🌫️ 体积雾配置

public struct CinematicFogConfiguration: Sendable {
    public let targetFPS: Int
    public let fogDensity: Float
    public let rayMarchSteps: Int
    public let noiseOctaves: Int
    public let scatteringEnabled: Bool
    public let depthFadeEnabled: Bool
    public let scrollSpeed: Float

    public init(targetFPS: Int, maxParticles: Int, intensity: Float = 0.6) {
        self.targetFPS = max(1, targetFPS)

 // 根据粒子数量判断性能级别
        if maxParticles >= 3000 {
 // 极致性能
            self.fogDensity = intensity
            self.rayMarchSteps = 64
            self.noiseOctaves = 6
            self.scatteringEnabled = true
            self.depthFadeEnabled = true
            self.scrollSpeed = 1.0
        } else if maxParticles >= 1500 {
 // 平衡模式
            self.fogDensity = intensity * 0.9
            self.rayMarchSteps = 32
            self.noiseOctaves = 4
            self.scatteringEnabled = true
            self.depthFadeEnabled = true
            self.scrollSpeed = 0.8
        } else {
 // 节能模式
            self.fogDensity = intensity * 0.7
            self.rayMarchSteps = 16
            self.noiseOctaves = 3
            self.scatteringEnabled = false
            self.depthFadeEnabled = false
            self.scrollSpeed = 0.6
        }
    }
}

// MARK: - 📐 体积雾数学库

/// 3D体积雾采样器
@MainActor
public class VolumetricFogSampler {
    private let noise: PerlinNoise3D
    private var time: Float = 0

    public init(seed: Int = 999) {
        self.noise = PerlinNoise3D(seed: seed)
    }

 /// 光线步进采样
 /// - Parameters:
 /// - rayOrigin: 光线起点（2D屏幕坐标 + 深度）
 /// - rayDirection: 光线方向
 /// - steps: 采样步数
 /// - density: 基础雾密度
 /// - Returns: 累积雾密度（0-1）
    public func rayMarchFog(
        rayOrigin: SIMD3<Float>,
        rayDirection: SIMD3<Float>,
        steps: Int,
        density: Float,
        octaves: Int
    ) -> Float {
        var accumulatedDensity: Float = 0
        let stepSize: Float = 200.0 / Float(steps)

        for step in 0..<steps {
            let position = rayOrigin + rayDirection * (Float(step) * stepSize)

 // 多层噪声采样（FBM）
            let noiseValue = noise.fbm(
                x: position.x * 0.01 + time * 0.5,
                y: position.y * 0.01 + time * 0.3,
                z: position.z * 0.01,
                octaves: octaves
            )

 // 密度累积（Beer-Lambert定律）
            let sampleDensity = max(0, noiseValue - 0.4) * density
            accumulatedDensity += sampleDensity * (1.0 - accumulatedDensity)

 // 早期退出优化
            if accumulatedDensity > 0.99 {
                break
            }
        }

        return min(1.0, accumulatedDensity)
    }

 /// 计算光散射（Mie散射）
    public func calculateScattering(depth: Float, lightDir: SIMD3<Float>) -> Float {
        let scatteringStrength: Float = 0.3
        let depthFactor = exp(-depth * 0.01)
        return scatteringStrength * depthFactor
    }

    public func update(deltaTime: Float) {
        time += deltaTime
    }
}

// MARK: - 🌫️ 体积雾粒子系统

/// 雾气粒子（用于叠加渲染）
public struct FogParticle: Sendable {
    var position: SIMD3<Float>
    var size: Float
    var density: Float
    var velocity: SIMD3<Float>
    var noisePhase: Float
}

/// 雾粒子管理器
@MainActor
public class FogParticleSystem {
    private var particles: [FogParticle] = []
    private var rng: WeatherNoiseRandom
    private let noise: PerlinNoise3D
    private var time: Float = 0

    public init(count: Int, seed: Int = 888) {
        self.rng = WeatherNoiseRandom(seed: seed)
        self.noise = PerlinNoise3D(seed: seed + 100)

        for _ in 0..<count {
            particles.append(createParticle())
        }
    }

    private func createParticle() -> FogParticle {
        let x = rng.next() * 2000 - 1000
        let y = rng.next() * 1500
        let z = rng.next() * 500

        return FogParticle(
            position: SIMD3<Float>(x, y, z),
            size: 100 + rng.next() * 200,
            density: 0.1 + rng.next() * 0.2,
            velocity: SIMD3<Float>(
                rng.next() * 2 - 1,
                rng.next() * 0.5 - 0.25,
                0
            ) * 0.3,
            noisePhase: rng.next() * 100
        )
    }

    public func update(deltaTime: Float, scrollSpeed: Float) {
        time += deltaTime

        for i in 0..<particles.count {
 // 风力驱动
            particles[i].position += particles[i].velocity * scrollSpeed * deltaTime * 60

 // 噪声扰动
            let noiseX = particles[i].position.x * 0.01 + time * 0.2
            let noiseY = particles[i].position.y * 0.01 + time * 0.15
            let noiseZ = particles[i].noisePhase

            let noiseValue = noise.fbm(x: noiseX, y: noiseY, z: noiseZ, octaves: 3)
            particles[i].density = 0.15 + noiseValue * 0.25

 // 循环边界
            if particles[i].position.x > 1000 {
                particles[i].position.x = -1000
            } else if particles[i].position.x < -1000 {
                particles[i].position.x = 1000
            }

            if particles[i].position.y > 1500 {
                particles[i].position.y = 0
            }
        }
    }

    public func render(context: inout GraphicsContext, in size: CGSize, globalDensity: Float) {
 // 按深度排序（远到近）
        let sorted = particles.sorted { $0.position.z < $1.position.z }

        for particle in sorted {
 // 3D到2D投影
            let depth = particle.position.z + 100
            let scale = 100.0 / depth

            let screenX = size.width / 2 + CGFloat(particle.position.x) * CGFloat(scale)
            let screenY = CGFloat(particle.position.y) * CGFloat(scale)
            let screenSize = CGFloat(particle.size) * CGFloat(scale)

 // 深度衰减
            let depthFade = max(0, 1.0 - depth / 600.0)
            let alpha = particle.density * globalDensity * depthFade

            let rect = CGRect(
                x: screenX - screenSize / 2,
                y: screenY - screenSize / 2,
                width: screenSize,
                height: screenSize
            )

 // 渐变雾气（中心浓，边缘淡）
            let gradient = Gradient(colors: [
                Color.white.opacity(Double(alpha)),
                Color.white.opacity(Double(alpha) * 0.5),
                Color.white.opacity(0)
            ])

            context.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(
                    gradient,
                    center: CGPoint(x: rect.midX, y: rect.midY),
                    startRadius: 0,
                    endRadius: screenSize / 2
                )
            )
        }
    }
}

// MARK: - 🎨 全屏雾效渲染器

/// 全屏体积雾效果
@MainActor
public class FullScreenFogRenderer {
    private let sampler: VolumetricFogSampler
    private let config: CinematicFogConfiguration
    private var densityImage: Image?
    private var cacheUpdateTimer: Float = 0
    private let cacheResolution = 32

    public init(config: CinematicFogConfiguration, seed: Int = 777) {
        self.sampler = VolumetricFogSampler(seed: seed)
        self.config = config
        updateDensityCache()
    }

    public func update(deltaTime: Float) {
        guard densityImage != nil else { return }
        sampler.update(deltaTime: deltaTime * config.scrollSpeed)
        cacheUpdateTimer += deltaTime

        if cacheUpdateTimer > 0.1 {
            cacheUpdateTimer = 0
            updateDensityCache()
        }
    }

    private func updateDensityCache() {
        // Grayscale + straight alpha: each sample is white, with opacity from the ray march.
        let bytesPerRow = cacheResolution * 2
        var pixels = Data(repeating: 255, count: bytesPerRow * cacheResolution)
        let rayDirection = SIMD3<Float>(0, 0, 1)
        for y in 0..<cacheResolution {
            let depth = Float(y) / Float(cacheResolution)
            for x in 0..<cacheResolution {
                let screenX = Float(x) / Float(cacheResolution) * 2000 - 1000
                let density = sampler.rayMarchFog(
                    rayOrigin: SIMD3<Float>(screenX, depth * 1000, 0),
                    rayDirection: rayDirection,
                    steps: config.rayMarchSteps,
                    density: config.fogDensity,
                    octaves: config.noiseOctaves
                )
                let opacity = density > 0.01 ? density * (0.5 + depth * 0.5) * 0.4 : 0
                pixels[y * bytesPerRow + x * 2 + 1] = UInt8((opacity * 255).rounded())
            }
        }

        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: cacheResolution, height: cacheResolution, bitsPerComponent: 8,
                                  bitsPerPixel: 16, bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else {
            Logger(subsystem: "com.skybridge.weather", category: "AtmosphereRendering")
                .error("Could not create the fog density image")
            densityImage = nil
            return
        }
        densityImage = Image(decorative: image, scale: 1).interpolation(.medium)
    }

    public func render(context: inout GraphicsContext, in size: CGSize, clearZones: [WeatherRainClearZone]) {
        guard let densityImage else {
            context.draw(Image(systemName: "cloud.slash"), at: CGPoint(x: size.width / 2, y: size.height / 2))
            return
        }
        var fog = context
        if !clearZones.isEmpty {
            // Clip only this fog layer. Overlapping masks multiply the remaining opacity.
            let now = Date()
            fog.clipToLayer(options: .inverse) { mask in
                for zone in clearZones {
                    let strength = zone.fogStrength(at: now)
                    guard strength > 0, zone.radius > 0 else { continue }
                    let radius = zone.radius
                    let gradient = Gradient(colors: [.white.opacity(Double(strength)), .white.opacity(0)])
                    let bounds = CGRect(x: zone.center.x - radius, y: zone.center.y - radius,
                                        width: radius * 2, height: radius * 2)
                    mask.fill(Path(ellipseIn: bounds), with: .radialGradient(
                        gradient, center: zone.center, startRadius: 0, endRadius: radius
                    ))
                }
            }
        }
        fog.draw(densityImage, in: CGRect(origin: .zero, size: size))
    }
}

// MARK: - 💨 雾气流动效果

/// 雾气流动线条
public struct FogStreamLine: Sendable {
    var points: [SIMD2<Float>]
    var opacity: Float
    var lifetime: Float
}

/// 雾气流动系统
@MainActor
public class FogStreamSystem {
    private var streamLines: [FogStreamLine] = []
    private var rng: WeatherNoiseRandom
    private var spawnTimer: Float = 0

    public init(seed: Int = 666) {
        self.rng = WeatherNoiseRandom(seed: seed)
    }

    public func update(deltaTime: Float, screenSize: CGSize) {
        spawnTimer += deltaTime

 // 生成新流线
        if spawnTimer > 0.5 && streamLines.count < 20 {
            spawnTimer = 0
            spawnStreamLine(screenSize: screenSize)
        }

 // 更新现有流线
        for i in (0..<streamLines.count).reversed() {
            streamLines[i].lifetime += deltaTime

 // 移动流线
            for j in 0..<streamLines[i].points.count {
                streamLines[i].points[j].x += 30 * deltaTime
                streamLines[i].points[j].y += sin(streamLines[i].points[j].x * 0.01) * 20 * deltaTime
            }

 // 移除过期流线
            if streamLines[i].lifetime > 10.0 ||
               streamLines[i].points.first?.x ?? 0 > Float(screenSize.width) + 100 {
                streamLines.remove(at: i)
            }
        }
    }

    private func spawnStreamLine(screenSize: CGSize) {
        let startY = rng.next() * Float(screenSize.height)
        let pointCount = Int(5 + rng.next() * 10)
        var points: [SIMD2<Float>] = []

        for i in 0..<pointCount {
            let x = Float(i) * 20 - 100
            let y = startY + (rng.next() * 40 - 20)
            points.append(SIMD2<Float>(x, y))
        }

        streamLines.append(FogStreamLine(
            points: points,
            opacity: 0.1 + rng.next() * 0.2,
            lifetime: 0
        ))
    }

    public func render(context: inout GraphicsContext, in size: CGSize) {
        for streamLine in streamLines {
            guard streamLine.points.count > 1 else { continue }

            var path = Path()
            let first = streamLine.points[0]
            path.move(to: CGPoint(x: CGFloat(first.x), y: CGFloat(first.y)))

            for point in streamLine.points.dropFirst() {
                path.addLine(to: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)))
            }

            let fadeRatio = max(0, 1.0 - streamLine.lifetime / 10.0)

            context.stroke(
                path,
                with: .color(.white.opacity(Double(streamLine.opacity) * Double(fadeRatio))),
                lineWidth: 2
            )
        }
    }
}

// MARK: - 🎬 电影级雾效主视图

@available(macOS 14.0, *)
public struct CinematicFogVolume: View {
    let config: CinematicFogConfiguration
    let isAnimating: Bool
    let clearZones: [WeatherRainClearZone]
    @StateObject private var simulation: FogSimulation

    public init(config: CinematicFogConfiguration, isAnimating: Bool, clearZones: [WeatherRainClearZone] = []) {
        self.config = config
        self.isAnimating = isAnimating
        self.clearZones = clearZones
        _simulation = StateObject(wrappedValue: FogSimulation(config: config))
    }

    public var body: some View {
        WeatherSceneTimeline(framesPerSecond: config.targetFPS, isAnimating: isAnimating) { elapsed in
            Canvas { context, size in
                simulation.draw(at: elapsed, context: &context, size: size, zones: clearZones)
            }
        }
    }
}

@MainActor
private final class FogSimulation: ObservableObject {
    let config: CinematicFogConfiguration
    let particles: FogParticleSystem
    let volume: FullScreenFogRenderer
    let streams = FogStreamSystem()
    private var previousTime: TimeInterval?

    init(config: CinematicFogConfiguration) {
        self.config = config
        let count = config.noiseOctaves >= 6 ? 150 : (config.noiseOctaves >= 4 ? 100 : 60)
        particles = FogParticleSystem(count: count)
        volume = FullScreenFogRenderer(config: config)
    }

    func draw(at time: TimeInterval, context: inout GraphicsContext, size: CGSize, zones: [WeatherRainClearZone]) {
        let delta = Float(min(0.1, max(0, time - (previousTime ?? time))))
        previousTime = time
        volume.update(deltaTime: delta)
        volume.render(context: &context, in: size, clearZones: zones)
        particles.update(deltaTime: delta, scrollSpeed: config.scrollSpeed)
        particles.render(context: &context, in: size, globalDensity: config.fogDensity)
        streams.update(deltaTime: delta, screenSize: size)
        streams.render(context: &context, in: size)
    }
}
