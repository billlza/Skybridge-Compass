#if os(macOS)
import SwiftUI
import SkyBridgeWeatherRendering

public struct CinematicSnowEffectView: View {
    @ObservedObject private var clearManager: InteractiveClearManager
    @State private var remoteDesktopActive = false

    public init(clearManager: InteractiveClearManager) {
        self.clearManager = clearManager
    }

    public var body: some View {
        DashboardWeatherScene(condition: .snowy, isAnimating: !remoteDesktopActive,
                              particlesVisible: !remoteDesktopActive, globalOpacity: clearManager.globalOpacity,
                              clearZones: clearManager.clearZones.map(\.weatherRenderZone))
            .onAppear { clearManager.start() }
            .onReceive(RemoteDesktopManager.shared.metrics) { remoteDesktopActive = $0.activeSessions > 0 }
    }
}
#endif
