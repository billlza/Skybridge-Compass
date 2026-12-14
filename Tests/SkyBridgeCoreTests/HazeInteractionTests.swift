import Combine
import Foundation
import Testing
@testable import SkyBridgeWeatherRendering

struct HazeInteractionTests {
    // A busy peer on the suite's main actor can starve the render loop for
    // longer than the 1.8 s clear window. Measure on a fresh main actor in
    // each child process, retaining the real update loop and its deadlines.
    @Test func activeWeatherWindowResumesAPausedDispersalClock() async throws {
        try await #require(processExitsWith: .success) {
            try await HazeInteractionTests.verifyResumedClock()
        }
    }

    @MainActor
    private static func verifyResumedClock() async throws {
        let manager = InteractiveClearManager(automaticallyStarts: false)
        manager.resetDisperseState(for: .foggy)
        manager.start()
        defer { manager.stop() }
        manager.stopUpdateLoop()
        // The surface is still mounted while a sheet or a different window is active.
        manager.start()
        manager.triggerTripleWaveBoost()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        // Capture the first frame synchronously. The test task may not run
        // again until after the 1.8-second clear window and normal recovery.
        var firstFrame: (opacity: Double, at: ContinuousClock.Instant)?
        let observation = manager.$globalOpacity.dropFirst().prefix(1).sink { opacity in
            firstFrame = (opacity, .now)
        }
        defer { observation.cancel() }
        while firstFrame == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let frame = try #require(firstFrame)
        #expect(frame.opacity == 0)
        #expect(frame.at < deadline)
    }

    @Test func mouseWaveStillDispersesRecoversAndResets() async throws {
        try await #require(processExitsWith: .success) {
            try await HazeInteractionTests.verifyMouseWave()
        }
    }

    @MainActor
    private static func verifyMouseWave() async throws {
        let manager = InteractiveClearManager()
        defer { manager.stop() }
        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !manager.isStarted && ContinuousClock.now < startupDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(manager.isStarted)
        manager.resetDisperseState()

        let now = ProcessInfo.processInfo.systemUptime
        manager.mouseTracker.trail = (0..<4).map { index in
            MouseTrailPoint(position: CGPoint(x: CGFloat(index) * 120, y: 200),
                            timestamp: now - 0.12 + Double(index) * 0.03, velocity: 2000)
        }
        manager.handleMouseMove(CGPoint(x: 480, y: 200))
        #expect(manager.disperseEnergy == 35)
        #expect(!manager.clearZones.isEmpty)

        let fadeDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while manager.globalOpacity >= 0.98 && ContinuousClock.now < fadeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.globalOpacity < 0.98)
        #expect(manager.disperseEnergy > 0 && manager.disperseEnergy < 35,
                "The original update loop must recover energy after the mouse stops")

        manager.resetDisperseState()
        #expect(manager.globalOpacity == 1)
        #expect(manager.disperseEnergy == 0)
        #expect(manager.clearZones.isEmpty)
    }
}
