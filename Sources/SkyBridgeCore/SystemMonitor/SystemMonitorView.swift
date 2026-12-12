// macOS-exclusive: built on macOS-only APIs (AppKit / IOKit / ScreenCaptureKit / CoreWLAN /
// MetalFX / ServiceManagement / ApplicationServices / CoreGraphics display services).
// Excluded from other platforms so SkyBridgeCore can be the single shared core for iOS as
// well. No behaviour changes on macOS.
#if os(macOS)
import SwiftUI
import Combine
import os.log
import Charts

/// ✅ 系统监控视图 - 使用SystemPerformanceMonitor真实性能数据
/// 应用启动后自动开始监控（等待CPU负载平稳）
@available(macOS 14.0, *)
public struct SystemMonitorView: View {
    
 // MARK: - 状态管理
    
    /// ✅ 使用SystemPerformanceMonitor获取真实性能数据
    @State private var systemPerformanceMonitor: SystemPerformanceMonitor?
    @State private var performanceModeManager: PerformanceModeManager?
    @StateObject private var settingsManager = SettingsManager.shared
    
    @State private var isMonitoring = false
    @State private var explicitlyStopped = false
    @State private var systemLoad: Double = 0.0
    @State private var overallHealth: String = "正常"
    @State private var thermalStatus: String = "正常"
    @State private var helperInstalled: Bool = false
    @State private var sampleSubscription: AnyCancellable?
    @State private var visibleSampleTime: Date?
    
    private let logger = Logger(subsystem: "SkyBridgeCore", category: "SystemMonitorView")
    
 // MARK: - 初始化器
    
 /// 公共初始化器，允许外部模块创建实例
    public init() {}
    
 // MARK: - 辅助方法
    
    private var showDiagnostics: Bool {
        if settingsManager.showDebugInfo {
            return true
        }
        #if DEBUG
        return true
        #else
        let env = ProcessInfo.processInfo.environment["SKYBRIDGE_MONITOR_DIAGNOSTICS"] ?? ""
        return env == "1" || env.lowercased() == "true" || env.lowercased() == "yes"
        #endif
    }

    private func metricReasonText(_ reason: MetricUnavailableReason?) -> String {
        switch reason {
        case .unsupported:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.unsupported")
        case .permissionDenied:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.permissionDenied")
        case .notProvidedByOS:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.notProvidedByOS")
        case .helperUnavailable:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.helperUnavailable")
        case .helperOutdated:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.helperOutdated")
        case .parsingFailed:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.parsingFailed")
        case .sampling:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.sampling")
        case .requiresExpertMode:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.requiresExpertMode")
        case .temporarilyInitializing:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.temporarilyInitializing")
        case .none:
            return LocalizationManager.shared.localizedString("monitor.metric.reason.notProvidedByOS")
        }
    }

    private func metricSourceText(_ source: MetricSource?) -> String {
        switch source {
        case .kernelAPI:
            return LocalizationManager.shared.localizedString("monitor.metric.source.kernelAPI")
        case .ioAccelerator:
            return LocalizationManager.shared.localizedString("monitor.metric.source.ioAccelerator")
        case .smc:
            return LocalizationManager.shared.localizedString("monitor.metric.source.smc")
        case .iohid:
            return LocalizationManager.shared.localizedString("monitor.metric.source.iohid")
        case .ioreport:
            return LocalizationManager.shared.localizedString("monitor.metric.source.ioreport")
        case .powermetrics:
            return LocalizationManager.shared.localizedString("monitor.metric.source.powermetrics")
        case .processInfoThermalState:
            return LocalizationManager.shared.localizedString("monitor.metric.source.processInfoThermalState")
        case .none:
            return LocalizationManager.shared.localizedString("common.unknown")
        }
    }

    private var modeSelection: Binding<MonitoringMode> {
        Binding(
            get: { systemPerformanceMonitor?.monitoringMode ?? .standardPublic },
            set: { mode in
                systemPerformanceMonitor?.setMonitoringMode(mode)
            }
        )
    }

    private func modeLabel(_ mode: MonitoringMode) -> String {
        switch mode {
        case .standardPublic:
            return LocalizationManager.shared.localizedString("monitor.mode.standard")
        case .expertPrivate:
            return LocalizationManager.shared.localizedString("monitor.mode.expert")
        }
    }

    private func unavailableText(for state: MetricState) -> String {
        let reason = metricReasonText(state.reason)
        let template = LocalizationManager.shared.localizedString("monitor.metric.unavailableWithReason")
        return String(format: template, reason)
    }

    private func formatNumericMetric(_ valueText: String?, state: MetricState) -> String {
        switch state.availability {
        case .available:
            return valueText ?? unavailableText(for: state)
        case .stale:
            if let valueText {
                return "\(valueText) \(LocalizationManager.shared.localizedString("monitor.metric.staleSuffix"))"
            }
            return LocalizationManager.shared.localizedString("monitor.metric.stale")
        case .unavailable:
            return unavailableText(for: state)
        }
    }

    private func formatTemperature(_ value: Double, state: MetricState) -> String {
        let valueText = value.isFinite && (-10...130).contains(value) ? "\(String(format: "%.1f", value))°C" : nil
        return formatNumericMetric(valueText, state: state)
    }

    private func formatPower(_ value: Double, state: MetricState) -> String {
        let valueText = value.isFinite && value >= 0 ? "\(String(format: "%.1f", value))W" : nil
        return formatNumericMetric(valueText, state: state)
    }

    @ViewBuilder
    private func powerBreakdownRows(for monitor: SystemPerformanceMonitor) -> some View {
        let readings = orderedPowerReadings(monitor.powerReadings)
        if readings.isEmpty {
            HStack {
                Text("GPU功耗:")
                Spacer()
                Text(formatPower(monitor.gpuPower, state: monitor.gpuPowerState))
            }
        } else {
            ForEach(Array(readings.enumerated()), id: \.offset) { _, reading in
                HStack {
                    Text("\(powerComponentLabel(reading.component))功耗:")
                    Spacer()
                    Text(formatPowerReading(reading, monitor: monitor))
                }
            }
        }
    }

    private func orderedPowerReadings(_ readings: [PowerMetricsPowerReading]) -> [PowerMetricsPowerReading] {
        let preferredOrder: [PowerMetricsPowerComponent] = [.cpu, .gpu, .ane, .ram, .package]
        return preferredOrder.compactMap { component in
            readings.first { $0.component == component }
        }
    }

    private func powerComponentLabel(_ component: PowerMetricsPowerComponent) -> String {
        switch component {
        case .cpu:
            return "CPU"
        case .gpu:
            return "GPU"
        case .ane:
            return "ANE"
        case .ram:
            return "RAM"
        case .package:
            return "Package"
        case .unknown:
            return "Unknown"
        }
    }

    private func formatPowerReading(_ reading: PowerMetricsPowerReading, monitor: SystemPerformanceMonitor) -> String {
        let valueText = "\(String(format: "%.1f", reading.watts))W"
        guard monitor.gpuPowerState.availability == .stale else { return valueText }
        return "\(valueText) \(LocalizationManager.shared.localizedString("monitor.metric.staleSuffix"))"
    }

    private func formatPercent(_ value: Double, state: MetricState) -> String {
        let valueText = value >= 0 ? "\(String(format: "%.1f", value))%" : nil
        return formatNumericMetric(valueText, state: state)
    }

    private func formatFanRPM(_ fans: [Int], state: MetricState) -> String {
        let valueText = fans.isEmpty ? nil : fans.map(String.init).joined(separator: " / ") + " RPM"
        return formatNumericMetric(valueText, state: state)
    }

    private func compactMetricText(_ valueText: String?, state: MetricState) -> String {
        switch state.availability {
        case .available:
            return valueText ?? LocalizationManager.shared.localizedString("monitor.metric.availability.unavailable")
        case .stale:
            if let valueText {
                return "\(valueText) \(LocalizationManager.shared.localizedString("monitor.metric.staleSuffix"))"
            }
            return LocalizationManager.shared.localizedString("monitor.metric.availability.stale")
        case .unavailable:
            return LocalizationManager.shared.localizedString("monitor.metric.availability.unavailable")
        }
    }

    private func formatPercentCompact(_ value: Double, state: MetricState) -> String {
        compactMetricText("\(String(format: "%.1f", value))%", state: state)
    }

    private func metricDiagnosticText(_ state: MetricState) -> String {
        let availability = LocalizationManager.shared.localizedString("monitor.metric.availability.\(state.availability.rawValue)")
        let source = metricSourceText(state.source)
        let reason = metricReasonText(state.reason)
        let age = metricAgeText(sampledAt: state.sampledAt)
        if state.availability == .unavailable {
            return "\(availability) · \(source) · \(reason) · \(age)"
        }
        return "\(availability) · \(source) · \(age)"
    }

    private func metricAgeText(sampledAt: Date?) -> String {
        guard let sampledAt else { return LocalizationManager.shared.localizedString("common.unknown") }
        let age = max(0, Int(Date().timeIntervalSince(sampledAt)))
        let template = LocalizationManager.shared.localizedString("monitor.metric.age.seconds")
        return String(format: template, age)
    }
    
 // MARK: - 监控控制视图主体
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            liveSnapshotPanel
                .padding()
        }
        .skyBridgeContentGlassViewport()
        .task {
            await initializeAndStartMonitoring()
            helperInstalled = HelperInstaller.isHelperInstalled()
        }
        .onDisappear {
            suspendViewMonitoring()
        }
    }

    private var liveSnapshotPanel: some View {
        VStack(alignment: .leading, spacing: 18) {
            liveSnapshotHeader
            advancedMonitoringNotice
            monitoringModeCard

            if let monitor = systemPerformanceMonitor, isMonitoring, visibleSampleTime != nil {
                if hasEnabledMonitorDisplayMetric {
                    liveSnapshotMetrics(for: monitor)
                    liveSnapshotHighlights(for: monitor)

                    if settingsManager.showTrendIndicators {
                        liveSnapshotTrend(for: monitor)
                    }

                    liveSnapshotStatusStrip
                } else {
                    monitorDisplayDisabledStateCard
                }

                if showDiagnostics {
                    liveSnapshotDiagnostics(for: monitor)
                }
            } else {
                liveSnapshotWaitingState
            }
        }
        .padding(24)
        .skyBridgeContentGlass(cornerRadius: 24)
    }

    private var liveSnapshotHeader: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(monitorLabel("title"))
                    .font(.title2)
                    .fontWeight(.bold)
                Text(monitorLabel("summary"))
                    .font(.subheadline)
                    .foregroundColor(.skyBridgePanelSecondary)
            }

            Spacer()

            HStack(spacing: 10) {
                Label(
                    isMonitoring
                        ? LocalizationManager.shared.localizedString("monitor.status.monitoring")
                        : explicitlyStopped ? monitorLabel("paused") : LocalizationManager.shared.localizedString("monitor.status.initializing"),
                    systemImage: "dot.radiowaves.left.and.right"
                )
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background((isMonitoring ? Color.green : Color.gray).opacity(0.16), in: Capsule())
                .foregroundStyle(.primary)

                if isMonitoring {
                    Button(action: stopMonitoring) {
                        Label {
                            Text(LocalizationManager.shared.localizedString("monitor.action.stop"))
                        } icon: {
                            Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                        }
                    }
                    .skyBridgeSecondaryButton()
                }
            }
        }
    }

    private func monitorLabel(_ key: String) -> String {
        LocalizationManager.shared.localizedString("monitor.live." + key)
    }

    private func usage(_ number: Double?) -> String {
        number.map { String(format: "%.1f%%", $0) } ?? monitorLabel("noSample")
    }

    private func liveSnapshotMetrics(for monitor: SystemPerformanceMonitor) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], spacing: 12) {
            if settingsManager.showMonitorCPU {
                liveSnapshotMetricCard(title: "CPU", value: usage(monitor.kernel.cpuPercent),
                    subtitle: monitorLabel("cpuInterval"), color: loadColor, icon: "cpu")
            }
            if settingsManager.showMonitorMemory {
                let memory = monitor.kernel
                let fraction = memory.usedMemoryBytes.map {
                    String(format: "%.1f / %.1f GiB", Double($0) / 1_073_741_824, Double(memory.totalMemoryBytes) / 1_073_741_824)
                } ?? monitorLabel("noSample")
                liveSnapshotMetricCard(title: monitorLabel("memory"), value: usage(memory.memoryPercent),
                    subtitle: fraction, color: .blue, icon: "memorychip")
            }
            if settingsManager.showMonitorDisk {
                liveSnapshotMetricCard(title: monitorLabel("disk"), value: usage(monitor.measuredDisk),
                    subtitle: monitorLabel("volume"), color: .indigo, icon: "internaldrive")
            }
            if settingsManager.showMonitorNetwork {
                liveSnapshotMetricCard(title: monitorLabel("throughput"),
                    value: monitor.measuredNetwork.map { String(format: "%.2f Mbps", $0.total) } ?? monitorLabel("noSample"),
                    subtitle: monitor.networkInterfaces.isEmpty ? monitorLabel("primary") : monitor.networkInterfaces,
                    color: .green, icon: "network")
            }
            liveSnapshotMetricCard(title: "GPU", value: formatPercentCompact(monitor.gpuUsage, state: monitor.gpuUsageState),
                subtitle: metricSourceText(monitor.gpuUsageState.source), color: .purple, icon: "cpu")
            if settingsManager.showMonitorTemperature {
                liveSnapshotMetricCard(title: monitorLabel("thermalPressure"), value: thermalStatus,
                    subtitle: "macOS", color: thermalColor, icon: "thermometer")
            }
        }
    }

    private func liveSnapshotHighlights(for monitor: SystemPerformanceMonitor) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            liveSnapshotInsightRow(title: monitorLabel("resources"), detail: overallHealth,
                caption: monitorLabel("thresholds"), color: healthColor)
            if settingsManager.showMonitorMemory {
                let pressure = monitor.kernel.pressure
                liveSnapshotInsightRow(title: monitorLabel("memoryPressure"),
                    detail: pressure.map { monitorLabel($0 == 1 ? "normal" : $0 == 2 ? "elevated" : "critical") } ?? monitorLabel("noSample"),
                    caption: monitorLabel("memoryPressureSource"), color: pressure == 4 ? .red : pressure == 2 ? .orange : .blue)
            }
            if settingsManager.showMonitorTemperature {
                liveSnapshotInsightRow(title: monitorLabel("dieTemperature"),
                    detail: "CPU " + formatTemperature(monitor.cpuTemperature, state: monitor.cpuTemperatureState)
                        + " · GPU " + formatTemperature(monitor.gpuTemperature, state: monitor.gpuTemperatureState),
                    caption: monitorLabel("temperatureSource"), color: thermalColor)
            }
            if settingsManager.showMonitorFanSpeed {
                liveSnapshotInsightRow(title: monitorLabel("fans"), detail: formatFanRPM(monitor.fanSpeed, state: monitor.fanState),
                    caption: monitorLabel("fanSource"), color: .cyan)
            }
            if settingsManager.showMonitorNetwork, let rate = monitor.measuredNetwork {
                liveSnapshotInsightRow(title: monitorLabel("traffic"), detail: String(format: "↓ %.2f · ↑ %.2f Mbps", rate.download, rate.upload),
                    caption: monitorLabel("primary"), color: .green)
            }
            if monitor.monitoringMode == .expertPrivate {
                liveSnapshotInsightRow(title: monitorLabel("power"),
                    detail: monitor.powerReadings.isEmpty ? formatPower(monitor.gpuPower, state: monitor.gpuPowerState) :
                        monitor.powerReadings.map { $0.component.rawValue.uppercased() + " " + formatPowerReading($0, monitor: monitor) }.joined(separator: " · "),
                    caption: monitorLabel("powerSource"), color: .orange)
            }
        }
    }

    private func liveSnapshotTrend(for monitor: SystemPerformanceMonitor) -> some View {
        let points = Array(monitor.historyPoints.suffix(20))

        return VStack(alignment: .leading, spacing: 12) {
            Text(monitorLabel("trend"))
                .font(.headline)
            if points.isEmpty {
                Text(LocalizationManager.shared.localizedString("monitor.noData"))
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
                    .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
            } else {
                Chart {
                    ForEach(points) { point in
                        if settingsManager.showMonitorCPU {
                            LineMark(x: .value("Time", point.timestamp), y: .value("CPU", point.cpuUsage),
                                     series: .value("Metric", "CPU"))
                                .foregroundStyle(.orange)
                        }
                        if settingsManager.showMonitorMemory {
                            LineMark(x: .value("Time", point.timestamp), y: .value("Memory", point.memoryUsage),
                                     series: .value("Metric", "Memory"))
                                .foregroundStyle(.blue)
                        }
                    }
                }
                .chartLegend(.visible)
                .frame(height: 180)
            }
        }
        .padding(18)
        .skyBridgeContentGlass(cornerRadius: 18, reading: true)
    }

    private var liveSnapshotStatusStrip: some View {
        HStack(spacing: 12) {
            liveSnapshotStatusPill(
                title: LocalizationManager.shared.localizedString("monitor.indicator.health"),
                value: overallHealth,
                color: healthColor
            )
            liveSnapshotStatusPill(
                title: LocalizationManager.shared.localizedString("monitor.indicator.thermal"),
                value: thermalStatus,
                color: thermalColor
            )
            liveSnapshotStatusPill(
                title: LocalizationManager.shared.localizedString("monitor.indicator.load"),
                value: systemPerformanceMonitor?.kernel.loadAvailable == true ? "\(String(format: "%.0f", systemLoad))%" : monitorLabel("noSample"),
                color: loadColor
            )
        }
    }

    private func liveSnapshotDiagnostics(for monitor: SystemPerformanceMonitor) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LocalizationManager.shared.localizedString("monitor.diagnostics.title"))
                .font(.headline)
            diagnosticRow(title: "GPU Usage", detail: metricDiagnosticText(monitor.gpuUsageState))
            diagnosticRow(title: "GPU Power", detail: metricDiagnosticText(monitor.gpuPowerState))
            diagnosticRow(title: "CPU Temp", detail: metricDiagnosticText(monitor.cpuTemperatureState))
            diagnosticRow(title: "GPU Temp", detail: metricDiagnosticText(monitor.gpuTemperatureState))
            diagnosticRow(title: "Fan", detail: metricDiagnosticText(monitor.fanState))
        }
        .padding(18)
        .skyBridgeContentGlass(cornerRadius: 18, reading: true)
    }

    private var liveSnapshotWaitingState: some View {
        VStack(spacing: 16) {
            if explicitlyStopped {
                Button(monitorLabel("start")) {
                    explicitlyStopped = false
                    systemPerformanceMonitor?.startMonitoring(afterDelay: 0)
                }
                .skyBridgeSecondaryButton()
            } else {
                ProgressView()
                Text(monitorLabel("firstSample"))
                    .foregroundStyle(Color.skyBridgePanelSecondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    private func liveSnapshotMetricCard(title: String, value: String, subtitle: String, color: Color, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(color)
                .font(.title3.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.skyBridgePanelSecondary)
            Text(value)
                .font(.title3.weight(.bold))
            Text(subtitle)
                .font(.caption)
                .foregroundColor(.skyBridgePanelSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .skyBridgeContentGlass(cornerRadius: 18, reading: true)
    }

    private func liveSnapshotInsightRow(title: String, detail: String, caption: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title)
                        .font(.headline)
                    Spacer()
                    Text(detail)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Text(caption)
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
            }
        }
        .padding(16)
        .skyBridgeContentGlass(cornerRadius: 18, reading: true)
    }

    private func liveSnapshotStatusPill(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.skyBridgePanelSecondary)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .skyBridgeContentGlass(cornerRadius: 16, reading: true)
    }

    private func diagnosticRow(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.caption.weight(.semibold))
            Spacer()
            Text(detail)
                .font(.caption)
                .foregroundColor(.skyBridgePanelSecondary)
                .multilineTextAlignment(.trailing)
        }
    }

 // MARK: - 子视图组件
    
 // 高级监控提示
    private var needsSensorHelp: Bool {
        guard !helperInstalled, let monitor = systemPerformanceMonitor, monitor.monitoringMode == .expertPrivate,
              visibleSampleTime != nil else { return false }
        return [monitor.cpuTemperatureState, monitor.gpuTemperatureState, monitor.fanState, monitor.gpuPowerState]
            .contains { $0.availability == .unavailable }
    }

    @ViewBuilder
    private var advancedMonitoringNotice: some View {
// 根据是否已安装 Helper 显示提示，避免在视图构建期间做 XPC 调用
            if needsSensorHelp {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundColor(.orange)
                    Text(LocalizationManager.shared.localizedString("monitor.helper.suggest"))
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)
                    Spacer()
                    Button(LocalizationManager.shared.localizedString("monitor.helper.enable")) { enableAdvancedMonitoring() }
                        .skyBridgeSecondaryButton()
                }
                .padding(10)
                .skyBridgeContentGlass(cornerRadius: 10, reading: true)
            } else if helperInstalled {
 // 提供卸载入口
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "externaldrive.fill.trianglebadge.exclamationmark")
                        .foregroundColor(.red)
                    Text(LocalizationManager.shared.localizedString("monitor.helper.uninstall.tip"))
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)
                    Spacer()
                    Button(LocalizationManager.shared.localizedString("monitor.helper.uninstall")) { uninstallAdvancedMonitoring() }
                        .skyBridgeSecondaryButton()
                }
                .padding(10)
                .skyBridgeContentGlass(cornerRadius: 10, reading: true)
            }
    }

    @ViewBuilder
    private var monitoringModeCard: some View {
        HStack(spacing: 12) {
            Text(LocalizationManager.shared.localizedString("monitor.mode.title"))
                .font(.caption)
                .foregroundColor(.skyBridgePanelSecondary)
            Picker("", selection: modeSelection) {
                Text(modeLabel(.standardPublic)).tag(MonitoringMode.standardPublic)
                Text(modeLabel(.expertPrivate)).tag(MonitoringMode.expertPrivate)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            if !helperInstalled, !needsSensorHelp {
                Button(monitorLabel("optionalService"), action: enableAdvancedMonitoring)
                    .skyBridgeSecondaryButton()
            }
        }
        .padding(10)
        .skyBridgeContentGlass(cornerRadius: 10, reading: true)
    }

    private var hasEnabledMonitorDisplayMetric: Bool {
        settingsManager.showMonitorCPU ||
        settingsManager.showMonitorMemory ||
        settingsManager.showMonitorDisk ||
        settingsManager.showMonitorNetwork ||
        settingsManager.showMonitorTemperature ||
        settingsManager.showMonitorFanSpeed
    }

    private var monitorDisplayDisabledStateCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizationManager.shared.localizedString("settings.systemMonitor.display.noneEnabled"))
                .font(.headline)
            Text(LocalizationManager.shared.localizedString("settings.systemMonitor.display.noneEnabled.detail"))
                .font(.caption)
                .foregroundColor(.skyBridgePanelSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 /// 系统概览卡片
    private var systemOverviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(LocalizationManager.shared.localizedString("monitor.overview"))
                    .font(.headline)
                    .fontWeight(.semibold)
                
                Spacer()
                
                Text(overallHealth)
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(healthColor.opacity(0.2))
                    .foregroundColor(healthColor)
                    .cornerRadius(8)
            }
            
            HStack(spacing: 20) {
 // ✅ 使用SystemPerformanceMonitor的真实数据
                if let monitor = systemPerformanceMonitor {
                    if settingsManager.showMonitorCPU {
 // CPU使用率
                        VStack(alignment: .leading, spacing: 4) {
                            Text("CPU")
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                            Text("\(String(format: "%.1f", monitor.cpuUsage))%")
                                .font(.title3)
                                .fontWeight(.medium)
                        }
                    }

                    if settingsManager.showMonitorMemory {
// 内存使用率
                        VStack(alignment: .leading, spacing: 4) {
                            Text("内存")
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                            Text("\(String(format: "%.1f", monitor.memoryUsage))%")
                                .font(.title3)
                                .fontWeight(.medium)
                        }
                    }

                    if settingsManager.showMonitorDisk {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("磁盘")
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                            Text("\(String(format: "%.1f", monitor.diskUsage))%")
                                .font(.title3)
                                .fontWeight(.medium)
                        }
                    }

                    if settingsManager.showMonitorNetwork {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("网络")
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                            Text("\(String(format: "%.2f", monitor.networkThroughputMbps)) Mbps")
                                .font(.title3)
                                .fontWeight(.medium)
                        }
                    }

                    if settingsManager.showMonitorTemperature || settingsManager.showMonitorFanSpeed {
// GPU使用率
                        VStack(alignment: .leading, spacing: 4) {
                            Text("GPU")
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                            Text(formatPercentCompact(monitor.gpuUsage, state: monitor.gpuUsageState))
                                .font(.title3)
                                .fontWeight(.medium)
                        }
                    }

                    if settingsManager.showMonitorCPU {
 // 系统负载（归一化为百分比）
                        VStack(alignment: .leading, spacing: 4) {
                            Text("系统负载")
                                .font(.caption)
                                .foregroundColor(.skyBridgePanelSecondary)
                            let cpuCount = Double(ProcessInfo.processInfo.activeProcessorCount)
                            let normalized = (monitor.loadAverage1Min / max(cpuCount, 1.0)) * 100.0
                            Text("\(String(format: "%.1f", min(max(normalized, 0.0), 100.0)))%")
                                .font(.title3)
                                .fontWeight(.medium)
                        }
                    }
                }
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 /// 详细监控卡片
    private var detailMonitoringCards: some View {
        LazyVGrid(columns: [
            GridItem(.flexible()),
            GridItem(.flexible())
        ], spacing: 16) {
            if settingsManager.showMonitorCPU {
 // CPU详细信息
                cpuDetailCard
            }

            if settingsManager.showMonitorMemory {
// 内存详细信息
                memoryDetailCard
            }

            if settingsManager.showMonitorDisk {
                diskDetailCard
            }

            if settingsManager.showMonitorNetwork {
                networkDetailCard
            }

            if settingsManager.showMonitorTemperature || settingsManager.showMonitorFanSpeed {
// GPU详细信息
                gpuDetailCard

 // 温度和风扇信息
                thermalDetailCard
            }
        }
    }
    
 /// CPU详细卡片
    private var cpuDetailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizationManager.shared.localizedString("monitor.cpu.details"))
                .font(.headline)
                .fontWeight(.semibold)
            
 // ✅ 使用SystemPerformanceMonitor的真实CPU数据
            if let monitor = systemPerformanceMonitor {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("总使用率:")
                    Spacer()
                        Text("\(String(format: "%.1f", monitor.cpuUsage))%")
                }
                
                HStack {
                        Text("温度:")
                    Spacer()
                        Text(formatTemperature(monitor.cpuTemperature, state: monitor.cpuTemperatureState))
                }
                
 // 系统负载平均值
                HStack {
                        Text("负载 (1分钟):")
                    Spacer()
                        Text("\(String(format: "%.2f", monitor.loadAverage1Min))")
                }
                
                HStack {
                        Text("负载 (5分钟):")
                    Spacer()
                        Text("\(String(format: "%.2f", monitor.loadAverage5Min))")
                    }
                }
                .font(.caption)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 /// 内存详情卡片
    private var memoryDetailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizationManager.shared.localizedString("monitor.memory.details"))
                .font(.headline)
                .fontWeight(.semibold)
            
 // ✅ 使用SystemPerformanceMonitor的真实内存数据
            if let monitor = systemPerformanceMonitor {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                        Text("使用率:")
                    Spacer()
                        Text("\(String(format: "%.1f", monitor.memoryUsage))%")
                }
                
                HStack {
                        Text("负载 (15分钟):")
                    Spacer()
                        Text("\(String(format: "%.2f", monitor.loadAverage15Min))")
                }
                
                HStack {
                    Text("热状态:")
                    Spacer()
                        Text(thermalStatus)
                    }
                }
                .font(.caption)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }

    private var diskDetailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("磁盘详情")
                .font(.headline)
                .fontWeight(.semibold)

            if let monitor = systemPerformanceMonitor {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("使用率:")
                        Spacer()
                        Text("\(String(format: "%.1f", monitor.diskUsage))%")
                    }
                    HStack {
                        Text("告警阈值:")
                        Spacer()
                        Text("\(Int(settingsManager.diskThreshold))%")
                    }
                }
                .font(.caption)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }

    private var networkDetailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("网络详情")
                .font(.headline)
                .fontWeight(.semibold)

            if let monitor = systemPerformanceMonitor {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("吞吐:")
                        Spacer()
                        Text("\(String(format: "%.2f", monitor.networkThroughputMbps)) Mbps")
                    }
                    HStack {
                        Text("刷新:")
                        Spacer()
                        Text("\(String(format: "%.1f", settingsManager.systemMonitorRefreshInterval))s")
                    }
                }
                .font(.caption)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 /// GPU详细卡片
    private var gpuDetailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizationManager.shared.localizedString("monitor.gpu.details"))
                .font(.headline)
                .fontWeight(.semibold)
            
 // ✅ 使用SystemPerformanceMonitor的真实GPU数据
            if let monitor = systemPerformanceMonitor {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("使用率:")
                    Spacer()
                        Text(formatPercent(monitor.gpuUsage, state: monitor.gpuUsageState))
                }
                
                HStack {
                    Text("温度:")
                    Spacer()
                        Text(formatTemperature(monitor.gpuTemperature, state: monitor.gpuTemperatureState))
                }
                
                    powerBreakdownRows(for: monitor)
                }
                .font(.caption)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 /// 散热详情卡片
    private var thermalDetailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizationManager.shared.localizedString("monitor.thermal.details"))
                .font(.headline)
                .fontWeight(.semibold)
            
 // ✅ 使用SystemPerformanceMonitor的真实风扇和温度数据
            if let monitor = systemPerformanceMonitor {
            VStack(alignment: .leading, spacing: 4) {
                    if settingsManager.showMonitorFanSpeed {
                        HStack {
                            Text("风扇转速:")
                            Spacer()
                            Text(formatFanRPM(monitor.fanSpeed, state: monitor.fanState))
                        }
                    }

                    if settingsManager.showMonitorTemperature {
                        HStack {
                            Text("CPU温度:")
                            Spacer()
                            Text(formatTemperature(monitor.cpuTemperature, state: monitor.cpuTemperatureState))
                        }

                        HStack {
                            Text("GPU温度:")
                            Spacer()
                            Text(formatTemperature(monitor.gpuTemperature, state: monitor.gpuTemperatureState))
                        }
                    }

                HStack {
                    Text("热状态:")
                    Spacer()
                    Text(thermalStatus)
                }
                }
                .font(.caption)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 /// 系统状态指示器
    private var systemStatusIndicators: some View {
        HStack(spacing: 16) {
 // 整体健康状态
            VStack(spacing: 4) {
                Circle()
                    .fill(healthColor)
                    .frame(width: 12, height: 12)
                Text(LocalizationManager.shared.localizedString("monitor.indicator.health"))
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
                Text(overallHealth)
                    .font(.caption)
                    .fontWeight(.medium)
            }
            
 // 热状态
            VStack(spacing: 4) {
                Circle()
                    .fill(thermalColor)
                    .frame(width: 12, height: 12)
                Text(LocalizationManager.shared.localizedString("monitor.indicator.thermal"))
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
                Text(thermalStatus)
                    .font(.caption)
                    .fontWeight(.medium)
            }
            
 // 系统负载
            VStack(spacing: 4) {
                Circle()
                    .fill(loadColor)
                    .frame(width: 12, height: 12)
                Text(LocalizationManager.shared.localizedString("monitor.indicator.load"))
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
                Text("\(String(format: "%.0f", systemLoad))%")
                    .font(.caption)
                    .fontWeight(.medium)
            }
        }
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }

    @ViewBuilder
    private var systemTrendChartCard: some View {
        if let monitor = systemPerformanceMonitor, !monitor.historyPoints.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(LocalizationManager.shared.localizedString("settings.systemMonitor.display.chartType"))
                    .font(.headline)
                    .fontWeight(.semibold)

                switch settingsManager.systemMonitorChartType {
                case .line:
                    Chart(monitor.historyPoints.suffix(120)) { point in
                        if settingsManager.showMonitorCPU {
                            LineMark(x: .value("Time", point.timestamp), y: .value("CPU", point.cpuUsage))
                                .foregroundStyle(.red)
                        }
                        if settingsManager.showMonitorMemory {
                            LineMark(x: .value("Time", point.timestamp), y: .value("Memory", point.memoryUsage))
                                .foregroundStyle(.blue)
                        }
                        if settingsManager.showMonitorDisk {
                            LineMark(x: .value("Time", point.timestamp), y: .value("Disk", point.diskUsage))
                                .foregroundStyle(.orange)
                        }
                        if settingsManager.showMonitorNetwork {
                            LineMark(x: .value("Time", point.timestamp), y: .value("Network", point.networkThroughputMbps))
                                .foregroundStyle(.green)
                        }
                    }
                case .bar:
                    Chart(monitor.historyPoints.suffix(60)) { point in
                        if settingsManager.showMonitorCPU {
                            BarMark(x: .value("Time", point.timestamp), y: .value("CPU", point.cpuUsage))
                                .foregroundStyle(.red.opacity(0.7))
                        }
                        if settingsManager.showMonitorMemory {
                            BarMark(x: .value("Time", point.timestamp), y: .value("Memory", point.memoryUsage))
                                .foregroundStyle(.blue.opacity(0.7))
                        }
                        if settingsManager.showMonitorDisk {
                            BarMark(x: .value("Time", point.timestamp), y: .value("Disk", point.diskUsage))
                                .foregroundStyle(.orange.opacity(0.7))
                        }
                        if settingsManager.showMonitorNetwork {
                            BarMark(x: .value("Time", point.timestamp), y: .value("Network", point.networkThroughputMbps))
                                .foregroundStyle(.green.opacity(0.7))
                        }
                    }
                case .area:
                    Chart(monitor.historyPoints.suffix(120)) { point in
                        if settingsManager.showMonitorCPU {
                            AreaMark(x: .value("Time", point.timestamp), y: .value("CPU", point.cpuUsage))
                                .foregroundStyle(.red.opacity(0.25))
                        }
                        if settingsManager.showMonitorMemory {
                            AreaMark(x: .value("Time", point.timestamp), y: .value("Memory", point.memoryUsage))
                                .foregroundStyle(.blue.opacity(0.25))
                        }
                        if settingsManager.showMonitorDisk {
                            AreaMark(x: .value("Time", point.timestamp), y: .value("Disk", point.diskUsage))
                                .foregroundStyle(.orange.opacity(0.25))
                        }
                        if settingsManager.showMonitorNetwork {
                            AreaMark(x: .value("Time", point.timestamp), y: .value("Network", point.networkThroughputMbps))
                                .foregroundStyle(.green.opacity(0.25))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 220)
            .padding()
            .skyBridgeContentGlass(cornerRadius: 12, reading: true)
        }
    }

    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizationManager.shared.localizedString("monitor.diagnostics.title"))
                .font(.headline)
                .fontWeight(.semibold)
            if let monitor = systemPerformanceMonitor {
                HStack {
                    Text(LocalizationManager.shared.localizedString("monitor.mode.title"))
                    Spacer()
                    Text(modeLabel(monitor.monitoringMode))
                }
                if let info = monitor.helperServiceInfo {
                    HStack {
                        Text("Helper")
                        Spacer()
                        Text("v\(info.helperVersion) / p\(info.protocolVersion)")
                    }
                }
                HStack {
                    Text("GPU使用率")
                    Spacer()
                    Text(metricDiagnosticText(monitor.gpuUsageState))
                }
                HStack {
                    Text("GPU功耗")
                    Spacer()
                    Text(metricDiagnosticText(monitor.gpuPowerState))
                }
                HStack {
                    Text("CPU温度")
                    Spacer()
                    Text(metricDiagnosticText(monitor.cpuTemperatureState))
                }
                HStack {
                    Text("GPU温度")
                    Spacer()
                    Text(metricDiagnosticText(monitor.gpuTemperatureState))
                }
                HStack {
                    Text("风扇")
                    Spacer()
                    Text(metricDiagnosticText(monitor.fanState))
                }
            }
        }
        .font(.caption)
        .padding()
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
    }
    
 // MARK: - 颜色计算
    
 /// 健康状态颜色
    private var healthColor: Color {
        switch overallHealth {
        case monitorLabel("within"): return .green
        case monitorLabel("elevated"): return .orange
        case monitorLabel("exceeded"): return .red
        default: return .secondary
        }
    }
    
 /// 热状态颜色
    private var thermalColor: Color {
        switch thermalStatus {
        case LocalizationManager.shared.localizedString("thermal.low"), LocalizationManager.shared.localizedString("thermal.nominal"):
            return .green
        case LocalizationManager.shared.localizedString("thermal.fair"):
            return .orange
        case LocalizationManager.shared.localizedString("thermal.serious"):
            return .red
        default:
            return .pink
        }
    }
    
 /// 负载颜色
    private var loadColor: Color {
        switch systemLoad {
        case 0..<30:
            return .green
        case 30..<60:
            return .yellow
        case 60..<80:
            return .orange
        default:
            return .red
        }
    }
    
 // MARK: - 方法
    
 /// ✅ 初始化并自动启动监控（应用启动后等待CPU负载平稳）
    private func initializeAndStartMonitoring() async {
        logger.info("🔧 初始化SystemPerformanceMonitor...")
        
 // 获取PerformanceModeManager实例（PerformanceModeManager.shared 是静态属性，非可选类型）
        let manager = PerformanceModeManager.shared
        performanceModeManager = manager
        
 // 获取SystemPerformanceMonitor实例
        let monitor = manager.systemPerformanceMonitor
        
        guard let monitor else {
            logger.error("SystemPerformanceMonitor unavailable from PerformanceModeManager")
            return
        }
        
        systemPerformanceMonitor = monitor
        
 // ✅ 自动启动监控（延迟启动，等待CPU负载平稳）
        if !explicitlyStopped { monitor.startMonitoring(afterDelay: 0) }
        
 // 监听监控状态变化
        observeMonitoringStatus()
        
        logger.info("✅ SystemPerformanceMonitor视图已绑定")
    }
    
 /// 监听监控状态
    private func observeMonitoringStatus() {
        guard let monitor = systemPerformanceMonitor else { return }
        sampleSubscription = monitor.$lastSampleTime.combineLatest(monitor.$isMonitoring)
            .receive(on: DispatchQueue.main)
            .sink { sampledAt, running in
                isMonitoring = running
                visibleSampleTime = sampledAt
                if running { updateSystemData() }
            }
    }
    
 /// 启用高级监控（使用现代 SMAppService API 安装 Helper）
    private func enableAdvancedMonitoring() {
        #if canImport(AppKit)
            let ok = HelperInstaller.installHelper()
            let alert = NSAlert()
            if ok {
                alert.messageText = "已提交安装请求"
                alert.informativeText = "Helper 已注册。如果状态为 '需要批准'，系统会打开设置页面供您批准。"
                alert.alertStyle = .informational
            } else {
                alert.messageText = "安装失败"
                let errorMsg = HelperInstaller.getLastError() ?? "未知错误"
                alert.informativeText = "错误: \(errorMsg)\n\n请检查:\n1. Helper 是否已正确打包到 App bundle\n2. launchd plist 文件是否存在\n3. 签名是否正确\n\n查看 Console.app 获取详细日志。"
                alert.alertStyle = .critical
            }
            alert.addButton(withTitle: "好")
            alert.runModal()
        #endif
    }

 /// 卸载高级监控（移除 Helper）
    private func uninstallAdvancedMonitoring() {
        #if canImport(AppKit)
            let ok = HelperInstaller.uninstallHelper()
        let alert = NSAlert()
            alert.messageText = ok ? "已卸载 Helper" : "卸载失败"
            alert.informativeText = ok ? "提权 Helper 已从系统移除。" : "请确认 Helper 正在运行且权限允许移除。"
            alert.alertStyle = ok ? .informational : .warning
            alert.addButton(withTitle: "好")
        alert.runModal()
        #endif
    }
    
 /// 更新系统数据（从SystemPerformanceMonitor）
    private func updateSystemData() {
        guard let monitor = systemPerformanceMonitor else { return }
        
 // 更新系统负载（将 load average 归一化为百分比：负载/逻辑CPU数*100）
        let cpuCount = Double(ProcessInfo.processInfo.activeProcessorCount)
        let normalized = (monitor.loadAverage1Min / max(cpuCount, 1.0)) * 100.0
        systemLoad = min(max(normalized, 0.0), 100.0)
        
 // 更新热状态
        updateThermalStatus(monitor: monitor)
        
 // 更新整体健康状态
        updateOverallHealth(monitor: monitor)
    }
    
 /// 暂停当前视图的本地轮询；共享 SystemPerformanceMonitor 生命周期由 PerformanceModeManager 持有。
    private func suspendViewMonitoring() {
        isMonitoring = false
        sampleSubscription?.cancel()
        sampleSubscription = nil
        logger.info("⏸️ 系统监控视图轮询已暂停")
    }

 /// 用户显式停止系统监控时，才停止共享监控器。
    private func stopMonitoring() {
        guard isMonitoring else { return }

        explicitlyStopped = true
        isMonitoring = false
        systemPerformanceMonitor?.stopMonitoring()

        logger.info("⏹️ 系统监控已停止")
    }
    
 /// 更新热状态
    private func updateThermalStatus(monitor: SystemPerformanceMonitor) {
        let key: String
        switch monitor.kernel.thermal {
        case .nominal: key = "thermal.nominal"
        case .fair: key = "thermal.fair"
        case .serious: key = "thermal.serious"
        case .critical: key = "thermal.critical"
        @unknown default: key = "common.unknown"
        }
        thermalStatus = LocalizationManager.shared.localizedString(key)
    }

    private func updateOverallHealth(monitor: SystemPerformanceMonitor) {
        guard let cpu = monitor.kernel.cpuPercent, let memory = monitor.kernel.memoryPercent,
              let disk = monitor.measuredDisk, let pressure = monitor.kernel.pressure else {
            overallHealth = monitorLabel("noSample")
            return
        }
        let overloaded = cpu >= settingsManager.cpuThreshold || memory >= settingsManager.memoryThreshold
            || disk >= settingsManager.diskThreshold || pressure >= 4 || monitor.kernel.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        overallHealth = monitorLabel(overloaded ? "exceeded" : pressure == 2 || monitor.kernel.thermal == .fair ? "elevated" : "within")
    }
}

// MARK: - 时间范围枚举

enum TimeRange: String, CaseIterable {
    case fifteenMinutes = "15m"
    case oneHour = "1h"
    case sixHours = "6h"
    case oneDay = "24h"
    
    var displayName: String {
        switch self {
        case .fifteenMinutes: return "15分钟"
        case .oneHour: return "1小时"
        case .sixHours: return "6小时"
        case .oneDay: return "24小时"
        }
    }
    
    var seconds: TimeInterval {
        switch self {
        case .fifteenMinutes: return 15 * 60
        case .oneHour: return 60 * 60
        case .sixHours: return 6 * 60 * 60
        case .oneDay: return 24 * 60 * 60
        }
    }
}

// MARK: - 图表数据点结构（已移除，使用PerformanceChartCard中的定义）

// MARK: - 预览

struct SystemMonitorView_Previews: PreviewProvider {
    static var previews: some View {
        SystemMonitorView()
            .frame(width: 800, height: 600)
    }
}
#endif
