import AppKit
import Foundation
import SkyBridgeCore

/// 为 SwiftUI 提供 Apple ID 设备链数据的 Service 抽象
@MainActor
public protocol CloudDeviceService: Sendable {
 /// 获取当前 Apple ID 下所有已注册设备
    func fetchDevices() async throws -> [iCloudDevice]

 /// 刷新本机心跳（可选，用于在线状态更准确）
    func refreshHeartbeat() async throws
    
 /// 获取本机设备 ID
    var currentDeviceId: String? { get }
}

@MainActor
public final class DefaultCloudDeviceService: CloudDeviceService {
    public static let shared = DefaultCloudDeviceService()

    private let manager = iCloudDeviceDiscoveryManager.shared

    public init() {}

    public func fetchDevices() async throws -> [iCloudDevice] {
        if manager.isStarted {
            await manager.refreshDevices()
        } else {
            await manager.startDiscovery()
        }
        try Self.requireReady(manager.discoveryStatus)
        return manager.discoveredDevices
    }

    static func requireReady(_ status: iCloudDeviceDiscoveryManager.DiscoveryStatus) throws {
        switch status {
        case .ready:
            return
        case let .error(message):
            throw NSError(domain: "SkyBridge.iCloudDiscovery", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        case .idle, .checking, .discovering:
            throw NSError(domain: "SkyBridge.iCloudDiscovery", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "iCloud 设备清单尚未就绪"])
        }
    }

    public func refreshHeartbeat() async throws {
        if manager.isStarted {
            await manager.updateHeartbeat()
        } else {
            await manager.startDiscovery()
        }
        try Self.requireReady(manager.discoveryStatus)
    }
    
    public var currentDeviceId: String? {
        manager.currentDevice?.id
    }
}

/// Preview 专用 Service
public final class PreviewCloudDeviceService: CloudDeviceService, @unchecked Sendable {
    public init() {}
    
    public func fetchDevices() async throws -> [iCloudDevice] {
        [
            iCloudDevice(
                id: "local-mac",
                name: "Preview MacBook Pro",
                model: "MacBookPro18,4",
                osVersion: "macOS 14.1",
                appVersion: "1.0.0",
                lastSeen: Date(),
                capabilities: [.remoteDesktop, .fileTransfer],
                isOnline: true,
                networkType: .wifi,
                ipAddress: "192.168.1.5"
            ),
            iCloudDevice(
                id: "iphone",
                name: "Preview iPhone",
                model: "iPhone16,2",
                osVersion: "iOS 18.0",
                appVersion: "1.0.0",
                lastSeen: Date().addingTimeInterval(-600),
                capabilities: [.clipboard, .calls],
                isOnline: false,
                networkType: .cellular,
                ipAddress: nil
            )
        ]
    }

    public func refreshHeartbeat() async throws {
 // Preview 模式下不做任何操作
    }
    
    public var currentDeviceId: String? {
        "local-mac"
    }
}

@MainActor
enum PairedMacDirectorySharing {
    static func approvalWindow(main: NSWindow?, key: NSWindow?, ordered: [NSWindow]) -> NSWindow? {
        let eligible = { (w: NSWindow) in
            w.isVisible && !w.isMiniaturized && w.canBecomeMain && !(w is NSPanel)
        }
        let candidates = ordered.filter(eligible)
        let primary = candidates.first { $0.identifier?.rawValue == "main" }
        let chosen = primary ?? main.flatMap { eligible($0) ? $0 : nil }
            ?? key.flatMap { eligible($0) ? $0 : nil }
            ?? (candidates.count == 1 ? candidates[0] : nil)
        guard let chosen, chosen.attachedSheet == nil else { return nil }
        return chosen
    }

    static func install() {
        ICloudDirectorySharing.shared.install(open: { peer, finish in
            guard let window = approvalWindow(main: NSApp.mainWindow, key: NSApp.keyWindow, ordered: NSApp.orderedWindows) else { return nil }
            let alert = NSAlert()
            alert.messageText = "共享 iCloud 设备清单？"
            alert.informativeText = "已配对的 " + peer + " 请求查看 SkyBridge iCloud 页中的设备名称、型号、在线状态和最近出现时间。此次授权仅用于这一次同步。"
            alert.addButton(withTitle: "拒绝")
            alert.addButton(withTitle: "共享一次")
            let attention = NSApp.isActive ? nil : NSApp.requestUserAttention(.informationalRequest)
            alert.beginSheetModal(for: window) { result in
                if let attention { NSApp.cancelUserAttentionRequest(attention) }
                finish(result == .alertSecondButtonReturn)
            }
            return { if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .abort) } }
        }, read: {
            let service = DefaultCloudDeviceService.shared
            let devices = try await service.fetchDevices()
            return try CloudDevicePresentationPolicy.visibleICloudDevices(from: devices, currentDeviceId: service.currentDeviceId).map {
                try SharedICloudDevice(name: $0.name, model: $0.model, online: $0.isOnline, lastSeen: $0.lastSeen)
            }
        })
    }
}
