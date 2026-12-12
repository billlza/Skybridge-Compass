// macOS-exclusive: this file is built on frameworks that exist only on macOS
// (AppKit / IOKit / ScreenCaptureKit / CoreWLAN / MetalFX / ServiceManagement /
// ApplicationServices). It is excluded from other platforms so SkyBridgeCore can be
// the single shared core for iOS as well. No behaviour changes on macOS.
#if os(macOS)
import Foundation
import IOKit
import PrivateSensorBridge
import ServiceManagement
import os.log

@available(macOS 14.0, *)
public struct UnifiedMetricsSnapshot: Sendable {
    public let timestamp: Date
    public let mode: MonitoringMode
    public let serviceInfo: PowerMetricsServiceInfo?

    public let cpuUsage: Double
    public let memoryUsage: Double
    public let loadAvg1: Double
    public let loadAvg5: Double
    public let loadAvg15: Double

    public let gpuUsage: Double
    public let cpuPower: Double
    public let gpuPower: Double
    public let anePower: Double
    public let ramPower: Double
    public let packagePower: Double
    public let powerReadings: [PowerMetricsPowerReading]
    public let cpuTemperature: Double
    public let gpuTemperature: Double
    public let fanRPMs: [Int]

    public let gpuUsageState: MetricState
    public let gpuPowerState: MetricState
    public let cpuTemperatureState: MetricState
    public let gpuTemperatureState: MetricState
    public let fanState: MetricState
    var kernel = MonitorKernelSample()


    public static func bootstrap(mode: MonitoringMode) -> UnifiedMetricsSnapshot {
        let now = Date()
        return UnifiedMetricsSnapshot(
            timestamp: now,
            mode: mode,
            serviceInfo: nil,
            cpuUsage: 0,
            memoryUsage: 0,
            loadAvg1: 0,
            loadAvg5: 0,
            loadAvg15: 0,
            gpuUsage: 0,
            cpuPower: 0,
            gpuPower: 0,
            anePower: 0,
            ramPower: 0,
            packagePower: 0,
            powerReadings: [],
            cpuTemperature: 0,
            gpuTemperature: 0,
            fanRPMs: [],
            gpuUsageState: .unavailable(reason: .temporarilyInitializing, source: .ioAccelerator, sampledAt: now),
            gpuPowerState: .unavailable(reason: .temporarilyInitializing, source: .powermetrics, sampledAt: now),
            cpuTemperatureState: .unavailable(reason: .temporarilyInitializing, source: .smc, sampledAt: now),
            gpuTemperatureState: .unavailable(reason: .temporarilyInitializing, source: .smc, sampledAt: now),
            fanState: .unavailable(reason: .temporarilyInitializing, source: .smc, sampledAt: now)
        )
    }
}

@available(macOS 14.0, *)
public actor UnifiedMetricsBackend {
    public static let shared = UnifiedMetricsBackend()

    private let logger = Logger(subsystem: "SkyBridgeCore.Performance", category: "UnifiedMetricsBackend")
    private let helperStaleThreshold: TimeInterval = 3.5
    private let minSampleInterval: TimeInterval = 1.0

    private var mode: MonitoringMode
    private var lastSnapshot: UnifiedMetricsSnapshot
    private var lastSampledAt: Date = .distantPast
    private var kernelReader = MonitorKernelReader()
    private var lastServiceInfoRefresh: Date = .distantPast
    private var cachedServiceInfo: PowerMetricsServiceInfo?
    private var lastModeLog: String = ""
    private var inFlight: (id: UUID, mode: MonitoringMode, task: Task<UnifiedMetricsSnapshot, Never>)?
    private var helperEnabled = false

    private init() {
        let raw = UserDefaults.standard.string(forKey: MonitoringMode.userDefaultsKey)
        let selectedMode = raw.flatMap { MonitoringMode(rawValue: $0) } ?? .standardPublic
        self.mode = selectedMode
        self.lastSnapshot = UnifiedMetricsSnapshot.bootstrap(mode: selectedMode)
    }

    public func monitoringMode() -> MonitoringMode {
        mode
    }

    public func setMonitoringMode(_ newMode: MonitoringMode) {
        guard newMode != mode else { return }
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: MonitoringMode.userDefaultsKey)
        logger.info("Unified monitoring mode changed: \(newMode.rawValue, privacy: .public)")
    }

    public func collectSnapshot(force: Bool = false) async -> UnifiedMetricsSnapshot {
        let selected = mode
        let pending: (id: UUID, mode: MonitoringMode, task: Task<UnifiedMetricsSnapshot, Never>)
        if let inFlight, inFlight.mode == selected {
            pending = inFlight
        } else {
            let now = Date()
            if !force, lastSnapshot.mode == selected, now.timeIntervalSince(lastSampledAt) < minSampleInterval { return lastSnapshot }
            pending = (UUID(), selected, Task { await self.sample(mode: selected, at: now) })
            inFlight = pending
        }
        let result = await pending.task.value
        guard selected == mode else { return await collectSnapshot() }
        if inFlight?.id == pending.id {
            lastSampledAt = result.timestamp
            lastSnapshot = result
            inFlight = nil
        }
        return result
    }

    private func sample(mode: MonitoringMode, at now: Date) async -> UnifiedMetricsSnapshot {
        var kernel = kernelReader.sample()
        let cpuUsage = kernel.cpuPercent ?? 0
        let memoryUsage = kernel.memoryPercent ?? 0
        let loads = readLoadAverages()
        kernel.loadAvailable = loads != nil
        let loadAverages = loads ?? (0, 0, 0)
        let ioAcceleratorUsage = readGPUUsageFromIOAccelerator()

        let gpuUsageState: MetricState
        let gpuUsageValue: Double
        if let ioAcceleratorUsage {
            gpuUsageValue = ioAcceleratorUsage
            gpuUsageState = .available(source: .ioAccelerator, sampledAt: now)
        } else {
            gpuUsageValue = 0
            gpuUsageState = .unavailable(reason: .notProvidedByOS, source: .ioAccelerator, sampledAt: now)
        }

        var snapshot = UnifiedMetricsSnapshot(
            timestamp: now,
            mode: mode,
            serviceInfo: cachedServiceInfo,
            cpuUsage: cpuUsage,
            memoryUsage: memoryUsage,
            loadAvg1: loadAverages.0,
            loadAvg5: loadAverages.1,
            loadAvg15: loadAverages.2,
            gpuUsage: gpuUsageValue,
            cpuPower: 0,
            gpuPower: 0,
            anePower: 0,
            ramPower: 0,
            packagePower: 0,
            powerReadings: [],
            cpuTemperature: 0,
            gpuTemperature: 0,
            fanRPMs: [],
            gpuUsageState: gpuUsageState,
            gpuPowerState: mode == .expertPrivate
                ? .unavailable(reason: .temporarilyInitializing, source: .powermetrics, sampledAt: now)
                : .unavailable(reason: .requiresExpertMode, source: .powermetrics, sampledAt: now),
            cpuTemperatureState: mode == .expertPrivate
                ? .unavailable(reason: .temporarilyInitializing, source: .smc, sampledAt: now)
                : .unavailable(reason: .requiresExpertMode, source: .smc, sampledAt: now),
            gpuTemperatureState: mode == .expertPrivate
                ? .unavailable(reason: .temporarilyInitializing, source: .smc, sampledAt: now)
                : .unavailable(reason: .requiresExpertMode, source: .smc, sampledAt: now),
            fanState: mode == .expertPrivate
                ? .unavailable(reason: .temporarilyInitializing, source: .smc, sampledAt: now)
                : .unavailable(reason: .requiresExpertMode, source: .smc, sampledAt: now)
        )

        if mode == .expertPrivate {
            if now.timeIntervalSince(lastServiceInfoRefresh) >= 15 {
                lastServiceInfoRefresh = now
                helperEnabled = SMAppService.daemon(plistName: "com.skybridge.PowerMetricsHelper.plist").status == .enabled
                if helperEnabled {
                    cachedServiceInfo = await PowerMetricsServiceClient.shared.fetchServiceInfo()
                } else {
                    cachedServiceInfo = nil
                }
            }

            if helperEnabled, let helperSnapshot = await PowerMetricsServiceClient.shared.fetchLatestSnapshot() {
                let helperStale = now.timeIntervalSince(helperSnapshot.timestamp) > helperStaleThreshold
                let protocolVersion = helperSnapshot.protocolVersion
                    ?? cachedServiceInfo?.protocolVersion
                    ?? 1
                let helperOutdated = protocolVersion < PowerMetricsProtocol.currentVersion

                let unavailableReason: MetricUnavailableReason = helperOutdated ? .helperOutdated : .notProvidedByOS
                let gpu = resolveGPUUsage(preferred: ioAcceleratorUsage,
                    helperValue: helperOutdated ? nil : helperSnapshot.gpuUsagePercent,
                    helperStale: helperStale, helperTimestamp: helperSnapshot.timestamp, sampledAt: now)
                snapshot = UnifiedMetricsSnapshot(
                    timestamp: now,
                    mode: mode,
                    serviceInfo: cachedServiceInfo,
                    cpuUsage: cpuUsage,
                    memoryUsage: memoryUsage,
                    loadAvg1: helperSnapshot.loadAvg1 ?? loadAverages.0,
                    loadAvg5: helperSnapshot.loadAvg5 ?? loadAverages.1,
                    loadAvg15: helperSnapshot.loadAvg15 ?? loadAverages.2,
                    gpuUsage: gpu.value,
                    cpuPower: helperSnapshot.cpuPowerWatts ?? 0,
                    gpuPower: helperSnapshot.gpuPowerWatts ?? 0,
                    anePower: helperSnapshot.anePowerWatts ?? 0,
                    ramPower: helperSnapshot.ramPowerWatts ?? 0,
                    packagePower: helperSnapshot.packagePowerWatts ?? 0,
                    powerReadings: helperSnapshot.powerReadings ?? [],
                    cpuTemperature: helperSnapshot.cpuTemperatureC ?? 0,
                    gpuTemperature: helperSnapshot.gpuTemperatureC ?? 0,
                    fanRPMs: helperSnapshot.fanRPMs ?? [],
                    gpuUsageState: gpu.state,
                    gpuPowerState: resolveState(
                        valueExists: helperSnapshot.gpuPowerWatts != nil,
                        provided: helperSnapshot.gpuPowerState,
                        fallbackSource: .powermetrics,
                        fallbackReason: unavailableReason,
                        helperTimestamp: helperSnapshot.timestamp,
                        stale: helperStale,
                        helperOutdated: helperOutdated
                    ),
                    cpuTemperatureState: resolveState(
                        valueExists: helperSnapshot.cpuTemperatureC != nil,
                        provided: helperSnapshot.cpuTemperatureState,
                        fallbackSource: .smc,
                        fallbackReason: unavailableReason,
                        helperTimestamp: helperSnapshot.timestamp,
                        stale: helperStale,
                        helperOutdated: helperOutdated
                    ),
                    gpuTemperatureState: resolveState(
                        valueExists: helperSnapshot.gpuTemperatureC != nil,
                        provided: helperSnapshot.gpuTemperatureState,
                        fallbackSource: .smc,
                        fallbackReason: unavailableReason,
                        helperTimestamp: helperSnapshot.timestamp,
                        stale: helperStale,
                        helperOutdated: helperOutdated
                    ),
                    fanState: resolveState(
                        valueExists: (helperSnapshot.fanRPMs?.isEmpty == false),
                        provided: helperSnapshot.fanState,
                        fallbackSource: .smc,
                        fallbackReason: unavailableReason,
                        helperTimestamp: helperSnapshot.timestamp,
                        stale: helperStale,
                        helperOutdated: helperOutdated
                    )
                )
            } else {
                // The expert mode may read sensors exposed to this user. Privileged
                // sampling still goes through the existing authenticated helper.
                let local = PrivateSensorBridge.shared.sample(includeSensorCatalog: false)
                let reason: MetricUnavailableReason = local.status == .permissionDenied ? .permissionDenied : .notProvidedByOS
                func state(_ present: Bool, _ source: MetricSource) -> MetricState {
                    present ? .available(source: source, sampledAt: local.timestamp)
                        : .unavailable(reason: reason, source: source, sampledAt: local.timestamp)
                }
                let power = local.powerReadings.compactMap { reading -> PowerMetricsPowerReading? in
                    let component: PowerMetricsPowerComponent
                    switch reading.component {
                    case .cpu: component = .cpu
                    case .gpu: component = .gpu
                    case .ane: component = .ane
                    case .ram: component = .ram
                    case .package: component = .package
                    case .unknown: return nil
                    }
                    return .init(component: component, source: .ioreport, watts: reading.watts)
                }
                snapshot = UnifiedMetricsSnapshot(
                    timestamp: now, mode: mode, serviceInfo: nil,
                    cpuUsage: cpuUsage, memoryUsage: memoryUsage,
                    loadAvg1: loadAverages.0, loadAvg5: loadAverages.1, loadAvg15: loadAverages.2,
                    gpuUsage: gpuUsageValue, cpuPower: local.cpuPowerWatts ?? 0, gpuPower: local.gpuPowerWatts ?? 0,
                    anePower: local.anePowerWatts ?? 0, ramPower: local.ramPowerWatts ?? 0,
                    packagePower: local.packagePowerWatts ?? 0, powerReadings: power,
                    cpuTemperature: local.cpuTemperatureC ?? 0, gpuTemperature: local.gpuTemperatureC ?? 0, fanRPMs: local.fanRPMs,
                    gpuUsageState: gpuUsageState, gpuPowerState: state(local.gpuPowerWatts != nil, .ioreport),
                    cpuTemperatureState: state(local.cpuTemperatureC != nil, local.cpuTemperatureFromHID ? .iohid : .smc),
                    gpuTemperatureState: state(local.gpuTemperatureC != nil, local.gpuTemperatureFromHID ? .iohid : .smc),
                    fanState: state(!local.fanRPMs.isEmpty, .smc)
                )
            }
        }

        let logSignature = "\(snapshot.mode.rawValue)|\(snapshot.gpuUsageState.availability.rawValue)|\(snapshot.gpuPowerState.availability.rawValue)|\(snapshot.cpuTemperatureState.availability.rawValue)|\(snapshot.fanState.availability.rawValue)"
        if logSignature != lastModeLog {
            logger.info("Unified snapshot state: \(logSignature, privacy: .public)")
            lastModeLog = logSignature
        }

        snapshot.kernel = kernel
        return snapshot
    }

    private func resolveGPUUsage(
        preferred: Double?,
        helperValue: Double?,
        helperStale: Bool, helperTimestamp: Date, sampledAt now: Date
    ) -> (value: Double, state: MetricState) {
        if let preferred {
            return (preferred, .available(source: .ioAccelerator, sampledAt: now))
        }
        if let helperValue, helperValue.isFinite, (0...100).contains(helperValue) {
            if helperStale {
                return (helperValue, .stale(source: .powermetrics, sampledAt: helperTimestamp))
            }
            return (helperValue, .available(source: .powermetrics, sampledAt: helperTimestamp))
        }
        return (0, .unavailable(reason: .notProvidedByOS, source: .ioAccelerator, sampledAt: now))
    }

    private func resolveState(
        valueExists: Bool,
        provided: MetricState?,
        fallbackSource: MetricSource,
        fallbackReason: MetricUnavailableReason,
        helperTimestamp: Date,
        stale: Bool,
        helperOutdated: Bool
    ) -> MetricState {
        var resolved: MetricState
        if let provided {
            resolved = MetricState(
                availability: provided.availability,
                reason: provided.reason,
                source: provided.source ?? fallbackSource,
                sampledAt: provided.sampledAt ?? helperTimestamp
            )
        } else if valueExists {
            resolved = .available(source: fallbackSource, sampledAt: helperTimestamp)
        } else {
            resolved = .unavailable(reason: fallbackReason, source: fallbackSource, sampledAt: helperTimestamp)
        }

        if helperOutdated {
            return .unavailable(reason: .helperOutdated, source: resolved.source ?? fallbackSource, sampledAt: resolved.sampledAt ?? helperTimestamp)
        }
        if !valueExists, resolved.availability != .unavailable {
            return .unavailable(reason: .parsingFailed, source: resolved.source, sampledAt: resolved.sampledAt)
        }
        if stale, resolved.availability == .available {
            return .stale(source: resolved.source, sampledAt: resolved.sampledAt ?? helperTimestamp)
        }
        return resolved
    }

    private func readLoadAverages() -> (Double, Double, Double)? {
        var averages = [Double](repeating: 0, count: 3)
        let result = getloadavg(&averages, 3)
        guard result == 3 else { return nil }
        return (averages[0], averages[1], averages[2])
    }

    private func readGPUUsageFromIOAccelerator() -> Double? {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        )
        guard result == KERN_SUCCESS, iterator != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(iterator) }

        var samples: [Double] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(service) }
            if let valueRef = IORegistryEntryCreateCFProperty(
                service,
                "PerformanceStatistics" as CFString,
                kCFAllocatorDefault,
                0
            ),
               let stats = valueRef.takeRetainedValue() as? [String: Any],
               let usage = Self.deviceUtilization(in: stats) {
                samples.append(usage)
            }
        }

        guard !samples.isEmpty else { return nil }
        let avg = samples.reduce(0, +) / Double(samples.count)
        return min(max(avg, 0), 100)
    }

    static func deviceUtilization(in statistics: [String: Any]) -> Double? {
        // These keys report percentage points. 1 means one percent, including at idle.
        for key in ["Device Utilization %", "GPU Activity(%)", "GPU Usage %", "GPU Utilization", "Device Utilization"] {
            guard let raw = statistics[key] else { continue }
            let value: Double?
            if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                value = number.doubleValue
            } else if let string = raw as? String {
                value = Double(string.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "%")))
            } else { value = nil }
            if let value, value.isFinite, (0...100).contains(value) { return value }
        }
        return nil
    }

}

public enum PowerMetricsProtocol {
    public static let currentVersion: Int = 3
}
#endif
