import Foundation
import Combine
import SkyBridgeCore

@MainActor
public final class CloudDeviceListViewModel: ObservableObject {
    @Published public var devices: [iCloudDevice] = []
    public enum DirectoryStatus: Equatable {
        case idle, loading, ready
        case unavailable(String)
    }

    @Published public private(set) var directoryStatus: DirectoryStatus = .idle
    public var isLoading: Bool { directoryStatus == .loading }
    @Published public var errorMessage: String?

    private let service: any CloudDeviceService

    public init(service: any CloudDeviceService = DefaultCloudDeviceService.shared) {
        self.service = service
    }

 /// 给 SwiftUI 用的入口
    public func load() {
        Task { await loadAsync() }
    }
    
    public var currentDeviceId: String? {
        service.currentDeviceId
    }

    private func loadAsync() async {
        guard !isLoading else { return }
        directoryStatus = .loading
        do {
            devices = try await service.fetchDevices()
            directoryStatus = .ready
        } catch {
            devices.removeAll()
            directoryStatus = .unavailable(error.localizedDescription)
        }
    }
    
    public func connectToDevice(_ device: iCloudDevice) {
        Task { await connectToDeviceAsync(device) }
    }

    public func connectToDeviceAsync(_ device: iCloudDevice) async {
        do {
            guard let liveDevice = UnifiedOnlineDeviceManager.shared.resolvedOnlineDevice(for: device),
                  UnifiedOnlineDeviceManager.shared.hasResolvedConnectableControlRoute(for: liveDevice) else {
                errorMessage = "没有发现这台设备的本地 P2P/Bonjour 端点，iCloud 自动连接暂不可用。请确认 iPad 与 Mac 在同一局域网、SkyBridge 在前台，并刷新设备。"
                return
            }

            try await OnlineDeviceConnectionCoordinator.connect(to: liveDevice)
            errorMessage = nil
        } catch {
            let localized = HandshakeErrorLocalizer.localizedMessage(for: error)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            errorMessage = localized.isEmpty ? error.localizedDescription : localized
            SkyBridgeLogger.discovery.error("iCloud device connect failed: \(device.name, privacy: .public) \(error.localizedDescription, privacy: .public)")
        }
    }

 // MARK: - Compatibility Properties
    
    public var authorizedDevices: [iCloudDevice] {
        CloudDevicePresentationPolicy.visibleICloudDevices(
            from: devices,
            currentDeviceId: currentDeviceId
        )
    }
    
    public var accountStatusDescription: String {
        let key = switch directoryStatus {
        case .idle: "discovery.icloud.status.idle"
        case .loading: "discovery.icloud.status.syncing"
        case .ready: "discovery.icloud.status.synced"
        case .unavailable: "discovery.icloud.status.unavailable"
        }
        return LocalizationManager.shared.localizedString(key)
    }

    public var directoryError: String? {
        guard case let .unavailable(message) = directoryStatus else { return nil }
        return message
    }
    
    public func refreshDevices() async {
        await loadAsync()
    }
}
