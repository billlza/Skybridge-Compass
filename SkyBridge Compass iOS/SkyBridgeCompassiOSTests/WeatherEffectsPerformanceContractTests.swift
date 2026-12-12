import XCTest
@testable import SkyBridgeCompass_iOS

@available(iOS 17.0, *)
final class WeatherEffectsPerformanceContractTests: XCTestCase {
    func testReportedConditionsKeepTheirStoredIdentityAndUseDesktopProviderRules() throws {
        let samples: [(Int?, String?, WeatherCondition)] = [
            (0, nil, .clear), (3, nil, .cloudy), (81, nil, .rainy), (73, nil, .snowy),
            (45, nil, .foggy), (143, nil, .haze), (95, nil, .stormy),
            (nil, "snowshowers_night", .snowy), (nil, "heavyrainandthunder_day", .stormy),
            (nil, "clearsky_night", .clear), (nil, nil, .unknown)
        ]
        for (code, text, expected) in samples {
            let condition = WeatherCondition.reported(code: code, description: text)
            XCTAssertEqual(condition, expected)
            XCTAssertEqual(try JSONDecoder().decode(WeatherCondition.self, from: JSONEncoder().encode(condition)), expected)
        }
    }

    func testWeatherRendererLeavesCadenceAndParticlesToTheSharedScene() throws {
        let source = try repositorySource("SkyBridgeCompassiOS/Sources/Views/Dashboard/DashboardWeatherEffectsView.swift")
        XCTAssertEqual(Self.countOccurrences(of: "DashboardWeatherScene(", in: source), 1)
        XCTAssertFalse(source.contains("TimelineView("))
        XCTAssertFalse(source.contains("Canvas("))
        XCTAssertFalse(source.contains("Timer.scheduledTimer"))
        XCTAssertTrue(source.contains("scenePhase == .active"))
        XCTAssertTrue(source.contains("!reduceMotion && !reduceTransparency && !differentiateWithoutColor && !lowPower"))
        XCTAssertTrue(source.contains("thermal != .serious && thermal != .critical"))
        XCTAssertTrue(source.contains("allowsLightning: !differentiateWithoutColor"))
        XCTAssertTrue(source.contains("globalOpacity: interaction.globalOpacity"))
        XCTAssertTrue(source.contains(".onDisappear { interaction.stop() }"))
    }

    func testDashboardViewDoesNotRetainLegacyInlineWeatherEffects() throws {
        let source = try repositorySource(
            "SkyBridgeCompassiOS/Sources/Views/Dashboard/DashboardView.swift"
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

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    private func repositorySource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = root.appendingPathComponent(relativePath)
        return try readRepositorySourceForSourceShapeTests(at: sourceURL)
    }
}
