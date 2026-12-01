import Foundation

struct FishMemorySample {
    let footprint: UInt64
    let available: UInt64
    let physical: UInt64
    let pressure: Int32
    let processFootprints: [pid_t: UInt64]
    var processIDs: [pid_t] { processFootprints.keys.sorted() }
    let sampledAt: Date

    // Match the existing reader policy, including its OS and ceiling reserves.
    func budget(now: Date = Date()) throws -> UInt64 {
        let age = now.timeIntervalSince(sampledAt)
        guard (0...5).contains(age) else {
            throw FishServiceFailure("memory_unavailable", "The Fish runtime memory measurement expired. Retry preparation.")
        }
        let reserve = max(2_000_000_000, physical / 20)
        guard pressure == 1, footprint < 99_000_000_000, available > reserve else {
            throw FishServiceFailure("memory_refused",
                "The Fish process set has insufficient memory headroom. Close other applications or use a smaller speech model.")
        }
        return min(99_000_000_000 - footprint, available - reserve)
    }

    var fields: [String: Any] {
        ["totalFootprintBytes": footprint, "availableMemoryBytes": available,
         "physicalMemoryBytes": physical, "processIds": processIDs.map(Int.init)]
    }

    static func measure(roots: Set<pid_t>) throws -> Self {
        let sampledAt = Date()
        func processSet() throws -> Set<pid_t> {
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
            var size = 0
            let stride = MemoryLayout<kinfo_proc>.stride
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, 0 < size, size < 64 * 1024 * 1024 else {
                throw unavailable
            }
            var records = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
            var bytes = records.count * stride
            let capacity = bytes
            let status = records.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &bytes, nil, 0) }
            guard status == 0, bytes > 0, bytes % stride == 0, bytes <= capacity else { throw unavailable }
            let table = records.prefix(bytes / stride)
            guard roots.isSubset(of: Set(table.map { $0.kp_proc.p_pid })) else { throw unavailable }

            var pids = roots
            var count = 0
            while pids.count != count {
                count = pids.count
                for record in table where pids.contains(record.kp_eproc.e_ppid) && record.kp_proc.p_pid > 0 {
                    pids.insert(record.kp_proc.p_pid)
                }
                guard pids.count <= 512 else { throw unavailable }
            }
            return pids
        }

        let pids = try processSet()
        var footprints: [pid_t: UInt64] = [:]
        for pid in pids {
            var info = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard status == 0 else { throw unavailable }
            footprints[pid] = info.ri_phys_footprint
        }
        guard try processSet() == pids else { throw unavailable }

        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        let status = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: 1) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pressure: Int32 = 0
        var pressureSize = MemoryLayout<Int32>.size
        guard status == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS,
              sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0) == 0 else {
            throw unavailable
        }
        let physical = ProcessInfo.processInfo.physicalMemory
        let freePages = statistics.free_count - min(statistics.free_count, statistics.speculative_count)
        let available = min(physical, (UInt64(freePages) + UInt64(statistics.external_page_count)) * UInt64(pageSize))
        return Self(footprint: footprints.values.reduce(0, +), available: available, physical: physical,
                    pressure: pressure, processFootprints: footprints, sampledAt: sampledAt)
    }

    private static let unavailable = FishServiceFailure("memory_unavailable",
        "Could not measure every participating Fish process. Close obsolete readers and retry.")
}
