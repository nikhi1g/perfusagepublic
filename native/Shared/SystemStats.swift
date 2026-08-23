import Foundation
import Darwin
import Darwin.libproc      // proc_pid_rusage (per-process memory)
import AppKit
import IOKit

public enum CoreCategory: String, Equatable {
    case performance = "Performance"
    case superCore = "Super"
}

/// Instantaneous system metrics sampled via the Mach kernel.
/// Shared by the host app and the widget extension.
enum SystemStats {

    /// RAM usage as a percentage of physical memory (0...100).
    static func ramPercent() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        let pageSize = Double(vm_kernel_page_size)
        let active = Double(stats.active_count) * pageSize
        let wired = Double(stats.wire_count) * pageSize
        let compressed = Double(stats.compressor_page_count) * pageSize
        let used = active + wired + compressed

        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard total > 0 else { return 0 }
        return min(100, max(0, used / total * 100))
    }

    /// Cumulative aggregate CPU ticks (busy, total). The caller diffs
    /// two readings to get utilization — no blocking sleep needed,
    /// since samples already arrive once per second.
    static func cpuLoadTicks() -> (busy: UInt64, total: UInt64)? {
        guard let t = cpuTicks() else { return nil }
        let busy = UInt64(t.user) + UInt64(t.system) + UInt64(t.nice)
        return (busy, busy + UInt64(t.idle))
    }

    /// Aggregate GPU utilization as a percentage (0...100), read from
    /// the IOAccelerator performance statistics in the IORegistry.
    /// Works on Apple Silicon and discrete/integrated GPUs; returns the
    /// max utilization across all accelerators if more than one exists.
    static func gpuPercent() -> Double {
        let matching = IOServiceMatching("IOAccelerator")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return 0 }
        defer { IOObjectRelease(iterator) }

        var best = 0.0
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            guard let stats = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString,
                kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any] else { continue }

            if let util = (stats["Device Utilization %"]
                ?? stats["GPU Activity(%)"]) as? NSNumber {
                best = max(best, util.doubleValue)
            }
        }
        return min(100, max(0, best))
    }

    private struct CPUTicks {
        let user: natural_t
        let system: natural_t
        let idle: natural_t
        let nice: natural_t
    }

    private static func cpuTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return CPUTicks(
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3
        )
    }

    // MARK: - Rate counters (cumulative; caller diffs over time)

    /// Cumulative bytes received / sent across all non-loopback
    /// interfaces, from the link-layer `if_data` counters.
    static func netCounters() -> (rx: UInt64, tx: UInt64) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return (0, 0) }
        defer { freeifaddrs(head) }

        var rx: UInt64 = 0, tx: UInt64 = 0
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            guard let addr = cur.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_LINK),
                  let raw = cur.pointee.ifa_data else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            if name.hasPrefix("lo") { continue }
            let d = raw.assumingMemoryBound(to: if_data.self).pointee
            rx += UInt64(d.ifi_ibytes)
            tx += UInt64(d.ifi_obytes)
        }
        return (rx, tx)
    }

    /// Cumulative bytes read / written across all block-storage
    /// drivers, from the IOKit `Statistics` dictionary.
    static func diskCounters() -> (read: UInt64, write: UInt64) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOBlockStorageDriver"), &iterator
        ) == KERN_SUCCESS else { return (0, 0) }
        defer { IOObjectRelease(iterator) }

        var rd: UInt64 = 0, wr: UInt64 = 0
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            guard let stats = IORegistryEntryCreateCFProperty(
                service, "Statistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any] else { continue }
            if let r = stats["Bytes (Read)"] as? NSNumber {
                rd += r.uint64Value
            }
            if let w = stats["Bytes (Write)"] as? NSNumber {
                wr += w.uint64Value
            }
        }
        return (rd, wr)
    }

    // MARK: - Point-in-time readings

    /// Swap space currently in use, in bytes.
    static func swapUsedBytes() -> UInt64 {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0
        else { return 0 }
        return usage.xsu_used
    }

    /// System load average over 1 / 5 / 15 minutes.
    static func loadAverage() -> (Double, Double, Double) {
        var l = [Double](repeating: 0, count: 3)
        guard getloadavg(&l, 3) == 3 else { return (0, 0, 0) }
        return (l[0], l[1], l[2])
    }

    /// Boot volume total/used/free capacity, in bytes.
    struct VolumeCapacity {
        let totalBytes: UInt64
        let freeBytes: UInt64
        var usedBytes: UInt64 { totalBytes > freeBytes ? totalBytes - freeBytes : 0 }
    }

    /// One named entry in the storage breakdown (a scanned top-level
    /// folder), sized via allocated-on-disk bytes.
    struct StorageEntry: Identifiable {
        let name: String
        let bytes: UInt64
        var id: String { name }
    }

    /// Boot volume capacity. Keep this prompt-free: recursive scans of
    /// user folders like Desktop, Music, Pictures, Downloads, or
    /// Documents trigger macOS TCC prompts every fresh install/signature.
    /// The capacity APIs still provide the useful used/free totals
    /// without touching protected locations.
    static func storageBreakdown() -> (capacity: VolumeCapacity?, top: [StorageEntry]) {
        (bootVolumeCapacity(), [])
    }

    private static func bootVolumeCapacity() -> VolumeCapacity? {
        let root = URL(fileURLWithPath: "/")
        if let values = try? root.resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey
        ]), let total = values.volumeTotalCapacity,
           let free = values.volumeAvailableCapacityForImportantUsage {
            return VolumeCapacity(totalBytes: UInt64(total), freeBytes: UInt64(free))
        }
        var buf = statfs()
        guard statfs("/", &buf) == 0 else { return nil }
        let total = UInt64(buf.f_blocks) * UInt64(buf.f_bsize)
        let free = UInt64(buf.f_bfree) * UInt64(buf.f_bsize)
        return VolumeCapacity(totalBytes: total, freeBytes: free)
    }

    /// Battery temperature in °C, read from the AppleSmartBattery
    /// IORegistry entry (units: 1/100 °C). nil on desktops / when
    /// unavailable. Same sandbox-safe path as the GPU/disk stats.
    static func batteryTempC() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        guard let raw = IORegistryEntryCreateCFProperty(
            service, "Temperature" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber else { return nil }
        let c = raw.doubleValue / 100
        return (c > 0 && c < 150) ? c : nil
    }

    /// Battery charge level and power state. `percent` is 0…100;
    /// `isCharging` is true while actively charging; `onAC` is true
    /// whenever wall power is connected (including when fully
    /// charged). nil on desktop Macs that have no battery. Same
    /// sandbox-safe AppleSmartBattery IORegistry path as the
    /// temperature reading above.
    struct BatteryInfo {
        let percent: Double
        let isCharging: Bool
        let onAC: Bool
    }

    static func batteryInfo() -> BatteryInfo? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        func prop(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(
                service, key as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue()
        }
        func bool(_ key: String) -> Bool { (prop(key) as? Bool) ?? false }

        // CurrentCapacity/MaxCapacity is a 0…100 pair on modern
        // macOS and a raw-mAh pair on older hardware; the ratio is
        // correct either way.
        guard let cur = (prop("CurrentCapacity") as? NSNumber)?.doubleValue
        else { return nil }
        let maxCap = (prop("MaxCapacity") as? NSNumber)?.doubleValue ?? 0
        let percent = maxCap > 0 ? cur / maxCap * 100 : cur
        return BatteryInfo(
            percent: min(100, max(0, percent)),
            isCharging: bool("IsCharging"),
            onAC: bool("ExternalConnected"))
    }

    /// Coarse thermal pressure reported by the OS.
    static func thermalState() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:  return "Nominal"
        case .fair:     return "Fair"
        case .serious:  return "Serious"
        case .critical: return "Critical"
        @unknown default: return "—"
        }
    }

    /// Per-core busy ticks (busy, total) for every logical CPU,
    /// sampled from `PROCESSOR_CPU_LOAD_INFO`. Caller diffs two
    /// readings to get per-core utilization.
    static func perCoreTicks() -> [(busy: UInt64, total: UInt64)] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(
            mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
            &count, &info, &infoCount
        ) == KERN_SUCCESS, let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: info),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }

        var out: [(UInt64, UInt64)] = []
        out.reserveCapacity(Int(count))
        for c in 0..<Int(count) {
            let base = c * Int(CPU_STATE_MAX)
            let user = UInt64(info[base + Int(CPU_STATE_USER)])
            let sys = UInt64(info[base + Int(CPU_STATE_SYSTEM)])
            let nice = UInt64(info[base + Int(CPU_STATE_NICE)])
            let idle = UInt64(info[base + Int(CPU_STATE_IDLE)])
            let busy = user + sys + nice
            out.append((busy, busy + idle))
        }
        return out
    }

    /// Classifies logical CPUs in the same order returned by
    /// `host_processor_info`. On the M5 Pro, the IORegistry marks the
    /// ten M-cluster cores as Performance and the five P-cluster cores
    /// as Super cores.
    static func coreCategories(count: Int) -> [CoreCategory] {
        guard count > 0 else { return [] }
        var categories = Array(repeating: CoreCategory.performance,
                               count: count)
        let maxNode = max(count * 2, count + 4)

        for nodeID in 0...maxNode {
            let path = "IODeviceTree:/cpus/cpu\(nodeID)"
            let entry = path.withCString {
                IORegistryEntryFromPath(kIOMainPortDefault, $0)
            }
            guard entry != 0 else { continue }
            defer { IOObjectRelease(entry) }

            guard let logicalID = registryInteger(entry, key: "logical-cpu-id"),
                  logicalID >= 0, logicalID < count,
                  let cluster = registryString(entry, key: "cluster-type")
            else { continue }

            if cluster == "P" {
                categories[logicalID] = .superCore
            } else if cluster == "M" {
                categories[logicalID] = .performance
            }
        }
        return categories
    }

    private static func registryString(_ entry: io_registry_entry_t,
                                       key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else { return nil }
        if let string = value as? String { return string }
        guard let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .controlCharacters)
    }

    private static func registryInteger(_ entry: io_registry_entry_t,
                                        key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        guard let data = value as? Data,
              data.count >= MemoryLayout<UInt32>.size else { return nil }
        return data.withUnsafeBytes { raw in
            Int(UInt32(littleEndian: raw.load(as: UInt32.self)))
        }
    }

    // MARK: - Per-process

    /// One running application's aggregated resource usage. `cpu`
    /// and `memBytes` are summed over the app's entire process tree
    /// (the main process plus every descendant — helpers, renderers,
    /// XPC children reachable by parent-pid), because quitting the
    /// app quits all of those. `cpu` is %-of-one-core (so 250 means
    /// 2.5 cores); `memBytes` is summed `phys_footprint`.
    struct AppStat {
        let pid: pid_t          // the app's main process
        let name: String        // localized app name
        let cpu: Double
        let memBytes: UInt64
    }

    struct ProcStat {
        let pid: pid_t
        let name: String
        let cpu: Double
        let memBytes: UInt64
    }

    /// One raw process. `cpuNs` is *cumulative* user+system CPU
    /// time in nanoseconds — the caller diffs two snapshots to get
    /// %CPU. (kinfo_proc.p_pctcpu, the old BSD-scheduler field, is
    /// not maintained on modern macOS — it reads back as 0 — so we
    /// must compute the rate from rusage time deltas instead.)
    struct RawProc {
        let pid: pid_t
        let ppid: pid_t
        let name: String
        let cpuNs: UInt64
        let memBytes: UInt64
    }

    /// A running application: its main-process pid and display name.
    struct AppInfo {
        let pid: pid_t
        let name: String
    }

    /// Snapshot of open applications — **hard-filtered to `.regular`
    /// activation policy**, i.e. the apps that appear in the Dock /
    /// ⌘-Tab. Menu-bar agents (`.accessory`) and background-only
    /// processes (`.prohibited`) are excluded, so the list is
    /// exactly "the applications you have open".
    ///
    /// **Call on the main thread** — `NSWorkspace.runningApplications`
    /// is not reliable off-main (it can hand back an empty set, which
    /// previously made the APPS list never populate).
    static func runningApps() -> [AppInfo] {
        let selfPid = getpid()
        var out: [AppInfo] = []
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0, pid != selfPid,
                  app.activationPolicy == .regular,
                  let name = app.localizedName?.nilIfEmpty
            else { continue }
            out.append(AppInfo(pid: pid, name: name))
        }
        return out
    }

    /// Attribute every process to the nearest ancestor that is one
    /// of `apps` (walking the parent-pid chain) and fold its CPU +
    /// memory into that app. %CPU per process is the cumulative
    /// `cpuNs` delta against `prevCPUns` over `elapsed` seconds.
    /// Processes with no app ancestor (pure daemons) are omitted.
    /// Pure function; cheap; thread-agnostic.
    static func aggregate(procs: [RawProc],
                          apps: [AppInfo],
                          prevCPUns: [pid_t: UInt64],
                          elapsed: TimeInterval) -> [AppStat] {
        guard !procs.isEmpty, !apps.isEmpty else { return [] }
        let elapsedNs = max(elapsed, 0.001) * 1_000_000_000

        let appName = Dictionary(apps.map { ($0.pid, $0.name) },
                                 uniquingKeysWith: { a, _ in a })
        var ppidOf: [pid_t: pid_t] = [:]
        ppidOf.reserveCapacity(procs.count)
        for p in procs { ppidOf[p.pid] = p.ppid }

        var aggCPU: [pid_t: Double] = [:]
        var aggMem: [pid_t: UInt64] = [:]
        for p in procs {
            // First time we see a pid → no prior sample → 0% (not a
            // spurious spike from treating its lifetime total as a
            // single interval's worth).
            let prev = prevCPUns[p.pid] ?? p.cpuNs
            let deltaNs = p.cpuNs > prev ? p.cpuNs - prev : 0
            let cpuPct = Double(deltaNs) / elapsedNs * 100

            var cur = p.pid
            var hops = 0
            while hops < 32 {
                if appName[cur] != nil {
                    aggCPU[cur, default: 0] += cpuPct
                    aggMem[cur, default: 0] += p.memBytes
                    break
                }
                guard let parent = ppidOf[cur], parent > 1 else { break }
                cur = parent
                hops += 1
            }
        }
        return appName.map { pid, name in
            AppStat(pid: pid, name: name,
                    cpu: aggCPU[pid] ?? 0,
                    memBytes: aggMem[pid] ?? 0)
        }
    }

    /// One process with its parent and live %CPU, for the expandable
    /// breakdown under a dashboard row.
    struct ProcTreeStat: Identifiable, Equatable {
        let pid: pid_t
        let ppid: pid_t
        let name: String
        let cpu: Double
        let memBytes: UInt64
        var id: pid_t { pid }
    }

    /// Every process with %CPU resolved the same way `aggregate` does
    /// it — cumulative `cpuNs` delta over `elapsed`. The dashboard
    /// keeps this keyed by pid so expanding a row is a lookup rather
    /// than another enumeration pass.
    static func processTree(procs: [RawProc],
                            prevCPUns: [pid_t: UInt64],
                            elapsed: TimeInterval) -> [ProcTreeStat] {
        let elapsedNs = max(elapsed, 0.001) * 1_000_000_000
        return procs.map { p in
            let prev = prevCPUns[p.pid] ?? p.cpuNs
            let deltaNs = p.cpuNs > prev ? p.cpuNs - prev : 0
            return ProcTreeStat(pid: p.pid, ppid: p.ppid, name: p.name,
                                cpu: Double(deltaNs) / elapsedNs * 100,
                                memBytes: p.memBytes)
        }
    }

    /// A process's argv, via `sysctl(KERN_PROCARGS2)`. Empty when the
    /// process belongs to another user or has already exited.
    static func processArguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else {
            return []
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }

        var argc: Int32 = 0
        withUnsafeMutableBytes(of: &argc) { dst in
            buffer.withUnsafeBytes { src in
                dst.copyMemory(from: UnsafeRawBufferPointer(
                    rebasing: src.prefix(4)))
            }
        }
        guard argc > 0 else { return [] }

        // Layout: argc, exec path, NUL padding, then argc NUL-terminated
        // arguments (argv[0] first).
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }

        var args: [String] = []
        var current: [CChar] = []
        while index < size, args.count < Int(argc) {
            if buffer[index] == 0 {
                if !current.isEmpty {
                    args.append(String(cString: current + [0]))
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(buffer[index])
            }
            index += 1
        }
        return args
    }

    /// Chromium-family apps (Chrome, Brave, Edge, Electron) name every
    /// child process "<App> Helper", which makes a row of them
    /// indistinguishable. The role is in argv, so read it from there:
    /// a tab is `--type=renderer`, and utilities name their service.
    static func chromiumRole(arguments: [String]) -> String? {
        guard let type = arguments.first(where: { $0.hasPrefix("--type=") })
            .map({ String($0.dropFirst("--type=".count)) })
        else { return nil }

        switch type {
        case "renderer":
            return arguments.contains { $0.hasPrefix("--extension-process") }
                ? "Extension" : "Tab"
        case "gpu-process":
            return "GPU"
        case "utility":
            guard let sub = arguments.first(where: {
                $0.hasPrefix("--utility-sub-type=")
            })?.split(separator: "=").last else { return "Utility" }
            // "network.mojom.NetworkService" → "NetworkService"
            return "Utility · \(sub.split(separator: ".").last.map(String.init) ?? String(sub))"
        case "zygote":
            return "Zygote"
        default:
            return type.capitalized
        }
    }

    /// The script an interpreter is running — what actually identifies a
    /// runaway `python`/`node`/`ruby` child in a shell session.
    static func interpreterScript(arguments: [String], comm: String) -> String? {
        let interpreters = ["python", "python3", "node", "ruby", "perl",
                            "bash", "zsh", "sh", "java", "deno", "bun"]
        let base = (comm as NSString).lastPathComponent
        guard interpreters.contains(where: { base.hasPrefix($0) }) else {
            return nil
        }
        guard let script = arguments.dropFirst().first(where: {
            !$0.hasPrefix("-") && $0.count > 1
        }) else { return nil }
        return (script as NSString).lastPathComponent
    }

    /// Name to show for a process in the expanded breakdown: the
    /// Chromium role, the interpreter's script, or the plain command.
    static func detailedName(pid: pid_t, fallback: String) -> String {
        let args = processArguments(pid)
        guard !args.isEmpty else { return fallback }
        if let role = chromiumRole(arguments: args) { return role }
        if let script = interpreterScript(arguments: args, comm: fallback) {
            return "\(fallback) · \(script)"
        }
        return fallback
    }

    /// Whether a hard restart can actually bring `pid` back: an app has a
    /// bundle to relaunch, a plain process needs a readable binary path.
    /// A child of some other process (a renderer, a shell job) is not
    /// restartable in any meaningful sense, so the control is hidden.
    static func canRestart(_ pid: pid_t) -> Bool {
        if NSRunningApplication(processIdentifier: pid)?.bundleURL != nil {
            return true
        }
        guard let path = executablePath(pid) else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// Processes that are not attributable to a regular app. This
    /// complements the app list by surfacing menu-bar agents, daemons,
    /// language servers, shells, and helper tools that consume CPU/RAM
    /// without appearing in Dock/Command-Tab.
    static func backgroundProcesses(procs: [RawProc],
                                    apps: [AppInfo],
                                    prevCPUns: [pid_t: UInt64],
                                    elapsed: TimeInterval) -> [ProcStat] {
        guard !procs.isEmpty else { return [] }
        let elapsedNs = max(elapsed, 0.001) * 1_000_000_000
        let appPids = Set(apps.map(\.pid))
        let selfPid = getpid()

        var ppidOf: [pid_t: pid_t] = [:]
        ppidOf.reserveCapacity(procs.count)
        for p in procs { ppidOf[p.pid] = p.ppid }

        func isUnderApp(_ pid: pid_t) -> Bool {
            var cur = pid
            var hops = 0
            while hops < 32 {
                if appPids.contains(cur) { return true }
                guard let parent = ppidOf[cur], parent > 1 else { return false }
                cur = parent
                hops += 1
            }
            return false
        }

        return procs.compactMap { p -> ProcStat? in
            guard p.pid != selfPid, !isUnderApp(p.pid) else { return nil }
            let prev = prevCPUns[p.pid] ?? p.cpuNs
            let deltaNs = p.cpuNs > prev ? p.cpuNs - prev : 0
            let cpuPct = Double(deltaNs) / elapsedNs * 100
            guard cpuPct > 0 || p.memBytes > 0 else { return nil }
            return ProcStat(pid: p.pid, name: p.name,
                            cpu: cpuPct, memBytes: p.memBytes)
        }
    }

    /// Enumerate every user-visible process via `sysctl(KERN_PROC_ALL)`
    /// for pid + parent pid, then read each one's cumulative CPU time
    /// and phys_footprint via `proc_pid_rusage`. `proc_pid_rusage`
    /// needs the app to be unsandboxed — the app sandbox returns
    /// EPERM for every process but our own (which is why PerfUsage
    /// disables the sandbox). Safe to call off-main.
    static func rawProcesses() -> [RawProc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > 0 else { return [] }

        // The list races with process churn, so allocate a slack
        // buffer and ask again.
        let stride = MemoryLayout<kinfo_proc>.stride
        let cap = size / stride + 32
        var bufBytes = cap * stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: cap)
        guard sysctl(&mib, UInt32(mib.count),
                     &procs, &bufBytes, nil, 0) == 0
        else { return [] }
        let count = bufBytes / stride

        var out: [RawProc] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let pid = procs[i].kp_proc.p_pid
            if pid <= 1 { continue }
            let ru = rusage(of: pid)
            out.append(RawProc(
                pid: pid,
                ppid: procs[i].kp_eproc.e_ppid,
                name: procName(procs[i].kp_proc.p_comm, fallbackPID: pid),
                cpuNs: ru.cpuNs,
                memBytes: ru.memBytes))
        }
        return out
    }

    private static func procName<T>(_ comm: T,
                                 fallbackPID pid: pid_t) -> String {
        let name = withUnsafeBytes(of: comm) { raw -> String? in
            let bytes = raw.prefix { $0 != 0 }
            guard !bytes.isEmpty else { return nil }
            return String(bytes: bytes, encoding: .utf8)
        }?.nilIfEmpty
        return name ?? "pid \(pid)"
    }

    /// Mach-absolute-time → nanoseconds conversion, queried once.
    /// `proc_pid_rusage`'s ri_user_time / ri_system_time are in
    /// mach time units (NOT nanoseconds, despite the field names) —
    /// on Apple Silicon that's 125/3 ns per unit, so treating them
    /// as ns under-counts CPU by ~42×.
    private static let machTimebase: (numer: UInt64, denom: UInt64) = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (UInt64(tb.numer), UInt64(max(tb.denom, 1)))
    }()


    /// Cumulative user+system CPU time (ns) and phys_footprint
    /// (bytes) for a PID via `proc_pid_rusage`. Returns zeros when
    /// the call fails — which it does for root-owned daemons (not
    /// same-user), but those aren't applications and are filtered
    /// out by the app-attribution step anyway.
    private static func rusage(of pid: pid_t)
        -> (cpuNs: UInt64, memBytes: UInt64) {
        var info = rusage_info_v6()
        let r = withUnsafeMutablePointer(to: &info) { p -> Int32 in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard r == 0 else { return (0, 0) }
        let ticks = info.ri_user_time + info.ri_system_time
        let cpuNs = ticks * machTimebase.numer / machTimebase.denom
        return (cpuNs, info.ri_phys_footprint)
    }

    /// Quit an application by its main-process pid via
    /// `NSRunningApplication.terminate()` — an Apple Event, which
    /// works under the app sandbox for the user's own apps and
    /// also brings down the app's helper/child processes. Returns
    /// false if the pid is no longer a running application.
    /// Force-quits `pid` with no save prompts: `forceTerminate` for an
    /// app (it takes the app's helper processes down with it), SIGKILL
    /// for everything else. This is the quit path the dashboard uses —
    /// the rows exist to deal with something that is already misbehaving,
    /// where a polite SIGTERM the process may ignore is not useful.
    @discardableResult
    static func forceQuit(_ pid: pid_t) -> Bool {
        guard pid > 1, pid != getpid() else { return false }
        if let app = NSRunningApplication(processIdentifier: pid),
           app.forceTerminate() {
            return true
        }
        return kill(pid, SIGKILL) == 0
    }

    /// Hard-reboots a crashed or wedged process: force-quit, wait for the
    /// pid to actually go away, then start it again. Apps relaunch through
    /// LaunchServices; a plain process is re-exec'd from its own binary.
    /// Processes that launchd owns are left for launchd to respawn, which
    /// is what killing them is for.
    @discardableResult
    static func hardRestart(_ pid: pid_t) async -> Bool {
        let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL
        let binary = executablePath(pid)
        guard forceQuit(pid) else { return false }

        for _ in 0..<40 where kill(pid, 0) == 0 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        if let bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            _ = try? await NSWorkspace.shared.openApplication(
                at: bundleURL, configuration: config)
            return true
        }
        guard let binary,
              FileManager.default.isExecutableFile(atPath: binary)
        else { return true }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        try? proc.run()
        return true
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return count > 0 ? String(cString: buffer) : nil
    }

    /// Force-quits every regular (Dock-visible) app except this one,
    /// then relaunches Finder. Finder is force-terminated along with the
    /// rest — `launchpad`/`loginwindow` normally respawn it, but we also
    /// relaunch it explicitly so the desktop/menus come back promptly.
    /// Returns the number of apps signalled. Force-quit (no save
    /// prompts), matching the "quit all, clean slate" intent.
    @discardableResult
    static func quitAllOtherApps() -> Int {
        let me = NSRunningApplication.current
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
                && $0.processIdentifier != me.processIdentifier
        }
        var count = 0
        for app in others where app.forceTerminate() { count += 1 }
        relaunchFinder()
        return count
    }

    /// Relaunches Finder via `open -a Finder` (no-op if already up).
    static func relaunchFinder() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", "Finder"]
        try? proc.run()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
