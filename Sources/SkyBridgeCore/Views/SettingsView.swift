// macOS-exclusive: built on macOS-only APIs (AppKit / IOKit / ScreenCaptureKit / CoreWLAN /
// MetalFX / ServiceManagement / ApplicationServices / CoreGraphics display services).
// Excluded from other platforms so SkyBridgeCore can be the single shared core for iOS as
// well. No behaviour changes on macOS.
#if os(macOS)
import SwiftUI
import Combine
import UserNotifications
import CryptoKit

/// 设置界面 - 提供完整的应用配置和设备管理设置
/// 适配平铺显示模式，符合macOS设计规范
@available(macOS 14.0, *)
public struct SettingsView: View {
    public struct AdditionalPage: Identifiable {
        public let id: String
        fileprivate let content: @MainActor () -> AnyView

        public init<Content: View>(_ titleKey: String, @ViewBuilder content: @escaping @MainActor () -> Content) {
            id = titleKey
            self.content = { AnyView(content()) }
        }
    }

    private let additionalPages: [SettingsTab: [AdditionalPage]]
    @State private var selectedAdditionalPage: String?
    private let onShowAccountDevices: (() -> Void)?
    
 // MARK: - 状态管理
    @StateObject private var settingsManager = SettingsManager.shared
    @StateObject private var localizationManager = LocalizationManager.shared
    @StateObject private var permissionManager = DevicePermissionManager()
    @StateObject private var wifiManager = WiFiManager()
    @StateObject private var bluetoothManager = BluetoothManager()
    @StateObject private var airplayManager = AirPlayManager()
    @StateObject private var videoSettingsManager = VideoTransferSettingsManager.shared
    @StateObject private var remoteDesktopSettingsManager = RemoteDesktopSettingsManager.shared
 // 启用性能模式管理器
    @StateObject private var performanceModeManager = PerformanceModeManager.shared
    @StateObject private var hud = MetalPerformanceHUD.shared
    
    @State private var selectedTab: SettingsTab = .general
    @StateObject private var ftBridge = FileTransferSettingsBridge.shared
    @State private var showingPermissionAlert = false
    @State private var showingResetAlert = false
    @State private var showingExportDialog = false
    @State private var showingImportDialog = false
    @State private var showingTransferPathFallbackAlert = false
    @State private var transferPathFallbackMessage = ""
    @State private var showingTransferPathFailureAlert = false
    @State private var newCustomServiceType = ""
    @State private var cacheSizeDisplay = "..."
    @State private var isCacheOperationInProgress = false
    @State private var cacheOperationMessage: String?
    @State private var requestedProtocolSigningAlgorithm: ProtocolSigningAlgorithm = .mlDSA65
    @State private var requestedProtocolSigningSecureEnclave = false
    @State private var cacheOperationIsError = false
    @State private var settingsFileOperationError: String?

    private let applicationCacheService = ApplicationCacheService.shared
    
 // MARK: - 设置标签页
    public enum SettingsTab: String, CaseIterable {
        case general
        case network
        case devices
        case fileTransfer
        case remoteDesktop
        case systemMonitor
        case permissions
        case advanced
        
        @MainActor var localizedName: String {
            switch self {
            case .general:
                return LocalizationManager.shared.localizedString("settings.tab.general")
            case .network:
                return LocalizationManager.shared.localizedString("settings.tab.network")
            case .devices:
                return LocalizationManager.shared.localizedString("settings.tab.devices")
            case .fileTransfer:
                return LocalizationManager.shared.localizedString("settings.tab.fileTransfer")
            case .remoteDesktop:
                return LocalizationManager.shared.localizedString("settings.tab.remoteDesktop")
            case .systemMonitor:
                return LocalizationManager.shared.localizedString("settings.tab.systemMonitor")
            case .permissions:
                return LocalizationManager.shared.localizedString("settings.tab.permissions")
            case .advanced:
                return LocalizationManager.shared.localizedString("settings.tab.advanced")
            }
        }
        
        var iconName: String {
            switch self {
            case .general:
                return "gearshape"
            case .network:
                return "network"
            case .devices:
                return "externaldrive.connected.to.line.below"
            case .fileTransfer:
                return "folder.badge.gearshape"
            case .remoteDesktop:
                return "display"
            case .systemMonitor:
                return "chart.line.uptrend.xyaxis"
            case .permissions:
                return "lock.shield"
            case .advanced:
                return "slider.horizontal.3"
            }
        }
    }
    
    public init(onShowAccountDevices: (() -> Void)? = nil,
                additionalPages: [SettingsTab: [AdditionalPage]] = [:]) {
        self.onShowAccountDevices = onShowAccountDevices
        self.additionalPages = additionalPages
    }
    
    public var body: some View {
        VStack(spacing: 0) {
 // 顶部标题栏
            settingsHeader
                .skyBridgeContentGlass(cornerRadius: 14, reading: true)
            
            Divider()
            
 // 主要内容区域 - 使用HStack布局
            HStack(spacing: 0) {
 // 左侧设置分类列表
                settingsSidebar
                    .frame(width: 200)
                    .skyBridgeContentGlass(cornerRadius: 14, reading: true)
                
                Divider()
                
 // 右侧详细设置内容（大块液态玻璃面板）
                VStack {
                    Group {
                        if let page = currentAdditionalPage {
                            VStack(alignment: .leading, spacing: 16) {
                                HStack(spacing: 12) {
                                    Button { selectedAdditionalPage = nil } label: {
                                        Label(selectedTab.localizedName, systemImage: "chevron.backward")
                                    }
                                    .skyBridgeSecondaryButton()
                                    .accessibilityIdentifier("settings.back-to-category")
                                    Divider().fixedSize()
                                    Text(localizationManager.localizedString(page.id)).font(.headline)
                                }
                                page.content()
                                    .skyBridgeContentGlassViewport()
                            }
                            .padding(.horizontal, 30)
                            .padding(.vertical, 20)
                        } else {
                            settingsDetail
                        }
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .padding(16)

                .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupBoxStyle(SettingsPanelGroupStyle())
        .alert(localizationManager.localizedString("alert.permissions.title"), isPresented: $showingPermissionAlert) {
            Button(localizationManager.localizedString("action.openSystemPreferences")) {
                permissionManager.openSystemPreferences()
            }
            Button(localizationManager.localizedString("action.cancel"), role: .cancel) {}
        } message: {
            Text(localizationManager.localizedString("alert.permissions.message"))
        }
        .alert(localizationManager.localizedString("alert.reset.title"), isPresented: $showingResetAlert) {
            Button(localizationManager.localizedString("action.reset"), role: .destructive) {
                resetAllSettings()
            }
            Button(localizationManager.localizedString("action.cancel"), role: .cancel) {}
        } message: {
            Text(localizationManager.localizedString("alert.reset.message"))
        }
        .fileExporter(
            isPresented: $showingExportDialog,
            document: SettingsDocument(data: Data()), // 临时空数据，实际导出在回调中处理
            contentType: .json,
            defaultFilename: localizationManager.localizedString("settings.general.export.defaultFilename")
        ) { result in
            switch result {
            case .success(let url):
 // 使用Task来处理异步导出操作，遵循Swift并发最佳实践
                Task { @MainActor in
                    do {
                        let exportedURL = try await settingsManager.exportSettings()
 // 将导出的文件复制到用户选择的位置
                        try await Task.detached(priority: .userInitiated) {
                            try FileManager.default.copyItem(at: exportedURL, to: url)
                        }.value
                    } catch {
                        let operationError = error as NSError
                        SkyBridgeLogger.ui.error(
                            "导出设置失败: domain=\(operationError.domain, privacy: .private) code=\(operationError.code, privacy: .public)"
                        )
                        settingsFileOperationError = error.localizedDescription
                    }
                }
            case .failure(let error):
                let operationError = error as NSError
                SkyBridgeLogger.ui.error(
                    "导出设置面板失败: domain=\(operationError.domain, privacy: .private) code=\(operationError.code, privacy: .public)"
                )
                settingsFileOperationError = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $showingImportDialog,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
 // 使用Task来处理异步导入操作，遵循Swift并发最佳实践
                    Task { @MainActor in
                        do {
                            try await settingsManager.importSettings(from: url)
                        } catch {
                            let operationError = error as NSError
                            SkyBridgeLogger.ui.error(
                                "导入设置失败: domain=\(operationError.domain, privacy: .private) code=\(operationError.code, privacy: .public)"
                            )
                            settingsFileOperationError = error.localizedDescription
                        }
                    }
                }
            case .failure(let error):
                let operationError = error as NSError
                SkyBridgeLogger.ui.error(
                    "导入设置面板失败: domain=\(operationError.domain, privacy: .private) code=\(operationError.code, privacy: .public)"
                )
                settingsFileOperationError = error.localizedDescription
            }
        }
        .alert(
            "设置文件操作失败",
            isPresented: Binding(
                get: { settingsFileOperationError != nil },
                set: { if !$0 { settingsFileOperationError = nil } }
            )
        ) {
            Button(localizationManager.localizedString("action.ok"), role: .cancel) {
                settingsFileOperationError = nil
            }
        } message: {
            Text(settingsFileOperationError ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FileTransferReceivePathFallback"))) { notification in
            let fallbackPath = notification.userInfo?["path"] as? String ?? settingsManager.defaultTransferPath
            transferPathFallbackMessage = String(
                format: localizationManager.localizedString("settings.fileTransfer.pathFallback.message"),
                fallbackPath
            )
            showingTransferPathFallbackAlert = true
        }
        .alert(localizationManager.localizedString("settings.fileTransfer.pathFallback.title"), isPresented: $showingTransferPathFallbackAlert) {
            Button(localizationManager.localizedString("action.ok"), role: .cancel) {}
        } message: {
            Text(transferPathFallbackMessage)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FileTransferReceivePathFailure"))) { _ in
            showingTransferPathFailureAlert = true
        }
        .alert(localizationManager.localizedString("settings.fileTransfer.pathFailure.title"), isPresented: $showingTransferPathFailureAlert) {
            Button(localizationManager.localizedString("action.ok"), role: .cancel) {}
        } message: {
            Text(localizationManager.localizedString("settings.fileTransfer.pathFailure.message"))
        }
        .onChange(of: selectedTab) { _, _ in selectedAdditionalPage = nil }
        .task(id: selectedTab) {
            guard selectedTab == .general else { return }
            await refreshApplicationCacheSize()
        }
    }
    
    private var currentAdditionalPage: AdditionalPage? {
        additionalPages[selectedTab]?.first { $0.id == selectedAdditionalPage }
    }

 // MARK: - 顶部标题栏
    private var settingsHeader: some View {
        HStack {
            Image(systemName: "gearshape")
                .font(.title2)
                .foregroundColor(.blue)
            
            Text(localizationManager.localizedString("settings.header.title"))
                .font(.title2.bold())
                .foregroundColor(.primary)
            
            Spacer()
            
            if currentAdditionalPage == nil {
                ForEach(additionalPages[selectedTab] ?? []) { page in
                    Button {
                        selectedAdditionalPage = page.id
                    } label: {
                        Label(localizationManager.localizedString(page.id), systemImage: "chevron.forward")
                            .labelStyle(.titleOnly)
                    }
                    .skyBridgeSecondaryButton()
                    .accessibilityIdentifier(page.id)
                }
            }

 // 快速操作按钮
            HStack(spacing: 8) {
                Button(action: { showingExportDialog = true }) {
                    Image(systemName: "square.and.arrow.up")
                }
                .help(localizationManager.localizedString("settings.general.exportSettings"))
                
                Button(action: { showingImportDialog = true }) {
                    Image(systemName: "square.and.arrow.down")
                }
                .help(localizationManager.localizedString("settings.general.importSettings"))
                
                Button(action: { showingResetAlert = true }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help(localizationManager.localizedString("settings.general.resetSettings"))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

 // MARK: - 侧边栏
    private var settingsSidebar: some View {
        VStack(spacing: 0) {
 // 顶部标题
            HStack {
                Text(localizationManager.localizedString("settings.header.title"))
                    .font(.title2.bold())
                    .foregroundColor(.primary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            
            Divider()
            
 // 设置选项列表
            List(SettingsTab.allCases, id: \.self, selection: $selectedTab) { tab in
                Label(tab.localizedName, systemImage: tab.iconName)
                    .tag(tab)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.vertical, 2)
            }
            .listStyle(SidebarListStyle())
            .scrollContentBackground(.hidden)
            
            Spacer()
        }
    }
    
 // MARK: - 详细内容
    private var settingsDetail: some View {
        Group {
            switch selectedTab {
            case .general:
                generalSettings
            case .network:
                networkSettings
            case .devices:
                deviceSettings
            case .fileTransfer:
                fileTransferSettings
            case .remoteDesktop:
                remoteDesktopSettings
            case .systemMonitor:
                systemMonitorSettings
            case .permissions:
                permissionSettings
            case .advanced:
                advancedSettings
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    
 // MARK: - 通用设置
    private var generalSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let onShowAccountDevices {
                    settingsSection(localizationManager.localizedString("discovery.accountDevices.title")) {
                        Button(action: onShowAccountDevices) {
                            Label(localizationManager.localizedString("accountDevices.myDevices"),
                                  systemImage: "person.crop.rectangle.stack")
                        }
                        .skyBridgeSecondaryButton()
                        .accessibilityIdentifier("settings.my-devices")
                    }
                }
                settingsSection(localizationManager.localizedString("settings.general.language.sectionTitle")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.general.language.label"))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { localizationManager.currentLanguage },
                                set: { newValue in
                                    localizationManager.setLanguage(newValue)
                                }
                            )) {
                                ForEach(AppLanguage.allCases) { language in
                                    if language == .system {
                                        Text(localizationManager.localizedString("settings.language.system")).tag(language)
                                    } else {
                                        Text(language.displayName).tag(language)
                                    }
                                }
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 120)
                        }
                        
                        Text(localizationManager.localizedString("settings.general.language.description"))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                }

                settingsSection(localizationManager.localizedString("settings.general.preferences")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.general.autoScan"), isOn: $settingsManager.autoScanOnStartup)
                        
                        Toggle(localizationManager.localizedString("settings.general.systemNotifications"), isOn: $settingsManager.showSystemNotifications)
                            .onChange(of: settingsManager.showSystemNotifications) { _, newValue in
// 请求通知权限
                                if newValue {
                                    requestNotificationPermission()
                                }
                            }
                        
                        Toggle(localizationManager.localizedString("settings.general.darkMode"), isOn: $settingsManager.useDarkMode)
                            .onChange(of: settingsManager.useDarkMode) { _, newValue in
// 应用主题模式
                                applyThemeMode(newValue ? "dark" : "light")
                            }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.general.scanInterval"))
                            Picker("", selection: $settingsManager.scanInterval) {
                                Text(localizationManager.localizedString("unit.seconds.15")).tag(15)
                                Text(localizationManager.localizedString("unit.seconds.30")).tag(30)
                                Text(localizationManager.localizedString("unit.seconds.60")).tag(60)
                                Text(localizationManager.localizedString("unit.seconds.120")).tag(120)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 100)
                            .onChange(of: settingsManager.scanInterval) { _, newValue in
// 更新扫描定时器
                                updateScanInterval(newValue)
                            }
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.general.interface")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.general.showDeviceDetails"), isOn: $settingsManager.showDeviceDetails)
                        
                        Toggle(localizationManager.localizedString("settings.general.showConnectionStats"), isOn: $settingsManager.showConnectionStats)
                        
                        Toggle(localizationManager.localizedString("settings.general.compactMode"), isOn: $settingsManager.compactMode)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.general.themeColor"))
                            ColorPicker("", selection: $settingsManager.themeColor)
                                .frame(width: 50)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.general.dataManagement")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Button(localizationManager.localizedString("settings.general.clearCache")) {
                                clearApplicationCache()
                            }
                            .skyBridgeSecondaryButton()
                            .disabled(isCacheOperationInProgress)

                            if isCacheOperationInProgress {
                                ProgressView()
                                    .controlSize(.small)
                            }

                            Spacer()

                            Text(String(format: localizationManager.localizedString("settings.general.cacheSize"), cacheSizeDisplay))
                                .foregroundColor(.skyBridgePanelSecondary)
                        }

                        if let cacheOperationMessage {
                            Text(cacheOperationMessage)
                                .font(.caption)
                                .foregroundColor(cacheOperationIsError ? .red : .secondary)
                        }
                        
                        HStack {
                            Button(localizationManager.localizedString("settings.general.exportSettings")) {
                                showingExportDialog = true
                            }
                            .skyBridgeSecondaryButton()
                            
                            Button(localizationManager.localizedString("settings.general.importSettings")) {
                                showingImportDialog = true
                            }
                            .skyBridgeSecondaryButton()
                            
                            Spacer()
                        }
                        
                        HStack {
                            Button(localizationManager.localizedString("settings.general.resetSettings")) {
                                showingResetAlert = true
                            }
                            .buttonStyle(.bordered)
                            .foregroundColor(.red)
                            
                            Spacer()
                        }

                    }
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }
    
 // MARK: - 网络设置
    private var networkSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(localizationManager.localizedString("settings.network.wifi.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.network.wifi.currentNetwork"))
                            Text(wifiManager.currentNetwork?.ssid ?? localizationManager.localizedString("settings.network.wifi.notConnected"))
                                .fontWeight(.medium)
                            Spacer()
                            Button(localizationManager.localizedString("action.refresh")) {
                                Task {
                                    await wifiManager.refreshNetworks()
                                }
                            }
                            .skyBridgeSecondaryButton()
                        }
                        
                        Toggle(localizationManager.localizedString("settings.network.wifi.autoConnectKnown"), isOn: $settingsManager.autoConnectKnownNetworks)
                        Toggle(localizationManager.localizedString("settings.network.wifi.showHidden"), isOn: $settingsManager.showHiddenNetworks)
                        Toggle(localizationManager.localizedString("settings.network.wifi.prefer5GHz"), isOn: $settingsManager.prefer5GHz)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.network.wifi.scanTimeout"))
                            Picker("", selection: $settingsManager.wifiScanTimeout) {
                                Text(localizationManager.localizedString("unit.seconds.5")).tag(5)
                                Text(localizationManager.localizedString("unit.seconds.10")).tag(10)
                                Text(localizationManager.localizedString("unit.seconds.15")).tag(15)
                                Text(localizationManager.localizedString("unit.seconds.30")).tag(30)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 100)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.network.discovery.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.network.discovery.enableBonjour"), isOn: $settingsManager.enableBonjourDiscovery)
                        Toggle(localizationManager.localizedString("settings.network.discovery.enableMDNS"), isOn: $settingsManager.enableMDNSResolution)
                        Toggle(localizationManager.localizedString("settings.network.discovery.scanCustomPorts"), isOn: $settingsManager.scanCustomPorts)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.network.discovery.timeout"))
                            TextField(localizationManager.localizedString("unit.second.short"), value: $settingsManager.discoveryTimeout, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                        }
                        
                        VStack(alignment: .leading, spacing: 8) {
                            Text(localizationManager.localizedString("settings.network.discovery.customServiceType"))
                                .fontWeight(.medium)
                            
 // 显示已添加的自定义服务类型
                            if !settingsManager.customServiceTypes.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(Array(settingsManager.customServiceTypes.enumerated()), id: \.offset) { index, serviceType in
                                        HStack {
                                            Text(serviceType)
                                                .font(.caption)
                                                .foregroundColor(.skyBridgePanelSecondary)
                                            Spacer()
                                            Button(action: {
                                                settingsManager.removeCustomServiceType(serviceType)
                                            }) {
                                                Image(systemName: "minus.circle.fill")
                                                    .foregroundColor(.red)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(Color(NSColor.controlBackgroundColor))
                                        .cornerRadius(4)
                                    }
                                }
                                .padding(.bottom, 8)
                            }
                            
                            HStack {
                                TextField(localizationManager.localizedString("settings.network.discovery.customServiceTypeExample"), text: $newCustomServiceType)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit {
                                        addCustomServiceType()
                                    }
                                
                                Button(localizationManager.localizedString("action.add")) {
                                    addCustomServiceType()
                                }
                                .skyBridgeSecondaryButton()
                                .disabled(newCustomServiceType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                }

                settingsSection(localizationManager.localizedString("settings.network.topBar.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.network.topBar.showIPLocation"), isOn: $settingsManager.showTopBarIPLocation)
                            .help(localizationManager.localizedString("settings.network.topBar.showIPLocation.help"))
                        Toggle(localizationManager.localizedString("settings.network.topBar.showSpeed"), isOn: $settingsManager.showTopBarNetworkSpeed)
                            .help(localizationManager.localizedString("settings.network.topBar.showSpeed.help"))
                        Toggle(localizationManager.localizedString("settings.network.topBar.showLatency"), isOn: $settingsManager.showTopBarNetworkLatency)
                            .help(localizationManager.localizedString("settings.network.topBar.showLatency.help"))
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.network.connection.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.network.connection.timeout"))
                            TextField(localizationManager.localizedString("unit.second.short"), value: $settingsManager.connectionTimeout, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.network.connection.retryCount"))
                            TextField(localizationManager.localizedString("unit.times.short"), value: $settingsManager.retryCount, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                        }
                    }
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }
    
 // MARK: - 设备设置
    private var deviceSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(localizationManager.localizedString("settings.devices.bluetooth.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.devices.bluetooth.status"))
                            Text(bluetoothManager.managerState.description)
                                .fontWeight(.medium)
                                .foregroundColor(bluetoothManager.managerState == BluetoothManagerState.poweredOn ? .green : .red)
                            Spacer()
                            
                            if bluetoothManager.isScanning {
                                ProgressView()
                                    .scaleEffect(0.8)
                            }
                        }
                        
                        HStack {
                            Button(bluetoothManager.isScanning ? localizationManager.localizedString("discovery.stopScan") : localizationManager.localizedString("discovery.startScan")) {
                                if bluetoothManager.isScanning {
                                    bluetoothManager.stopScanning()
                                } else {
                                    bluetoothManager.startScanning()
                                }
                            }
                            .skyBridgeSecondaryButton()
                            
                            Spacer()
                            
                            Text(String(format: localizationManager.localizedString("settings.devices.bluetooth.discoveredCount"), bluetoothManager.discoveredDevices.count))
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        
                        Toggle(localizationManager.localizedString("settings.devices.bluetooth.autoConnectPaired"), isOn: $settingsManager.autoConnectPairedDevices)
                        Toggle(localizationManager.localizedString("settings.devices.bluetooth.showRSSI"), isOn: $settingsManager.showDeviceRSSI)
                        Toggle(localizationManager.localizedString("settings.devices.bluetooth.showConnectableOnly"), isOn: $settingsManager.showConnectableDevicesOnly)
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.devices.airplay.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.devices.airplay.status"))
                            Text(airplayManager.isScanning ? localizationManager.localizedString("status.scanning") : localizationManager.localizedString("status.idle"))
                                .fontWeight(.medium)
                                .foregroundColor(airplayManager.isScanning ? .blue : .secondary)
                            Spacer()
                            
                            if airplayManager.isScanning {
                                ProgressView()
                                    .scaleEffect(0.8)
                            }
                        }
                        
                        HStack {
                            Button(airplayManager.isScanning ? localizationManager.localizedString("discovery.stopScan") : localizationManager.localizedString("discovery.startScan")) {
                                if airplayManager.isScanning {
                                    airplayManager.stopScanning()
                                } else {
                                    airplayManager.startScanning()
                                }
                            }
                            .skyBridgeSecondaryButton()
                            
                            Spacer()
                            
                            Text(String(format: localizationManager.localizedString("settings.devices.airplay.discoveredCount"), airplayManager.discoveredDevices.count))
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        
                        Toggle(localizationManager.localizedString("settings.devices.airplay.autoDiscoverAppleTV"), isOn: $settingsManager.autoDiscoverAppleTV)
                        Toggle(localizationManager.localizedString("settings.devices.airplay.showHomePodDevices"), isOn: $settingsManager.showHomePodDevices)
                        Toggle(localizationManager.localizedString("settings.devices.airplay.showThirdPartyAirPlayDevices"), isOn: $settingsManager.showThirdPartyAirPlayDevices)
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.devices.filters.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.devices.filters.hideOffline"), isOn: $settingsManager.hideOfflineDevices)
                        Toggle(localizationManager.localizedString("settings.devices.filters.sortBySignal"), isOn: $settingsManager.sortBySignalStrength)
                        Toggle(localizationManager.localizedString("settings.devices.filters.showIcons"), isOn: $settingsManager.showDeviceIcons)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.devices.filters.minSignalStrength"))
                            Slider(value: $settingsManager.minimumSignalStrength, in: -100...(-30))
                            Text("\(Int(settingsManager.minimumSignalStrength)) \(localizationManager.localizedString("unit.dbm"))")
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                    }
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }
    
 // MARK: - 权限设置
    private var permissionSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(localizationManager.localizedString("settings.permissions.status.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.permissions.summary"))
                            Text(permissionManager.permissionSummary)
                                .fontWeight(.medium)
                            Spacer()
                            
                            Button(localizationManager.localizedString("action.refreshStatus")) {
                                permissionManager.checkAllPermissions()
                            }
                            .skyBridgeSecondaryButton()
                        }
                        
                        if !permissionManager.allRequiredPermissionsGranted {
                            HStack {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundColor(.orange)
                                Text(localizationManager.localizedString("settings.permissions.warning.notAuthorized"))
                                    .foregroundColor(.orange)
                                Spacer()
                                
                                Button(localizationManager.localizedString("action.requestPermissions")) {
                                    Task {
                                        await permissionManager.requestAllRequiredPermissions()
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .padding()
                            .background(Color.orange.opacity(0.1))
                            .cornerRadius(8)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.permissions.details.title")) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(permissionManager.permissions) { permission in
                            permissionRow(permission)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.permissions.help.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(localizationManager.localizedString("settings.permissions.help.description.title"))
                            .fontWeight(.medium)
                        
                        VStack(alignment: .leading, spacing: 8) {
                            Text(localizationManager.localizedString("settings.permissions.help.wifiAccess"))
                            Text(localizationManager.localizedString("settings.permissions.help.bluetoothAccess"))
                            Text(localizationManager.localizedString("settings.permissions.help.locationAccess"))
                            Text(localizationManager.localizedString("settings.permissions.help.systemConfigAccess"))
                        }
                        .foregroundColor(.skyBridgePanelSecondary)
                        
                        HStack {
                            Button(localizationManager.localizedString("action.openSystemPreferences")) {
                                permissionManager.openSystemPreferences()
                            }
                            .skyBridgeSecondaryButton()
                            
                            Spacer()
                        }
                    }
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }
    
 // MARK: - 高级设置
    private var advancedSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(localizationManager.localizedString("settings.advanced.debug.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.advanced.debug.enableVerboseLogging"), isOn: $settingsManager.enableVerboseLogging)
                        Toggle(localizationManager.localizedString("settings.advanced.debug.showDebugInfo"), isOn: $settingsManager.showDebugInfo)
                        Toggle(localizationManager.localizedString("settings.advanced.debug.saveNetworkLogs"), isOn: $settingsManager.saveNetworkLogs)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.advanced.debug.logLevel"))
                            Picker("", selection: $settingsManager.logLevel) {
                                Text("Error").tag("Error")
                                Text("Warning").tag("Warning")
                                Text("Info").tag("Info")
                                Text("Debug").tag("Debug")
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 100)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.advanced.performance.title")) {
                    VStack(alignment: .leading, spacing: 12) {
 // 性能模式选择
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(localizationManager.localizedString("settings.advanced.performance.mode"))
                                    .font(.system(size: 13, weight: .medium))
                                Spacer()
                                Text(String(format: localizationManager.localizedString("settings.advanced.currentMode"), performanceModeManager.currentMode.displayName))
                                    .font(.caption)
                                    .foregroundColor(.skyBridgePanelSecondary)
                            }
                            
 // MetalFX 性能模式选择器
                            Picker(localizationManager.localizedString("settings.advanced.performance.mode"), selection: $performanceModeManager.currentMode) {
                                ForEach(PerformanceModeType.allCases, id: \.self) { mode in
                                    HStack {
                                        Image(systemName: mode.iconName)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(mode.displayName)
                                                .font(.system(size: 12, weight: .medium))
                                            Text(mode.description)
                                                .font(.system(size: 10))
                                                .foregroundColor(.skyBridgePanelSecondary)
                                        }
                                    }
                                    .tag(mode)
                                }
                            }
                            .pickerStyle(MenuPickerStyle())
                            .onChange(of: performanceModeManager.currentMode) { _, newMode in
                                performanceModeManager.switchToMode(newMode)
                            }
                            
 // 配置详情显示
                            VStack(alignment: .leading, spacing: 6) {
                                Text(localizationManager.localizedString("settings.advanced.performance.details.title"))
                                    .font(.caption)
                                    .foregroundColor(.skyBridgePanelSecondary)
                                
 // 根据模式显示不同的配置信息
                                if performanceModeManager.currentMode == .adaptive {
 // 自适应模式显示性能范围
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(localizationManager.localizedString("settings.advanced.performance.renderScale.range"))
                                            Text(localizationManager.localizedString("settings.advanced.performance.maxParticles.range"))
                                            Text(localizationManager.localizedString("settings.advanced.performance.targetFPS.range"))
                                        }
                                        .font(.system(size: 10))
                                        .foregroundColor(.skyBridgePanelSecondary)
                                        
                                        Spacer()
                                        
                                        VStack(alignment: .trailing, spacing: 2) {
                                            Text(localizationManager.localizedString("settings.advanced.performance.metalFXQuality.range"))
                                            Text(localizationManager.localizedString("settings.advanced.performance.shadowQuality.dynamic"))
                                            Text(localizationManager.localizedString("settings.advanced.performance.postProcessing.smart"))
                                        }
                                        .font(.system(size: 10))
                                        .foregroundColor(.skyBridgePanelSecondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                                    .cornerRadius(4)
                                    
 // 显示当前自适应状态
                                    HStack {
                                        Text(localizationManager.localizedString("settings.advanced.performance.currentStatus"))
                                            .font(.caption)
                                            .foregroundColor(.skyBridgePanelSecondary)
                                        Spacer()
                                        Text(localizationManager.localizedString("status.adaptiveTuning"))
                                            .font(.caption)
                                            .foregroundColor(.blue)
                                    }
                                    .padding(.top, 4)
                                } else {
 // 其他模式显示具体配置值
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(String(format: localizationManager.localizedString("settings.advanced.performance.renderScale.formatPercent"), Int(performanceModeManager.currentConfiguration.renderScale * 100)))
                                            Text(String(format: localizationManager.localizedString("settings.advanced.performance.maxParticles.format"), performanceModeManager.currentConfiguration.maxParticles))
                                            Text(String(format: localizationManager.localizedString("settings.advanced.performance.targetFPS.format"), performanceModeManager.currentConfiguration.targetFrameRate))
                                        }
                                        .font(.system(size: 10))
                                        .foregroundColor(.skyBridgePanelSecondary)
                                        
                                        Spacer()
                                        
                                        VStack(alignment: .trailing, spacing: 2) {
                                            Text(String(format: localizationManager.localizedString("settings.advanced.performance.metalFXQuality.formatPercent"), Int(performanceModeManager.currentConfiguration.metalFXQuality * 100)))
                                            Text("阴影质量: \(performanceModeManager.currentConfiguration.shadowQuality == 2 ? "高" : performanceModeManager.currentConfiguration.shadowQuality == 1 ? "中" : "低")")
                                            Text("后处理: \(performanceModeManager.currentConfiguration.postProcessingLevel > 0 ? "启用" : "禁用")")
                                        }
                                        .font(.system(size: 10))
                                        .foregroundColor(.skyBridgePanelSecondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                                    .cornerRadius(4)
                                }
                            }
                        }
                        
                        Divider()
                        
 // 实时天气API设置
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(localizationManager.localizedString("settings.advanced.weather.api.title"))
                                    .font(.system(size: 13, weight: .medium))
                                Spacer()
                                Text(settingsManager.enableRealTimeWeather ? localizationManager.localizedString("status.enabled") : localizationManager.localizedString("status.disabled"))
                                    .font(.caption)
                                    .foregroundColor(settingsManager.enableRealTimeWeather ? .green : .orange)
                            }
                            
                            Toggle(localizationManager.localizedString("settings.advanced.weather.enable"), isOn: $settingsManager.enableRealTimeWeather)
                            
                            HStack {
                                Text(localizationManager.localizedString("settings.common.status"))
                                Spacer()
                                Text(settingsManager.enableRealTimeWeather ? localizationManager.localizedString("status.enabled") : localizationManager.localizedString("status.disabled"))
                                    .font(.caption)
                                    .foregroundColor(.skyBridgePanelSecondary)
                            }
                        }
                        
                        Divider()
                        
 // 显示实时FPS（顶部导航全局显示，开启后无数据时显示占位 — FPS）
                        Toggle(localizationManager.localizedString("settings.advanced.performance.showRealtimeFPS"), isOn: $settingsManager.showRealtimeFPS)
                            .help(localizationManager.localizedString("settings.advanced.performance.showRealtimeFPS.help"))
                        
                        Toggle(localizationManager.localizedString("settings.advanced.hardware.enableAcceleration"), isOn: $settingsManager.enableHardwareAcceleration)
                        Toggle(localizationManager.localizedString("settings.advanced.memory.optimize"), isOn: $settingsManager.optimizeMemoryUsage)
                        Toggle(localizationManager.localizedString("settings.advanced.backgroundScanning"), isOn: $settingsManager.enableBackgroundScanning)
                        
                        Divider()

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Metal Performance HUD")
                                    .font(.system(size: 13, weight: .medium))
                                Spacer()
                                if !hud.isAvailable {
                                    Text(localizationManager.localizedString("status.unavailable"))
                                        .font(.caption)
                                        .foregroundColor(.skyBridgePanelSecondary)
                                } else if hud.isEnabled {
                                    Text(localizationManager.localizedString("status.enabled"))
                                        .font(.caption)
                                        .foregroundColor(.green)
                                } else {
                                    Text(localizationManager.localizedString("status.disabled"))
                                        .font(.caption)
                                        .foregroundColor(.skyBridgePanelSecondary)
                                }
                            }

                            Toggle(localizationManager.localizedString("settings.hud.enableRealtimeMonitoring"), isOn: Binding(
                                get: { hud.isEnabled },
                                set: { enabled in
                                    if enabled {
                                        hud.enable()
                                    } else {
                                        hud.disable()
                                    }
                                }
                            ))
                            .disabled(!hud.isAvailable)
                            .help(localizationManager.localizedString("settings.hud.enableRealtimeMonitoring.help"))

                            if hud.isEnabled {
                                Toggle(localizationManager.localizedString("settings.hud.showHUD"), isOn: Binding(
                                     get: { hud.isVisible },
                                     set: { visible in
                                         if visible {
                                             self.hud.isVisible = true
                            } else {
                                self.hud.isVisible = false
                                         }
                                        }
                                 ))
                                .help(localizationManager.localizedString("settings.hud.showHUD.help"))

                                HStack {
                                    Text(localizationManager.localizedString("settings.hud.position"))
                                    Picker("", selection: Binding(
                                        get: { hud.hudConfiguration.position },
                                        set: { position in
                                            var config = hud.hudConfiguration
                                            config.position = position
                                            hud.updateConfiguration(config)
                                        }
                                    )) {
                                        Text(localizationManager.localizedString("position.topLeft")).tag(HUDPosition.topLeft)
                                        Text(localizationManager.localizedString("position.topRight")).tag(HUDPosition.topRight)
                                        Text(localizationManager.localizedString("position.bottomLeft")).tag(HUDPosition.bottomLeft)
                                        Text(localizationManager.localizedString("position.bottomRight")).tag(HUDPosition.bottomRight)
                                    }
                                    .pickerStyle(MenuPickerStyle())
                                    .frame(width: 100)
                                }

 // 性能指标显示选项
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(localizationManager.localizedString("settings.hud.metrics.title"))
                                        .font(.caption)
                                        .foregroundColor(.skyBridgePanelSecondary)

                                    HStack {
                                        Toggle(localizationManager.localizedString("metric.frameRate"), isOn: Binding(
                                            get: { hud.hudConfiguration.showFrameRate },
                                            set: { show in
                                                var config = hud.hudConfiguration
                                                config.showFrameRate = show
                                                hud.updateConfiguration(config)
                                            }
                                        ))
                                        .toggleStyle(.checkbox)

                                        Toggle(localizationManager.localizedString("metric.gpuTime"), isOn: Binding(
                                            get: { hud.hudConfiguration.showGPUTime },
                                            set: { show in
                                                var config = hud.hudConfiguration
                                                config.showGPUTime = show
                                                hud.updateConfiguration(config)
                                            }
                                        ))
                                        .toggleStyle(.checkbox)

                                        Toggle(localizationManager.localizedString("metric.memory"), isOn: Binding(
                                            get: { hud.hudConfiguration.showMemoryUsage },
                                            set: { show in
                                                var config = hud.hudConfiguration
                                                config.showMemoryUsage = show
                                                hud.updateConfiguration(config)
                                            }
                                        ))
                                        .toggleStyle(.checkbox)
                                    }
                                    .font(.caption)
                                }
                            }
                        }
                        
                        Divider()
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.common.maxConcurrentConnections"))
                            TextField(localizationManager.localizedString("unit.count.short"), value: $settingsManager.maxConcurrentConnections, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.advanced.experimental.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.advanced.experimental.enableIPv6"), isOn: $settingsManager.enableIPv6Support)
                        Toggle(localizationManager.localizedString("settings.advanced.experimental.useNewDiscovery"), isOn: $settingsManager.useNewDiscoveryAlgorithm)
                        Toggle(localizationManager.localizedString("settings.advanced.experimental.enableP2P"), isOn: $settingsManager.enableP2PDirectConnection)
                        
                        Text(localizationManager.localizedString("settings.advanced.experimental.warning"))
                            .foregroundColor(.orange)
                            .font(.caption)
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.advanced.pqc.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundColor(.green)
                            Text(localizationManager.localizedString("settings.advanced.pqc.enableAppLayer"))
                            Spacer()
                            Text(localizationManager.localizedString("status.enabled"))
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                        Text("策略强制启用")
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                        Picker(
                            "协议身份签名",
                            selection: $requestedProtocolSigningAlgorithm
                        ) {
                            Text("ML-DSA-65 · Category 3")
                                .tag(ProtocolSigningAlgorithm.mlDSA65)
                            Text("ML-DSA-87 · Category 5")
                                .tag(ProtocolSigningAlgorithm.mlDSA87)
                        }
                        .pickerStyle(.segmented)
                        Toggle(
                            "主协议 ML-DSA 私钥使用 Secure Enclave",
                            isOn: $requestedProtocolSigningSecureEnclave
                        )
                        .disabled(!secureEnclaveMLDSAAvailable)
                        .help(
                            secureEnclaveMLDSAAvailable
                                ? "仅保护本机 sigA/sigB 私钥；启用失败不会回退软件密钥。"
                                : "需要 macOS 26+ 且当前设备 Secure Enclave 可用。"
                        )
                        HStack {
                            Button("应用协议身份配置") {
                                let protection: ProtocolSigningKeyProtection =
                                    requestedProtocolSigningSecureEnclave
                                        ? .secureEnclaveRequired
                                        : .softwareKeychain
                                Task { @MainActor in
                                    do {
                                        let expectedScope = try await CrossNetworkConnectionManager
                                            .currentAuthenticatedIdentityRotationScope()
                                        try await CurrentPathDeviceIdentityRotationCoordinator
                                            .shared.rotate(
                                                algorithm: requestedProtocolSigningAlgorithm,
                                                protection: protection,
                                                expectedScope: expectedScope
                                            )
                                    } catch {
                                        SkyBridgeLogger.ui.error(
                                            "协议身份轮换失败: \(error.localizedDescription, privacy: .private)"
                                        )
                                    }
                                }
                            }
                            .disabled(
                                settingsManager.protocolIdentityConfigurationState == .provisioning
                                    || (requestedProtocolSigningSecureEnclave
                                        && !secureEnclaveMLDSAAvailable)
                            )
                            Text(protocolIdentityConfigurationStatusText)
                                .font(.caption)
                                .foregroundColor(protocolIdentityConfigurationStatusColor)
                        }
                        if let error = settingsManager.protocolIdentityConfigurationError {
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                                .textSelection(.enabled)
                        }
                        // 混合 PQC TLS 的密钥交换组（X25519MLKEM768）由系统 TLS 1.3 栈在 macOS 26+ 自动协商，
                        // 没有公开 API 可供 App 强制开/关（C 层 sec_protocol_options 无此旋钮，SwiftTLSOptions.keyExchangeGroup
                        // 未导出到公开接口）。因此此处不再提供仅改状态文字的假开关，改为如实说明。
                        HStack {
                            Text(localizationManager.localizedString("settings.advanced.pqc.enableHybridTLS"))
                            Spacer()
                            Text("由系统自动协商 (macOS 26+)")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        .help("传输层 TLS 1.3 的混合后量子密钥交换组（X25519MLKEM768）由系统在双方支持时自动协商，App 无公开接口可强制开关。SkyBridge 的设备握手另行协商后量子算法，与此传输层 TLS 设置独立。")
                        PQCModeSettingsView(settingsManager: settingsManager)
                        Text("现有 peer 继续使用已 pin 的 ML-DSA-65；只有完成 87 公钥认证与持久化后才使用 ML-DSA-87，不会因失败自动降级。")
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                        HStack {
                            Text(localizationManager.localizedString("settings.advanced.pqc.signatureAlgorithm"))
                            Spacer()
                            Text("\(settingsManager.activeProtocolSigningAlgorithm.rawValue) · 协议身份绑定")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        HStack {
                            Text("PQC 密钥执行")
                            Spacer()
                            Text(
                                settingsManager.activeProtocolSigningKeyProtection == .secureEnclaveRequired
                                    ? "主协议 ML-DSA · Secure Enclave"
                                    : "主协议 ML-DSA · 软件 Keychain"
                            )
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        .help("此状态来自已恢复并完成签名自检的本机协议身份 authority；不代表远端硬件证明。")
                        Text("没有双方共同支持且允许的后量子算法时，连接会明确停止。不会自动改为经典算法。")
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    .onAppear {
                        requestedProtocolSigningAlgorithm = settingsManager.activeProtocolSigningAlgorithm
                        requestedProtocolSigningSecureEnclave =
                            settingsManager.activeProtocolSigningKeyProtection == .secureEnclaveRequired
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.advanced.smoothing.title")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(localizationManager.localizedString("settings.advanced.smoothing.alpha"))
                                .font(.system(size: 13, weight: .medium))
                            Spacer()
                            Text(String(format: "%.2f", settingsManager.signalStrengthAlpha))
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        Slider(value: $settingsManager.signalStrengthAlpha, in: 0.10...0.95, step: 0.05)
                            .help(localizationManager.localizedString("settings.advanced.smoothing.alpha.help"))
                        Text(localizationManager.localizedString("settings.advanced.smoothing.alpha.desc"))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.advanced.reset.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Button(localizationManager.localizedString("action.resetAllSettings")) {
                                showingResetAlert = true
                            }
                            .buttonStyle(.bordered)
                            .foregroundColor(.red)
                            
                            Button(localizationManager.localizedString("action.resetNetworkSettings")) {
                                settingsManager.resetNetworkSettings()
                            }
                            .buttonStyle(.bordered)
                            
                            Spacer()
                        }
                        
                        Text(localizationManager.localizedString("settings.advanced.reset.warning"))
                            .foregroundColor(.skyBridgePanelSecondary)
                            .font(.caption)
                    }
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }
    
 // MARK: - 辅助视图
    
 /// 设置分组
    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        SettingsGlassSection(title, content: content)
    }
    
 /// 权限行
    private func permissionRow(_ permission: PermissionInfo) -> some View {
        HStack {
 // 使用通用符号视图，确保蓝牙等符号在 macOS 14+ 上可靠显示
            SystemSymbolIcon(name: permission.type.iconName, color: .blue, size: 16)
                .frame(width: 20)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.type.description)
                    .fontWeight(.medium)
                
                Text(permission.description)
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
            }
            
            Spacer()
            
            VStack(alignment: .trailing, spacing: 2) {
                Text(permissionManager.statusDescription(for: permission.type))
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(Color(permission.status.color))
                
                if !permission.status.isAuthorized && permission.isRequired {
                    Button(localizationManager.localizedString("action.request")) {
                        Task {
                            await permissionManager.requestPermission(for: permission.type)
                        }
                    }
                    .skyBridgeSecondaryButton()
                    .controlSize(.mini)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var strictCertificateValidationNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundColor(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(localizationManager.localizedString("settings.security.certificateValidation.alwaysOn"))
                    .font(.subheadline)
                Text(localizationManager.localizedString("settings.security.certificateValidation.alwaysOn.detail"))
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var requiredFileTransferEncryptionNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.fill")
                .foregroundColor(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(localizationManager.localizedString("settings.fileTransfer.security.encryption.alwaysOn"))
                    .font(.subheadline)
                Text(localizationManager.localizedString("settings.fileTransfer.security.encryption.alwaysOn.detail"))
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var secureEnclaveMLDSAAvailable: Bool {
        #if HAS_APPLE_PQC_SDK
        guard #available(macOS 26.0, *) else { return false }
        return SecureEnclave.isAvailable
        #else
        return false
        #endif
    }

    private var protocolIdentityConfigurationStatusText: String {
        switch settingsManager.protocolIdentityConfigurationState {
        case .active:
            return "已激活"
        case .provisioning:
            return "正在创建并验证身份…"
        case .waitingForPeerRepin:
            return "本机已就绪；既有 peer 待认证新 pin"
        case .requiresExplicitConfirmation:
            return "需要显式确认"
        case .unavailable:
            return "当前设备不可用"
        case .failed:
            return "配置失败；原身份保持不变"
        }
    }

    private var protocolIdentityConfigurationStatusColor: Color {
        switch settingsManager.protocolIdentityConfigurationState {
        case .active: return .green
        case .provisioning, .waitingForPeerRepin: return .orange
        case .requiresExplicitConfirmation, .unavailable, .failed: return .red
        }
    }
    
 // MARK: - 文件传输设置
    private var fileTransferSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(localizationManager.localizedString("settings.fileTransfer.config.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.fileTransfer.defaultPath"))
                            TextField(localizationManager.localizedString("unit.path"), text: $settingsManager.defaultTransferPath)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    applyDefaultTransferPathFromSettings()
                                }
                            Button(localizationManager.localizedString("action.select")) {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.allowsMultipleSelection = false
                                panel.begin { response in
                                    if response == .OK, let url = panel.url {
                                        settingsManager.defaultTransferPath = url.path
                                        applyDefaultTransferPathFromSettings()
                                    }
                                }
                            }
                            .skyBridgeSecondaryButton()
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.fileTransfer.maxConcurrentTransfers"))
                            Spacer()
                            Stepper(
                                value: $settingsManager.maxConcurrentFileTransfers,
                                in: 1...SettingsManager.maximumConcurrentFileTransfers
                            ) {
                                Text("\(settingsManager.maxConcurrentFileTransfers)")
                                    .monospacedDigit()
                            }
                            .fixedSize()
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.fileTransfer.chunkSize"))
                            Picker("", selection: $settingsManager.transferBufferSize) {
                                Text("64KB").tag(65536)
                                Text("128KB").tag(131072)
                                Text("256KB").tag(262144)
                                Text("512KB").tag(524288)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 100)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(localizationManager.localizedString("settings.fileTransfer.rateLimit"))
                                Spacer()
                                if settingsManager.transferSpeedLimitMBps <= 0 {
                                    Text(localizationManager.localizedString("settings.fileTransfer.rateLimit.unlimited"))
                                        .foregroundColor(.skyBridgePanelSecondary)
                                } else {
                                    Text("\(settingsManager.transferSpeedLimitMBps, specifier: "%.0f") MB/s")
                                        .foregroundColor(.skyBridgePanelSecondary)
                                }
                            }

                            Slider(value: $settingsManager.transferSpeedLimitMBps, in: 0...500, step: 5)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.fileTransfer.options.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.fileTransfer.options.showNotification"), isOn: $settingsManager.showFileTransferNotifications)
                        Toggle(localizationManager.localizedString("settings.fileTransfer.options.resumeEnabled"), isOn: $settingsManager.autoRetryFailedTransfers)
                        Toggle(localizationManager.localizedString("settings.fileTransfer.options.keepHistory"), isOn: $settingsManager.keepTransferHistory)
                        Toggle(localizationManager.localizedString("settings.fileTransfer.options.keepAwake"), isOn: $settingsManager.keepSystemAwakeDuringTransfer)
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.fileTransfer.security.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        requiredFileTransferEncryptionNotice
                        strictCertificateValidationNotice
                        Toggle(localizationManager.localizedString("settings.fileTransfer.security.scanVirus"), isOn: $settingsManager.scanTransferFilesForVirus)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.fileTransfer.security.scanLevel"))
                            Picker("", selection: $settingsManager.scanLevel) {
                                Text(localizationManager.localizedString("settings.fileTransfer.security.scanLevel.quick"))
                                    .tag(FileScanLevel.quick)
                                Text(localizationManager.localizedString("settings.fileTransfer.security.scanLevel.standard"))
                                    .tag(FileScanLevel.standard)
                                Text(localizationManager.localizedString("settings.fileTransfer.security.scanLevel.deep"))
                                    .tag(FileScanLevel.deep)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 120)
                            .disabled(!settingsManager.scanTransferFilesForVirus)
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.fileTransfer.security.algorithm"))
                            Spacer()
                            Text(settingsManager.encryptionAlgorithm.displayName)
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                    }
                }

                HStack {
                    Spacer()
                    Button(localizationManager.localizedString("action.applySettings")) {
                        ftBridge.apply()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }
    
 // MARK: - 视频传输配置部分
    
    private var videoTransferConfigurationSection: some View {
        settingsSection(localizationManager.localizedString("settings.remote.qualityPerformance.title")) {
            VStack(alignment: .leading, spacing: 16) {
 // 当前配置状态显示 - 增强版本，包含实时状态指示器
                HStack {
 // 动态状态指示器
                    ZStack {
                        Circle()
                            .fill(videoSettingsManager.isConfigurationOptimal ? Color.green.opacity(0.2) : Color.orange.opacity(0.2))
                            .frame(width: 40, height: 40)
                            .scaleEffect(videoSettingsManager.isConfigurationOptimal ? 1.0 : 1.1)
                            .animation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true), value: videoSettingsManager.isConfigurationOptimal)
                        
                        Image(systemName: videoSettingsManager.isConfigurationOptimal ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(videoSettingsManager.isConfigurationOptimal ? .green : .orange)
                            .font(.title2)
                            .scaleEffect(videoSettingsManager.isConfigurationOptimal ? 1.0 : 0.9)
                            .animation(.spring(response: 0.5, dampingFraction: 0.6), value: videoSettingsManager.isConfigurationOptimal)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(localizationManager.localizedString("settings.videoTransfer.currentConfig"))
                                .font(.headline)
                            
 // 配置状态徽章
                            Text(videoSettingsManager.isConfigurationOptimal ? localizationManager.localizedString("status.optimized") : localizationManager.localizedString("status.needsAdjust"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(videoSettingsManager.isConfigurationOptimal ? Color.green : Color.orange)
                                )
                                .scaleEffect(videoSettingsManager.isConfigurationOptimal ? 1.0 : 1.05)
                                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: videoSettingsManager.isConfigurationOptimal)
                        }
                        
                        Text(videoSettingsManager.configurationStatus)
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                            .transition(.opacity.combined(with: .slide))
                            .animation(.easeInOut(duration: 0.3), value: videoSettingsManager.configurationStatus)
                    }
                    
                    Spacer()
                    
 // 预估数据传输率 - 增强版本，包含动态更新动画
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
 // 传输率指示器
                            Circle()
                                .fill(videoSettingsManager.estimatedDataRate > 10 ? Color.red : 
                                      videoSettingsManager.estimatedDataRate > 5 ? Color.orange : Color.green)
                                .frame(width: 8, height: 8)
                                .scaleEffect(1.2)
                                .animation(.easeInOut(duration: 0.5), value: videoSettingsManager.estimatedDataRate)
                            
                            Text(localizationManager.localizedString("settings.videoTransfer.estimatedRate"))
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                        }
                        
                        HStack(spacing: 4) {
                            Text(String(format: "%.1f", videoSettingsManager.estimatedDataRate))
                                .font(.headline.monospacedDigit())
                                .foregroundColor(.blue)
                                .contentTransition(.numericText())
                                .animation(.spring(response: 0.4, dampingFraction: 0.8), value: videoSettingsManager.estimatedDataRate)
                            
                            Text(localizationManager.localizedString("unit.mbPerSecond"))
                                .font(.caption)
                                .foregroundColor(.blue)
                        }
                        
 // 传输率等级指示
                        Text(videoSettingsManager.estimatedDataRate > 10 ? localizationManager.localizedString("status.load.high") : 
                             videoSettingsManager.estimatedDataRate > 5 ? localizationManager.localizedString("status.load.medium") : localizationManager.localizedString("status.load.low"))
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(videoSettingsManager.estimatedDataRate > 10 ? .red : 
                                           videoSettingsManager.estimatedDataRate > 5 ? .orange : .green)
                            .transition(.opacity.combined(with: .scale))
                            .animation(.easeInOut(duration: 0.3), value: videoSettingsManager.estimatedDataRate)
                    }
                }
                .padding(.bottom, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(videoSettingsManager.isConfigurationOptimal ? Color.green.opacity(0.3) : Color.orange.opacity(0.3), lineWidth: 1)
                        )
                )
                .padding(.horizontal, 4)
                
                Divider()
                
 // 分辨率选择 - 增强版本，包含选择动画效果
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(localizationManager.localizedString("settings.videoTransfer.resolution.title"))
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(localizationManager.localizedString("settings.videoTransfer.resolution.desc"))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 2), spacing: 8) {
                        ForEach(VideoResolution.allCases, id: \.self) { resolution in
                            resolutionOptionCard(resolution)
                                .scaleEffect(videoSettingsManager.selectedResolution == resolution ? 1.02 : 1.0)
                                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: videoSettingsManager.selectedResolution)
                        }
                    }
                }
                
                Divider()
                
 // 帧率选择 - 增强版本，包含选择动画效果
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(localizationManager.localizedString("settings.videoTransfer.frameRate.title"))
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(localizationManager.localizedString("settings.videoTransfer.frameRate.desc"))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    
                    HStack(spacing: 12) {
                        ForEach(VideoFrameRate.allCases, id: \.self) { frameRate in
                            frameRateOptionButton(frameRate)
                                .scaleEffect(videoSettingsManager.selectedFrameRate == frameRate ? 1.05 : 1.0)
                                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: videoSettingsManager.selectedFrameRate)
                        }
                        Spacer()
                    }
                }
                
                Divider()
                
 // 快速预设配置
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(localizationManager.localizedString("settings.videoTransfer.presets.title"))
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(localizationManager.localizedString("settings.videoTransfer.presets.desc"))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    
                    HStack(spacing: 8) {
                        ForEach(VideoTransferPreset.allCases, id: \.self) { preset in
                            presetButton(preset)
                        }
                    }
                }
                
 // 高级选项
                DisclosureGroup(localizationManager.localizedString("settings.videoTransfer.advancedOptions.title"), isExpanded: $videoSettingsManager.showAdvancedOptions) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.videoTransfer.enableHardwareAcceleration"), isOn: $videoSettingsManager.enableHardwareAcceleration)
                            .help(localizationManager.localizedString("settings.videoTransfer.enableHardwareAcceleration.help"))
                        
                        Toggle(localizationManager.localizedString("settings.videoTransfer.enableAppleSiliconOptimization"), isOn: $videoSettingsManager.enableAppleSiliconOptimization)
                            .help(localizationManager.localizedString("settings.videoTransfer.enableAppleSiliconOptimization.help"))
                        
                        Toggle(localizationManager.localizedString("settings.videoTransfer.enableAdaptiveBitrate"), isOn: $videoSettingsManager.enableAdaptiveBitrate)
                            .help(localizationManager.localizedString("settings.videoTransfer.enableAdaptiveBitrate.help"))
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.videoTransfer.compressionQuality"))
                            Picker("", selection: $videoSettingsManager.compressionQuality) {
                                ForEach(VideoCompressionQuality.allCases, id: \.self) { quality in
                                    Text(quality.displayName).tag(quality)
                                }
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 120)
                        }
                        
 // 配置验证警告
                        let validation = videoSettingsManager.validateConfiguration()
                        if !validation.isValid {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(validation.warnings, id: \.self) { warning in
                                    HStack {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundColor(.orange)
                                            .font(.caption)
                                        Text(warning)
                                            .font(.caption)
                                            .foregroundColor(.orange)
                                    }
                                }
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(.top, 12)
                }
                .padding(.top, 8)
            }
        }
    }
    
 // MARK: - 视频配置辅助视图
    
 /// 分辨率选项卡片
    private func resolutionOptionCard(_ resolution: VideoResolution) -> some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.2)) {
                videoSettingsManager.selectedResolution = resolution
            }
        }) {
            VStack(spacing: 6) {
                HStack {
                    Text(resolution.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(videoSettingsManager.selectedResolution == resolution ? .white : .primary)
                    Spacer()
                    if videoSettingsManager.selectedResolution == resolution {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.white)
                            .font(.caption)
                    }
                }
                
                HStack {
                    let dimensions = resolution.dimensions
                    Text("\(dimensions.width)×\(dimensions.height)")
                        .font(.system(size: 10))
                        .foregroundColor(videoSettingsManager.selectedResolution == resolution ? .white.opacity(0.8) : .secondary)
                    Spacer()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(videoSettingsManager.selectedResolution == resolution ? Color.blue : Color(NSColor.controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(videoSettingsManager.selectedResolution == resolution ? Color.blue : Color(NSColor.separatorColor), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
    
 /// 帧率选项按钮
    private func frameRateOptionButton(_ frameRate: VideoFrameRate) -> some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.2)) {
                videoSettingsManager.selectedFrameRate = frameRate
            }
        }) {
            Text(frameRate.displayName)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(videoSettingsManager.selectedFrameRate == frameRate ? .white : .primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(videoSettingsManager.selectedFrameRate == frameRate ? Color.blue : Color(NSColor.controlBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(videoSettingsManager.selectedFrameRate == frameRate ? Color.blue : Color(NSColor.separatorColor), lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }
    
 /// 预设配置按钮
    private func presetButton(_ preset: VideoTransferPreset) -> some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.3)) {
                videoSettingsManager.applyPresetConfiguration(preset)
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: preset.iconName)
                    .font(.caption)
                Text(preset.rawValue)
                    .font(.system(size: 11, weight: .medium))
            }
        }
        .skyBridgeSecondaryButton()
        .help(preset.description)
    }

    private var remoteNetworkCompressionEnabled: Binding<Bool> {
        Binding(
            get: { remoteDesktopSettingsManager.settings.networkSettings.compressionLevel > 0 },
            set: { isEnabled in
                let currentLevel = remoteDesktopSettingsManager.settings.networkSettings.boundedCompressionLevel
                let restoredLevel = currentLevel > 0 ? currentLevel : 6
                remoteDesktopSettingsManager.settings.networkSettings.compressionLevel = isEnabled ? restoredLevel : 0
            }
        )
    }
    
 // MARK: - 远程桌面设置
    private var remoteDesktopSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                videoTransferConfigurationSection

                settingsSection(localizationManager.localizedString("settings.remote.display.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.remote.display.compressionLevel"))
                            Slider(
                                value: $remoteDesktopSettingsManager.settings.displaySettings.compressionLevel,
                                in: 1...100,
                                step: 1
                            )
                            Text("\(Int(remoteDesktopSettingsManager.settings.displaySettings.compressionLevel))")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 20)
                        }
                        Toggle(localizationManager.localizedString("settings.remote.display.fullScreenMode"), isOn: $remoteDesktopSettingsManager.settings.displaySettings.fullScreenMode)
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.remote.interaction.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.remote.interaction.clipboardSync"), isOn: $remoteDesktopSettingsManager.settings.interactionSettings.enableClipboardSync)
                        Toggle(localizationManager.localizedString("settings.remote.interaction.audioRedirection"), isOn: $remoteDesktopSettingsManager.settings.interactionSettings.enableAudioRedirection)
                        Toggle(localizationManager.localizedString("settings.remote.interaction.fileTransfer"), isOn: $remoteDesktopSettingsManager.settings.interactionSettings.enableFileTransfer)
                        Toggle(localizationManager.localizedString("settings.remote.interaction.trackpadGestures"), isOn: $remoteDesktopSettingsManager.settings.interactionSettings.enableTrackpadGestures)
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.remote.interaction.mouseSensitivity"))
                            Slider(
                                value: $remoteDesktopSettingsManager.settings.interactionSettings.mouseSensitivity,
                                in: 0.1...3.0,
                                step: 0.1
                            )
                            Text("\(remoteDesktopSettingsManager.settings.interactionSettings.mouseSensitivity, specifier: "%.1f")")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 30)
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.remote.interaction.doubleClickInterval"))
                            TextField(localizationManager.localizedString("unit.millisecond.short"), 
                                value: Binding(
                                    get: { remoteDesktopSettingsManager.settings.interactionSettings.doubleClickInterval },
                                    set: { remoteDesktopSettingsManager.settings.interactionSettings.doubleClickInterval = $0 }
                                ),
                                format: .number
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        }
                    }
                }
                
                settingsSection(localizationManager.localizedString("settings.remote.network.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.remote.network.enableBandwidthAdaptive"), isOn: $remoteDesktopSettingsManager.settings.networkSettings.enableAdaptiveQuality)
                        Toggle(localizationManager.localizedString("settings.remote.network.enableUDP"), isOn: $remoteDesktopSettingsManager.settings.networkSettings.enableUDPTransport)
                        HStack {
                            Text(localizationManager.localizedString("settings.remote.network.enableEncryption"))
                            Spacer()
                            Text("Strict-PQC / TLS 1.3")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.green)
                        }
                        Toggle(localizationManager.localizedString("settings.remote.network.enableCompression"), isOn: remoteNetworkCompressionEnabled)
                        HStack {
                            Text(localizationManager.localizedString("settings.remote.display.compressionLevel"))
                            Slider(
                                value: Binding(
                                    get: { Double(remoteDesktopSettingsManager.settings.networkSettings.boundedCompressionLevel) },
                                    set: { remoteDesktopSettingsManager.settings.networkSettings.compressionLevel = Int($0) }
                                ),
                                in: 1...9,
                                step: 1
                            )
                            .disabled(!remoteNetworkCompressionEnabled.wrappedValue)
                            Text("\(remoteDesktopSettingsManager.settings.networkSettings.boundedCompressionLevel)")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 20)
                        }
                        .help("网络数据压缩级别（1 = 最低，9 = 最大压缩）。关闭压缩时写入 0。")

                        HStack {
                            Text(localizationManager.localizedString("settings.remote.network.bandwidthLimit"))
                            TextField(localizationManager.localizedString("unit.bandwidth"), 
                                value: Binding(
                                    get: { remoteDesktopSettingsManager.settings.networkSettings.bandwidthLimit },
                                    set: { remoteDesktopSettingsManager.settings.networkSettings.bandwidthLimit = $0 }
                                ),
                                format: .number
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.remote.network.bufferSize"))
                            Picker("", selection: $remoteDesktopSettingsManager.settings.networkSettings.bufferSize) {
                                Text("512KB").tag(512)
                                Text("1MB").tag(1024)
                                Text("2MB").tag(2048)
                                Text("4MB").tag(4096)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 100)
                        }
                    }
                }
                
 // 添加设置操作按钮
                HStack {
                    Button(localizationManager.localizedString("action.resetToDefaults")) {
                        resetRemoteDesktopSettingsToDefaults()
                    }
                    .skyBridgeSecondaryButton()
                    
                    Spacer()
                    
                    Button(localizationManager.localizedString("action.applySettings")) {
                        applyRemoteDesktopSettings()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.top, 20)
            }
        }
        .skyBridgeContentGlassViewport()
        .onAppear {
            hydrateVideoQualityFromRemoteDesktopSettings()
        }
    }
    
 // MARK: - 系统监控设置
    private var systemMonitorSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection(localizationManager.localizedString("settings.systemMonitor.config.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.config.refreshInterval"))
                            Picker("", selection: Binding(
                                get: { Int(settingsManager.systemMonitorRefreshInterval) },
                                set: { settingsManager.systemMonitorRefreshInterval = Double($0) }
                            )) {
                                Text(localizationManager.localizedString("unit.seconds.1")).tag(1)
                                Text(localizationManager.localizedString("unit.seconds.5")).tag(5)
                                Text(localizationManager.localizedString("unit.seconds.10")).tag(10)
                                Text(localizationManager.localizedString("unit.seconds.30")).tag(30)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 80)
                        }

                        Toggle(localizationManager.localizedString("settings.systemMonitor.config.enableRealtime"), isOn: $settingsManager.enableAutoRefresh)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.config.enableHistory"), isOn: $settingsManager.showTrendIndicators)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.config.enablePerformanceAlerts"), isOn: $settingsManager.enablePerformanceAlerts)

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.config.retentionDays"))
                            TextField(
                                localizationManager.localizedString("unit.days.short"),
                                value: $settingsManager.systemMonitorRetentionDays,
                                format: .number
                            )
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                        }

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.config.maxHistoryPoints"))
                            Slider(value: $settingsManager.maxHistoryPoints, in: 50...2000, step: 50)
                            Text("\(Int(settingsManager.maxHistoryPoints))")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 50)
                        }
                    }
                }

                settingsSection(localizationManager.localizedString("settings.systemMonitor.display.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.systemMonitor.display.cpu"), isOn: $settingsManager.showMonitorCPU)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.display.memory"), isOn: $settingsManager.showMonitorMemory)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.display.disk"), isOn: $settingsManager.showMonitorDisk)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.display.network"), isOn: $settingsManager.showMonitorNetwork)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.display.temperature"), isOn: $settingsManager.showMonitorTemperature)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.display.fanSpeed"), isOn: $settingsManager.showMonitorFanSpeed)

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.display.chartType"))
                            Picker("", selection: $settingsManager.systemMonitorChartType) {
                                Text(localizationManager.localizedString("chart.line")).tag(SettingsManager.SystemMonitorChartType.line)
                                Text(localizationManager.localizedString("chart.bar")).tag(SettingsManager.SystemMonitorChartType.bar)
                                Text(localizationManager.localizedString("chart.area")).tag(SettingsManager.SystemMonitorChartType.area)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 100)
                        }
                    }
                }

                settingsSection(localizationManager.localizedString("settings.systemMonitor.alerts.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.alerts.cpuThreshold"))
                            Slider(value: $settingsManager.cpuThreshold, in: 50...95, step: 5)
                            Text("\(Int(settingsManager.cpuThreshold))%")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 40)
                        }
                        
                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.alerts.memoryThreshold"))
                            Slider(value: $settingsManager.memoryThreshold, in: 50...95, step: 5)
                            Text("\(Int(settingsManager.memoryThreshold))%")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 40)
                        }

                        Toggle(localizationManager.localizedString("settings.systemMonitor.alerts.enableTemperatureMonitoring"), isOn: $settingsManager.enableTemperatureMonitoring)

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.alerts.temperatureThreshold"))
                            Slider(value: $settingsManager.temperatureThreshold, in: 60...95, step: 5)
                                .disabled(!settingsManager.enableTemperatureMonitoring)
                            Text("\(Int(settingsManager.temperatureThreshold))°C")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 50)
                        }

                        Toggle(localizationManager.localizedString("settings.systemMonitor.alerts.enableFanSpeedMonitoring"), isOn: $settingsManager.enableFanSpeedMonitoring)

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.alerts.fanSpeedThreshold"))
                            Slider(value: $settingsManager.fanSpeedThreshold, in: 2000...8000, step: 200)
                                .disabled(!settingsManager.enableFanSpeedMonitoring)
                            Text("\(Int(settingsManager.fanSpeedThreshold)) RPM")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 80)
                        }

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.alerts.diskThreshold"))
                            Slider(value: $settingsManager.diskThreshold, in: 70...95, step: 5)
                            Text("\(Int(settingsManager.diskThreshold))%")
                                .foregroundColor(.skyBridgePanelSecondary)
                                .frame(width: 40)
                        }

                        Toggle(localizationManager.localizedString("settings.systemMonitor.alerts.enableSound"), isOn: $settingsManager.enableSoundAlerts)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.alerts.enableNotificationCenter"), isOn: $settingsManager.enableSystemNotifications)
                    }
                }

                settingsSection(localizationManager.localizedString("settings.systemMonitor.advanced.title")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(localizationManager.localizedString("settings.systemMonitor.alerts.thermalThrottling"), isOn: $settingsManager.enableThermalThrottlingAlert)
                        Toggle(localizationManager.localizedString("settings.systemMonitor.advanced.enableRemoteMonitoring"), isOn: $settingsManager.enableRemoteMonitoring)

                        HStack {
                            Text(localizationManager.localizedString("settings.systemMonitor.advanced.samplingPrecision"))
                            Picker("", selection: $settingsManager.systemMonitorSamplingPrecision) {
                                Text(localizationManager.localizedString("precision.low")).tag(SettingsManager.SystemMonitorSamplingPrecision.low)
                                Text(localizationManager.localizedString("precision.normal")).tag(SettingsManager.SystemMonitorSamplingPrecision.normal)
                                Text(localizationManager.localizedString("precision.high")).tag(SettingsManager.SystemMonitorSamplingPrecision.high)
                            }
                            .pickerStyle(MenuPickerStyle())
                            .frame(width: 80)
                        }

                        HStack {
                            Button(localizationManager.localizedString("action.exportMonitorData")) {
                                NotificationCenter.default.post(name: .systemMonitorExport, object: nil)
                            }
                            .skyBridgeSecondaryButton()

                            Button(localizationManager.localizedString("action.clearMonitorHistory")) {
                                NotificationCenter.default.post(name: .systemMonitorClearHistory, object: nil)
                            }
                            .skyBridgeSecondaryButton()

                            Spacer()

                            Button(localizationManager.localizedString("action.resetMonitorData")) {
                                settingsManager.resetSystemMonitorSettingsToDefaults()
                            }
                            .skyBridgeSecondaryButton()
                        }
                    }
                }
            }
        }
        .skyBridgeContentGlassViewport()
    }

 // MARK: - 私有方法
    
 /// 重置所有设置 - 使用异步方法遵循Swift并发最佳实践
    private func resetAllSettings() {
 // 使用Task来处理异步重置操作，确保在主线程上执行UI更新
    Task { @MainActor in
        await settingsManager.resetToDefaults()
    }
    }
    
 /// 更新扫描间隔
    private func updateScanInterval(_ interval: Int) {
 // 通知设备管理设置管理器更新扫描间隔
        let deviceSettingsManager = DeviceManagementSettingsManager.shared
        deviceSettingsManager.wifiScanInterval = Double(interval)
        deviceSettingsManager.bluetoothScanInterval = Double(interval)
        deviceSettingsManager.airplayScanInterval = Double(interval)
        
 // 如果正在扫描，重新启动扫描以应用新间隔
        if wifiManager.isScanning {
            Task {
                wifiManager.stopScanning()
                await wifiManager.startScanning()
            }
        }
        
        if bluetoothManager.isScanning {
            bluetoothManager.stopScanning()
            bluetoothManager.startScanning()
        }
        
        if airplayManager.isScanning {
            airplayManager.stopScanning()
            airplayManager.startScanning()
        }
    }
    
 /// 请求通知权限（统一入口）
 /// 说明：通过 SettingsManager 统一申请系统通知权限，并同步开关状态
    private func requestNotificationPermission() {
        Task { @MainActor in
            let granted = await settingsManager.requestNotificationPermission()
        SkyBridgeLogger.ui.debugOnly("🔔 [设置] 通知权限已\(granted ? "授予" : "拒绝")")
        }
    }
    
 /// 应用主题模式
    private func applyThemeMode(_ mode: String) {
        UserDefaults.standard.set(mode, forKey: "themeMode")
        
 // 发送通知更新界面主题
        NotificationCenter.default.post(
            name: NSNotification.Name("ThemeModeChanged"),
            object: nil,
            userInfo: ["mode": mode]
        )
    }
    
 /// 清除应用缓存
    private func clearApplicationCache() {
        guard !isCacheOperationInProgress else { return }

        isCacheOperationInProgress = true
        cacheOperationIsError = false
        cacheOperationMessage = localizationManager.localizedString("settings.general.cache.clearing")

        Task {
            do {
                let result = try await applicationCacheService.clearCaches()

                DeviceManagementSettingsManager.shared.clearDeviceCache()
                await wifiManager.refreshNetworks()
                bluetoothManager.refreshDevices()
                airplayManager.refreshDevices()

                await refreshApplicationCacheSize(showErrorMessage: false)

                cacheOperationIsError = false
                cacheOperationMessage = String(
                    format: localizationManager.localizedString("settings.general.cache.clearComplete"),
                    formattedByteCount(result.clearedBytes)
                )
            } catch {
                cacheOperationIsError = true
                cacheOperationMessage = String(
                    format: localizationManager.localizedString("settings.general.cache.clearFailed"),
                    error.localizedDescription
                )
                SkyBridgeLogger.ui.error("清理缓存失败: \(error.localizedDescription, privacy: .private)")
                await refreshApplicationCacheSize(showErrorMessage: false)
            }

            isCacheOperationInProgress = false
        }
    }
    
    private func refreshApplicationCacheSize(showErrorMessage: Bool = true) async {
        do {
            let snapshot = try await applicationCacheService.cacheUsageSnapshot()
            cacheSizeDisplay = formattedByteCount(snapshot.totalBytes)
            if showErrorMessage && !isCacheOperationInProgress {
                cacheOperationIsError = false
                cacheOperationMessage = nil
            }
        } catch {
            cacheSizeDisplay = localizationManager.localizedString("settings.general.cacheSize.unavailable")
            SkyBridgeLogger.ui.error("计算缓存大小失败: \(error.localizedDescription, privacy: .private)")

            if showErrorMessage {
                cacheOperationIsError = true
                cacheOperationMessage = String(
                    format: localizationManager.localizedString("settings.general.cache.sizeFailed"),
                    error.localizedDescription
                )
            }
        }
    }

    private func formattedByteCount(_ byteCount: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: byteCount)
    }
    
    private func applyDefaultTransferPathFromSettings() {
        let path = settingsManager.defaultTransferPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            ftBridge.updateReceiveDirectory(nil)
            return
        }

        let expandedPath = (path as NSString).expandingTildeInPath
        ftBridge.updateReceiveDirectory(URL(fileURLWithPath: expandedPath, isDirectory: true))
    }
    
 /// 应用远程桌面设置
    private func applyRemoteDesktopSettings() {
        Task { @MainActor in
            syncVideoQualityToRemoteDesktopSettings()
            remoteDesktopSettingsManager.saveSettings()
            
 // 注意：设置将在下次创建新会话时自动应用
 // 如需立即应用到现有会话，请使用各会话的 applySettings 方法
        }
    }

    private func resetRemoteDesktopSettingsToDefaults() {
        Task { @MainActor in
            videoSettingsManager.resetToDefaults()
            remoteDesktopSettingsManager.resetToDefaults()
            syncVideoQualityToRemoteDesktopSettings()
            remoteDesktopSettingsManager.saveSettings()
        }
    }

    private func syncVideoQualityToRemoteDesktopSettings() {
        remoteDesktopSettingsManager.settings.displaySettings.resolution = remoteResolution(from: videoSettingsManager.selectedResolution)
        remoteDesktopSettingsManager.settings.displaySettings.refreshRate = remoteRefreshRate(from: videoSettingsManager.selectedFrameRate)
        remoteDesktopSettingsManager.settings.displaySettings.targetFrameRate = videoSettingsManager.selectedFrameRate.rawValue
        remoteDesktopSettingsManager.settings.displaySettings.videoQuality = remoteVideoQuality(from: videoSettingsManager.compressionQuality)
        remoteDesktopSettingsManager.settings.displaySettings.enableHardwareAcceleration = videoSettingsManager.enableHardwareAcceleration
        remoteDesktopSettingsManager.settings.displaySettings.enableAppleSiliconOptimization = videoSettingsManager.enableAppleSiliconOptimization
        remoteDesktopSettingsManager.settings.networkSettings.enableAdaptiveQuality = videoSettingsManager.enableAdaptiveBitrate
    }

    private func hydrateVideoQualityFromRemoteDesktopSettings() {
        let displaySettings = remoteDesktopSettingsManager.settings.displaySettings
        let networkSettings = remoteDesktopSettingsManager.settings.networkSettings

        if let mappedResolution = videoResolution(from: displaySettings.resolution) {
            videoSettingsManager.selectedResolution = mappedResolution
        }
        videoSettingsManager.selectedFrameRate = videoFrameRate(
            fromTargetFrameRate: displaySettings.targetFrameRate,
            legacyRefreshRate: displaySettings.refreshRate
        )
        videoSettingsManager.compressionQuality = compressionQuality(from: displaySettings.videoQuality)
        videoSettingsManager.enableHardwareAcceleration = displaySettings.enableHardwareAcceleration
        videoSettingsManager.enableAppleSiliconOptimization = displaySettings.enableAppleSiliconOptimization
        videoSettingsManager.enableAdaptiveBitrate = networkSettings.enableAdaptiveQuality
    }

    private func remoteResolution(from resolution: VideoResolution) -> ResolutionSetting {
        switch resolution {
        case .hd1080p:
            return .resolution1920x1080
        case .qhd2k:
            return .resolution2560x1440
        case .uhd4k:
            return .resolution3840x2160
        case .apple5k:
            return .resolution5120x2880
        }
    }

    private func videoResolution(from resolution: ResolutionSetting) -> VideoResolution? {
        switch resolution {
        case .resolution2560x1440:
            return .qhd2k
        case .resolution3840x2160:
            return .uhd4k
        case .resolution5120x2880:
            return .apple5k
        case .resolution1024x768, .resolution1280x720, .resolution1366x768, .resolution1920x1080:
            return .hd1080p
        case .auto, .custom:
            return nil
        }
    }

    private func remoteRefreshRate(from frameRate: VideoFrameRate) -> RefreshRate {
        switch frameRate {
        case .fps30:
            return .hz30
        case .fps60:
            return .hz60
        case .fps120:
            return .hz120
        }
    }

    private func videoFrameRate(from refreshRate: RefreshRate) -> VideoFrameRate {
        switch refreshRate {
        case .hz30:
            return .fps30
        case .hz60, .hz75:
            return .fps60
        case .hz120, .hz144:
            return .fps120
        }
    }

    private func videoFrameRate(
        fromTargetFrameRate targetFrameRate: Int,
        legacyRefreshRate: RefreshRate
    ) -> VideoFrameRate {
        guard targetFrameRate > 0 else {
            return videoFrameRate(from: legacyRefreshRate)
        }
        if targetFrameRate <= 45 {
            return .fps30
        }
        if targetFrameRate < 90 {
            return .fps60
        }
        if targetFrameRate >= 90 {
            return .fps120
        }
        return videoFrameRate(from: legacyRefreshRate)
    }

    private func remoteVideoQuality(from compressionQuality: VideoCompressionQuality) -> VideoQuality {
        switch compressionQuality {
        case .none:
            return .ultra
        case .fast:
            return .low
        case .balanced:
            return .medium
        case .maximum:
            return .high
        }
    }

    private func compressionQuality(from videoQuality: VideoQuality) -> VideoCompressionQuality {
        switch videoQuality {
        case .low:
            return .fast
        case .medium:
            return .balanced
        case .high:
            return .maximum
        case .ultra:
            return .none
        }
    }
    
 /// 添加自定义服务类型
    private func addCustomServiceType() {
 // 去除首尾空格
        let trimmedType = newCustomServiceType.trimmingCharacters(in: .whitespacesAndNewlines)
        
 // 验证输入
        guard !trimmedType.isEmpty else {
            return
        }
        
 // 检查是否已存在
        guard !settingsManager.customServiceTypes.contains(trimmedType) else {
            return
        }
        
 // 添加到设置管理器
        settingsManager.addCustomServiceType(trimmedType)
        
 // 清空输入框
        newCustomServiceType = ""
    }
}
private struct SettingsPanelGroupStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            configuration.label.font(.headline)
            configuration.content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
}
#endif
