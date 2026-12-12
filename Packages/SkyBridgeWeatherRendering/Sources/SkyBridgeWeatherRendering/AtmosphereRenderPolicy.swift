import Foundation

enum AtmosphereRenderPolicy {
    /// Rain widths are authored for the Mac Retina point grid. Keep the scene geometry
    /// fixed at equal point sizes while Metal rasterizes at the actual display resolution.
    static func rainSceneSize(in points: CGSize, quality: Float) -> CGSize {
        drawableSize(for: CGSize(width: points.width * 2, height: points.height * 2), quality: quality, kind: .rain)
    }

    /// Same pixel budget and quality tiers as the Android cloud volume.
    static func drawableSize(for size: CGSize, quality: Float, kind: AtmosphereKind = .clouds) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return .zero
        }
        let qualityScale: CGFloat = quality > 0.65 ? 1 : 0.75
        let shortEdge: CGFloat = kind == .rain ? 900 : 600
        let longEdge: CGFloat = kind == .rain ? 1950 : 1300
        let scale = min(1, shortEdge / min(size.width, size.height), longEdge / max(size.width, size.height)) * qualityScale
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }
}

struct AtmosphereAnimationClock {
    private(set) var elapsed: TimeInterval = 0
    private var previous: TimeInterval?

    mutating func sample(at timestamp: TimeInterval, animating: Bool) -> Float {
        if animating, let previous {
            elapsed += min(max(timestamp - previous, 0), 0.1)
        }
        previous = animating ? timestamp : nil
        return Float(elapsed)
    }

    mutating func pause() { previous = nil }
}
