#if os(macOS)
import Darwin
import Foundation
import SystemConfiguration

struct MonitorKernelSample: Sendable {
    var cpuPercent: Double?
    var usedMemoryBytes: UInt64?
    var totalMemoryBytes: UInt64 = 0
    var pressure: Int32?
    var loadAvailable = false
    var thermal = ProcessInfo.processInfo.thermalState

    var memoryPercent: Double? {
        guard let usedMemoryBytes, totalMemoryBytes > 0 else { return nil }
        return 100 * Double(usedMemoryBytes) / Double(totalMemoryBytes)
    }
}

struct MonitorKernelReader {
    private var previous: [UInt32]?
    private let physicalMemory = ProcessInfo.processInfo.physicalMemory

    mutating func sample() -> MonitorKernelSample {
        var ticks = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &ticks) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        var sample = MonitorKernelSample()
        if status == KERN_SUCCESS {
            let current = [ticks.cpu_ticks.0, ticks.cpu_ticks.1, ticks.cpu_ticks.2, ticks.cpu_ticks.3]
            if let previous { sample.cpuPercent = Self.usage(previous: previous, current: current) }
            previous = current
        } else { previous = nil }

        var vm = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size)
        let vmStatus = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics64(host, HOST_VM_INFO64, $0, &size) }
        }
        sample.totalMemoryBytes = physicalMemory
        if vmStatus == KERN_SUCCESS {
            sample.usedMemoryBytes = Self.usedMemory(anonymous: vm.internal_page_count, purgeable: vm.purgeable_count,
                wired: vm.wire_count, compressed: vm.compressor_page_count, pageSize: UInt64(getpagesize()), total: physicalMemory)
        }
        var value: Int32 = 0
        var length = MemoryLayout.size(ofValue: value)
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &length, nil, 0) == 0,
           length == MemoryLayout<Int32>.size, [1, 2, 4].contains(value) { sample.pressure = value }
        return sample
    }

    static func usage(previous: [UInt32], current: [UInt32]) -> Double? {
        guard previous.count == 4, current.count == 4 else { return nil }
        let ticks = zip(current, previous).map { UInt64($0 &- $1) }
        let total = ticks.reduce(0, +)
        guard total != 0 else { return nil }
        return Double(total - ticks[Int(CPU_STATE_IDLE)]) * 100 / Double(total)
    }

    static func usedMemory(anonymous: UInt32, purgeable: UInt32, wired: UInt32, compressed: UInt32,
                           pageSize: UInt64, total: UInt64) -> UInt64? {
        guard pageSize > 0, total > 0 else { return nil }
        let pages = UInt64(anonymous - min(anonymous, purgeable)) + UInt64(wired) + UInt64(compressed)
        let (bytes, overflow) = pages.multipliedReportingOverflow(by: pageSize)
        return !overflow && bytes <= total ? bytes : nil
    }
}

struct MonitorNetworkSample: Sendable {
    struct Counters: Equatable, Sendable { let received: UInt64; let sent: UInt64 }
    let uptime: TimeInterval
    let links: [String: Counters]

    struct Rate: Sendable {
        let download: Double
        let upload: Double
        var total: Double { download + upload }
    }

    func rate(since previous: Self) -> Rate? {
        let seconds = uptime - previous.uptime
        guard seconds > 0, !links.isEmpty, links.keys == previous.links.keys else { return nil }
        var received = 0.0, sent = 0.0
        for (name, value) in links {
            guard let old = previous.links[name], value.received >= old.received, value.sent >= old.sent else { return nil }
            received += Double(value.received - old.received)
            sent += Double(value.sent - old.sent)
        }
        return Rate(download: received * 8 / 1_000_000 / seconds, upload: sent * 8 / 1_000_000 / seconds)
    }

    static func read() -> Self? {
        // The default IPv4 and IPv6 routes frequently share one interface. Count it once.
        let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
        guard let routes = SCDynamicStoreCopyMultiple(nil, keys as CFArray, nil) as? [String: [String: Any]] else { return nil }
        let interfaces = Set(routes.values.compactMap { $0[kSCDynamicStorePropNetPrimaryInterface as String] as? String })
        let indexes = Dictionary(grouping: interfaces, by: { if_nametoindex($0) })
        guard !indexes.isEmpty, indexes[0] == nil else { return nil }
        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var data = Data(count: size)
        let status = data.withUnsafeMutableBytes { sysctl(&mib, 6, $0.baseAddress, &size, nil, 0) }
        guard status == 0 else { return nil }
        return data.withUnsafeBytes { bytes in
            var links: [String: Counters] = [:]
            var offset = 0
            while offset < size {
                guard size - offset >= 4 else { return nil }
                let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, length <= size - offset else { return nil }
                if bytes[offset + 3] == UInt8(RTM_IFINFO2) {
                    guard length >= MemoryLayout<if_msghdr2>.size else { return nil }
                    let msg = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if let name = indexes[UInt32(msg.ifm_index)]?.first {
                        links[name] = Counters(received: msg.ifm_data.ifi_ibytes, sent: msg.ifm_data.ifi_obytes)
                    }
                }
                offset += length
            }
            guard links.count == interfaces.count else { return nil }
            return Self(uptime: ProcessInfo.processInfo.systemUptime, links: links)
        }
    }
}
#endif
