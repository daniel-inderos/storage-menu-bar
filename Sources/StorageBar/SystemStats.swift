import Foundation
import IOKit
import IOKit.ps

struct DiskInfo {
    let volumeName: String
    let total: Int64
    /// Finder-style available space (includes purgeable space the system can reclaim).
    let available: Int64
    /// Space that is actually free right now.
    let free: Int64

    var used: Int64 { max(0, total - available) }
    var purgeable: Int64 { max(0, available - free) }
    var usedFraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
}

struct VolumeInfo: Equatable {
    let url: URL
    let name: String
    let total: Int64
    let available: Int64
}

struct BatteryInfo {
    let percent: Int
    let isCharging: Bool
    let onACPower: Bool
    /// Estimated minutes until empty (only meaningful when discharging).
    let timeToEmpty: Int?
    /// Estimated minutes until fully charged (only meaningful when charging).
    let timeToFull: Int?
    let cycleCount: Int?
    /// Current maximum capacity as a percentage of design capacity.
    let healthPercent: Int?
}

enum SystemStats {
    typealias CPUTicks = (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)

    private static var prevCPUTicks: CPUTicks?

    /// `mach_host_self()` adds a port reference on every call, so ask once.
    private static let host = mach_host_self()

    private static let startupURL = URL(fileURLWithPath: "/")

    /// Cheap startup-disk query, suitable for every refresh.
    static func startupVolume() -> DiskSampler.Volume? {
        // A URL caches its resource values, so drop them before reading again.
        var url = startupURL
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        ]), let total = values.volumeTotalCapacity else { return nil }
        return DiskSampler.Volume(
            name: values.volumeName ?? "Macintosh HD",
            total: Int64(total),
            free: Int64(values.volumeAvailableCapacity ?? 0)
        )
    }

    /// Space macOS can reclaim on the startup disk: Finder's available figure
    /// minus what is free now. Goes through CacheDelete, which can take
    /// hundreds of milliseconds, so call it off the main thread.
    static func purgeableSpace() -> Int64? {
        var url = startupURL
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ]), let free = values.volumeAvailableCapacity,
            let available = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return max(0, available - Int64(free))
    }

    /// Mounted, user-visible volumes other than the startup disk.
    static func otherVolumes() -> [VolumeInfo] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey, .volumeIsBrowsableKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]
        ) else { return [] }
        var volumes: [VolumeInfo] = []
        for url in urls where url.path != "/" {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsBrowsable == true,
                  let total = values.volumeTotalCapacity, total > 0 else { continue }
            volumes.append(VolumeInfo(
                url: url,
                name: values.volumeName ?? url.lastPathComponent,
                total: Int64(total),
                available: Int64(values.volumeAvailableCapacity ?? 0)
            ))
        }
        return volumes
    }

    /// Total allocated size of everything under `url`. Walks the tree, so run it
    /// off the main thread. Returns nil when the directory itself can't be read
    /// (e.g. ~/.Trash without Full Disk Access) — that's "unknown", not zero.
    /// Unreadable entries deeper in the tree are skipped.
    ///
    /// Uses `getattrlistbulk`, which returns names, types and sizes for many
    /// entries per system call, because these folders can hold hundreds of
    /// thousands of files.
    static func directorySize(_ url: URL) -> Int64? {
        let errorAttribute = attrgroup_t(bitPattern: ATTR_CMN_ERROR)
        let nameAttribute = attrgroup_t(ATTR_CMN_NAME)
        let typeAttribute = attrgroup_t(ATTR_CMN_OBJTYPE)
        let sizeAttribute = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | errorAttribute | nameAttribute | typeAttribute
        request.fileattr = sizeAttribute

        let capacity = 128 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }

        var total: Int64 = 0
        var isRoot = true
        var pending = [url.path]
        while let directory = pending.popLast() {
            // Only the root may be a symlink (e.g. Downloads moved to another disk).
            let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (isRoot ? 0 : O_NOFOLLOW))
            guard descriptor >= 0 else {
                if isRoot { return nil }
                continue
            }
            defer { close(descriptor) }

            while true {
                let count = getattrlistbulk(descriptor, &request, buffer, capacity, 0)
                if count < 0, isRoot { return nil }
                guard count > 0 else { break }

                // Each entry is packed as: length, returned attributes, then only
                // the attributes that were returned, in this order.
                var entry = buffer
                for _ in 0..<count {
                    let returned = entry.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
                    var field = entry + 4 + MemoryLayout<attribute_set_t>.size
                    entry += Int(entry.loadUnaligned(as: UInt32.self))

                    if returned.commonattr & errorAttribute != 0 { field += 4 }
                    guard returned.commonattr & nameAttribute != 0,
                          returned.commonattr & typeAttribute != 0 else { continue }
                    let name = field + Int(field.loadUnaligned(as: Int32.self))
                    field += MemoryLayout<attrreference_t>.size
                    let type = field.loadUnaligned(as: UInt32.self)
                    field += 4

                    if type == VDIR.rawValue {
                        pending.append(directory + "/" + String(cString: name.assumingMemoryBound(to: CChar.self)))
                    } else if type == VREG.rawValue, returned.fileattr & sizeAttribute != 0 {
                        total += field.loadUnaligned(as: Int64.self)
                    }
                }
            }
            isRoot = false
        }
        return total
    }

    /// Used memory with Activity Monitor's formula:
    /// app memory (internal - purgeable) + wired + compressed.
    static func memory() -> (used: UInt64, total: UInt64)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        let appPages = UInt64(stats.internal_page_count) - min(UInt64(stats.internal_page_count), UInt64(stats.purgeable_count))
        let pages = appPages + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        return (pages * UInt64(pageSize), ProcessInfo.processInfo.physicalMemory)
    }

    /// Overall CPU usage in percent, computed from the tick delta since the previous call.
    /// Returns nil on the first call (no baseline yet).
    static func cpuUsage() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks: CPUTicks = (
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3
        )
        defer { prevCPUTicks = ticks }
        guard let prev = prevCPUTicks else { return nil }
        return cpuUsage(from: prev, to: ticks)
    }

    static func cpuUsage(from prev: CPUTicks, to ticks: CPUTicks) -> Double? {
        let user = UInt64(ticks.user &- prev.user)
        let system = UInt64(ticks.system &- prev.system)
        let idle = UInt64(ticks.idle &- prev.idle)
        let nice = UInt64(ticks.nice &- prev.nice)
        let busy = user + system + nice
        let total = busy + idle
        guard total > 0 else { return nil }
        return Double(busy) / Double(total) * 100
    }

    static func loadAverage() -> Double? {
        var load = [Double](repeating: 0, count: 3)
        guard getloadavg(&load, 3) >= 1 else { return nil }
        return load[0]
    }

    static func uptime() -> String {
        // ProcessInfo.systemUptime excludes time asleep; kern.boottime gives
        // wall-clock time since boot, matching the `uptime` command.
        var boottime = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        let seconds: Int
        if sysctl(&mib, 2, &boottime, &size, nil, 0) == 0, boottime.tv_sec > 0 {
            seconds = Int(Date().timeIntervalSince1970) - Int(boottime.tv_sec)
        } else {
            seconds = Int(ProcessInfo.processInfo.systemUptime)
        }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    static func battery() -> BatteryInfo? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [Any] else { return nil }
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, source as CFTypeRef)?
                .takeUnretainedValue() as? [String: Any],
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            // Time estimates are in minutes; 0, -1, or 65535 mean unknown / still calculating.
            func minutes(_ key: String) -> Int? {
                batteryMinutes(desc[key] as? Int)
            }
            let details = smartBatteryDetails()
            let isCharging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let timeToFull = minutes(kIOPSTimeToFullChargeKey) ?? details.timeToFull
            return BatteryInfo(
                percent: current * 100 / max,
                isCharging: isCharging,
                onACPower: (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue,
                timeToEmpty: minutes(kIOPSTimeToEmptyKey),
                timeToFull: isCharging ? timeToFull : nil,
                cycleCount: details.cycleCount,
                healthPercent: details.healthPercent
            )
        }
        return nil
    }

    /// Cycle count and health from the battery's IORegistry entry. MaxCapacity is
    /// normalized to 100 on Apple Silicon, so prefer the raw capacity readings.
    private static func smartBatteryDetails() -> (cycleCount: Int?, healthPercent: Int?, timeToFull: Int?) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return (nil, nil, nil) }
        defer { IOObjectRelease(service) }
        func intProp(_ key: String) -> Int? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int
        }
        let cycles = intProp("CycleCount")
        var health: Int?
        // System Settings derives "Maximum Capacity" from NominalChargeCapacity,
        // so prefer it to match what the user sees there.
        if let design = intProp("DesignCapacity"), design > 0,
           let maxCapacity = intProp("NominalChargeCapacity") ?? intProp("AppleRawMaxCapacity") {
            // A fresh battery's raw capacity can exceed its design capacity; cap at 100.
            health = min(100, Int((Double(maxCapacity) / Double(design) * 100).rounded()))
        }
        let telemetry = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
        let estimatedTimeToFull = batteryMinutes(intProp("AvgTimeToFull"))
            ?? estimatedChargeMinutes(
                currentCapacity: intProp("AppleRawCurrentCapacity"),
                maxCapacity: intProp("AppleRawMaxCapacity") ?? intProp("NominalChargeCapacity"),
                chargeRateMilliamps: telemetryChargeRateMilliamps(
                    batteryPowerMilliwatts: telemetry?["BatteryPower"] as? Int,
                    voltageMillivolts: intProp("Voltage")
                ) ?? batteryChargeRateMilliamps(intProp("Amperage") ?? intProp("InstantAmperage"))
            )
        return (cycles, health, estimatedTimeToFull)
    }

    static func batteryMinutes(_ value: Int?) -> Int? {
        guard let value, value > 0, value < 7 * 24 * 60 else { return nil }
        return value
    }

    static func estimatedChargeMinutes(
        currentCapacity: Int?,
        maxCapacity: Int?,
        chargeRateMilliamps: Int?
    ) -> Int? {
        guard let currentCapacity,
              let maxCapacity,
              maxCapacity > currentCapacity,
              let chargeRateMilliamps,
              chargeRateMilliamps >= 100 else { return nil }
        let remaining = maxCapacity - currentCapacity
        let linearMinutes = Double(remaining) / Double(chargeRateMilliamps) * 60
        return batteryMinutes(Int((linearMinutes * 1.2).rounded()))
    }

    static func telemetryChargeRateMilliamps(
        batteryPowerMilliwatts: Int?,
        voltageMillivolts: Int?
    ) -> Int? {
        guard let batteryPowerMilliwatts,
              batteryPowerMilliwatts < 0,
              let voltageMillivolts,
              voltageMillivolts > 0 else { return nil }
        return abs(batteryPowerMilliwatts) * 1000 / voltageMillivolts
    }

    static func batteryChargeRateMilliamps(_ amperage: Int?) -> Int? {
        guard let amperage, amperage != 0 else { return nil }
        return abs(amperage)
    }

    // MARK: Formatting

    /// Long form for the menu, e.g. "245.93 GB" (decimal units, matches Finder).
    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    /// "45m" or "1h 5m".
    static func formatMinutes(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    /// Compact form for the menu bar title, e.g. "246 GB" or "85.3 GB".
    static func formatBytesShort(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1000 { return String(format: "%.2f TB", gb / 1000) }
        if gb >= 100 { return String(format: "%.0f GB", gb) }
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }
}
