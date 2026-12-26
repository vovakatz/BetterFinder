import Foundation
import IOKit

@Observable
final class SystemMonitorService {
    // MARK: - Configuration

    var refreshInterval: TimeInterval = 1.0

    // MARK: - CPU

    var cpuUsagePercent: Double = 0
    var cpuUserPercent: Double = 0
    var cpuSystemPercent: Double = 0
    var cpuIdlePercent: Double = 0
    var processCount: Int = 0

    // MARK: - Memory

    var memoryTotal: UInt64 = 0
    var memoryUsed: UInt64 = 0
    var memoryFree: UInt64 = 0
    var memoryWired: UInt64 = 0
    var memoryCompressed: UInt64 = 0
    var swapUsed: UInt64 = 0

    // MARK: - GPU

    var gpuUsagePercent: Double = 0
    var gpuAvailable: Bool = false

    // MARK: - Battery

    var batteryAvailable: Bool = false
    var batteryChargePercent: Int = 0
    var batteryIsCharging: Bool = false
    var batteryIsPluggedIn: Bool = false
    var batteryTimeRemaining: Int = 0 // minutes
    var batteryCycleCount: Int = 0

    // MARK: - Disk I/O

    var diskReadRate: UInt64 = 0
    var diskWriteRate: UInt64 = 0
    var diskBytesRead: UInt64 = 0
    var diskBytesWritten: UInt64 = 0

    // MARK: - Network

    var netInRate: UInt64 = 0
    var netOutRate: UInt64 = 0
    var netBytesIn: UInt64 = 0
    var netBytesOut: UInt64 = 0

    // MARK: - System

    var uptime: TimeInterval = 0
    var uptimeFormatted: String = ""
    var loadAverages: (Double, Double, Double) = (0, 0, 0)

    // MARK: - Private Delta State

    /// Turns a growing total into a speed.
    private struct Speedometer {
        private var last: (total: UInt64, time: ContinuousClock.Instant)?

        /// The average per second since the last call.
        mutating func rate(at total: UInt64) -> UInt64 {
            let now = ContinuousClock.now
            defer { last = (total, now) }
            // The total shrinks when a disk or network interface goes away.
            guard let last, total > last.total, now > last.time else { return 0 }
            return UInt64(Double(total - last.total) / (last.time.duration(to: now) / .seconds(1)))
        }
    }

    typealias CPUTicks = (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)

    private var prevCPUTicks: CPUTicks?
    private var diskRead = Speedometer()
    private var diskWritten = Speedometer()
    private var netIn = Speedometer()
    private var netOut = Speedometer()
    private var monitorTask: Task<Void, Never>?

    // MARK: - Lifecycle

    func startMonitoring() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(self?.refreshInterval ?? 1.0))
            }
        }
    }

    func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    // MARK: - Refresh

    func refresh() {
        refreshCPU()
        refreshMemory()
        refreshGPU()
        refreshBattery()
        refreshDiskIO()
        refreshNetworkIO()
        refreshUptime()
        refreshLoadAverages()
        refreshProcessCount()
    }

    // MARK: - CPU

    private func refreshCPU() {
        var loadInfo = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)

        let result = withUnsafeMutablePointer(to: &loadInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }

        guard result == KERN_SUCCESS else { return }

        let ticks: CPUTicks = loadInfo.cpu_ticks  // CPU_STATE_USER, SYSTEM, IDLE and NICE
        if let prevCPUTicks, let usage = Self.cpuUsage(from: prevCPUTicks, to: ticks) {
            cpuUserPercent = usage.user
            cpuSystemPercent = usage.system
            cpuIdlePercent = usage.idle
            cpuUsagePercent = 100 - usage.idle
        }
        prevCPUTicks = ticks
    }

    /// Percentages of the time between two readings.
    static func cpuUsage(from old: CPUTicks, to new: CPUTicks) -> (user: Double, system: Double, idle: Double)? {
        // These counters start over when they're full, which `&-` allows for.
        let user = Double(new.user &- old.user) + Double(new.nice &- old.nice)
        let system = Double(new.system &- old.system)
        let idle = Double(new.idle &- old.idle)
        let total = user + system + idle
        guard total > 0 else { return nil }
        return (user / total * 100, system / total * 100, idle / total * 100)
    }

    // MARK: - Memory

    private func refreshMemory() {
        memoryTotal = ProcessInfo.processInfo.physicalMemory

        var vmInfo = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)

        let result = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        guard result == KERN_SUCCESS else { return }

        let pageSize = UInt64(vm_kernel_page_size)
        let free = UInt64(vmInfo.free_count) * pageSize
        let wired = UInt64(vmInfo.wire_count) * pageSize
        let compressed = UInt64(vmInfo.compressor_page_count) * pageSize
        let active = UInt64(vmInfo.active_count) * pageSize
        let inactive = UInt64(vmInfo.inactive_count) * pageSize
        let speculative = UInt64(vmInfo.speculative_count) * pageSize

        memoryFree = free + inactive + speculative
        memoryWired = wired
        memoryCompressed = compressed
        memoryUsed = active + wired + compressed

        // Swap
        var swapUsage = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swapUsage, &swapSize, nil, 0) == 0 {
            swapUsed = swapUsage.xsu_used
        }
    }

    // MARK: - GPU

    private func refreshGPU() {
        let matching = IOServiceMatching("IOAccelerator")
        var iterator: io_iterator_t = 0

        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            gpuAvailable = false
            return
        }
        defer { IOObjectRelease(iterator) }

        var entry = IOIteratorNext(iterator)
        guard entry != 0 else {
            gpuAvailable = false
            return
        }
        defer { IOObjectRelease(entry) }

        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = properties?.takeRetainedValue() as? [String: Any] else {
            gpuAvailable = false
            return
        }

        let usage = (dict["PerformanceStatistics"] as? [String: Any]).flatMap(Self.gpuUsage)
        gpuAvailable = usage != nil
        gpuUsagePercent = usage ?? 0

        // Release any additional entries
        entry = IOIteratorNext(iterator)
        while entry != 0 {
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
    }

    /// The percentage in use, which goes by different names on different Macs.
    static func gpuUsage(in statistics: [String: Any]) -> Double? {
        let names = ["Device Utilization %", "GPU Core Utilization", "GPU Activity(%)", "gpuCoreUtilizationPercent"]
        guard let value = names.lazy.compactMap({ statistics[$0] as? Int }).first else { return nil }
        // Some report it scaled, with 10,000,000 for 100%.
        return value > 100 ? Double(value) / 100_000 : Double(value)
    }

    // MARK: - Battery

    private func refreshBattery() {
        let matching = IOServiceMatching("AppleSmartBattery")
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)

        guard service != 0 else {
            batteryAvailable = false
            return
        }
        defer { IOObjectRelease(service) }

        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = properties?.takeRetainedValue() as? [String: Any] else {
            batteryAvailable = false
            return
        }

        batteryAvailable = true
        batteryChargePercent = dict["CurrentCapacity"] as? Int ?? 0
        batteryIsCharging = dict["IsCharging"] as? Bool ?? false
        batteryIsPluggedIn = dict["ExternalConnected"] as? Bool ?? false
        batteryTimeRemaining = dict["TimeRemaining"] as? Int ?? 0
        batteryCycleCount = dict["CycleCount"] as? Int ?? 0
    }

    // MARK: - Disk I/O

    private func refreshDiskIO() {
        let matching = IOServiceMatching("IOBlockStorageDriver")
        var iterator: io_iterator_t = 0

        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        var totalRead: UInt64 = 0
        var totalWritten: UInt64 = 0

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = properties?.takeRetainedValue() as? [String: Any],
               let stats = dict["Statistics"] as? [String: Any] {
                totalRead += stats["Bytes (Read)"] as? UInt64 ?? 0
                totalWritten += stats["Bytes (Write)"] as? UInt64 ?? 0
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }

        diskReadRate = diskRead.rate(at: totalRead)
        diskWriteRate = diskWritten.rate(at: totalWritten)
        diskBytesRead = totalRead
        diskBytesWritten = totalWritten
    }

    // MARK: - Network I/O

    private func refreshNetworkIO() {
        guard let total = Self.networkTotals() else { return }
        netInRate = netIn.rate(at: total.received)
        netOutRate = netOut.rate(at: total.sent)
        netBytesIn = total.received
        netBytesOut = total.sent
    }

    /// Bytes for all network interfaces since the Mac started. The other ways to
    /// ask, `getifaddrs` and `NET_RT_IFLIST2`, start over every 4 GB for apps
    /// that aren't Apple's.
    private static func networkTotals() -> (received: UInt64, sent: UInt64)? {
        var request = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT]
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&request, UInt32(request.count), &count, &size, nil, 0) == 0, count > 0 else { return nil }

        var received: UInt64 = 0, sent: UInt64 = 0
        for row in 1...count {
            request = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, row, IFDATA_GENERAL]
            var interface = ifmibdata()
            size = MemoryLayout<ifmibdata>.size
            // Fails for a row whose interface is gone.
            guard sysctl(&request, UInt32(request.count), &interface, &size, nil, 0) == 0 else { continue }
            received += interface.ifmd_data.ifi_ibytes
            sent += interface.ifmd_data.ifi_obytes
        }
        return (received, sent)
    }

    // MARK: - Uptime

    private func refreshUptime() {
        uptime = ProcessInfo.processInfo.systemUptime
        let totalSeconds = Int(uptime)
        let days = totalSeconds / 86400
        let hours = (totalSeconds % 86400) / 3600
        let minutes = (totalSeconds % 3600) / 60

        if days > 0 {
            uptimeFormatted = "\(days)d \(hours)h \(minutes)m"
        } else if hours > 0 {
            uptimeFormatted = "\(hours)h \(minutes)m"
        } else {
            uptimeFormatted = "\(minutes)m"
        }
    }

    // MARK: - Load Averages

    private func refreshLoadAverages() {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        loadAverages = (loads[0], loads[1], loads[2])
    }

    // MARK: - Process Count

    private func refreshProcessCount() {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size: Int = 0
        sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0)
        processCount = size / MemoryLayout<kinfo_proc>.stride
    }

    // MARK: - Formatting Helpers

    static func formattedRate(_ bytesPerSec: UInt64) -> String {
        let value = Double(bytesPerSec)
        if value < 1024 {
            return "\(Int(value)) B/s"
        } else if value < 1024 * 1024 {
            return String(format: "%.1f KB/s", value / 1024)
        } else if value < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB/s", value / (1024 * 1024))
        } else {
            return String(format: "%.1f GB/s", value / (1024 * 1024 * 1024))
        }
    }

    static func formattedBytes(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if value < 1024 {
            return "\(bytes) B"
        } else if value < 1024 * 1024 {
            return String(format: "%.1f KB", value / 1024)
        } else if value < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", value / (1024 * 1024))
        } else {
            return String(format: "%.2f GB", value / (1024 * 1024 * 1024))
        }
    }
}
