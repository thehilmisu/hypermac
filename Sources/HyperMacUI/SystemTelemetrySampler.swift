import Foundation
import Darwin
import IOKit.ps

public struct TelemetrySnapshot: Equatable, Sendable {
    public var cpuPercent: Int = 0
    public var ramUsedGB: Double = 0.0
    public var ramTotalGB: Double = 16.0
    public var netDownKBps: Double = 0.0
    public var batteryPercent: Int? = nil
    public var isCharging: Bool = false

    public init() {}

    public var formattedNet: String {
        if netDownKBps >= 1024.0 {
            return String(format: "↓%.1fM", netDownKBps / 1024.0)
        }
        return String(format: "↓%.0fK", netDownKBps)
    }

    public var formattedRAM: String {
        String(format: "%.1fG", ramUsedGB)
    }
}

public final class SystemTelemetrySampler: ObservableObject {
    @Published public private(set) var snapshot = TelemetrySnapshot()

    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.hypermac.telemetry", qos: .utility)

    private var prevCPUTicks: (used: UInt64, total: UInt64)?
    private var prevNetBytesIn: UInt64?
    private var prevNetTimestamp: TimeInterval?
    private let totalRAMGB: Double

    public init() {
        var memSize: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.memsize", &memSize, &size, nil, 0) == 0, memSize > 0 {
            self.totalRAMGB = Double(memSize) / (1024.0 * 1024.0 * 1024.0)
        } else {
            self.totalRAMGB = Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)
        }
    }

    public func start(intervalSeconds: Double = 2.0) {
        stop()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: intervalSeconds)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let next = self.sampleNow()
            DispatchQueue.main.async {
                self.snapshot = next
            }
        }
        self.timer = t
        t.resume()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    public func sampleNow() -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.ramTotalGB = totalRAMGB
        snap.cpuPercent = sampleCPUPercent()
        snap.ramUsedGB = sampleRAMUsedGB()
        snap.netDownKBps = sampleNetDownKBps()
        let batt = sampleBattery()
        snap.batteryPercent = batt.percent
        snap.isCharging = batt.charging
        return snap
    }

    private func sampleCPUPercent() -> Int {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return 0 }
        defer {
            let byteCount = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
        }

        var usedTicks: UInt64 = 0
        var totalTicks: UInt64 = 0
        for i in 0..<Int(numCPUs) {
            let base = i * Int(CPU_STATE_MAX)
            let user = UInt64(max(0, info[base + Int(CPU_STATE_USER)]))
            let sys  = UInt64(max(0, info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(max(0, info[base + Int(CPU_STATE_NICE)]))
            let idle = UInt64(max(0, info[base + Int(CPU_STATE_IDLE)]))
            usedTicks += (user + sys + nice)
            totalTicks += (user + sys + nice + idle)
        }

        defer { prevCPUTicks = (usedTicks, totalTicks) }
        guard let prev = prevCPUTicks, totalTicks > prev.total else { return 0 }
        let dUsed = Double(usedTicks - prev.used)
        let dTotal = Double(totalTicks - prev.total)
        return min(100, max(0, Int(round((dUsed / dTotal) * 100.0))))
    }

    private func sampleRAMUsedGB() -> Double {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0.0 }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let usedPages = UInt64(vmStats.active_count) + UInt64(vmStats.wire_count) + UInt64(vmStats.compressor_page_count)
        let usedBytes = Double(usedPages) * Double(pageSize)
        return usedBytes / (1024.0 * 1024.0 * 1024.0)
    }

    private func sampleNetDownKBps() -> Double {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return 0.0 }
        defer { freeifaddrs(ifaddrPtr) }

        var totalInBytes: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let addr = cursor {
            let name = String(cString: addr.pointee.ifa_name)
            let flags = Int32(addr.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback && (name.hasPrefix("en") || name.hasPrefix("utun")),
               let dataPtr = addr.pointee.ifa_data {
                let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                totalInBytes &+= UInt64(ifData.ifi_ibytes)
            }
            cursor = addr.pointee.ifa_next
        }

        let now = ProcessInfo.processInfo.systemUptime
        defer {
            prevNetBytesIn = totalInBytes
            prevNetTimestamp = now
        }

        guard let prevBytes = prevNetBytesIn,
              let prevTime = prevNetTimestamp,
              now > prevTime,
              totalInBytes >= prevBytes else {
            return 0.0
        }
        let dt = now - prevTime
        return Double(totalInBytes - prevBytes) / 1024.0 / dt
    }

    private func sampleBattery() -> (percent: Int?, charging: Bool) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return (nil, false)
        }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0 {
                let pct = Int(round(Double(cur) / Double(maxCap) * 100.0))
                let state = desc[kIOPSPowerSourceStateKey as String] as? String
                let isCharging = (desc[kIOPSIsChargingKey as String] as? Bool == true) || (state == kIOPSACPowerValue as String)
                return (pct, isCharging)
            }
        }
        return (nil, false)
    }

    deinit {
        stop()
    }
}
