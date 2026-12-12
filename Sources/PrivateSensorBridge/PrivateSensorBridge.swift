import Foundation
import IOKit
import PrivateSensorBridgeC

public enum PrivateSensorBackendStatus: Sendable {
    case available
    case permissionDenied
    case unsupported
}

public struct PrivateSensorSnapshot: Sendable {
    public let timestamp: Date
    public let status: PrivateSensorBackendStatus
    public let cpuTemperatureC: Double?
    public let gpuTemperatureC: Double?
    public let cpuTemperatureFromHID: Bool
    public let gpuTemperatureFromHID: Bool
    public let fanRPMs: [Int]
    public let temperatureReadings: [PrivateTemperatureReading]
    public let fanReadings: [PrivateFanReading]
    public let powerReadings: [PrivatePowerReading]
    public let cpuPowerWatts: Double?
    public let gpuPowerWatts: Double?
    public let anePowerWatts: Double?
    public let ramPowerWatts: Double?
    public let packagePowerWatts: Double?

    public init(
        timestamp: Date,
        status: PrivateSensorBackendStatus,
        cpuTemperatureC: Double?,
        gpuTemperatureC: Double?,
        cpuTemperatureFromHID: Bool,
        gpuTemperatureFromHID: Bool,
        fanRPMs: [Int],
        temperatureReadings: [PrivateTemperatureReading] = [],
        fanReadings: [PrivateFanReading] = [],
        powerReadings: [PrivatePowerReading] = [],
        cpuPowerWatts: Double? = nil,
        gpuPowerWatts: Double?,
        anePowerWatts: Double? = nil,
        ramPowerWatts: Double? = nil,
        packagePowerWatts: Double? = nil
    ) {
        self.timestamp = timestamp
        self.status = status
        self.cpuTemperatureC = cpuTemperatureC
        self.gpuTemperatureC = gpuTemperatureC
        self.cpuTemperatureFromHID = cpuTemperatureFromHID
        self.gpuTemperatureFromHID = gpuTemperatureFromHID
        self.fanRPMs = fanRPMs
        self.temperatureReadings = temperatureReadings
        self.fanReadings = fanReadings
        self.powerReadings = powerReadings
        self.cpuPowerWatts = cpuPowerWatts
        self.gpuPowerWatts = gpuPowerWatts
        self.anePowerWatts = anePowerWatts
        self.ramPowerWatts = ramPowerWatts
        self.packagePowerWatts = packagePowerWatts
    }
}

public enum PrivateSensorSource: Sendable, Equatable {
    case smc
    case iohid
    case ioreport
}

public enum PrivateTemperatureSensorGroup: Sendable, Equatable {
    case cpu
    case gpu
    case memory
    case system
    case unknown
}

public struct PrivateTemperatureReading: Sendable, Equatable {
    public let key: String
    public let valueCelsius: Double
    public let group: PrivateTemperatureSensorGroup
    public let source: PrivateSensorSource

    public init(
        key: String,
        valueCelsius: Double,
        group: PrivateTemperatureSensorGroup,
        source: PrivateSensorSource = .smc
    ) {
        self.key = key
        self.valueCelsius = valueCelsius
        self.group = group
        self.source = source
    }
}

public struct PrivateFanReading: Sendable, Equatable {
    public let index: Int
    public let key: String
    public let rpm: Int
    public let source: PrivateSensorSource

    public init(
        index: Int,
        key: String,
        rpm: Int,
        source: PrivateSensorSource = .smc
    ) {
        self.index = index
        self.key = key
        self.rpm = rpm
        self.source = source
    }
}

public enum PrivatePowerComponent: Sendable, Equatable {
    case cpu
    case gpu
    case ane
    case ram
    case package
    case unknown
}

public struct PrivatePowerReading: Sendable, Equatable {
    public let component: PrivatePowerComponent
    public let watts: Double
    public let source: PrivateSensorSource

    public init(
        component: PrivatePowerComponent,
        watts: Double,
        source: PrivateSensorSource = .ioreport
    ) {
        self.component = component
        self.watts = watts
        self.source = source
    }
}

public final class PrivateSensorBridge: @unchecked Sendable {
    public static let shared = PrivateSensorBridge()

    private var cpuTemperatureKeys: [String]
    private var gpuTemperatureKeys: [String]
    private var temperatureKeys: [String]
    private var sensorKeysDiscovered = false
    private let samplingLock = NSLock()
    private let dashboardProfile = TemperatureProfile.current()
    private var dashboardTemperatureKeys: [String]?
    private var lastKeyCheck: TimeInterval = -.infinity

    struct TemperatureProfile {
        let cpu: [String]
        let gpu: [String]

        static func current() -> Self {
            var storage = [CChar](repeating: 0, count: 128)
            var size = storage.count
            guard sysctlbyname("machdep.cpu.brand_string", &storage, &size, nil, 0) == 0 else { return .init(cpu: [], gpu: []) }
            let brand = String(decoding: storage.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return forProcessor(brand)
        }

        // SMC keys are case-sensitive and change meaning across SoC generations.
        // Cross-checked against the platform-specific core entries in exelban/Stats, Modules/Sensors/values.swift.
        static func forProcessor(_ brand: String) -> Self {
            let words = brand.split(separator: " ")
            if words.contains("M1") {
                return .init(
                    cpu: ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"],
                    gpu: ["Tg05", "Tg0D", "Tg0L", "Tg0T"]
                )
            }
            if words.contains("M2") {
                return .init(
                    cpu: ["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"],
                    gpu: ["Tg0f", "Tg0j"]
                )
            }
            if words.contains("M3") {
                return .init(
                    cpu: ["Te05", "Te0L", "Te0P", "Te0S", "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
                          "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"],
                    gpu: ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"]
                )
            }
            if words.contains("M4") {
                let variant = words.contains("Pro") || words.contains("Max") ? ["Tg1U", "Tg1k"] : ["Tg0G", "Tg0H"]
                return .init(
                    cpu: ["Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"],
                    gpu: variant + ["Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]
                )
            }
            if words.contains("M5") {
                return .init(
                    cpu: ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U",
                          "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"],
                    gpu: ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"]
                )
            }
            if brand.contains("Intel") {
                return .init(cpu: ["TC0D", "TC0P"], gpu: ["TG0D", "TGDD", "TG0P"])
            }
            // Unknown models can still report CPU/GPU-labelled HID events.
            return .init(cpu: [], gpu: [])
        }
    }

    private init() {
        self.cpuTemperatureKeys = [
            "TC0P", "TC0E", "TC0F", "TC0D", "TC0c", "TC0H", "TC0p",
            "Tp0P", "Tp0E", "Tp0F", "Tp0D", "Tp0C", "Tp09", "Tp1h", "Tp1P", "Tp2P",
            "Te0P", "Te0S", "Te1S", "Te1P"
        ]
        self.gpuTemperatureKeys = [
            "TG0P", "TG0D", "TG0H", "Tg0P", "Tg0D", "Tg0H", "Tg1D", "Tg1P", "Tg2D"
        ]
        self.temperatureKeys = []
        self.temperatureKeys = dedupe(cpuTemperatureKeys + gpuTemperatureKeys)
    }

    deinit {
        sb_smc_close()
        sb_ioreport_close()
    }

    public func sample(includeSensorCatalog: Bool = true) -> PrivateSensorSnapshot {
        samplingLock.lock()
        defer { samplingLock.unlock() }
        let now = Date()
        let smcStatus = sb_smc_open()
        let smcAvailable = smcStatus == kIOReturnSuccess

        var smcCPUTemperature: Double?
        var smcGPUTemperature: Double?
        var temperatureReadings: [PrivateTemperatureReading] = []
        var fanReadings: [PrivateFanReading] = []
        if smcAvailable {
            if includeSensorCatalog {
                discoverAdditionalSensorKeysIfNeeded()
                temperatureReadings = readTemperatureReadings(keys: dedupe(temperatureKeys + dashboardProfile.cpu + dashboardProfile.gpu), source: .smc)
            } else {
                // No complete key inventory in the periodic dashboard path. Use real readings
                // from known CPU/GPU keys; keep only supported keys after the first sample.
                let uptime = ProcessInfo.processInfo.systemUptime
                let refresh = dashboardTemperatureKeys == nil || uptime - lastKeyCheck >= 60
                let keys = refresh ? dashboardProfile.cpu + dashboardProfile.gpu : dashboardTemperatureKeys ?? []
                temperatureReadings = readTemperatureReadings(keys: keys, source: .smc)
                if refresh {
                    lastKeyCheck = uptime
                    dashboardTemperatureKeys = temperatureReadings.map(\.key)
                }
            }
            smcCPUTemperature = representativeTemperature(temperatureReadings, group: .cpu)
            smcGPUTemperature = representativeTemperature(temperatureReadings, group: .gpu)
            fanReadings = readFanReadings()
        }

        var hidCPUTemperature: Double = 0
        var hidGPUTemperature: Double = 0
        let needsHID = includeSensorCatalog || smcCPUTemperature == nil || smcGPUTemperature == nil
        let hidStatus = needsHID ? sb_hid_read_temperatures(&hidCPUTemperature, &hidGPUTemperature) : 0
        let hidHasCPU = Self.hasHIDReading(status: hidStatus, bit: 1, temperature: hidCPUTemperature)
        let hidHasGPU = Self.hasHIDReading(status: hidStatus, bit: 2, temperature: hidGPUTemperature)
        if hidHasCPU {
            temperatureReadings.append(
                PrivateTemperatureReading(
                    key: "IOHID:CPU",
                    valueCelsius: hidCPUTemperature,
                    group: .cpu,
                    source: .iohid
                )
            )
        }
        if hidHasGPU {
            temperatureReadings.append(
                PrivateTemperatureReading(
                    key: "IOHID:GPU",
                    valueCelsius: hidGPUTemperature,
                    group: .gpu,
                    source: .iohid
                )
            )
        }

        let powerReadings = readPowerReadings()
        let cpuPowerWatts = Self.powerValue(powerReadings, component: .cpu)
        let gpuPowerWatts = Self.powerValue(powerReadings, component: .gpu)
        let anePowerWatts = Self.powerValue(powerReadings, component: .ane)
        let ramPowerWatts = Self.powerValue(powerReadings, component: .ram)
        let packagePowerWatts = Self.powerValue(powerReadings, component: .package)

        let cpuTemperatureUsesHID = smcCPUTemperature == nil && hidHasCPU
        let gpuTemperatureUsesHID = smcGPUTemperature == nil && hidHasGPU
        let cpuTemperature = smcCPUTemperature ?? (cpuTemperatureUsesHID ? hidCPUTemperature : nil)
        let gpuTemperature = smcGPUTemperature ?? (gpuTemperatureUsesHID ? hidGPUTemperature : nil)
        let fanRPMs = fanReadings.map(\.rpm)

        let status: PrivateSensorBackendStatus
        if cpuTemperature != nil || gpuTemperature != nil || !fanRPMs.isEmpty || !powerReadings.isEmpty {
            status = .available
        } else if smcStatus == kIOReturnNotPrivileged || smcStatus == kIOReturnNotPermitted {
            status = .permissionDenied
        } else if hidStatus == kIOReturnNotPrivileged || hidStatus == kIOReturnNotPermitted {
            status = .permissionDenied
        } else {
            status = .unsupported
        }

        return PrivateSensorSnapshot(
            timestamp: now,
            status: status,
            cpuTemperatureC: cpuTemperature,
            gpuTemperatureC: gpuTemperature,
            cpuTemperatureFromHID: cpuTemperatureUsesHID,
            gpuTemperatureFromHID: gpuTemperatureUsesHID,
            fanRPMs: fanRPMs,
            temperatureReadings: temperatureReadings,
            fanReadings: fanReadings,
            powerReadings: powerReadings,
            cpuPowerWatts: cpuPowerWatts,
            gpuPowerWatts: gpuPowerWatts,
            anePowerWatts: anePowerWatts,
            ramPowerWatts: ramPowerWatts,
            packagePowerWatts: packagePowerWatts
        )
    }

    private func representativeTemperature(
        _ readings: [PrivateTemperatureReading],
        group: PrivateTemperatureSensorGroup
    ) -> Double? {
        let known = group == .cpu ? dashboardProfile.cpu : dashboardProfile.gpu
        return Self.hottestTemperature(readings.filter { $0.source == .smc && known.contains($0.key) })
    }

    private func readTemperatureReadings(
        keys: [String],
        source: PrivateSensorSource
    ) -> [PrivateTemperatureReading] {
        var readings: [PrivateTemperatureReading] = []
        for key in keys {
            let group = Self.classifyTemperatureKey(key)
            guard group != .unknown else { continue }
            guard let value = readKeyValue(key), isValidTemperature(value) else { continue }
            readings.append(PrivateTemperatureReading(key: key, valueCelsius: value, group: group, source: source))
        }
        return readings
    }

    static func hasHIDReading(status: Int32, bit: Int32, temperature: Double) -> Bool {
        // IOKit errors can have the low bit set but do not contain a reading.
        (1...3).contains(status) && status & bit != 0 && isValidTemperature(temperature)
    }

    public static func hottestTemperature(_ readings: [PrivateTemperatureReading]) -> Double? {
        readings
            .filter { isValidTemperature($0.valueCelsius) }
            .map(\.valueCelsius)
            .max()
    }

    public static func averageTemperature(_ readings: [PrivateTemperatureReading]) -> Double? {
        let values = readings
            .filter { isValidTemperature($0.valueCelsius) }
            .map(\.valueCelsius)
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    public static func powerValue(
        _ readings: [PrivatePowerReading],
        component: PrivatePowerComponent
    ) -> Double? {
        readings.first { $0.component == component }?.watts
    }

    private func readPowerReadings() -> [PrivatePowerReading] {
        var cpu = 0.0
        var gpu = 0.0
        var ane = 0.0
        var ram = 0.0
        var package = 0.0
        var mask: Int32 = 0

        let status = sb_ioreport_read_power(&cpu, &gpu, &ane, &ram, &package, &mask)
        guard status == kIOReturnSuccess else { return [] }

        var readings: [PrivatePowerReading] = []
        appendPowerReading(&readings, mask: mask, flag: SB_IOREPORT_POWER_CPU_FLAG, component: .cpu, watts: cpu)
        appendPowerReading(&readings, mask: mask, flag: SB_IOREPORT_POWER_GPU_FLAG, component: .gpu, watts: gpu)
        appendPowerReading(&readings, mask: mask, flag: SB_IOREPORT_POWER_ANE_FLAG, component: .ane, watts: ane)
        appendPowerReading(&readings, mask: mask, flag: SB_IOREPORT_POWER_RAM_FLAG, component: .ram, watts: ram)
        appendPowerReading(&readings, mask: mask, flag: SB_IOREPORT_POWER_PACKAGE_FLAG, component: .package, watts: package)
        return readings
    }

    private func appendPowerReading(
        _ readings: inout [PrivatePowerReading],
        mask: Int32,
        flag: Int32,
        component: PrivatePowerComponent,
        watts: Double
    ) {
        guard (mask & flag) != 0,
              watts.isFinite,
              watts >= 0,
              watts <= 500 else {
            return
        }
        readings.append(PrivatePowerReading(component: component, watts: watts, source: .ioreport))
    }

    private func readFanReadings() -> [PrivateFanReading] {
        var count: Int32 = 0
        let countStatus = sb_smc_read_fan_count(&count)

        var fanValues: [Int: PrivateFanReading] = [:]

        if countStatus == kIOReturnSuccess {
            for index in 0..<min(Int(count), 10) {
                var rpm: Double = 0
                if sb_smc_read_fan_speed(Int32(index), &rpm) == kIOReturnSuccess,
                   rpm.isFinite,
                   rpm >= 0,
                   rpm < 20_000 {
                    fanValues[index] = PrivateFanReading(
                        index: index,
                        key: "F\(index)Ac",
                        rpm: Int(rpm.rounded())
                    )
                }
            }
        }

        if countStatus != kIOReturnSuccess {
            for index in 0..<4 {
                var rpm: Double = 0
                if sb_smc_read_fan_speed(Int32(index), &rpm) == kIOReturnSuccess,
                   rpm.isFinite,
                   rpm >= 0,
                   rpm < 20_000 {
                    fanValues[index] = PrivateFanReading(
                        index: index,
                        key: "F\(index)Ac",
                        rpm: Int(rpm.rounded())
                    )
                }
            }
        }

        return fanValues.keys.sorted().compactMap { fanValues[$0] }
    }

    private func discoverAdditionalSensorKeysIfNeeded() {
        guard !sensorKeysDiscovered else { return }
        sensorKeysDiscovered = true

        guard let keyCountValue = readKeyValue("#KEY"),
              keyCountValue.isFinite,
              keyCountValue > 0 else {
            return
        }

        let keyCount = min(Int(keyCountValue.rounded()), 4096)
        guard keyCount > 0 else { return }

        var discoveredCPU: [String] = []
        var discoveredGPU: [String] = []
        var discoveredTemperature: [String] = []
        for index in 0..<keyCount {
            var rawKey = [CChar](repeating: 0, count: 5)
            let status = sb_smc_read_key_at_index(Int32(index), &rawKey)
            guard status == kIOReturnSuccess else { continue }

            let keyBytes = rawKey.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let key = String(decoding: keyBytes, as: UTF8.self)
            guard key.count == 4, key.hasPrefix("T") else { continue }

            switch Self.classifyTemperatureKey(key) {
            case .cpu:
                discoveredCPU.append(key)
                discoveredTemperature.append(key)
            case .gpu:
                discoveredGPU.append(key)
                discoveredTemperature.append(key)
            case .memory, .system:
                discoveredTemperature.append(key)
            case .unknown:
                continue
            }
        }

        if !discoveredCPU.isEmpty {
            cpuTemperatureKeys = dedupe(cpuTemperatureKeys + discoveredCPU)
        }
        if !discoveredGPU.isEmpty {
            gpuTemperatureKeys = dedupe(gpuTemperatureKeys + discoveredGPU)
        }
        if !discoveredTemperature.isEmpty {
            temperatureKeys = dedupe(temperatureKeys + discoveredTemperature)
        }
    }

    public static func classifyTemperatureKey(_ key: String) -> PrivateTemperatureSensorGroup {
        guard key.count == 4, key.hasPrefix("T") else { return .unknown }
        if key.hasPrefix("TC")
            || key.hasPrefix("Tp")
            || key.hasPrefix("Te")
            || key.hasPrefix("Tf") {
            return .cpu
        }
        if key.hasPrefix("TG") || key.hasPrefix("Tg") {
            return .gpu
        }
        if key.hasPrefix("Tm") {
            return .memory
        }
        if key.hasPrefix("TB") || key.hasPrefix("Ts") || key.hasPrefix("Ta") {
            return .system
        }
        return .unknown
    }

    private func dedupe(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        ordered.reserveCapacity(keys.count)
        for key in keys where seen.insert(key).inserted {
            ordered.append(key)
        }
        return ordered
    }

    private func readKeyValue(_ key: String) -> Double? {
        var value: Double = 0
        var type = [CChar](repeating: 0, count: 5)
        let status = key.withCString { cString -> Int32 in
            sb_smc_read_key(cString, &value, &type)
        }
        guard status == kIOReturnSuccess else { return nil }
        guard value.isFinite else { return nil }
        return value
    }

    private static func isValidTemperature(_ value: Double) -> Bool {
        value >= -10 && value <= 130
    }

    private func isValidTemperature(_ value: Double) -> Bool {
        Self.isValidTemperature(value)
    }
}
