import SwiftUI
import SkyBridgeWeatherRendering

@main
struct CloudRenderingHost: App {
    private let isRunningRenderingTests = ProcessInfo.processInfo.arguments.contains("--weather-rendering-tests")
    private let previewCode = ProcessInfo.processInfo.arguments
        .first { $0.hasPrefix("--weather-code=") }
        .flatMap { Int($0.dropFirst("--weather-code=".count)) }

    var body: some Scene {
        WindowGroup {
            Group {
                if isRunningRenderingTests {
                    // Each test owns its rendering workload and any native test window.
                    Color.black
                } else if let previewCode {
                    WeatherFramePreview(condition: .reported(code: previewCode))
                } else {
                    CinematicHazeView(wind: 0.25)
                }
            }
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
        }
    }
}

/// Fixed viewport and paused presentation for comparing actual native frames.
/// The registration border lies outside the weather viewport.
private struct WeatherFramePreview: View {
    let condition: DashboardWeatherCondition

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.065, blue: 0.115)
            if condition == .foggy {
                WeatherFogBackdrop(framesPerSecond: 60, isAnimating: false)
            }
            DashboardWeatherScene(condition: condition, windSpeed: 15, aqi: 125, isAnimating: false,
                                  glassRegions: [WeatherGlassRegion(bounds: CGRect(x: 44, y: 56, width: 230, height: 115),
                                                                   cornerRadius: 18)])
        }
        .frame(width: 320, height: 240)
        .clipped()
        .padding(3)
        .background { Color(.sRGB, red: 1, green: 0, blue: 1, opacity: 1) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
    }
}
