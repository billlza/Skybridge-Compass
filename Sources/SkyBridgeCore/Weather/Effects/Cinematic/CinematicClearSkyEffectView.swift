#if os(macOS)
import SwiftUI
import SkyBridgeWeatherRendering

public struct CinematicClearSkyEffectView: View {
    @ObservedObject private var clearManager: InteractiveClearManager
    @State private var remoteDesktopActive = false

    public init(clearManager: InteractiveClearManager) {
        self.clearManager = clearManager
    }

    public var body: some View {
        DashboardWeatherScene(condition: .clear, isAnimating: !remoteDesktopActive,
                              particlesVisible: !remoteDesktopActive, globalOpacity: clearManager.globalOpacity)
            .onAppear { clearManager.start() }
            .onReceive(RemoteDesktopManager.shared.metrics) { remoteDesktopActive = $0.activeSessions > 0 }
    }
}
#endif
