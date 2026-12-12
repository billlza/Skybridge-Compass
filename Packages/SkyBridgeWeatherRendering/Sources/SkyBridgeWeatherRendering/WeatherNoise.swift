import Foundation

/// 3D噪声生成器（基于Perlin噪声）
public struct PerlinNoise3D: Sendable {
    private let permutation: [Int]

    public init(seed: Int = 42) {
        var p = Array(0..<256)
        var rng = WeatherNoiseRandom(seed: seed)

 // Fisher-Yates shuffle
        for i in stride(from: 255, through: 1, by: -1) {
            let j = Int(rng.next() * Float(i + 1))
            p.swapAt(i, j)
        }

        self.permutation = p + p // 重复以避免边界检查
    }

 /// 3D Perlin噪声
    public func noise(x: Float, y: Float, z: Float) -> Float {
        let X = Int(floor(x)) & 255
        let Y = Int(floor(y)) & 255
        let Z = Int(floor(z)) & 255

        let xf = x - floor(x)
        let yf = y - floor(y)
        let zf = z - floor(z)

        let u = fade(xf)
        let v = fade(yf)
        let w = fade(zf)

        let aaa = permutation[permutation[permutation[X] + Y] + Z]
        let aba = permutation[permutation[permutation[X] + Y + 1] + Z]
        let aab = permutation[permutation[permutation[X] + Y] + Z + 1]
        let abb = permutation[permutation[permutation[X] + Y + 1] + Z + 1]
        let baa = permutation[permutation[permutation[X + 1] + Y] + Z]
        let bba = permutation[permutation[permutation[X + 1] + Y + 1] + Z]
        let bab = permutation[permutation[permutation[X + 1] + Y] + Z + 1]
        let bbb = permutation[permutation[permutation[X + 1] + Y + 1] + Z + 1]

        let x1 = lerp(grad(aaa, xf, yf, zf), grad(baa, xf - 1, yf, zf), u)
        let x2 = lerp(grad(aba, xf, yf - 1, zf), grad(bba, xf - 1, yf - 1, zf), u)
        let y1 = lerp(x1, x2, v)

        let x3 = lerp(grad(aab, xf, yf, zf - 1), grad(bab, xf - 1, yf, zf - 1), u)
        let x4 = lerp(grad(abb, xf, yf - 1, zf - 1), grad(bbb, xf - 1, yf - 1, zf - 1), u)
        let y2 = lerp(x3, x4, v)

        return (lerp(y1, y2, w) + 1) / 2
    }

 /// 分形布朗运动（多层噪声叠加）
    public func fbm(x: Float, y: Float, z: Float, octaves: Int = 4) -> Float {
        var value: Float = 0
        var amplitude: Float = 1.0
        var frequency: Float = 1.0
        var maxValue: Float = 0

        for _ in 0..<octaves {
            value += amplitude * noise(x: x * frequency, y: y * frequency, z: z * frequency)
            maxValue += amplitude
            amplitude *= 0.5
            frequency *= 2.0
        }

        return value / maxValue
    }

    private func fade(_ t: Float) -> Float {
        return t * t * t * (t * (t * 6 - 15) + 10)
    }

    private func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float {
        return a + t * (b - a)
    }

    private func grad(_ hash: Int, _ x: Float, _ y: Float, _ z: Float) -> Float {
        let h = hash & 15
        let u = h < 8 ? x : y
        let v = h < 4 ? y : (h == 12 || h == 14 ? x : z)
        return ((h & 1) == 0 ? u : -u) + ((h & 2) == 0 ? v : -v)
    }
}

struct WeatherParticleRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

/// Matches the original volumetric fog and rain noise sequence.
public struct WeatherNoiseRandom: Sendable {
    private var generator: WeatherParticleRandom

    public init(seed: Int) {
        generator = WeatherParticleRandom(state: UInt64(truncatingIfNeeded: seed))
    }

    public mutating func next() -> Float {
        Float(generator.next() >> 33) / Float(UInt32.max)
    }
}
