import XCTest

final class DashboardWeatherEffectsPerformanceContractTests: XCTestCase {
    func testBothDashboardsUseTheSameSceneAndReserveTheAdditionalBackdropForFog() throws {
        let mac = try repositorySource("Sources/SkyBridgeCore/Weather/WeatherEffectView.swift")
        let ios = try repositorySource("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Views/Dashboard/DashboardWeatherEffectsView.swift")
        let dashboard = try repositorySource("Sources/SkyBridgeCompassApp/Dashboard/DashboardBackgroundView.swift")
        let shared = try repositorySource("Packages/SkyBridgeWeatherRendering/Sources/SkyBridgeWeatherRendering/DashboardWeatherScene.swift")
        for adapter in [mac, ios] {
            XCTAssertEqual(Self.countOccurrences(of: "DashboardWeatherScene(", in: adapter), 1)
            XCTAssertFalse(adapter.contains("TimelineView("))
            XCTAssertFalse(adapter.contains("WeatherParticleField("))
            XCTAssertTrue(adapter.contains("glassRegions: glassRegions, rainScene: rainScene"))
            XCTAssertTrue(adapter.contains("thermal != .serious && thermal != .critical"))
        }
        for renderer in ["CinematicClearSkyView", "CinematicCloudView", "CinematicRainView", "CinematicSnowView", "CinematicFogVolume", "CinematicHazeView"] {
            XCTAssertEqual(Self.countOccurrences(of: renderer + "(", in: shared), 1, renderer)
        }
        XCTAssertTrue(shared.contains("let storm = condition == .stormy"))
        XCTAssertTrue(shared.contains("allowsLightning: allowsLightning"))
        XCTAssertTrue(ios.contains("if weather.condition == .foggy"))
        XCTAssertTrue(dashboard.contains("weatherManager.currentTheme.condition == .foggy"))
        XCTAssertEqual(Self.countOccurrences(of: "GlobalHazeBackground(", in: dashboard), 1)
        XCTAssertEqual(Self.countOccurrences(of: "WeatherFogBackdrop(", in: ios), 1)
        XCTAssertTrue(ios.contains("scenePhase == .active"))
        XCTAssertTrue(mac.contains("!remoteDesktopActive"))
        XCTAssertTrue(ios.contains("weather.condition != .unknown"))
    }

    func testIOSDashboardViewUsesExtractedWeatherBackgroundLayer() throws {
        let source = try repositorySource(
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Views/Dashboard/DashboardView.swift"
        )

        XCTAssertTrue(source.contains("DashboardWeatherEffectsBackgroundLayer("))
        XCTAssertTrue(source.contains("isHomeVisible: selectedTab == .home"))
        XCTAssertTrue(source.contains("isHomeVisible &&"))
        XCTAssertTrue(source.contains("let highLoadMode = fileTransferManager.isTransferring || remoteDesktopManager.isStreaming"))
        XCTAssertTrue(source.contains("let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled"))
        XCTAssertTrue(source.contains("let thermalPressureMode = thermalState == .serious || thermalState == .critical"))
        XCTAssertTrue(source.contains("let shouldAnimateBackground ="))
        XCTAssertTrue(source.contains("let shouldRunWeatherEffects ="))
        XCTAssertTrue(source.contains("!highLoadMode &&"))
        XCTAssertTrue(source.contains("!reduceMotion &&"))
        XCTAssertTrue(source.contains("!lowPowerMode &&"))
        XCTAssertTrue(source.contains("!thermalPressureMode &&"))
        XCTAssertTrue(source.contains("!reduceTransparency &&"))
        XCTAssertTrue(source.contains("!differentiateWithoutColor"))
        XCTAssertTrue(source.contains("if shouldAnimateBackground"))
        XCTAssertTrue(source.contains(".id(animationPolicyGeneration)"))
        XCTAssertFalse(source.contains("CinematicRainEffectView_iOS"))
        XCTAssertFalse(source.contains("CinematicSnowEffectView_iOS"))
        XCTAssertFalse(source.contains("CinematicClearSkyEffectView_iOS"))
        XCTAssertFalse(source.contains("private struct WeatherEffectsBackgroundLayer"))
    }

    func testMacCinematicWeatherEffectsDoNotWriteStateEveryFrame() throws {
        let shared = "Packages/SkyBridgeWeatherRendering/Sources/SkyBridgeWeatherRendering/"
        let timeline = try repositorySource(shared + "WeatherSceneTimeline.swift")
        XCTAssertTrue(timeline.contains("if isAnimating"))
        XCTAssertTrue(timeline.contains("frame.date.timeIntervalSince(epoch)"))
        XCTAssertTrue(timeline.contains("content(0)"))
        for file in ["CinematicClearSkyView.swift", "CinematicSnowView.swift", "CinematicFogVolume.swift"] {
            let source = try repositorySource(shared + file)
            XCTAssertEqual(Self.countOccurrences(of: "WeatherSceneTimeline(", in: source), 1)
            XCTAssertFalse(source.contains(".onChange(of: time"))
            XCTAssertFalse(source.contains("Timer.scheduledTimer"))
            XCTAssertFalse(source.contains("Task { @MainActor"))
        }
    }

    func testMacDashboardStagesHeavyFirstFrameWork() throws {
        let dashboardSource = try repositorySource(
            "Sources/SkyBridgeCompassApp/Dashboard/DashboardView.swift"
        )
        let contentSource = try repositorySource(
            "Sources/SkyBridgeCompassApp/Dashboard/Sections/DashboardContentView.swift"
        )
        let backgroundSource = try repositorySource(
            "Sources/SkyBridgeCompassApp/Dashboard/DashboardBackgroundView.swift"
        )
        let appSource = try repositorySource(
            "Sources/SkyBridgeCompassApp/SkyBridgeCompassApp.swift"
        )

        XCTAssertTrue(dashboardSource.contains("private enum DashboardPresentationPhase"))
        XCTAssertTrue(dashboardSource.contains("presentationPhase = .animatedBackground"))
        XCTAssertTrue(dashboardSource.contains("presentationPhase = .fullContent"))
        XCTAssertTrue(dashboardSource.contains("showDeferredContent: presentationPhase.enablesDeferredContent"))
        XCTAssertEqual(
            Self.countOccurrences(of: "ScrollView {", in: contentSource),
            0,
            "DashboardContentView must rely on the owning Dashboard scroll view instead of nesting scroll containers."
        )
        XCTAssertTrue(contentSource.contains("LazyVStack(spacing: sectionSpacing)"))
        XCTAssertTrue(backgroundSource.contains("weatherManager.currentWeather != nil"))
        XCTAssertTrue(backgroundSource.contains("enableWeatherEffects"))
        XCTAssertFalse(
            appSource.contains(".animation(.easeInOut(duration: 0.25), value: authModel.currentSession != nil)"),
            "Authentication routing must not retain both heavyweight roots for an implicit transition animation."
        )
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    private func repositorySource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
