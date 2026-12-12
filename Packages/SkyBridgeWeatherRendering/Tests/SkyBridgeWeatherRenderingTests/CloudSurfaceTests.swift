import SwiftUI
import MetalKit
import Testing
@testable import SkyBridgeWeatherRendering

@Suite(.serialized)
@MainActor
struct CloudSurfaceTests {
    @Test(arguments: AtmosphereKind.allCases)
    func updatingPausedSurfaceDoesNotDrawInsideTheUpdateCallback(kind: AtmosphereKind) throws {
        let renderer = try AtmosphereRenderer(kind: kind)
        let settings = AtmosphereNativeView(renderer: renderer, intensity: 0.68, wind: 0.25, quality: 1,
                                       framesPerSecond: 30, isAnimating: false, onFailure: { Issue.record("\($0)") })
        let coordinator = settings.makeCoordinator()
        let view = DrawTrackingMetalView(frame: CGRect(x: 0, y: 0, width: 480, height: 780), device: renderer.device)
        coordinator.update(settings, view: view)
        #expect(view.drawCalls == 0, "A view update must schedule a frame instead of synchronously entering MetalKit drawing")
        #expect(view.isPaused)
        #expect(!view.enableSetNeedsDisplay)
    }

    @Test(arguments: AtmosphereKind.allCases)
    func nativeSurfaceLoadsWhenPausedAndTracksWindowSize(kind: AtmosphereKind) async throws {
        let rainScene = WeatherRainScene()
        let frameRateMonitor = WeatherFrameRateMonitor()
        let root = AtmosphereView(kind: kind, isAnimating: false, rainScene: kind == .rain ? rainScene : nil)
            .overlay { if kind == .rain { WeatherRainGlassOverlay(scene: rainScene) } }
            .environment(\.weatherFrameRateMonitor, frameRateMonitor)
        #if os(macOS)
        let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: 480, height: 780),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        #else
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: root)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let host = try #require(controller.view)
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif

        // Wait for the real asynchronous resource load, then require a native Metal surface.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (findSurface(in: host) == nil || findSurface(in: host)?.isPaused == false) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let surface = try #require(findSurface(in: host))
        #expect(surface.window != nil)
        #expect(surface.isPaused)
        #expect(surface.bounds.width > 0 && surface.bounds.height > 0)
        #expect(surface.drawableSize.width > 0 && surface.drawableSize.height > 0)
        #expect(min(surface.drawableSize.width, surface.drawableSize.height) <= (kind == .rain ? 900 : 600))
        #expect(max(surface.drawableSize.width, surface.drawableSize.height) <= (kind == .rain ? 1950 : 1300))
        #expect(abs(surface.drawableSize.width / surface.drawableSize.height - surface.bounds.width / surface.bounds.height) < 0.01)
        #expect(surface.colorPixelFormat == .bgra8Unorm)
        let metalLayer = try #require(surface.layer as? CAMetalLayer)
        #expect(metalLayer.colorspace?.name == CGColorSpace.sRGB)
        #expect(metalLayer.isOpaque == (kind != .fogBackdrop))
        #expect(surface.delegate != nil)
        let coordinator = try #require(surface.delegate as? AtmosphereNativeView.Coordinator)
        let observer = SurfaceFrameObserver(coordinator: coordinator)
        surface.delegate = observer
        let original = coordinator.settings
        let changed = AtmosphereNativeView(renderer: original.renderer, intensity: 0.5, wind: original.wind,
                                      quality: original.quality, framesPerSecond: original.framesPerSecond,
                                      isAnimating: false, onFailure: { Issue.record("\($0)") }, rainScene: original.rainScene,
                                      frameRateMonitor: frameRateMonitor)
        coordinator.update(changed, view: surface)
        #expect(!surface.isPaused, "A static settings change must request one new frame")
        try await requireSubmittedStaticFrame(surface)
        let frame = try #require(observer.lastFrame)
        #expect(frame.width == Int(surface.drawableSize.width))
        #expect(frame.height == Int(surface.drawableSize.height))
        #expect(frame.pixelFormat == .bgra8Unorm)

        let parent = try #require(surface.superview)
        surface.removeFromSuperview()
        #expect(surface.isPaused, "Detached surfaces must stop their frame clock")
        parent.addSubview(surface)
        #expect(!surface.isPaused, "Reattaching a static surface must redraw even when its size is unchanged")
        try await requireSubmittedStaticFrame(surface)

        let animated = AtmosphereNativeView(renderer: original.renderer, intensity: changed.intensity,
                                           wind: original.wind, quality: original.quality,
                                           framesPerSecond: 30, isAnimating: true,
                                           onFailure: { Issue.record("\($0)") }, rainScene: original.rainScene,
                                           frameRateMonitor: frameRateMonitor)
        #if targetEnvironment(simulator)
        coordinator.update(animated, view: surface)
        await Task.yield()
        #expect(frameRateMonitor.reading == .unavailable,
            "The simulator cannot prove presentation timing; it must not show a measured FPS")
        #else
        let firstAnimatedFrame = observer.presentedAnimationFrames
        coordinator.update(animated, view: surface)
        let animationDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        while observer.presentedAnimationFrames - firstAnimatedFrame < 60 && ContinuousClock.now < animationDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(observer.presentedAnimationFrames - firstAnimatedFrame >= 60, "A visible surface must present at least 60 animated frames")
        #endif
        #expect(!surface.isPaused)
        coordinator.update(changed, view: surface)
        #expect(surface.isPaused, "Stopping animation must pause the frame clock without another settings change")
        if kind == .rain {
            #expect(rainScene.hasPresentationTarget(owner: coordinator))
            let replacement = NSObject()
            rainScene.bind(owner: replacement, device: original.renderer.device, requestFrame: {})
            coordinator.update(changed, view: surface)
            #expect(rainScene.hasPresentationTarget(owner: replacement), "A retiring rain view's settings update cannot reclaim the foreground")
            rainScene.unbind(owner: coordinator)
            #expect(rainScene.hasPresentationTarget(owner: replacement), "An old rain view cannot detach the replacement weather owner")
            rainScene.unbind(owner: replacement)
            #expect(!rainScene.hasPresentationTarget(owner: replacement), "Leaving rain must hide foreground droplets")
        }
    }

    private func requireSubmittedStaticFrame(_ surface: MTKView) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !surface.isPaused && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(surface.window != nil)
        try #require(surface.isPaused, "A static surface must pause after submitting its requested frame")
    }

    #if os(macOS)
    private func findSurface(in view: NSView) -> MTKView? {
        if let surface = view as? MTKView { return surface }
        for child in view.subviews {
            if let surface = findSurface(in: child) { return surface }
        }
        return nil
    }
    #else
    private func findSurface(in view: UIView) -> MTKView? {
        if let surface = view as? MTKView { return surface }
        for child in view.subviews {
            if let surface = findSurface(in: child) { return surface }
        }
        return nil
    }
    #endif
}

@MainActor
struct FogVolumeRenderingTests {
    private let width = 640
    private let height = 480

    @Test(arguments: [800, 1800, 5000])
    func fogDensityVariesSmoothlyAcrossTheCanvas(maxParticles: Int) throws {
        let config = CinematicFogConfiguration(targetFPS: 60, maxParticles: maxParticles)
        let fog = FullScreenFogRenderer(config: config)
        let first = try alphaFrame(fog)
        fog.update(deltaTime: 0.4)
        let later = try alphaFrame(fog)
        #expect(first != later)

        for frame in [first, later] {
            let range = Int(try #require(frame.max())) - Int(try #require(frame.min()))
            #expect(range > 20, "The fog must retain visible density variation")
            var largestStep = 0
            for y in 1..<height {
                for x in 1..<width {
                    let i = y * width + x
                    let alpha = Int(frame[i])
                    largestStep = max(largestStep, abs(alpha - Int(frame[i - 1])), abs(alpha - Int(frame[i - width])))
                }
            }
            // The 0.4 maximum opacity spans at least 15 pixels between samples at this size.
            #expect(largestStep <= 8, "Adjacent pixels must blend across density samples")
        }
    }

    @Test func clearingAFogPatchFollowsThePointerBetweenSamples() throws {
        let fog = FullScreenFogRenderer(config: .init(targetFPS: 60, maxParticles: 5000))
        let x = 341, y = 301, radius = 12
        let zone = WeatherRainClearZone(center: CGPoint(x: x, y: y), radius: CGFloat(radius), strength: 1)
        let base = try alphaFrame(fog)
        let cleared = try alphaFrame(fog, zones: [zone])
        let center = y * width + x
        #expect(base[center] > 30)
        #expect(cleared[center] < base[center] / 8)
        let overlap = try alphaFrame(fog, zones: [zone, zone])
        for offset in [-radius / 2, radius / 2] {
            let i = center + offset
            let fraction = Double(cleared[i]) / Double(base[i])
            #expect((0.35...0.65).contains(fraction))
            #expect(abs(Double(overlap[i]) / Double(base[i]) - fraction * fraction) < 0.04)
        }
        #expect(cleared[center + radius + 1] == base[center + radius + 1])
        #expect(cleared[center - (radius + 1) * width] == base[center - (radius + 1) * width])
        let aged = WeatherRainClearZone(center: zone.center, radius: 80, strength: 1, createdAt: .distantPast)
        #expect(try alphaFrame(fog, zones: [aged]) == base, "An expired sweep must leave every fog pixel intact")
        let zero = WeatherRainClearZone(center: zone.center, radius: 80, strength: 0)
        #expect(try alphaFrame(fog, zones: [zero]) == base)
        let weak = WeatherRainClearZone(center: zone.center, radius: 80, strength: 0.25)
        let dimmed = try alphaFrame(fog, zones: [weak])
        #expect(abs(Double(dimmed[center]) / Double(base[center]) - 0.75) < 0.03)
    }

    @Test(arguments: [60, 120, 240])
    func fogRequiresADeliberateSweepAndCountsAContinuousStrokeOnce(inputHz: Int) throws {
        let manager = InteractiveClearManager(automaticallyStarts: false)
        manager.resetDisperseState(for: .foggy)
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0...inputHz {
            let t = Double(i) / Double(inputHz)
            manager.handleMouseMove(CGPoint(x: 200 + t * 140, y: 480), at: start + t)
        }
        #expect(manager.clearZones.isEmpty)
        #expect(manager.disperseEnergy == 0)
        #expect(manager.globalOpacity == 1)

        for i in 0...inputHz / 2 {
            let t = Double(i) / Double(inputHz)
            manager.handleMouseMove(CGPoint(x: 340 + t * 1600, y: 480), at: start + 2 + t)
        }
        #expect(manager.disperseEnergy == 35)
        try #require(manager.clearZones.count == 1)
        let sweep = manager.clearZones[0].weatherRenderZone
        let began = try #require(sweep.createdAt)
        #expect(sweep.fogStrength(at: began) > 0)
        #expect(abs(sweep.fogStrength(at: began.addingTimeInterval(0.5)) - sweep.strength / 2) < 0.001)
        #expect(sweep.fogStrength(at: began.addingTimeInterval(1)) == 0)

        // Re-entering far from the exit is a new pointer sequence.
        manager.endPointerInteraction()
        manager.handleMouseMove(CGPoint(x: 10, y: 10), at: start + 3)
        #expect(manager.clearZones.count == 1)
        #expect(manager.disperseEnergy == 35)
        manager.resetDisperseState(for: .rainy)
        manager.handleMouseMove(CGPoint(x: 10, y: 10), at: start + 4)
        #expect(manager.clearZones.count == 1, "Rain still responds to ordinary pointer motion")
    }

    @Test func fogRecognizesACoalescedSweepWithoutCountingAPauseOrTeleport() {
        let manager = InteractiveClearManager(automaticallyStarts: false)
        manager.resetDisperseState(for: .foggy)
        let start = ProcessInfo.processInfo.systemUptime
        // Coordinates and callback intervals observed on the native dashboard.
        for (elapsed, x) in [(0.0, 435.0), (1.687, 438.0), (1.842, 800.0), (2.006, 1164.0)] {
            manager.handleMouseMove(CGPoint(x: x, y: 432), at: start + elapsed)
        }
        #expect(manager.disperseEnergy == 35)
        #expect(manager.clearZones.count == 1)

        manager.resetDisperseState(for: .foggy)
        for (elapsed, x) in [(0.0, 30.0), (1.0, 900.0), (1.17, 915.0), (1.34, 930.0)] {
            manager.handleMouseMove(CGPoint(x: x, y: 432), at: start + 3 + elapsed)
        }
        #expect(manager.disperseEnergy == 0)
        #expect(manager.clearZones.isEmpty)
    }

    @Test func aWeakClearZoneNeverIntensifiesDuringRecovery() {
        var patch = DynamicClearZone(center: .zero, radius: 80, strength: 0.25, maxLifetime: 4)
        patch.update(deltaTime: 1)
        #expect(abs(patch.strength - 0.1875) < 0.0001)
        patch.update(deltaTime: 3)
        #expect(patch.strength == 0)
    }

    private func alphaFrame(_ fog: FullScreenFogRenderer, zones: [WeatherRainClearZone] = []) throws -> [UInt8] {
        let canvas = Canvas { context, size in
            fog.render(context: &context, in: size, clearZones: zones)
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let image = try #require(ImageRenderer(content: canvas).cgImage)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var pixels = [UInt8](repeating: 0, count: width * height)
        try pixels.withUnsafeMutableBytes { buffer in
            let bitmap = try #require(CGContext(data: buffer.baseAddress, width: width, height: height,
                                                bitsPerComponent: 8, bytesPerRow: width,
                                                space: CGColorSpaceCreateDeviceGray(),
                                                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
            bitmap.draw(image, in: bounds)
        }
        return pixels
    }
}

@MainActor
private final class SurfaceFrameObserver: NSObject, MTKViewDelegate {
    struct FrameLayout {
        let width: Int
        let height: Int
        let pixelFormat: MTLPixelFormat
    }

    private let coordinator: AtmosphereNativeView.Coordinator
    private(set) var lastFrame: FrameLayout?
    private(set) var presentedAnimationFrames = 0

    init(coordinator: AtmosphereNativeView.Coordinator) {
        self.coordinator = coordinator
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        coordinator.mtkView(view, drawableSizeWillChange: size)
    }

    func draw(in view: MTKView) {
        // Inspect the real render target inside MetalKit's owning callback, before presentation.
        if let texture = view.currentRenderPassDescriptor?.colorAttachments[0].texture {
            lastFrame = FrameLayout(width: texture.width, height: texture.height, pixelFormat: texture.pixelFormat)
        }
        #if !targetEnvironment(simulator)
        let isAnimating = coordinator.settings.isAnimating
        if let drawable = view.currentDrawable {
            drawable.addPresentedHandler { [weak self] presented in
                guard isAnimating, presented.presentedTime > 0 else { return }
                Task { @MainActor [weak self] in
                    self?.presentedAnimationFrames += 1
                }
            }
        }
        #endif
        coordinator.draw(in: view)
    }
}

@MainActor
private final class DrawTrackingMetalView: MTKView {
    private(set) var drawCalls = 0

    override func draw() { drawCalls += 1 }
}
