import SwiftUI
import AppKit

/// A metric column the apps list can show / sort by. Multiple can
/// be active at once. GPU is intentionally absent — macOS exposes
/// GPU utilization only as a single global figure (see the graph),
/// never per-process, so a per-app GPU column would be all "—".
enum ProcMetric: String, CaseIterable, Identifiable {
    case cpu = "CPU", ram = "RAM"
    var id: String { rawValue }
    var columnHeader: String { self == .cpu ? "%CPU" : "MEM" }
}

/// Selectable rolling window for the graph.
enum TimeWindow: String, CaseIterable, Identifiable {
    case m1 = "1m", m5 = "5m", m10 = "10m", m30 = "30m", h1 = "1h", all = "All"
    var id: String { rawValue }
    /// Seconds of history to show; nil = everything since launch.
    var seconds: TimeInterval? {
        switch self {
        case .m1: return 60
        case .m5: return 300
        case .m10: return 600
        case .m30: return 1800
        case .h1: return 3600
        case .all: return nil
        }
    }
}

@MainActor
func scheduleDashboardTimer(interval: TimeInterval,
                            tolerance: TimeInterval,
                            _ action: @MainActor @escaping () -> Void) -> Timer {
    let timer = Timer(timeInterval: interval, repeats: true) { _ in
        MainActor.assumeIsolated { action() }
    }
    timer.tolerance = tolerance
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: .eventTracking)
    return timer
}

func updatedCoreUtilizationTrail(_ trail: [[Double]],
                                 appending sample: [Double]) -> [[Double]] {
    var updated = trail.last?.count == sample.count ? trail : []
    updated.append(sample)
    if updated.count > 10 {
        updated.removeFirst(updated.count - 10)
    }
    return updated
}

/// Rolling system-metrics history, sampled once per second.
@MainActor
final class MetricsStore: ObservableObject {
    /// Retained once per second for the graph — deliberately tiny
    /// (value type, no heap members) so 6h of history stays cheap.
    struct GraphPoint {
        let t: Date
        let cpu: Double, ram: Double, gpu: Double
    }

    /// One open application in the TOP list, with CPU/RAM summed
    /// across its whole process tree. Identifiable on pid so
    /// SwiftUI's diff stays stable as ranks shuffle.
    struct AppRow: Identifiable, Equatable {
        let pid: pid_t            // app's main process
        let name: String          // localized app name
        let cpu: Double            // aggregated % of one core
        let memBytes: UInt64       // aggregated phys_footprint
        var id: pid_t { pid }
    }

    struct ProcessRow: Identifiable, Equatable {
        let pid: pid_t
        let name: String
        let cpu: Double
        let memBytes: UInt64
        var id: pid_t { pid }
    }

    /// Point-in-time readouts for the footer. Only the *latest* is
    /// ever shown, so exactly one is kept alive — no history of
    /// per-core arrays / strings / process rows.
    struct Snapshot {
        let cpu: Double, ram: Double, gpu: Double
        let netRx: Double, netTx: Double      // bytes/sec
        let diskR: Double, diskW: Double      // bytes/sec
        let swap: UInt64                      // bytes
        let thermal: String                   // OS pressure (for tint)
        let tempC: Double?                     // battery °C, nil on desktop
        let battery: SystemStats.BatteryInfo?  // charge/state, nil on desktop
        let load: (Double, Double, Double)    // load avg 1/5/15 min
        let cores: [Double]                   // per-core %, 0…100
        let coreTrail: [[Double]]             // latest 10 one-second samples
        let coreCategories: [CoreCategory]
        let apps: [AppRow]                    // open applications
        let processes: [ProcessRow]           // non-app/background processes
    }

    private struct SlowReadings {
        let gpu: Double
        let disk: (read: UInt64, write: UInt64)
        let swap: UInt64
        let thermal: String
        let tempC: Double?
        let battery: SystemStats.BatteryInfo?
        let load: (Double, Double, Double)
    }

    @Published private(set) var history: [GraphPoint] = []
    @Published private(set) var latest: Snapshot?
    /// Every live process keyed by pid, plus the child lists, so a row
    /// can be expanded into its process tree without re-enumerating.
    @Published private(set) var processIndex: [pid_t: SystemStats.ProcTreeStat] = [:]
    @Published private(set) var childrenOf: [pid_t: [pid_t]] = [:]
    private let cap = 6 * 3600          // ~6h at 1 Hz, bounded memory
    private let trimSlack = 600         // trim in batches, not every tick
    private var timer: Timer?

    // Previous cumulative counters, for rate diffing.
    private var prevCPU: (busy: UInt64, total: UInt64)?
    private var prevNet: (rx: UInt64, tx: UInt64)?
    private var prevDisk: (read: UInt64, write: UInt64)?
    private var prevCores: [(busy: UInt64, total: UInt64)]?
    private var prevTime: Date?
    private var prevDiskTime: Date?
    private var cachedGPU = 0.0
    private var cachedDiskRates = (read: 0.0, write: 0.0)
    private var cachedSwap: UInt64 = 0
    private var cachedThermal = "Nominal"
    private var cachedTempC: Double?
    private var cachedBattery: SystemStats.BatteryInfo?
    private var cachedLoad = (0.0, 0.0, 0.0)
    private var cachedCoreCategories: [CoreCategory] = []
    private var coreUtilizationTrail: [[Double]] = []
    /// Process enumeration is the dominant per-tick cost (~800
    /// proc_pid_rusage syscalls). Run it every fifth tick and reuse
    /// the cached rows in between — the app list updates at ~5 s.
    private var tick = 0
    private var cachedApps: [AppRow] = []
    private var cachedProcesses: [ProcessRow] = []
    /// Per-pid cumulative CPU ns + timestamp from the previous
    /// process fetch, for computing %CPU as a rate.
    private var prevCPUns: [pid_t: UInt64] = [:]
    private var prevProcTime: Date?

    func start() {
        guard timer == nil else { return }
        sample()
        timer = scheduleDashboardTimer(interval: 1, tolerance: 0.15) {
            [weak self] in self?.sample()
        }
    }

    /// Keep the cheap live counters at 1 Hz; cache heavier IORegistry
    /// and process reads on `fetchSlow` to reduce wakeup work.
    private func sample() {
        tick &+= 1
        let fetchSlow = (tick % 5 == 1)    // fetch on the first tick
        DispatchQueue.global(qos: .utility).async {
            let cpuTicks = SystemStats.cpuLoadTicks()
            let r = SystemStats.ramPercent()
            let net = SystemStats.netCounters()
            let cores = SystemStats.perCoreTicks()
            let slow = fetchSlow ? SlowReadings(
                gpu: SystemStats.gpuPercent(),
                disk: SystemStats.diskCounters(),
                swap: SystemStats.swapUsedBytes(),
                thermal: SystemStats.thermalState(),
                tempC: SystemStats.batteryTempC(),
                battery: SystemStats.batteryInfo(),
                load: SystemStats.loadAverage()
            ) : nil
            // Heavy process enumeration off-main; the NSWorkspace
            // app snapshot is taken on the main thread below.
            let rawProcs: [SystemStats.RawProc] = fetchSlow
                ? SystemStats.rawProcesses() : []
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let now = Date()
                let dt = max(now.timeIntervalSince(self.prevTime ?? now), 0.001)

                func rate(_ cur: UInt64, _ prev: UInt64?) -> Double {
                    guard let prev, cur >= prev else { return 0 }
                    return Double(cur - prev) / dt
                }
                let netRx = rate(net.rx, self.prevNet?.rx)
                let netTx = rate(net.tx, self.prevNet?.tx)

                let gpu: Double
                let diskR: Double
                let diskW: Double
                let swap: UInt64
                let thermal: String
                let tempC: Double?
                let battery: SystemStats.BatteryInfo?
                let load: (Double, Double, Double)
                if let slow {
                    let diskDt = max(now.timeIntervalSince(
                        self.prevDiskTime ?? now), 0.001)
                    func slowRate(_ cur: UInt64, _ prev: UInt64?) -> Double {
                        guard let prev, cur >= prev else { return 0 }
                        return Double(cur - prev) / diskDt
                    }
                    gpu = slow.gpu
                    diskR = slowRate(slow.disk.read, self.prevDisk?.read)
                    diskW = slowRate(slow.disk.write, self.prevDisk?.write)
                    swap = slow.swap
                    thermal = slow.thermal
                    tempC = slow.tempC
                    battery = slow.battery
                    load = slow.load
                    self.prevDisk = slow.disk
                    self.prevDiskTime = now
                    self.cachedGPU = gpu
                    self.cachedDiskRates = (read: diskR, write: diskW)
                    self.cachedSwap = swap
                    self.cachedThermal = thermal
                    self.cachedTempC = tempC
                    self.cachedBattery = battery
                    self.cachedLoad = load
                } else {
                    gpu = self.cachedGPU
                    diskR = self.cachedDiskRates.read
                    diskW = self.cachedDiskRates.write
                    swap = self.cachedSwap
                    thermal = self.cachedThermal
                    tempC = self.cachedTempC
                    battery = self.cachedBattery
                    load = self.cachedLoad
                }

                var corePct: [Double] = []
                if let prev = self.prevCores, prev.count == cores.count {
                    for i in 0..<cores.count {
                        let db = Double(cores[i].busy &- prev[i].busy)
                        let dtot = Double(cores[i].total &- prev[i].total)
                        corePct.append(dtot > 0
                            ? min(100, max(0, db / dtot * 100)) : 0)
                    }
                } else {
                    corePct = Array(repeating: 0, count: cores.count)
                }
                if self.cachedCoreCategories.count != cores.count {
                    self.cachedCoreCategories = SystemStats.coreCategories(
                        count: cores.count)
                }
                let coreCategories = self.cachedCoreCategories
                self.coreUtilizationTrail = updatedCoreUtilizationTrail(
                    self.coreUtilizationTrail, appending: corePct)
                let coreTrail = self.coreUtilizationTrail

                var c = 0.0
                if let cur = cpuTicks, let prev = self.prevCPU {
                    let db = Double(cur.busy &- prev.busy)
                    let dtot = Double(cur.total &- prev.total)
                    c = dtot > 0 ? min(100, max(0, db / dtot * 100)) : 0
                }

                // Snapshot running apps on the main thread (NSWorkspace
                // is unreliable off-main), aggregate the off-main
                // process list into them with %CPU from cumulative-
                // time deltas, then the view sorts client-side by the
                // selected metric (CPU/RAM).
                let appRows: [MetricsStore.AppRow]
                let processRows: [MetricsStore.ProcessRow]
                if fetchSlow {
                    let apps = SystemStats.runningApps()
                    let elapsed = self.prevProcTime
                        .map { now.timeIntervalSince($0) } ?? 0
                    appRows = SystemStats.aggregate(
                        procs: rawProcs, apps: apps,
                        prevCPUns: self.prevCPUns, elapsed: elapsed
                    ).map {
                        .init(pid: $0.pid, name: $0.name,
                              cpu: $0.cpu, memBytes: $0.memBytes)
                    }
                    processRows = SystemStats.backgroundProcesses(
                        procs: rawProcs, apps: apps,
                        prevCPUns: self.prevCPUns, elapsed: elapsed
                    ).map {
                        .init(pid: $0.pid, name: $0.name,
                              cpu: $0.cpu, memBytes: $0.memBytes)
                    }
                    let tree = SystemStats.processTree(
                        procs: rawProcs, prevCPUns: self.prevCPUns,
                        elapsed: elapsed)
                    self.processIndex = Dictionary(
                        tree.map { ($0.pid, $0) },
                        uniquingKeysWith: { a, _ in a })
                    var kids: [pid_t: [pid_t]] = [:]
                    for node in tree where node.ppid > 0 {
                        kids[node.ppid, default: []].append(node.pid)
                    }
                    self.childrenOf = kids
                    self.prevCPUns = Dictionary(
                        rawProcs.map { ($0.pid, $0.cpuNs) },
                        uniquingKeysWith: { a, _ in a })
                    self.prevProcTime = now
                    self.cachedApps = appRows
                    self.cachedProcesses = processRows
                } else {
                    appRows = self.cachedApps
                    processRows = self.cachedProcesses
                }

                self.prevCPU = cpuTicks
                self.prevNet = net
                self.prevCores = cores
                self.prevTime = now

                self.history.append(.init(t: now, cpu: c, ram: r, gpu: gpu))
                // Amortized trim: drop a batch occasionally instead of
                // an O(n) shift every single second once full.
                if self.history.count > self.cap + self.trimSlack {
                    self.history.removeFirst(self.history.count - self.cap)
                }
                self.latest = .init(
                    cpu: c, ram: r, gpu: gpu,
                    netRx: netRx, netTx: netTx,
                    diskR: diskR, diskW: diskW,
                    swap: swap, thermal: thermal, tempC: tempC,
                    battery: battery,
                    load: load, cores: corePct,
                    coreTrail: coreTrail,
                    coreCategories: coreCategories, apps: appRows,
                    processes: processRows)
            }
        }
    }
}

@MainActor
final class DashboardModel: ObservableObject {
    let metrics: MetricsStore
    let usage: UsageStore
    let storage: StorageStore
    let caffeinate = CaffeinateGovernor()
    let sessionActivity = OmpSessionActivityStore()

    init() {
        self.metrics = MetricsStore()
        self.usage = UsageStore()
        self.storage = StorageStore()
    }

    func start() {
        metrics.start()
        usage.start()
        storage.start()
        sessionActivity.start(metrics: metrics)
    }
}

enum CaffeinateDurationUnit: String, CaseIterable, Identifiable {
    case seconds
    case minutes
    case hours
    case days
    case noLimit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .seconds: return "Seconds"
        case .minutes: return "Minutes"
        case .hours: return "Hours"
        case .days: return "Days"
        case .noLimit: return "No limit"
        }
    }

    var multiplier: TimeInterval? {
        switch self {
        case .seconds: return 1
        case .minutes: return 60
        case .hours: return 3_600
        case .days: return 86_400
        case .noLimit: return nil
        }
    }
}

enum CaffeinateDurationChoice: Equatable {
    case noLimit
    case timed(TimeInterval)

    var maxDuration: TimeInterval? {
        switch self {
        case .noLimit: return nil
        case .timed(let seconds): return seconds
        }
    }
}

func normalizedCaffeinateSeconds(_ duration: TimeInterval) -> Int? {
    guard duration.isFinite,
          duration >= 1,
          duration <= Double(Int.max / 4)
    else { return nil }
    return Int(ceil(duration))
}

func parseCaffeinateDuration(_ value: String,
                             unit: CaffeinateDurationUnit) -> CaffeinateDurationChoice? {
    guard let multiplier = unit.multiplier else { return .noLimit }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let amount = Double(trimmed), amount.isFinite, amount > 0 else {
        return nil
    }
    let seconds = amount * multiplier
    guard normalizedCaffeinateSeconds(seconds) != nil else { return nil }
    return .timed(seconds)
}

func parsePositiveCaffeinateDurationAmount(_ value: String) -> Int? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let amount = Int(trimmed), amount > 0 else { return nil }
    return amount
}

func parseCaffeinateIntegerDuration(
    _ value: String,
    unit: CaffeinateDurationUnit
) -> CaffeinateDurationChoice? {
    guard unit != .noLimit else { return .noLimit }
    guard let amount = parsePositiveCaffeinateDurationAmount(value) else {
        return nil
    }
    return parseCaffeinateDuration(String(amount), unit: unit)
}

func formatCaffeinateCountdown(_ totalSeconds: Int) -> String {
    let seconds = max(totalSeconds, 0)
    let days = seconds / 86_400
    let hours = (seconds % 86_400) / 3_600
    let minutes = (seconds % 3_600) / 60
    let remainder = seconds % 60
    if days > 0 {
        return String(format: "%dd %02d:%02d:%02d", days, hours, minutes, remainder)
    }
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, remainder)
    }
    return String(format: "%d:%02d", minutes, remainder)
}

/// Side-effect boundary between the toggle's state machine and the real
/// world: how a governor is started, stopped, and detected. The app uses
/// `ScriptGovernorController`; tests inject fakes.
protocol GovernorControlling: AnyObject {
    /// True when a governor process is currently alive.
    func isRunning() -> Bool
    /// Spawns a governor. False when it could not be launched.
    func start(maxDuration: TimeInterval?) -> Bool
    /// Stops every governor process, including ones we didn't spawn.
    func stop()
}

/// The real controller: runs `~/.omp/bin/omp-caffeinate.sh` as a child
/// process and checks/kills it by full-path pgrep/pkill patterns.
final class ScriptGovernorController: GovernorControlling {
    private let scriptPath: String
    /// Full-path pattern; `[.]` keeps pgrep/pkill from matching their own args.
    private let processPattern: String
    private var child: Process?

    init(scriptPath: String? = nil, processPattern: String? = nil) {
        let resolvedScriptPath = scriptPath
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".omp/bin/omp-caffeinate.sh").path
        self.scriptPath = resolvedScriptPath
        self.processPattern = processPattern
            ?? NSRegularExpression.escapedPattern(for: resolvedScriptPath)
    }

    func isRunning() -> Bool {
        Self.runTool("/usr/bin/pgrep", ["-f", processPattern]) == 0
    }

    func start(maxDuration: TimeInterval?) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: scriptPath)
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if let maxDuration {
            guard let seconds = normalizedCaffeinateSeconds(maxDuration) else {
                return false
            }
            var environment = ProcessInfo.processInfo.environment
            environment["OMP_CAFF_MAX_DURATION"] = String(seconds)
            p.environment = environment
        }
        do {
            try p.run()
        } catch {
            return false
        }
        child = p
        return true
    }

    func stop() {
        if let p = child, p.isRunning {
            p.terminate()  // SIGTERM → script trap kills its caffeinate + lock
        }
        child = nil
        // Also covers an instance this app didn't spawn.
        _ = Self.runTool("/usr/bin/pkill", ["-TERM", "-f", processPattern])
    }

    /// Exit status; nonzero just means "no match" for pgrep/pkill.
    private static func runTool(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}

protocol CaffeinateDeadlineStoring: AnyObject {
    var deadline: Date? { get set }
}

final class UserDefaultsCaffeinateDeadlineStore: CaffeinateDeadlineStoring {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard,
         key: String = "perfUsageCaffeinateDeadline") {
        self.defaults = defaults
        self.key = key
    }

    var deadline: Date? {
        get { defaults.object(forKey: key) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }
}

/// Owns the single global omp-caffeinate governor (`~/.omp/bin/omp-caffeinate.sh`).
/// A selected duration is a hard maximum: the script exits at the deadline
/// even if the app is gone, while this object persists/re-arms the same
/// deadline and provides a second stop path while PerfUsage is alive.
@MainActor
final class CaffeinateGovernor: ObservableObject {
    @Published private(set) var isOn: Bool
    @Published private(set) var deadline: Date?
    @Published private(set) var remainingSeconds: Int?

    private let governor: GovernorControlling
    private let deadlineStore: CaffeinateDeadlineStoring
    private let clock: () -> Date
    /// How long to wait before re-checking that a freshly spawned governor
    /// is still alive (it exits instantly when it loses the singleton race).
    private let reconcileDelay: TimeInterval
    private var deadlineTimer: Timer?

    init(governor: GovernorControlling = ScriptGovernorController(),
         deadlineStore: CaffeinateDeadlineStoring = UserDefaultsCaffeinateDeadlineStore(),
         clock: @escaping () -> Date = Date.init,
         reconcileDelay: TimeInterval = 2) {
        self.governor = governor
        self.deadlineStore = deadlineStore
        self.clock = clock
        self.reconcileDelay = reconcileDelay

        let running = governor.isRunning()
        let savedDeadline = deadlineStore.deadline
        let now = clock()
        if running, let savedDeadline {
            if savedDeadline > now {
                isOn = true
                deadline = savedDeadline
                remainingSeconds = Int(ceil(savedDeadline.timeIntervalSince(now)))
            } else {
                governor.stop()
                deadlineStore.deadline = nil
                isOn = false
                deadline = nil
                remainingSeconds = nil
            }
        } else {
            isOn = running
            deadline = nil
            remainingSeconds = nil
            if !running { deadlineStore.deadline = nil }
        }

        if deadline != nil { armDeadlineTimer() }
    }

    deinit {
        deadlineTimer?.invalidate()
    }

    func toggle(maxDuration: TimeInterval? = nil) {
        if isOn { stop() } else { start(maxDuration: maxDuration) }
    }

    func start(maxDuration: TimeInterval? = nil) {
        guard !isOn else { return }

        let durationSeconds: Int?
        if let maxDuration {
            guard let seconds = normalizedCaffeinateSeconds(maxDuration) else {
                return
            }
            durationSeconds = seconds
        } else {
            durationSeconds = nil
        }

        if governor.isRunning() {
            if durationSeconds == nil {
                isOn = true
                clearDeadline()
                return
            }
            governor.stop()
        }

        let normalizedDuration = durationSeconds.map { TimeInterval($0) }
        guard governor.start(maxDuration: normalizedDuration) else { return }
        isOn = true
        setDeadline(seconds: durationSeconds)

        // If the script exits right away (lost the singleton race, broken
        // install), fall back to the truth instead of leaving the toggle lying.
        DispatchQueue.main.asyncAfter(deadline: .now() + reconcileDelay) { [weak self] in
            guard let self = self, self.isOn else { return }
            let running = self.governor.isRunning()
            self.isOn = running
            if !running { self.clearDeadline() }
        }
    }

    func stop() {
        governor.stop()
        isOn = false
        clearDeadline()
    }

    private func setDeadline(seconds: Int?) {
        clearDeadline()
        guard let seconds else { return }
        let value = clock().addingTimeInterval(TimeInterval(seconds))
        deadline = value
        remainingSeconds = seconds
        deadlineStore.deadline = value
        armDeadlineTimer()
    }

    private func armDeadlineTimer() {
        deadlineTimer?.invalidate()
        refreshDeadline()
        guard deadline != nil else { return }
        deadlineTimer = scheduleDashboardTimer(interval: 1, tolerance: 0.1) {
            [weak self] in self?.refreshDeadline()
        }
    }

    private func refreshDeadline() {
        guard let deadline else {
            remainingSeconds = nil
            return
        }
        let remaining = Int(ceil(deadline.timeIntervalSince(clock())))
        if remaining <= 0 {
            stop()
        } else {
            remainingSeconds = remaining
        }
    }

    private func clearDeadline() {
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        deadline = nil
        remainingSeconds = nil
        deadlineStore.deadline = nil
    }
}


func caffeinateSessionStateDescription(isOn: Bool,
                                       holdingWakeLock: Bool,
                                       active: Int,
                                       total: Int) -> String {
    if !isOn {
        return "Caffeinate off · \(active) out of \(total) sessions active"
    }
    if active > 0 {
        return holdingWakeLock
            ? "Caffeinating \(active) out of \(total) sessions"
            : "Starting caffeinate for \(active) out of \(total) sessions"
    }
    if holdingWakeLock {
        return "No sessions active · caffeinate grace hold is active"
    }
    if total > 0 {
        return "No sessions active, waiting for next session to caffeinate"
    }
    return "No sessions open, waiting for next session to caffeinate"
}

func compactCaffeinatePIDText(_ pids: [pid_t]) -> String {
    guard !pids.isEmpty else { return "P—" }
    return "P" + pids.map { String($0) }.joined(separator: ",")
}

@MainActor
final class OmpSessionActivityStore: ObservableObject {
    @Published private(set) var sessionPIDs: [pid_t] = []
    @Published private(set) var activePIDs = Set<pid_t>()
    @Published private(set) var ownedCaffeinatePIDs: [pid_t] = []

    var totalCount: Int { sessionPIDs.count }
    var activeCount: Int { activePIDs.count }
    var isHoldingWakeLock: Bool { !ownedCaffeinatePIDs.isEmpty }

    private weak var metrics: MetricsStore?
    private var timer: Timer?
    private var sampling = false
    private let logMonitor: OmpSessionLogMonitor

    init(logMonitor: OmpSessionLogMonitor = OmpSessionLogMonitor()) {
        self.logMonitor = logMonitor
    }

    func start(metrics: MetricsStore) {
        self.metrics = metrics
        guard timer == nil else { return }
        sample()
        timer = scheduleDashboardTimer(interval: 1, tolerance: 0.1) {
            [weak self] in self?.sample()
        }
    }

    private func sample() {
        guard !sampling, let metrics else { return }
        sampling = true

        let index = metrics.processIndex
        let children = metrics.childrenOf
        let monitor = logMonitor

        DispatchQueue.global(qos: .utility).async {
            let roots = index.values
                .filter { proc in
                    guard proc.name == "omp" else { return false }
                    let argv = SystemStats.processArguments(proc.pid)
                    return !argv.contains {
                        $0.hasPrefix("__omp_worker")
                    }
                }
                .map(\.pid)
                .sorted()

            let active = monitor.activeSessionPIDs(roots)

            let governorPIDs = index.values
                .filter { proc in
                    guard proc.name == "bash" else { return false }
                    return SystemStats.processArguments(proc.pid)
                        .contains { $0.hasSuffix("omp-caffeinate.sh") }
                }
                .map(\.pid)
            let ownedCaffeinates = governorPIDs
                .flatMap { children[$0] ?? [] }
                .filter { index[$0]?.name == "caffeinate" }
                .sorted()

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sessionPIDs = roots
                self.activePIDs = active
                self.ownedCaffeinatePIDs = ownedCaffeinates
                self.sampling = false
            }
        }
    }
}

/// PIDs of every live process named `name`, ascending.
func pidsNamed(_ name: String,
               in procs: some Collection<SystemStats.ProcTreeStat>) -> [pid_t] {
    procs.filter { $0.name == name }.map(\.pid).sorted()
}

/// Open omp sessions: processes whose comm is `omp`, minus the worker
/// daemons — those carry a `__omp_worker` argv marker (comm alone can't
/// tell them apart). Unreadable argv counts as a session, never a daemon.
func countOmpSessions(in procs: [(pid: pid_t, comm: String)],
                      argvOf: (pid_t) -> [String]) -> Int {
    procs.reduce(0) { count, proc in
        guard proc.comm == "omp" else { return count }
        let argv = argvOf(proc.pid)
        return argv.contains { $0.hasPrefix("__omp_worker") } ? count : count + 1
    }
}

func ompSessionsText(_ count: Int) -> String {
    "\(count) open omp session\(count == 1 ? "" : "s")"
}

/// The readout beside the CAFFEINATE OMP switch: exact caffeinate PID(s),
/// then how many omp sessions are open.
func caffeinateStatusText(pids: [pid_t], isOn: Bool, sessions: Int) -> String {
    let pidPart: String
    switch pids.count {
    case 0:
        pidPart = isOn ? "PID waiting…" : "PID —"
    case 1:
        pidPart = "PID \(pids[0])"
    default:
        pidPart = "PIDs \(pids.map { String($0) }.joined(separator: ", "))"
    }
    return "\(pidPart) · \(ompSessionsText(sessions))"
}

/// Polls Claude + Codex usage on a slow 60 s timer, fully off the 1 Hz
/// metrics path so the meter can never jitter the live graph. Transient
/// failures keep the last good per-field value rather than blanking a bar.
@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var usage: UsageSnapshot?
    @Published private(set) var codexFeed: CodexFeedItem?
    @Published private(set) var claudeFeed: CodexFeedItem?
    @Published private(set) var antigravityHistory: [CodexFeedEvent]
    @Published private(set) var statuses = UsageProviderStatuses()
    @Published private(set) var deepSeek: DeepSeekBalance?
    @Published private(set) var deepSeekStatus: UsageFetchStatus = .notFetched
    @Published private(set) var deepSeekSpend = DeepSeekModelSpend()
    @Published private(set) var isRefreshing = false
    private var timer: Timer?
    private static let cacheKey = "usageSnapshotCacheV2"

    /// Seed from the persisted snapshot so the bars show last-known
    /// values on launch instead of blank "—" until the first fetch lands.
    init() {
        deepSeek = Self.loadDeepSeekCache()
        usage = Self.loadCache()
        antigravityHistory = Self.loadAntigravityHistory()
    }

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = scheduleDashboardTimer(interval: 60, tolerance: 5) {
            [weak self] in self?.refresh()
        }
    }

    /// Trigger an immediate fetch (manual refresh button). No-op while
    /// a previous refresh is still in flight, so a double-click can't
    /// fan out two simultaneous Claude requests and trip 429.
    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        let baseline = deepSeek?.baseline
        Task.detached(priority: .utility) {
            async let claude = UsageStats.fetchClaude()   // metadata GET
            async let codex  = UsageStats.fetchCodex()    // metadata GET
            async let codexFeed = UsageStats.fetchCodexFeed() // public RSS
            async let claudeFeed = UsageStats.fetchClaudeFeed() // public RSS
            async let antigravityPageStatus = UsageStats.fetchAntigravityStatus()
            async let antigravity = UsageStats.fetchAntigravity() // metadata placeholder GET
            async let deepSeek = UsageStats.fetchDeepSeek(baseline: baseline)
            async let deepSeekSpend = DeepSeekSpendScanner.shared.scan()
            let c = await claude
            let cx = await codex
            let feed = await codexFeed
            let claudeStatus = await claudeFeed
            let antigravityStatus = await antigravityPageStatus
            let ag = await antigravity
            let ds = await deepSeek
            let dsSpend = await deepSeekSpend
            let snap = UsageSnapshot(claude5h: c.fiveHour,
                                     claudeWeek: c.weekly,
                                     codexPrimary: cx.primary,
                                     codexSecondary: cx.secondary,
                                     codexSparkPrimary: cx.sparkPrimary,
                                     codexSparkSecondary: cx.sparkSecondary,
                                     antigravity5h: ag.gemini5h,
                                     antigravityWeek: ag.geminiWeek,
                                     antigravity3p5h: ag.thirdParty5h,
                                     antigravity3pWeek: ag.thirdPartyWeek)
            let statuses = UsageProviderStatuses(
                claude: c.status,
                codex: cx.status,
                antigravity: ag.status)
            await MainActor.run { [weak self] in
                self?.merge(snap, statuses: statuses,
                            codexFeed: feed, claudeFeed: claudeStatus,
                            antigravityStatus: antigravityStatus,
                            deepSeek: ds.balance,
                            deepSeekStatus: ds.status,
                            deepSeekSpend: dsSpend)
            }
        }
    }

    /// Overwrite only on success: a nil field (fetch failed) keeps the
    /// previously shown value.
    private func merge(_ s: UsageSnapshot,
                       statuses: UsageProviderStatuses,
                       codexFeed: CodexFeedItem?,
                       claudeFeed: CodexFeedItem?,
                       antigravityStatus: [CodexFeedEvent]?,
                       deepSeek: DeepSeekBalance?,
                       deepSeekStatus: UsageFetchStatus,
                       deepSeekSpend: DeepSeekModelSpend) {
        let prev = usage.map(Self.markStale)
        let merged = Self.markStale(UsageSnapshot(
            claude5h: s.claude5h ?? prev?.claude5h,
            claudeWeek: s.claudeWeek ?? prev?.claudeWeek,
            codexPrimary: s.codexPrimary ?? prev?.codexPrimary,
            codexSecondary: s.codexSecondary ?? prev?.codexSecondary,
            codexSparkPrimary: s.codexSparkPrimary ?? prev?.codexSparkPrimary,
            codexSparkSecondary: s.codexSparkSecondary ?? prev?.codexSparkSecondary,
            antigravity5h: s.antigravity5h ?? prev?.antigravity5h,
            antigravityWeek: s.antigravityWeek ?? prev?.antigravityWeek,
            antigravity3p5h: s.antigravity3p5h ?? prev?.antigravity3p5h,
            antigravity3pWeek: s.antigravity3pWeek ?? prev?.antigravity3pWeek))
        usage = merged
        self.statuses = statuses
        if let codexFeed { self.codexFeed = codexFeed }
        if let claudeFeed { self.claudeFeed = claudeFeed }
        if let antigravityStatus {
            antigravityHistory = antigravityStatus
            Self.saveAntigravityHistory(antigravityStatus)
        }
        self.deepSeekStatus = deepSeekStatus
        self.deepSeekSpend = deepSeekSpend
        if let deepSeek {
            self.deepSeek = deepSeek
            Self.saveDeepSeekCache(deepSeek)
        }
        isRefreshing = false
        Self.saveCache(merged)
    }

    private static let deepSeekCacheKey = "deepSeekBalanceCacheV1"
    private static func loadDeepSeekCache() -> DeepSeekBalance? {
        guard let data = UserDefaults.standard.data(forKey: deepSeekCacheKey)
        else { return nil }
        return try? JSONDecoder().decode(DeepSeekBalance.self, from: data)
    }
    private static func saveDeepSeekCache(_ b: DeepSeekBalance) {
        guard let data = try? JSONEncoder().encode(b) else { return }
        UserDefaults.standard.set(data, forKey: deepSeekCacheKey)
    }

    private static func loadCache() -> UsageSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(UsageSnapshot.self, from: data)
        else { return nil }
        return markStale(snapshot)
    }
    private static func saveCache(_ s: UsageSnapshot) {
        guard let data = try? JSONEncoder().encode(s) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey)
    }

    private static let antigravityHistoryKey = "antigravityStatusHistoryV4"
    private static func loadAntigravityHistory() -> [CodexFeedEvent] {
        guard let data = UserDefaults.standard.data(forKey: antigravityHistoryKey),
              let history = try? JSONDecoder().decode([CodexFeedEvent].self, from: data)
        else { return [] }
        return history
    }
    private static func saveAntigravityHistory(_ history: [CodexFeedEvent]) {
        guard let data = try? JSONEncoder().encode(history) else { return }
        UserDefaults.standard.set(data, forKey: antigravityHistoryKey)
    }

    private static func markStale(_ s: UsageSnapshot) -> UsageSnapshot {
        UsageSnapshot(
            claude5h: markStale(s.claude5h),
            claudeWeek: markStale(s.claudeWeek),
            codexPrimary: markStale(s.codexPrimary),
            codexSecondary: markStale(s.codexSecondary),
            codexSparkPrimary: markStale(s.codexSparkPrimary),
            codexSparkSecondary: markStale(s.codexSparkSecondary),
            antigravity5h: markStale(s.antigravity5h),
            antigravityWeek: markStale(s.antigravityWeek),
            antigravity3p5h: markStale(s.antigravity3p5h),
            antigravity3pWeek: markStale(s.antigravity3pWeek))
    }

    private static func markStale(_ w: UsageWindow?) -> UsageWindow? {
        guard let w else { return nil }
        guard let resetsAt = w.resetsAt, resetsAt <= Date(), !w.stale else {
            return w
        }
        return UsageWindow(usedPercent: w.usedPercent,
                           resetsAt: w.resetsAt,
                           stale: true,
                           fetchedAt: w.fetchedAt,
                           windowSeconds: w.windowSeconds)
    }
}

/// Polls boot-volume capacity + the top-5 largest folders on a slow
/// 60 s timer, off the main thread — folder scanning touches the
/// filesystem repeatedly and must never block the 1 Hz metrics path.
@MainActor
final class StorageStore: ObservableObject {
    @Published private(set) var capacity: SystemStats.VolumeCapacity?
    @Published private(set) var top: [SystemStats.StorageEntry] = []
    @Published private(set) var isRefreshing = false
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = scheduleDashboardTimer(interval: 60, tolerance: 5) {
            [weak self] in self?.refresh()
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task.detached(priority: .utility) {
            let (capacity, top) = SystemStats.storageBreakdown()
            await MainActor.run { [weak self] in
                self?.capacity = capacity
                self?.top = top
                self?.isRefreshing = false
            }
        }
    }
}

/// bytes/sec → "1.2 MB/s" style string.
private func fmtRate(_ bps: Double) -> String {
    let v = max(bps, 0)
    if v >= 1_000_000 { return String(format: "%.1f MB/s", v / 1_048_576) }
    if v >= 1_000 { return String(format: "%.0f KB/s", v / 1024) }
    return String(format: "%.0f B/s", v)
}

/// bytes → "0.4 GB" / "512 MB" style string.
private func fmtBytes(_ b: UInt64) -> String {
    let v = Double(b)
    if v >= 1_073_741_824 { return String(format: "%.1f GB", v / 1_073_741_824) }
    if v >= 1_048_576 { return String(format: "%.0f MB", v / 1_048_576) }
    return String(format: "%.0f KB", v / 1024)
}

/// bytes → "494.38 GB" style string, decimal (powers of 1000). Used
/// only for storage/volume capacity, matching how `df -H`, Disk
/// Utility, and System Settings ▸ Storage report capacity — unlike
/// `fmtBytes` (binary, matches Activity Monitor's memory columns).
private func fmtBytesDecimal(_ b: UInt64) -> String {
    let v = Double(b)
    if v >= 1_000_000_000 { return String(format: "%.2f GB", v / 1_000_000_000) }
    if v >= 1_000_000 { return String(format: "%.0f MB", v / 1_000_000) }
    return String(format: "%.0f KB", v / 1000)
}

/// Which edge or corner of the window a `ResizeHandle` controls.
/// The eight values map to the standard resize affordances on any
/// resizable window.
private enum ResizeEdge {
    case top, bottom, left, right
    case topLeft, topRight, bottomLeft, bottomRight
}

/// A thin NSView pinned to one edge or corner that drives a manual
/// window-resize loop on mouse-drag and shows the matching cursor on
/// hover. Borderless windows don't get system resize affordances; this
/// provides all eight (4 edges + 4 corners). The opposite edge/corner
/// stays pinned so the grab point follows the cursor exactly.
private struct ResizeHandle: NSViewRepresentable {
    let edge: ResizeEdge
    func makeNSView(context: Context) -> NSView { V(edge: edge) }
    func updateNSView(_ v: NSView, context: Context) {}

    final class V: NSView {
        let edge: ResizeEdge
        init(edge: ResizeEdge) {
            self.edge = edge
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

        // Stop `isMovableByWindowBackground` from claiming the click —
        // it would otherwise start a window-drag instead of a resize.
        override var mouseDownCanMoveWindow: Bool { false }

        /// Reinstall the tracking area on every layout. `cursorUpdate`
        /// is more reliable than `addCursorRect` inside an
        /// NSHostingView (SwiftUI may skip `resetCursorRects`).
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach { removeTrackingArea($0) }
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.activeAlways, .inVisibleRect,
                          .cursorUpdate, .mouseEnteredAndExited],
                owner: self, userInfo: nil))
        }
        override func cursorUpdate(with event: NSEvent) { cursor.set() }
        override func mouseEntered(with event: NSEvent) { cursor.set() }
        // No mouseExited: let the system route to whatever sits
        // beneath rather than slamming the arrow cursor on top of
        // SwiftUI cursors (e.g. button pointers).

        private var cursor: NSCursor {
            switch edge {
            case .top, .bottom:          return .resizeUpDown
            case .left, .right:          return .resizeLeftRight
            case .topLeft, .bottomRight: return Self.nwseCursor
            case .topRight, .bottomLeft: return Self.neswCursor
            }
        }
        /// Diagonal cursors aren't public AppKit API. Try the private
        /// selector that every system app (Finder, Preview, …) uses;
        /// fall back to an SF Symbol-derived cursor, then crosshair.
        private static let nwseCursor = diagonalCursor(
            selector: "_windowResizeNorthWestSouthEastCursor",
            symbol: "arrow.up.left.and.arrow.down.right")
        private static let neswCursor = diagonalCursor(
            selector: "_windowResizeNorthEastSouthWestCursor",
            symbol: "arrow.up.right.and.arrow.down.left")
        private static func diagonalCursor(selector sel: String,
                                           symbol: String) -> NSCursor {
            let s = NSSelectorFromString(sel)
            if NSCursor.responds(to: s),
               let c = NSCursor.perform(s)?.takeUnretainedValue() as? NSCursor {
                return c
            }
            if let base = NSImage(systemSymbolName: symbol,
                                  accessibilityDescription: "Resize") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 14,
                                                     weight: .bold)
                let img = base.withSymbolConfiguration(cfg) ?? base
                img.isTemplate = true
                return NSCursor(image: img,
                                hotSpot: NSPoint(x: img.size.width / 2,
                                                 y: img.size.height / 2))
            }
            return .crosshair
        }

        override func mouseDown(with e: NSEvent) {
            guard let w = window else { return }
            let startFrame = w.frame
            let startMouse = NSEvent.mouseLocation
            let minS = w.minSize
            // Which sides stay pinned during this drag — i.e. the
            // *opposite* edges/corner of the one the user grabbed.
            let pinRight  = edge == .left   || edge == .topLeft    || edge == .bottomLeft
            let pinLeft   = edge == .right  || edge == .topRight   || edge == .bottomRight
            let pinBottom = edge == .top    || edge == .topLeft    || edge == .topRight
            let pinTop    = edge == .bottom || edge == .bottomLeft || edge == .bottomRight
            w.trackEvents(matching: [.leftMouseDragged, .leftMouseUp],
                          timeout: .greatestFiniteMagnitude,
                          mode: .eventTracking) { event, stop in
                guard let event else { stop.pointee = true; return }
                if event.type == .leftMouseUp { stop.pointee = true; return }
                let now = NSEvent.mouseLocation
                let dx = now.x - startMouse.x
                let dy = now.y - startMouse.y
                var f = startFrame
                if pinRight {
                    let newW = max(minS.width, startFrame.width - dx)
                    f.origin.x = startFrame.maxX - newW
                    f.size.width = newW
                } else if pinLeft {
                    f.size.width = max(minS.width, startFrame.width + dx)
                }
                if pinTop {
                    let newH = max(minS.height, startFrame.height - dy)
                    f.origin.y = startFrame.maxY - newH
                    f.size.height = newH
                } else if pinBottom {
                    f.size.height = max(minS.height, startFrame.height + dy)
                }
                w.setFrame(f, display: true)
            }
        }
    }
}

/// A broom/brush glyph, since SF Symbols has no broom. Traced from
/// Lucide's `brush-cleaning` icon (24×24, stroke-based); arcs are
/// simplified to corners, which is invisible at icon sizes.
struct BroomShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * s, y: rect.minY + y * s)
        }
        var path = Path()
        // Bristle head (closed).
        path.move(to: p(19, 14))
        path.addLine(to: p(5, 14))
        path.addLine(to: p(3.03, 20.77))
        path.addLine(to: p(4, 22))
        path.addLine(to: p(20, 22))
        path.addLine(to: p(20.97, 20.77))
        path.closeSubpath()
        // Handle + collar (open).
        path.move(to: p(19, 14))
        path.addLine(to: p(20, 13)); path.addLine(to: p(20, 12))
        path.addLine(to: p(18, 10)); path.addLine(to: p(15, 10))
        path.addLine(to: p(14, 9));  path.addLine(to: p(14, 4))
        path.addLine(to: p(10, 4));  path.addLine(to: p(10, 9))
        path.addLine(to: p(9, 10));  path.addLine(to: p(6, 10))
        path.addLine(to: p(4, 12));  path.addLine(to: p(4, 13))
        path.addLine(to: p(5, 14))
        // Two bristle strands.
        path.move(to: p(16, 22)); path.addLine(to: p(15, 18))
        path.move(to: p(8, 22));  path.addLine(to: p(9, 18))
        return path
    }
}

/// Button style shared by every control in the overlay so clickable
/// things are obviously clickable: a subtle highlight + pointing-hand
/// cursor on hover, and a slight scale/darken "press" on click.
struct HoverButtonStyle: ButtonStyle {
    var shape: AnyShape = AnyShape(Capsule())
    func makeBody(configuration: Configuration) -> some View {
        HoverButtonBody(configuration: configuration, shape: shape)
    }
}

private struct HoverButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let shape: AnyShape
    @State private var hovering = false
    var body: some View {
        configuration.label
            .background(hovering ? AnyShapeStyle(Color.primary.opacity(0.14))
                                 : AnyShapeStyle(.clear), in: shape)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(.easeOut(duration: 0.10), value: hovering)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .contentShape(shape)
            .onHover { h in
                hovering = h
                if h { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
    }
}

/// Hover affordance for tap-gesture controls that aren't `Button`s
/// (rows, chips): same highlight + pointing-hand cursor.
private struct HoverHighlight: ViewModifier {
    var shape: AnyShape = AnyShape(RoundedRectangle(cornerRadius: 5))
    var opacity: Double = 0.10
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(hovering ? AnyShapeStyle(Color.primary.opacity(opacity))
                                 : AnyShapeStyle(.clear), in: shape)
            .animation(.easeOut(duration: 0.10), value: hovering)
            .onHover { h in
                hovering = h
                if h { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
    }
}

extension View {
    func hoverHighlight<S: Shape>(_ shape: S = RoundedRectangle(cornerRadius: 5),
                                  opacity: Double = 0.10) -> some View {
        modifier(HoverHighlight(shape: AnyShape(shape), opacity: opacity))
    }
}

private extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: opacity)
    }
}

private struct OverlayTheme {
    let panel: Color
    let ink: Color
    let border: Color
    let selected: Color

    static func github(for scheme: ColorScheme) -> OverlayTheme {
        if scheme == .dark {
            return OverlayTheme(
                panel: Color(hex: 0x22272e),       // GitHub dark dimmed
                ink: Color(hex: 0xadbac7),
                border: Color(hex: 0x444c56),
                selected: Color(hex: 0x444c56, opacity: 0.45))
        }
        return OverlayTheme(
            panel: Color(hex: 0xffffff),       // GitHub light
            ink: Color(hex: 0x1f2328),
            border: Color(hex: 0xd0d7de),
            selected: Color(hex: 0xd8dee4, opacity: 0.70))
    }
}

private struct SessionActivityPill: View {
    let active: Int
    let total: Int
    let ink: Color

    private var fraction: CGFloat {
        guard total > 0 else { return 0 }
        return CGFloat(min(max(active, 0), total)) / CGFloat(total)
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(ink.opacity(0.14))
                    Capsule()
                        .fill(active > 0 ? Color.green : ink.opacity(0.28))
                        .frame(width: geo.size.width * fraction)
                }
            }
            Text("\(active)/\(total)")
                .font(.system(size: 7, weight: .bold, design: .monospaced))
                .foregroundStyle(ink)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(width: 38, height: 14)
        .animation(.easeOut(duration: 0.25), value: active)
        .animation(.easeOut(duration: 0.25), value: total)
        .accessibilityLabel("Active omp sessions")
        .accessibilityValue(Text("\(active) out of \(total)"))
    }
}

struct MenuBarDashboardView: View {
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @ObservedObject private var dashboard: DashboardModel
    @ObservedObject private var store: MetricsStore
    @ObservedObject private var usage: UsageStore
    @ObservedObject private var storage: StorageStore
    @ObservedObject private var caffeinate: CaffeinateGovernor
    @ObservedObject private var sessionActivity: OmpSessionActivityStore
    @State private var pendingQuitAll = false
    @State private var pendingQuit: pid_t?
    @State private var pendingProcessQuit: pid_t?
    @State private var pendingRestart: pid_t?
    @State private var pendingProcessRestart: pid_t?
    /// At most one row is expanded at a time, across both sections.
    @State private var expandedRow: RowKey?
    @State private var hoveredRow: RowKey?
    @State private var drilldownMetric: DrilldownMetric = .cpu
    @StateObject private var netRates = NetworkRates()
    @State private var frozenRows: [MetricsStore.AppRow]?
    @State private var frozenProcessRows: [MetricsStore.ProcessRow]?
    @State private var lastQuitAll: String?
    @State private var caffeinateDurationUnitsExpanded = false
    @State private var caffeinateDurationAmountText: String
    @FocusState private var caffeinateDurationAmountFocused: Bool
    @AppStorage("perfUsageUseDimmedDarkTheme") private var useDimmedDarkTheme = false
    @AppStorage("perfUsageCaffeinateDurationAmount")
    private var caffeinateDurationAmount = 1
    @AppStorage("perfUsageCaffeinateDurationUnit")
    private var caffeinateDurationUnit: CaffeinateDurationUnit = .noLimit

    let onQuitApp: () -> Void

    private static let storageColors: [Color] = [
        .blue, .purple, .pink, .teal, .indigo
    ]
    private let metricColWidth: CGFloat = 52
    /// Width of the trailing restart + quit buttons (23pt each, 6pt gap),
    /// so the header columns line up with the values below them.
    private let metricTrailingControlsWidth: CGFloat = 52
    private var orderedMetrics: [ProcMetric] { ProcMetric.allCases }
    private var latest: MetricsStore.Snapshot? { store.latest }
    private var displayScheme: ColorScheme {
        useDimmedDarkTheme ? .dark : .light
    }
    private var theme: OverlayTheme { .github(for: displayScheme) }
    private var ink: Color { theme.ink }
    private var cpuDetail: String? {
        guard let cpu = latest?.cpu else { return nil }
        let cores = Double(ProcessInfo.processInfo.processorCount)
        return String(format: "%.1f / %.0f core capacity",
                      cpu / 100 * cores, cores)
    }
    private var ramDetail: String? {
        guard let ram = latest?.ram else { return nil }
        let total = ProcessInfo.processInfo.physicalMemory
        let used = UInt64(Double(total) * min(max(ram, 0), 100) / 100)
        return "\(fmtBytes(used)) / \(fmtBytes(total))"
    }
    private var gpuDetail: String? {
        guard let gpu = latest?.gpu else { return nil }
        return "\(Int(gpu.rounded())) / 100 load"
    }

    init(dashboard: DashboardModel,
         onQuitApp: @escaping () -> Void) {
        _dashboard = ObservedObject(wrappedValue: dashboard)
        _store = ObservedObject(wrappedValue: dashboard.metrics)
        _usage = ObservedObject(wrappedValue: dashboard.usage)
        _storage = ObservedObject(wrappedValue: dashboard.storage)
        _caffeinate = ObservedObject(wrappedValue: dashboard.caffeinate)
        _sessionActivity = ObservedObject(
            wrappedValue: dashboard.sessionActivity)
        let defaults = UserDefaults.standard
        let amountKey = "perfUsageCaffeinateDurationAmount"
        let savedAmount = defaults.object(forKey: amountKey) == nil
            ? 1
            : defaults.integer(forKey: amountKey)
        _caffeinateDurationAmountText = State(
            initialValue: String(savedAmount))
        self.onQuitApp = onQuitApp
    }

    /// Identifies an expandable row. Apps and processes can share a
    /// pid-space position, so the section is part of the key.
    enum RowKey: Hashable {
        case app(pid_t)
        case process(pid_t)

        var pid: pid_t {
            switch self {
            case .app(let pid), .process(let pid): return pid
            }
        }
    }

    /// Expanding a row collapses whatever was open, and the network
    /// sampler only runs while something is expanded.
    private func toggleExpanded(_ key: RowKey) {
        expandedRow = (expandedRow == key) ? nil : key
        if expandedRow == nil { netRates.stop() } else { netRates.start() }
    }

    private func drilldown(for key: RowKey) -> some View {
        ProcessDrilldownView(rootPid: key.pid,
                             index: store.processIndex,
                             childrenOf: store.childrenOf,
                             rates: netRates.rates,
                             ink: ink,
                             metric: $drilldownMetric)
    }

    /// Hover/expansion highlight behind a row, so the whole line reads
    /// as one clickable bar.
    private func rowBackground(_ key: RowKey) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(ink.opacity(expandedRow == key ? 0.12
                              : (hoveredRow == key ? 0.07 : 0)))
    }

    /// Pid awaiting a force-quit or restart confirmation, if any; the
    /// row list is frozen while one is pending so it can't reshuffle
    /// under the cursor.
    private var appRowFocus: pid_t? { pendingQuit ?? pendingRestart }
    private var processRowFocus: pid_t? {
        pendingProcessQuit ?? pendingProcessRestart
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                header
                Divider().overlay(ink.opacity(0.12))
                vitalsSection
                systemSection
                Divider().overlay(ink.opacity(0.12))
                usageSection
                Divider().overlay(ink.opacity(0.12))
                topAppsSection
                Divider().overlay(ink.opacity(0.12))
                topProcessesSection
                Divider().overlay(ink.opacity(0.12))
                actionFooter
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .frame(width: 410, alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.panel)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .foregroundStyle(ink)
        .environment(\.colorScheme, displayScheme)
        .onAppear { dashboard.start() }
        .onChange(of: appRowFocus) { _, new in
            frozenRows = (new == nil) ? nil : displayedTopRows()
        }
        .onChange(of: processRowFocus) { _, new in
            frozenProcessRows = (new == nil) ? nil : displayedTopProcessRows()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.blue)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text("PerfUsage")
                    .font(.system(size: 13, weight: .semibold))
                Text("Menu bar monitor")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            topStorageReadout
            Button {
                useDimmedDarkTheme.toggle()
            } label: {
                Image(systemName: useDimmedDarkTheme
                      ? "sun.max.fill" : "moon.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: 26, height: 26)
                    .background(ink.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
            .help(useDimmedDarkTheme
                  ? "Use GitHub Light"
                  : "Use GitHub Dark Dimmed")
            .accessibilityLabel(useDimmedDarkTheme
                                ? "Use GitHub Light"
                                : "Use GitHub Dark Dimmed")
            Button(action: onQuitApp) {
                actionLabel("Quit", systemImage: "power", tint: .red)
            }
            .buttonStyle(HoverButtonStyle())
            .help("Quit PerfUsage")
        }
    }

    private var topStorageReadout: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(storage.capacity.map {
                "\(fmtBytesDecimal($0.freeBytes)) free"
            } ?? "Storage —")
                .font(.system(size: 9, design: .rounded).weight(.semibold))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            StorageSegmentedBar(capacity: storage.capacity,
                                top: storage.top,
                                colors: Self.storageColors,
                                ink: ink)
                .frame(width: 86)
        }
        .frame(width: 96, alignment: .trailing)
        .help(storage.capacity.map {
            "\(fmtBytesDecimal($0.usedBytes)) of \(fmtBytesDecimal($0.totalBytes)) used"
        } ?? "Storage warming up")
    }

    private var vitalsSection: some View {
        HStack(spacing: 10) {
            menuReadout("CPU", latest?.cpu, cpuDetail, .blue)
            menuReadout("RAM", latest?.ram, ramDetail, .green)
            menuReadout("GPU", latest?.gpu,
                        gpuDetail,
                        Color(red: 0.80, green: 0.05, blue: 0.32))
        }
    }

    private var storageSection: some View {
        let cap = storage.capacity
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                sectionTitle("STORAGE")
                Spacer(minLength: 0)
                Text(cap.map {
                    "\(fmtBytesDecimal($0.freeBytes)) free"
                } ?? "—")
                    .font(.system(size: 10, design: .rounded).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            StorageSegmentedBar(capacity: cap, top: storage.top,
                                colors: Self.storageColors, ink: ink)
            HStack(spacing: 6) {
                Text(cap.map {
                    "\(fmtBytesDecimal($0.usedBytes)) of \(fmtBytesDecimal($0.totalBytes)) used"
                } ?? "Warming up…")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 0)
                if storage.isRefreshing {
                    ProgressView().controlSize(.mini)
                }
            }
            if !storage.top.isEmpty {
                VStack(spacing: 3) {
                    ForEach(Array(storage.top.enumerated()),
                            id: \.element.id) { i, entry in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Self.storageColors[i % Self.storageColors.count])
                                .frame(width: 6, height: 6)
                            Text(entry.name)
                                .font(.system(size: 10, design: .rounded))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(fmtBytesDecimal(entry.bytes))
                                .font(.system(size: 10, design: .rounded).weight(.semibold))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
    }

    /// Every live `/usr/bin/caffeinate`, not just the one this toggle owns.
    /// `processIndex` is the dashboard's existing all-process snapshot.
    private var caffeinatePIDs: [pid_t] {
        pidsNamed("caffeinate", in: store.processIndex.values)
    }

    private var ompSessionCount: Int { sessionActivity.totalCount }
    private var activeSessionCount: Int { sessionActivity.activeCount }
    private var isHoldingWakeLock: Bool {
        sessionActivity.isHoldingWakeLock
    }

    private var sessionText: String {
        ompSessionsText(ompSessionCount)
    }

    private var caffeinatePIDText: String {
        caffeinateStatusText(pids: caffeinatePIDs,
                             isOn: caffeinate.isOn,
                             sessions: ompSessionCount)
    }

    private var caffeinateSessionDescription: String {
        caffeinateSessionStateDescription(
            isOn: caffeinate.isOn,
            holdingWakeLock: isHoldingWakeLock,
            active: activeSessionCount,
            total: ompSessionCount)
    }

    private var caffeinateButtonTitle: String {
        let base = "CAFFEINATE"
        if let remaining = caffeinate.remainingSeconds {
            return "\(base) · \(formatCaffeinateCountdown(remaining))"
        }
        if caffeinateDurationUnit != .noLimit {
            return "\(base) · HARD"
        }
        return base
    }

    private var caffeinateStateColor: Color {
        if isHoldingWakeLock { return .green }
        return caffeinate.isOn ? .orange : ink.opacity(0.55)
    }

    private var caffeinatePIDLabel: some View {
        Text(compactCaffeinatePIDText(caffeinatePIDs))
            .font(.system(size: 7, weight: .medium, design: .monospaced))
            .foregroundStyle(caffeinatePIDs.isEmpty ? Color.secondary : ink)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(minWidth: 16, maxWidth: 30, alignment: .leading)
            .help(caffeinatePIDText)
            .accessibilityLabel("Caffeinate process IDs")
            .accessibilityValue(Text(caffeinatePIDs.isEmpty
                                     ? "None"
                                     : caffeinatePIDs.map { String($0) }
                                        .joined(separator: ", ")))
    }

    private var caffeinateDurationChoice: CaffeinateDurationChoice? {
        parseCaffeinateIntegerDuration(
            caffeinateDurationAmountText,
            unit: caffeinateDurationUnit)
    }

    private var caffeinateDurationHelp: String {
        if caffeinate.isOn {
            return "Duration edits apply to the next start; stop and start Caffeinate OMP to apply them."
        }
        return "Sets the hard maximum for the next start; the governor stops at that deadline even if omp is still active."
    }

    private var caffeinateDurationAmountIsValid: Bool {
        caffeinateDurationChoice != nil
    }

    private var caffeinateDurationAmountHelp: String {
        if !caffeinateDurationAmountIsValid {
            return "Enter a positive whole number within the supported \(caffeinateDurationUnit.label.lowercased()) range. Caffeinate will not start until this value is valid. \(caffeinateDurationHelp)"
        }
        return "Press Return to save this amount. \(caffeinateDurationHelp)"
    }

    private var caffeinateDurationAmountAccessibilityValue: String {
        let value = caffeinateDurationAmountText.isEmpty
            ? "Empty"
            : caffeinateDurationAmountText
        return caffeinateDurationAmountIsValid
            ? value
            : "\(value), invalid"
    }

    private func commitCaffeinateDurationAmount() {
        guard let amount = parsePositiveCaffeinateDurationAmount(
            caffeinateDurationAmountText),
              parseCaffeinateIntegerDuration(
                String(amount), unit: caffeinateDurationUnit) != nil
        else { return }

        caffeinateDurationAmount = amount
        caffeinateDurationAmountText = String(amount)
        caffeinateDurationAmountFocused = false
    }

    private var caffeinateDurationDisclosureAnimation: Animation? {
        accessibilityReduceMotion ? nil : .easeOut(duration: 0.12)
    }

    private var caffeinateDurationDisclosureTransition: AnyTransition {
        accessibilityReduceMotion
            ? .identity
            : .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
    }

    private var caffeinateDurationUnitDisclosure: some View {
        HStack(spacing: 2) {
            ForEach(CaffeinateDurationUnit.allCases) { unit in
                Button {
                    caffeinateDurationUnit = unit
                    caffeinateDurationUnitsExpanded = false
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 7, weight: .bold))
                            .opacity(unit == caffeinateDurationUnit ? 1 : 0)
                            .frame(width: 8)
                        Text(unit.label)
                            .font(.system(size: 8.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(ink)
                    .padding(.horizontal, 4)
                    .frame(height: 24)
                    .background {
                        RoundedRectangle(cornerRadius: 4,
                                         style: .continuous)
                            .fill(unit == caffeinateDurationUnit
                                  ? theme.selected
                                  : theme.panel)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 4,
                                         style: .continuous)
                            .stroke(unit == caffeinateDurationUnit
                                    ? ink.opacity(0.35)
                                    : theme.border,
                                    lineWidth: 1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: true)
                .accessibilityLabel(unit.label)
                .accessibilityValue(
                    unit == caffeinateDurationUnit
                        ? "Selected"
                        : "Not selected")
                .accessibilityHint(
                    "Selects \(unit.label) and collapses the unit choices. \(caffeinateDurationHelp)")
                .help("\(unit.label). \(caffeinateDurationHelp)")
            }
        }
        .padding(1)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(theme.panel)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(theme.border, lineWidth: 1)
        }
    }

    private var caffeinateDurationRow: some View {
        HStack(spacing: 3) {
            if caffeinateDurationUnit != .noLimit {
                TextField("Amount", text: $caffeinateDurationAmountText)
                    .textFieldStyle(.plain)
                    .controlSize(.small)
                    .font(.system(size: 10, weight: .semibold,
                                  design: .monospaced))
                    .foregroundStyle(ink)
                    .tint(ink)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 5)
                    .frame(width: 54, height: 20)
                    .background {
                        RoundedRectangle(cornerRadius: 5,
                                         style: .continuous)
                            .fill(theme.panel)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 5,
                                         style: .continuous)
                            .stroke(
                                caffeinateDurationAmountIsValid
                                    ? (caffeinateDurationAmountFocused
                                       ? ink.opacity(0.75)
                                       : theme.border)
                                    : Color.red,
                                lineWidth:
                                    caffeinateDurationAmountFocused
                                    || !caffeinateDurationAmountIsValid
                                        ? 1.5
                                        : 1)
                    }
                    .focused($caffeinateDurationAmountFocused)
                    .onSubmit(commitCaffeinateDurationAmount)
                    .onChange(of: caffeinateDurationAmount) { _, amount in
                        guard !caffeinateDurationAmountFocused else { return }
                        caffeinateDurationAmountText = String(amount)
                    }
                    .accessibilityLabel("Caffeinate duration value")
                    .accessibilityValue(
                        caffeinateDurationAmountAccessibilityValue)
                    .accessibilityHint(caffeinateDurationAmountHelp)
                    .help(caffeinateDurationAmountHelp)
            }

            Button {
                caffeinateDurationUnitsExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(caffeinateDurationUnit.label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(ink.opacity(0.70))
                        .rotationEffect(.degrees(
                            caffeinateDurationUnitsExpanded ? 180 : 0))
                }
                .padding(.horizontal, 6)
                .frame(width: 86, height: 20)
                .background {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(caffeinateDurationUnitsExpanded
                              ? theme.selected
                              : theme.panel)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(caffeinateDurationUnitsExpanded
                                ? ink.opacity(0.35)
                                : theme.border,
                                lineWidth: 1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: true)
            .accessibilityLabel("Caffeinate duration unit")
            .accessibilityValue(
                "\(caffeinateDurationUnit.label), "
                + (caffeinateDurationUnitsExpanded
                   ? "expanded"
                   : "collapsed"))
            .accessibilityHint(
                "\(caffeinateDurationUnitsExpanded ? "Collapses" : "Expands") the duration unit choices. \(caffeinateDurationHelp)")
            .help(
                "\(caffeinateDurationUnitsExpanded ? "Hide" : "Show") duration units. \(caffeinateDurationHelp)")
        }
        .fixedSize(horizontal: true, vertical: true)
        .help(caffeinateDurationHelp)
    }

    private var caffeinatePillHelp: String {
        if !caffeinate.isOn && caffeinateDurationChoice == nil {
            return "\(caffeinateSessionDescription). \(caffeinateDurationAmountHelp)"
        }
        return "\(caffeinateSessionDescription). Click to \(caffeinate.isOn ? "stop" : "start")."
    }

    private var caffeinatePill: some View {
        Button {
            if caffeinate.isOn {
                caffeinate.stop()
            } else if let choice = caffeinateDurationChoice {
                if caffeinateDurationUnit != .noLimit {
                    commitCaffeinateDurationAmount()
                }
                caffeinate.start(maxDuration: choice.maxDuration)
            }
        } label: {
            HStack(spacing: 2) {
                Circle()
                    .fill(caffeinateStateColor)
                    .frame(width: 4, height: 4)
                Text(caffeinateButtonTitle)
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(caffeinateStateColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
            .background(Capsule().fill(caffeinateStateColor.opacity(0.10)))
            .fixedSize(horizontal: true, vertical: true)
        }
        .fixedSize(horizontal: true, vertical: true)
        .layoutPriority(3)
        .buttonStyle(HoverButtonStyle())
        .accessibilityLabel("Caffeinate OMP")
        .accessibilityValue(
            Text("\(caffeinateSessionDescription). \(caffeinateButtonTitle)"))
        .accessibilityHint(caffeinatePillHelp)
        .help(caffeinatePillHelp)
    }

    private var caffeinatePanel: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 2) {
                caffeinatePill
                SessionActivityPill(active: activeSessionCount,
                                    total: ompSessionCount,
                                    ink: ink)
                Rectangle()
                    .fill(ink.opacity(0.16))
                    .frame(width: 1, height: 12)
                if caffeinate.isOn {
                    caffeinatePIDLabel
                }
                caffeinateDurationRow
            }
            if caffeinateDurationUnitsExpanded {
                caffeinateDurationUnitDisclosure
                    .transition(caffeinateDurationDisclosureTransition)
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 1)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(ink.opacity(0.035))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(ink.opacity(0.16), lineWidth: 1)
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
        .animation(caffeinateDurationDisclosureAnimation,
                   value: caffeinateDurationUnitsExpanded)
        .help("\(caffeinateSessionDescription). \(caffeinateDurationHelp)")
    }

    private var usageSection: some View {
        let u = usage.usage
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button { usage.refresh() } label: {
                    HStack(spacing: 2) {
                        sectionTitle("AGENT USAGE")
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 7, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 9, height: 14)
                            .rotationEffect(.degrees(usage.isRefreshing ? 360 : 0))
                            .animation(usage.isRefreshing
                                       ? .linear(duration: 0.9)
                                            .repeatForever(autoreverses: false)
                                       : .default,
                                       value: usage.isRefreshing)
                    }
                    .fixedSize(horizontal: true, vertical: true)
                }
                .buttonStyle(HoverButtonStyle(
                    shape: AnyShape(RoundedRectangle(cornerRadius: 4))))
                .disabled(usage.isRefreshing)
                .help("Refresh usage limits")
                caffeinatePanel
                Spacer(minLength: 0)
            }
            .padding(.bottom, 6)
            providerPanel("Anthropic") {
                UsageLimitRow(name: "Claude",
                              windows: [
                                .init(tag: "5h", window: u?.claude5h),
                                .init(tag: "wk", window: u?.claudeWeek),
                              ],
                              status: usage.statuses.claude,
                              history: usage.claudeFeed?.history ?? [],
                              ink: ink,
                              panel: theme.panel)
            }
            Divider().overlay(ink.opacity(0.10))
            providerPanel("OpenAI") {
                UsageLimitRow(name: "Codex",
                              windows: codexWindows(primary: u?.codexPrimary,
                                                    secondary: u?.codexSecondary),
                              status: usage.statuses.codex,
                              history: usage.codexFeed?.history ?? [],
                              ink: ink,
                              panel: theme.panel)
                UsageLimitRow(name: "Spark",
                              windows: codexWindows(primary: u?.codexSparkPrimary,
                                                    secondary: u?.codexSparkSecondary),
                              status: usage.statuses.codex,
                              history: [],
                              ink: ink,
                              panel: theme.panel)
            }
            Divider().overlay(ink.opacity(0.10))
            Divider().overlay(ink.opacity(0.10))
            providerPanel("DeepSeek") {
                DeepSeekBalanceRow(balance: usage.deepSeek,
                                   status: usage.deepSeekStatus,
                                   spend: usage.deepSeekSpend,
                                   ink: ink)
            }
            Divider().overlay(ink.opacity(0.10))
            providerPanel("Google") {
                UsageLimitRow(name: "Antigravity",
                              windows: [
                                .init(tag: "5h", window: u?.antigravity5h),
                                .init(tag: "wk", window: u?.antigravityWeek),
                              ],
                              status: usage.statuses.antigravity,
                              history: usage.antigravityHistory,
                              ink: ink,
                              panel: theme.panel)
                UsageLimitRow(name: "Antigravity 3P",
                              windows: [
                                .init(tag: "5h", window: u?.antigravity3p5h),
                                .init(tag: "wk", window: u?.antigravity3pWeek),
                              ],
                              status: usage.statuses.antigravity,
                              history: [],
                              ink: ink,
                              panel: theme.panel)
            }
        }
    }

    private func providerPanel<Content: View>(
        _ name: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name.uppercased())
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 3) {
                content()
            }
            .padding(.leading, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 1)
    }

    private func codexWindows(primary: UsageWindow?, secondary: UsageWindow?)
        -> [UsageLimitDisplayWindow] {
        func sortPriority(_ tag: String) -> Int {
            if tag == "5h" { return 0 }
            if tag == "wk" { return 1 }
            return 2
        }
        let windows = [primary, secondary].compactMap { $0 }.map {
            UsageLimitDisplayWindow(tag: $0.windowLabel ?? "limit", window: $0)
        }.sorted {
            if $0.tag != $1.tag { return sortPriority($0.tag) < sortPriority($1.tag) }
            return $0.tag < $1.tag
        }
        return windows.isEmpty
            ? [UsageLimitDisplayWindow(tag: "wk", window: nil)]
            : windows
    }

    private var topAppsSection: some View {
        let rows = displayedTopRows()
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                sectionTitle("TOP APPS")
                Spacer()
                ForEach(orderedMetrics) { m in
                    Text(m.columnHeader)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: metricColWidth, alignment: .trailing)
                }
                Spacer().frame(width: metricTrailingControlsWidth)
            }
            if rows.isEmpty {
                Text("Warming up…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 2)
            } else {
                ForEach(rows) { row in
                    appRow(row)
                }
            }
        }
    }

    private var topProcessesSection: some View {
        let rows = displayedTopProcessRows()
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                sectionTitle("TOP PROCESSES")
                Spacer()
                ForEach(orderedMetrics) { m in
                    Text(m.columnHeader)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: metricColWidth, alignment: .trailing)
                }
                Spacer().frame(width: metricTrailingControlsWidth)
            }
            if rows.isEmpty {
                Text("Warming up…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 2)
            } else {
                ForEach(rows) { row in
                    processRow(row)
                }
            }
        }
    }

    private var systemSection: some View {
        let s = latest
        let load = s?.load ?? (0, 0, 0)
        let cores = s?.cores ?? []
        let coreTrail = s?.coreTrail ?? []
        let coreCategories = s?.coreCategories ?? []
        let activeCoreCount = cores.filter { $0 >= 1 }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("CORES")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Text(cores.isEmpty
                             ? "Warming"
                             : "\(activeCoreCount) / \(cores.count) active")
                            .font(.system(size: 8, design: .rounded)
                                .weight(.semibold))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .frame(width: 154)
                    CoreTopologyMapView(coreUtilizations: cores,
                                        trailingCoreUtilizations: coreTrail,
                                        coreCategories: coreCategories)
                        .frame(width: 154, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 8,
                                                    style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8,
                                             style: .continuous)
                                .strokeBorder(ink.opacity(0.10), lineWidth: 1)
                        }
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        menuStat("NET", "↓\(fmtRate(s?.netRx ?? 0)) ↑\(fmtRate(s?.netTx ?? 0))")
                        menuStat("DISK", "R \(fmtRate(s?.diskR ?? 0)) W \(fmtRate(s?.diskW ?? 0))")
                    }
                    HStack(spacing: 6) {
                        menuStat("SWAP", fmtBytes(s?.swap ?? 0))
                        menuStat("TEMP",
                                 s?.tempC.map { String(format: "%.1f°C", $0) }
                                    ?? s?.thermal ?? "—",
                                 tint: thermalTint(s?.thermal))
                    }
                    HStack(spacing: 6) {
                        menuStat("LOAD",
                                 String(format: "%.2f %.2f %.2f",
                                        load.0, load.1, load.2))
                        batteryStat(s?.battery)
                    }
                }
            }
        }
    }

    private var actionFooter: some View {
        quitAllControl
    }

    private func menuReadout(_ label: String, _ value: Double?,
                             _ detail: String?,
                             _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(value.map { "\(Int($0.rounded()))%" } ?? "—")
                .font(.system(size: 20, design: .rounded).weight(.bold))
                .monospacedDigit()
            Text(detail ?? "—")
                .font(.system(size: 10, design: .rounded).weight(.semibold))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private func displayedTopRows() -> [MetricsStore.AppRow] {
        if let frozenRows { return frozenRows }
        let all = latest?.apps ?? []
        guard !all.isEmpty else { return [] }
        return Array(all.sorted { a, b in
            abs(a.cpu - b.cpu) > 0.5
                ? a.cpu > b.cpu
                : a.memBytes > b.memBytes
        }.prefix(6))
    }

    private func displayedTopProcessRows() -> [MetricsStore.ProcessRow] {
        if let frozenProcessRows { return frozenProcessRows }
        let all = latest?.processes ?? []
        guard !all.isEmpty else { return [] }
        return Array(all.sorted { a, b in
            abs(a.cpu - b.cpu) > 0.5
                ? a.cpu > b.cpu
                : a.memBytes > b.memBytes
        }.prefix(6))
    }

    private func appRow(_ p: MetricsStore.AppRow) -> some View {
        let key = RowKey.app(p.pid)
        return VStack(alignment: .leading, spacing: 2) {
            Button { toggleExpanded(key) } label: {
                appRowBar(p)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(rowBackground(key))
            .onHover { hovering in
                if hovering { hoveredRow = key }
                else if hoveredRow == key { hoveredRow = nil }
            }
            if expandedRow == key { drilldown(for: key) }
        }
        .animation(.easeInOut(duration: 0.15), value: expandedRow)
    }

    private func appRowBar(_ p: MetricsStore.AppRow) -> some View {
        HStack(spacing: 6) {
            Image(systemName: expandedRow == .app(p.pid)
                  ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.tertiary)
                .frame(width: 8)
            Text(p.name)
                .font(.system(size: 11, design: .rounded))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(pendingQuit == p.pid
                                 ? AnyShapeStyle(.secondary)
                                 : AnyShapeStyle(.primary))
            Spacer(minLength: 4)
            if pendingQuit == p.pid {
                confirmBar("Force quit?", action: "Force Quit", tint: .red) {
                    SystemStats.forceQuit(p.pid)
                    pendingQuit = nil
                } cancel: {
                    pendingQuit = nil
                }
            } else if pendingRestart == p.pid {
                confirmBar("Hard restart?", action: "Restart",
                           tint: .orange) {
                    let pid = p.pid
                    pendingRestart = nil
                    Task { await SystemStats.hardRestart(pid) }
                } cancel: {
                    pendingRestart = nil
                }
            } else {
                ForEach(orderedMetrics) { m in
                    Text(metricValue(p, m))
                        .font(.system(size: 11, design: .rounded)
                            .monospacedDigit())
                        .foregroundStyle(metricTint(p, m))
                        .frame(width: metricColWidth, alignment: .trailing)
                }
                restartButton(name: p.name) { requestRestart(p.pid) }
                quitButton(name: p.name) { requestQuit(p.pid) }
            }
        }
        .frame(height: 24)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.12), value: pendingQuit)
        .animation(.easeInOut(duration: 0.12), value: pendingRestart)
    }

    /// Force-quit control: the row's red ✕. Force-quit is the point —
    /// these rows exist for apps that are already stuck.
    private func quitButton(name: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.red.opacity(0.8))
                .padding(4)
        }
        .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
        .help("Force quit \(name)")
    }

    /// Hard-restart control: kill it and bring it straight back.
    private func restartButton(name: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange.opacity(0.85))
                .padding(4)
        }
        .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
        .help("Hard restart \(name)")
    }

    /// Shared confirm strip that replaces a row's metrics while a
    /// destructive action is pending.
    private func confirmBar(_ prompt: String, action: String, tint: Color,
                            confirm: @escaping () -> Void,
                            cancel: @escaping () -> Void) -> some View {
        Group {
            Text(prompt)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Button(action: confirm) {
                Text(action)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4)
                    .background(tint, in: Capsule())
            }
            .buttonStyle(HoverButtonStyle())
            Button(action: cancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
            .help("Cancel")
        }
    }

    private func metricValue(_ p: MetricsStore.AppRow,
                             _ m: ProcMetric) -> String {
        switch m {
        case .cpu: return String(format: "%.0f%%", p.cpu)
        case .ram: return fmtBytes(p.memBytes)
        }
    }

    private func metricValue(_ p: MetricsStore.ProcessRow,
                             _ m: ProcMetric) -> String {
        switch m {
        case .cpu: return String(format: "%.0f%%", p.cpu)
        case .ram: return fmtBytes(p.memBytes)
        }
    }

    private func metricTint(_ p: MetricsStore.AppRow,
                            _ m: ProcMetric) -> Color {
        switch m {
        case .cpu:
            return p.cpu > 150 ? .orange
                 : (p.cpu > 60 ? .yellow : .secondary)
        case .ram:
            let mb = Double(p.memBytes) / 1_048_576
            return mb > 2048 ? .orange
                 : (mb > 512 ? .yellow : .secondary)
        }
    }

    private func metricTint(_ p: MetricsStore.ProcessRow,
                            _ m: ProcMetric) -> Color {
        switch m {
        case .cpu:
            return p.cpu > 150 ? .orange
                 : (p.cpu > 60 ? .yellow : .secondary)
        case .ram:
            let mb = Double(p.memBytes) / 1_048_576
            return mb > 2048 ? .orange
                 : (mb > 512 ? .yellow : .secondary)
        }
    }

    private func requestQuit(_ pid: pid_t) {
        pendingQuit = pid
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if pendingQuit == pid { pendingQuit = nil }
        }
    }

    private func requestRestart(_ pid: pid_t) {
        pendingRestart = pid
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if pendingRestart == pid { pendingRestart = nil }
        }
    }

    private func processRow(_ p: MetricsStore.ProcessRow) -> some View {
        let key = RowKey.process(p.pid)
        return VStack(alignment: .leading, spacing: 2) {
            Button { toggleExpanded(key) } label: {
                processRowBar(p)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(rowBackground(key))
            .onHover { hovering in
                if hovering { hoveredRow = key }
                else if hoveredRow == key { hoveredRow = nil }
            }
            if expandedRow == key { drilldown(for: key) }
        }
        .animation(.easeInOut(duration: 0.15), value: expandedRow)
    }

    private func processRowBar(_ p: MetricsStore.ProcessRow) -> some View {
        HStack(spacing: 6) {
            Image(systemName: expandedRow == .process(p.pid)
                  ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.tertiary)
                .frame(width: 8)
            VStack(alignment: .leading, spacing: 0) {
                Text(p.name)
                    .font(.system(size: 11, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(pendingProcessQuit == p.pid
                                     ? AnyShapeStyle(.secondary)
                                     : AnyShapeStyle(.primary))
                Text("pid \(p.pid)")
                    .font(.system(size: 8, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Spacer(minLength: 4)
            if pendingProcessQuit == p.pid {
                confirmBar("Force quit?", action: "Force Quit", tint: .red) {
                    SystemStats.forceQuit(p.pid)
                    pendingProcessQuit = nil
                } cancel: {
                    pendingProcessQuit = nil
                }
            } else if pendingProcessRestart == p.pid {
                confirmBar("Hard restart?", action: "Restart",
                           tint: .orange) {
                    let pid = p.pid
                    pendingProcessRestart = nil
                    Task { await SystemStats.hardRestart(pid) }
                } cancel: {
                    pendingProcessRestart = nil
                }
            } else {
                ForEach(orderedMetrics) { m in
                    Text(metricValue(p, m))
                        .font(.system(size: 11, design: .rounded)
                            .monospacedDigit())
                        .foregroundStyle(metricTint(p, m))
                        .frame(width: metricColWidth, alignment: .trailing)
                }
                restartButton(name: p.name) { requestProcessRestart(p.pid) }
                quitButton(name: p.name) { requestProcessQuit(p.pid) }
            }
        }
        .frame(height: 28)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.12), value: pendingProcessQuit)
        .animation(.easeInOut(duration: 0.12), value: pendingProcessRestart)
    }

    private func requestProcessQuit(_ pid: pid_t) {
        pendingProcessQuit = pid
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if pendingProcessQuit == pid { pendingProcessQuit = nil }
        }
    }

    private func requestProcessRestart(_ pid: pid_t) {
        pendingProcessRestart = pid
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if pendingProcessRestart == pid { pendingProcessRestart = nil }
        }
    }

    private func menuStat(_ label: String, _ value: String,
                          tint: Color = .primary) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12.5, design: .rounded).weight(.semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func batteryStat(
        _ b: SystemStats.BatteryInfo?) -> some View {
        HStack(spacing: 3) {
            Text("BAT")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.secondary)
            if let b {
                BatteryBar(percent: b.percent,
                           charging: b.isCharging, ink: ink)
                Text("\(Int(b.percent.rounded()))%")
                    .font(.system(size: 12.5, design: .rounded).weight(.semibold))
                    .monospacedDigit()
            } else {
                Text("—")
                    .font(.system(size: 12.5, design: .rounded).weight(.semibold))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func thermalTint(_ s: String?) -> Color {
        switch s {
        case "Fair":     return .yellow
        case "Serious":  return .orange
        case "Critical": return .red
        default:         return .primary
        }
    }

    @ViewBuilder private var quitAllControl: some View {
        if let done = lastQuitAll {
            Text(done)
                .font(.system(size: 12, design: .rounded).weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(ink.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 8,
                                                 style: .continuous))
        } else if pendingQuitAll {
            Button { confirmQuitAll() } label: {
                fullWidthQuitAllLabel("Confirm Quit All",
                                      fill: .red,
                                      foreground: .white.opacity(0.92))
            }
            .buttonStyle(HoverButtonStyle(
                shape: AnyShape(RoundedRectangle(cornerRadius: 8,
                                                 style: .continuous))))
            .help("Click to force-quit every other app")
        } else {
            Button { requestQuitAll() } label: {
                fullWidthQuitAllLabel("Quit All",
                                      fill: ink.opacity(0.10),
                                      foreground: .red)
            }
            .buttonStyle(HoverButtonStyle(
                shape: AnyShape(RoundedRectangle(cornerRadius: 8,
                                                 style: .continuous))))
            .help("Force-quit every app except PerfUsage, then relaunch Finder")
        }
    }

    private func fullWidthQuitAllLabel(_ text: String,
                                       fill: Color,
                                       foreground: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "power")
                .font(.system(size: 12, weight: .semibold))
            Text(text)
                .font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, minHeight: 36)
        .background(fill, in: RoundedRectangle(cornerRadius: 8,
                                               style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 8,
                                       style: .continuous))
    }

    private func actionLabel(_ text: String, systemImage: String,
                             tint: Color = .primary) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(ink.opacity(0.12), in: Capsule())
        .contentShape(Capsule())
    }

    private func requestQuitAll() {
        pendingQuitAll = true
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if pendingQuitAll { pendingQuitAll = false }
        }
    }

    private func confirmQuitAll() {
        pendingQuitAll = false
        Task {
            let n = await Task.detached(priority: .userInitiated) {
                SystemStats.quitAllOtherApps()
            }.value
            lastQuitAll = "Quit \(n) app\(n == 1 ? "" : "s")"
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            lastQuitAll = nil
        }
    }
}

private struct UsageLimitDisplayWindow {
    let tag: String
    let window: UsageWindow?
}

private struct ServiceStatusCard: View {
    let service: String
    let feed: CodexFeedItem
    let ink: Color

    private var isIssue: Bool {
        let text = "\(feed.title) \(feed.summary)".lowercased()
        return ["issue", "incident", "error", "outage", "degraded",
                "investigating", "monitoring", "identified", "disruption"]
            .contains { text.contains($0) }
            && !["resolved", "recovered", "restored"].contains {
                text.contains($0)
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: isIssue ? "exclamationmark.triangle" : "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isIssue ? .orange : .green)
                    Text(isIssue ? "We're currently experiencing issues" : "\(service) is operational")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("LIVE RSS")
                    .font(.system(size: 8, design: .rounded).weight(.bold))
                    .foregroundStyle(.secondary)
            }
            Divider().overlay(ink.opacity(0.10))
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(isIssue ? Color.orange : Color.green)
                    .frame(width: 7, height: 7)
                    .padding(.top, 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text(feed.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(2)
                    if !feed.summary.isEmpty {
                        Text(feed.summary)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 5) {
                        Text(isIssue ? "Monitoring" : "Operational")
                        Text("·")
                        Text(feed.publishedAt.map { ageText($0) } ?? "Recently updated")
                    }
                    .font(.system(size: 9, design: .rounded))
                    .foregroundStyle(.secondary)
                }
            }
            ServiceHistoryBars(events: feed.history, ink: ink)
        }
        .padding(10)
        .background(ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ink.opacity(0.10)))
        .help(feed.link?.absoluteString ?? "OpenAI status RSS")
    }

    private func ageText(_ date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "Updated just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "Updated \(minutes)m ago" }
        return "Updated \(minutes / 60)h ago"
    }
}

private struct ServiceHistoryBars: View {
    let events: [CodexFeedEvent]
    let ink: Color
    private let dayCount = 90

    private var days: [Date] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return (0..<dayCount).compactMap {
            calendar.date(byAdding: .day, value: $0 - dayCount + 1, to: today)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("90 days ago")
                Spacer()
                Text("Recent status history")
                Spacer()
                Text("Today")
            }
            .font(.system(size: 8.5, design: .rounded))
            .foregroundStyle(.secondary)
            HStack(spacing: 2) {
                ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                    let dayEvents = events(for: day)
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(color(for: dayEvents))
                        .frame(maxWidth: .infinity, minHeight: 12, maxHeight: 16)
                        .help(helpText(for: day, events: dayEvents))
                }
            }
        }
    }

    private func events(for day: Date) -> [CodexFeedEvent] {
        let calendar = Calendar.current
        return events.filter {
            guard let date = $0.publishedAt else { return false }
            return calendar.isDate(date, inSameDayAs: day)
        }
    }

    private func color(for events: [CodexFeedEvent]) -> Color {
        guard let event = events.first else { return .green.opacity(0.78) }
        let text = "\(event.title) \(event.summary)".lowercased()
        if text.contains("operational") || text.contains("no active incidents") {
            return .green.opacity(0.78)
        }
        if text.contains("resolved") || text.contains("recovered") { return .yellow }
        if text.contains("outage") || text.contains("error") || text.contains("incident") {
            return .red.opacity(0.84)
        }
        return .orange.opacity(0.9)
    }

    private func helpText(for day: Date, events: [CodexFeedEvent]) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        guard !events.isEmpty else { return "\(formatter.string(from: day))\nNo incident recorded" }
        return events.map { "\(formatter.string(from: day)): \($0.title)\n\($0.summary)" }
            .joined(separator: "\n\n")
    }
}

private extension UsageWindow {
    var windowLabel: String? {
        guard let windowSeconds, windowSeconds > 0 else { return nil }
        let seconds = Int(windowSeconds.rounded())
        if seconds == 7 * 86_400 { return "wk" }
        if seconds.isMultiple(of: 86_400) { return "\(seconds / 86_400)d" }
        if seconds.isMultiple(of: 3_600) { return "\(seconds / 3_600)h" }
        return nil
    }
}

private struct ServiceHistoryChips: View {
    let events: [CodexFeedEvent]
    let ink: Color
    let panel: Color
    @State private var selectedFeedDay: Date?
    @State private var hoveredFeedDay: Date?
    @State private var popoverHovered = false
    @State private var dismissTask: Task<Void, Never>?
    private let dayCount = 7

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                let matches = events.filter {
                    guard let date = $0.publishedAt else { return false }
                    return Calendar.current.isDate(date, inSameDayAs: day)
                }
                if matches.isEmpty {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(color(for: matches))
                        .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16)
                } else {
                    Button {
                        toggleSelection(for: day)
                    } label: {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(color(for: matches))
                            .overlay {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .strokeBorder(
                                        ink.opacity(selectedFeedDay == day ? 0.42
                                            : (hoveredFeedDay == day ? 0.18 : 0)),
                                        lineWidth: selectedFeedDay == day ? 1.5 : 1
                                    )
                            }
                            .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16)
                    }
                    .buttonStyle(HoverButtonStyle(
                        shape: AnyShape(RoundedRectangle(cornerRadius: 1.5))))
                    .frame(maxWidth: .infinity)
                    .onHover { hovering in
                        if hovering {
                            hoveredFeedDay = day
                            if selectedFeedDay == day { cancelDismiss() }
                        } else {
                            if hoveredFeedDay == day { hoveredFeedDay = nil }
                            if selectedFeedDay == day { scheduleDismiss() }
                        }
                    }
                    .popover(isPresented: Binding(
                        get: { selectedFeedDay == day },
                        set: { presented in
                            if !presented, selectedFeedDay == day {
                                dismissSelection()
                            }
                        })) {
                            ScrollView {
                                Text(helpText(for: day, events: matches))
                                    .font(.system(size: 10))
                                    .foregroundStyle(ink)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(8)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 320)
                            .frame(maxHeight: 360)
                            .background(panel)
                            .presentationBackground(panel)
                            .onHover { hovering in
                                guard selectedFeedDay == day else { return }
                                popoverHovered = hovering
                                hovering ? cancelDismiss() : scheduleDismiss()
                            }
                        }
                    .accessibilityLabel(helpText(for: day, events: matches))
                    .accessibilityValue(
                        selectedFeedDay == day ? "Details shown" : "Details hidden")
                    .accessibilityHint(
                        selectedFeedDay == day
                            ? "Click to dismiss feed details"
                            : "Click to show feed details")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel("Recent service status history")
        .onDisappear { cancelDismiss() }
    }

    private func toggleSelection(for day: Date) {
        cancelDismiss()
        popoverHovered = false
        selectedFeedDay = selectedFeedDay == day ? nil : day
    }

    private func dismissSelection() {
        cancelDismiss()
        selectedFeedDay = nil
        popoverHovered = false
    }

    private func cancelDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled,
                  selectedFeedDay != nil,
                  hoveredFeedDay != selectedFeedDay,
                  !popoverHovered else { return }
            selectedFeedDay = nil
            popoverHovered = false
            dismissTask = nil
        }
    }

    private var days: [Date] {
        let today = Calendar.current.startOfDay(for: Date())
        return (0..<dayCount).compactMap {
            Calendar.current.date(byAdding: .day, value: $0 - dayCount + 1,
                                  to: today)
        }
    }

    private func color(for events: [CodexFeedEvent]) -> Color {
        guard let event = events.first else { return .green.opacity(0.8) }
        let text = "\(event.title) \(event.summary)".lowercased()
        if text.contains("operational") || text.contains("no active incidents") {
            return .green.opacity(0.8)
        }
        if text.contains("resolved") || text.contains("recovered") { return .yellow }
        if text.contains("outage") || text.contains("error") || text.contains("incident") {
            return .red.opacity(0.85)
        }
        return .orange
    }

    private func helpText(for day: Date, events: [CodexFeedEvent]) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        guard !events.isEmpty else {
            return "\(formatter.string(from: day))\nNo incident recorded"
        }
        return events.map { event in
            "\(formatter.string(from: day))\n\(event.title)\n\(event.summary)"
        }.joined(separator: "\n\n")
    }
}

/// Since 2026-08-16 DeepSeek bills peak hours at double the off-peak
/// rate. Peak is 01:00-04:00 and 06:00-10:00 UTC; everything else is
/// off-peak, at half. Rates are USD per 1M tokens.
private enum DeepSeekRates {
    /// Peak windows as UTC hour ranges, start inclusive, end exclusive.
    private static let peakHours = [1..<4, 6..<10]

    struct Model: Identifiable {
        let name: String
        /// Peak prices; off-peak is exactly half of each.
        let cacheHit: Double
        let cacheMiss: Double
        let output: Double
        var id: String { name }
        var isFlash: Bool { name == "Flash" }
    }

    static let models = [
        Model(name: "Flash", cacheHit: 0.014, cacheMiss: 0.44, output: 1.32),
        Model(name: "Pro", cacheHit: 0.044, cacheMiss: 1.32, output: 3.96),
    ]

    private static var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    static func isPeak(_ date: Date) -> Bool {
        let hour = utc.component(.hour, from: date)
        return peakHours.contains { $0.contains(hour) }
    }

    /// The next hour boundary where the rate flips, so the panel can say
    /// how long the current price holds.
    static func nextChange(after date: Date) -> Date? {
        let cal = utc
        let peak = isPeak(date)
        guard let hourStart = cal.dateInterval(of: .hour, for: date)?.start
        else { return nil }
        for step in 1...24 {
            guard let candidate = cal.date(byAdding: .hour,
                                           value: step,
                                           to: hourStart)
            else { return nil }
            if isPeak(candidate) != peak { return candidate }
        }
        return nil
    }

}

/// The one bar every provider row draws: a capsule track of fixed
/// height, a gradient fill for what is left, and its label centered on
/// top. `tail` optionally tints the spent remainder — DeepSeek splits it
/// by model — so a new provider can reuse the geometry as-is.
struct UsageMeterBar: View {
    struct Segment: Identifiable {
        let id: String
        let weight: Double
        let color: Color
    }

    /// Share of the track that is still available, 0…1.
    let fraction: Double
    let color: Color
    let text: String
    let ink: Color
    /// Split of the spent remainder; empty leaves it as bare track.
    var tail: [Segment] = []
    /// Dim, no fill — for a window with no data yet.
    var isEmpty = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let filled = isEmpty ? 0 : min(max(fraction, 0), 1) * width
            ZStack(alignment: .leading) {
                Capsule().fill(ink.opacity(0.08))
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(LinearGradient(
                            colors: [color.opacity(0.74), color],
                            startPoint: .leading,
                            endPoint: .trailing))
                        .frame(width: filled)
                    ForEach(tailWidths(in: width - filled), id: \.0.id) {
                        segment, segmentWidth in
                        Rectangle()
                            .fill(segment.color)
                            .frame(width: segmentWidth)
                    }
                }
                .frame(width: width, alignment: .leading)
                .clipShape(Capsule())
                Text(text)
                    .font(.system(size: 10, design: .rounded)
                        .monospacedDigit().weight(.heavy))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
                    .frame(width: width, height: geo.size.height,
                           alignment: .center)
            }
        }
        .frame(height: 18)
        .frame(maxWidth: .infinity)
    }

    /// Biggest consumer first, so the largest block always butts up
    /// against the fill and the order stays stable as models are added.
    private var sortedTail: [Segment] {
        tail.filter { $0.weight > 0 }.sorted { $0.weight > $1.weight }
    }

    /// Proportional widths, except that a model with any spend at all
    /// gets at least a visible sliver — a rounding-error share would
    /// otherwise vanish and read as "never used".
    private func tailWidths(in available: CGFloat)
        -> [(Segment, CGFloat)] {
        let segments = sortedTail
        let total = segments.reduce(0) { $0 + $1.weight }
        guard total > 0, available > 0 else { return [] }
        let minWidth: CGFloat = 3
        var widths: [CGFloat] = segments.map {
            max(minWidth, available * CGFloat($0.weight / total))
        }
        // Give back whatever the minimums borrowed, from the largest.
        let overflow = widths.reduce(0, +) - available
        if overflow > 0, let first = widths.first {
            widths[0] = max(minWidth, first - overflow)
        }
        return Array(zip(segments, widths))
    }

    /// The label sits over the middle of the track, so it flips to dark
    /// ink once the fill reaches past the center.
    private var textColor: Color {
        if isEmpty { return ink.opacity(0.72) }
        return fraction >= 0.52 ? Color(hex: 0x0d1117) : ink.opacity(0.86)
    }
}

/// DeepSeek has no rate-limit window — it bills per token against a
/// prepaid balance — so the meter shows money: what is left, and what
/// has been spent since the last top-up.
private struct DeepSeekBalanceRow: View {
    let balance: DeepSeekBalance?
    let status: UsageFetchStatus
    /// Per-model spend from the local session logs; splits the bar.
    let spend: DeepSeekModelSpend
    let ink: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("API credit")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    peakChip(now: ctx.date)
                    if spend.tokens > 0 {
                        Text("\(fmtTokens(spend.tokens)) tok")
                            .font(.system(size: 9, design: .rounded)
                                .weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(ink.opacity(0.6))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(statusText)
                        .font(.system(size: 9, design: .rounded)
                            .weight(.semibold))
                        .foregroundStyle(statusTint)
                        .lineLimit(1)
                }
                creditBar
                rates(now: ctx.date)
            }
            .frame(minHeight: 38)
        }
    }

    /// Credit left, drawn like every other window bar; the spent tail is
    /// split by model — blue Flash, pink Pro — matching the rate table.
    private var creditBar: UsageMeterBar {
        guard let balance else {
            return UsageMeterBar(fraction: 0, color: .gray,
                                 text: "credit unavailable",
                                 ink: ink, isEmpty: true)
        }
        let left = 100 - usedPercent(balance)
        return UsageMeterBar(
            fraction: left / 100,
            color: UsageMath.gradientColor(remaining: left),
            text: "credit \(Int(left.rounded()))% · "
                + "\(balance.symbol)\(fmtMoney(balance.remaining)) left",
            ink: ink,
            tail: spend.isEmpty ? [] : [
                .init(id: "flash", weight: spend.flash,
                      color: Self.flashTint.opacity(0.42)),
                .init(id: "pro", weight: spend.pro,
                      color: Self.proTint.opacity(0.42)),
            ])
    }

    /// The balance API only reports what is left, so "used" needs a
    /// denominator. The app's own high-water baseline only goes back to
    /// the first time it ran, which understates spend from before that.
    /// The logged per-model total is the longer memory, so the budget is
    /// whatever is left plus the larger of the two spend figures.
    private func usedPercent(_ b: DeepSeekBalance) -> Double {
        let spent = max(b.spent, spend.total)
        let budget = b.remaining + spent
        guard budget > 0 else { return 0 }
        return min(max(spent / budget * 100, 0), 100)
    }

    /// Which side of the peak/off-peak line we are on and how much
    /// longer it holds — a label, not a meter, since nothing about it is
    /// a quantity the user is spending down.
    private func peakChip(now: Date) -> some View {
        let peak = DeepSeekRates.isPeak(now)
        let tint = peak ? Self.peakTint : Self.offPeakTint
        let until = DeepSeekRates.nextChange(after: now)
        let left = until.map { countdown(to: $0, from: now) } ?? "—"
        return Text(peak ? "PEAK 2× · \(left)" : "OFF-PEAK ½× · \(left)")
            .font(.system(size: 9, design: .rounded).weight(.bold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
    }

    // Blue and pink: far enough apart to tell at a glance in a 5pt
    // sliver, and legible against both panel themes.
    private static let flashTint = Color(red: 0.25, green: 0.55, blue: 1.0)
    private static let proTint = Color(red: 1.0, green: 0.35, blue: 0.66)
    private static let peakTint = Color(red: 1.0, green: 0.58, blue: 0.18)
    private static let offPeakTint = Color(red: 0.30, green: 0.80, blue: 0.45)

    /// What a token costs right now, and how long that price holds.
    @ViewBuilder
    private func rates(now: Date) -> some View {
        let peak = DeepSeekRates.isPeak(now)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text("$/1M")
                    .frame(width: 34, alignment: .leading)
                Text("in hit").frame(maxWidth: .infinity, alignment: .trailing)
                Text("in miss").frame(maxWidth: .infinity, alignment: .trailing)
                Text("output").frame(maxWidth: .infinity, alignment: .trailing)
                Text("spent").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 9, design: .rounded).weight(.semibold))
            .foregroundStyle(ink.opacity(0.55))
            ForEach(DeepSeekRates.models) { model in
                HStack(spacing: 4) {
                    Text(model.name)
                        .font(.system(size: 10, design: .rounded)
                            .weight(.semibold))
                        .foregroundStyle(tint(for: model))
                        .frame(width: 34, alignment: .leading)
                    priceCell(model.cacheHit, peak: peak)
                    priceCell(model.cacheMiss, peak: peak)
                    priceCell(model.output, peak: peak)
                    Text(spentText(for: model))
                        .font(.system(size: 10, design: .rounded)
                            .weight(.medium))
                        .foregroundStyle(ink.opacity(0.8))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.top, 2)
    }

    private func tint(for model: DeepSeekRates.Model) -> Color {
        model.isFlash ? Self.flashTint : Self.proTint
    }

    /// What this model has actually cost, per the local session logs.
    private func spentText(for model: DeepSeekRates.Model) -> String {
        guard !spend.isEmpty else { return "—" }
        return "$" + fmtMoney(model.isFlash ? spend.flash : spend.pro)
    }

    private func priceCell(_ peakPrice: Double, peak: Bool) -> some View {
        Text("$\(fmtRate(peakPrice, peak: peak))")
            .font(.system(size: 10, design: .rounded))
            .foregroundStyle(ink.opacity(0.8))
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// Cache-hit input lands in fractions of a cent, so keep enough
    /// digits for it without padding the dollar-scale prices.
    private func fmtRate(_ peakPrice: Double, peak: Bool) -> String {
        let value = peak ? peakPrice : peakPrice / 2
        return String(format: value < 0.1 ? "%.3f" : "%.2f", value)
    }

    private func countdown(to date: Date, from now: Date) -> String {
        let mins = max(0, Int(date.timeIntervalSince(now) / 60))
        return mins >= 60 ? "\(mins / 60)h \(mins % 60)m" : "\(mins)m"
    }

    private var statusText: String {
        if status == .missingCredentials { return "No API key" }
        if let balance, !balance.isAvailable { return "Balance empty" }
        return status.label
    }

    private var statusTint: Color {
        switch status {
        case .ok: return .green
        case .notFetched: return ink.opacity(0.6)
        default: return .orange
        }
    }

    /// Low balance is the thing worth noticing here, not high spend.
    private func barTint(_ b: DeepSeekBalance) -> Color {
        if b.remaining <= 1 { return .red }
        if b.remaining <= 5 { return .orange }
        return .green
    }

    /// Token counts run to the millions, so abbreviate rather than let
    /// the header wrap.
    private func fmtTokens(_ n: Int) -> String {
        let v = Double(n)
        if v >= 1_000_000 { return String(format: "%.1fM", v / 1_000_000) }
        if v >= 1_000 { return String(format: "%.0fK", v / 1_000) }
        return "\(n)"
    }

    private func fmtMoney(_ v: Double) -> String {
        String(format: v >= 100 ? "%.0f" : "%.2f", v)
    }
}

private struct UsageLimitRow: View {
    let name: String
    let windows: [UsageLimitDisplayWindow]
    let status: UsageFetchStatus
    let history: [CodexFeedEvent]
    let ink: Color
    let panel: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if !history.isEmpty {
                        ServiceHistoryChips(events: history,
                                           ink: ink,
                                           panel: panel)
                    }
                    Spacer(minLength: 0)
                    Text(statusText(now: ctx.date))
                        .font(.system(size: 9, design: .rounded)
                            .weight(.semibold))
                        .foregroundStyle(statusTint)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    ForEach(windows.indices, id: \.self) { index in
                        let display = windows[index]
                        usageBar(display.tag, display.window, now: ctx.date)
                    }
                }
            }
            .frame(minHeight: 38)
        }
    }

    private func usageBar(_ tag: String, _ window: UsageWindow?,
                          now: Date) -> UsageMeterBar {
        let remaining = UsageMath.remaining(window)
        return UsageMeterBar(fraction: remaining / 100,
                             color: UsageMath.levelColor(window),
                             text: barText(tag, window, now: now),
                             ink: ink,
                             isEmpty: window == nil)
    }

    private func barText(_ tag: String, _ window: UsageWindow?,
                         now: Date) -> String {
        guard let window else { return "\(tag) unavailable" }
        let remaining = Int(UsageMath.remaining(window).rounded())
        let reset = UsageMath.resetText(window, now: now)
        return "\(tag) \(remaining)% · \(reset)"
    }

    private func statusText(now: Date) -> String {
        if windows.compactMap(\.window).contains(where: \.stale) {
            return "Stale"
        }
        let fetched = windows.compactMap(\.window).compactMap(\.fetchedAt).max()
        if let fetched {
            return ageText(since: fetched, now: now)
        }
        return status.label
    }

    private var statusTint: Color {
        if windows.compactMap(\.window).contains(where: \.stale) {
            return .orange
        }
        switch status {
        case .ok: return .secondary
        case .notFetched: return .secondary.opacity(0.6)
        case .missingCredentials: return .orange
        case .unauthorized, .rateLimited, .failed: return .red
        }
    }

    private func ageText(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }
}

// MARK: - Usage ring gauges

/// Shared usage math, used by both the ring arcs and the detail lines.
enum UsageMath {
    /// Percent of the window still available (0…100).
    static func remaining(_ w: UsageWindow?) -> Double {
        min(max(100 - (w?.usedPercent ?? 0), 0), 100)
    }
    /// Smooth green→yellow→red tint that shifts continuously with the
    /// remaining fraction (green when full, red when nearly spent); dim
    /// for missing/stale windows. The `pow` easing keeps high levels
    /// comfortably green and pushes toward red only as it runs low.
    static func levelColor(_ w: UsageWindow?) -> Color {
        guard let w, !w.stale else { return .secondary }
        return gradientColor(remaining: 100 - w.usedPercent)
    }
    static func gradientColor(remaining: Double) -> Color {
        let r = min(max(remaining, 0), 100) / 100
        let hue = pow(r, 0.55) * 0.33   // 0 = red … 0.33 = green
        return Color(hue: hue, saturation: 0.9, brightness: 0.95)
    }
    /// Compact reset countdown — the two largest units only, no "in"
    /// prefix or seconds ("5d 20h", "3h 21m", "45m"), so it stays
    /// visible without eating the row.
    static func resetText(_ w: UsageWindow?, now: Date) -> String {
        guard let w, let r = w.resetsAt else { return "—" }
        let s = max(0, Int(r.timeIntervalSince(now).rounded(.down)))
        let d = s / 86_400, h = (s % 86_400) / 3_600, m = (s % 3_600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return s > 0 ? "<1m" : "now"
    }
}

/// Two concentric depletion arcs — inner = 5-hour, outer = weekly — each
/// sweeping clockwise from 12 o'clock over a dim track, tinted by level.
/// The center shows the tighter (more depleted) of the two remaining
/// percents: the number that actually constrains you.
private struct UsageRing: View {
    let five: UsageWindow?
    let week: UsageWindow?
    let ink: Color

    private let size: CGFloat = 38
    private let lineWidth: CGFloat = 4
    private let gap: CGFloat = 2.5

    private var tighter: UsageWindow? {
        [five, week].compactMap { $0 }
            .min { UsageMath.remaining($0) < UsageMath.remaining($1) }
    }

    var body: some View {
        ZStack {
            arc(week, diameter: size)                        // outer = weekly
            arc(five, diameter: size - 2 * (lineWidth + gap)) // inner = 5h
            Text(tighter.map { "\(Int(UsageMath.remaining($0).rounded()))" } ?? "—")
                .font(.system(size: 10, design: .rounded).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(UsageMath.levelColor(tighter))
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder private func arc(_ w: UsageWindow?, diameter: CGFloat) -> some View {
        ZStack {
            Circle().stroke(ink.opacity(0.12), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: UsageMath.remaining(w) / 100)
                .stroke(UsageMath.levelColor(w),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))   // start at 12 o'clock
        }
        .frame(width: diameter, height: diameter)
    }
}

/// One agent as a ring-gauge card: the two-window ring beside the full
/// (untruncated) model name and a live per-window remaining%/reset line.
private struct AgentRingCard: View {
    let agent: String
    let five: UsageWindow?
    let week: UsageWindow?
    let ink: Color

    var body: some View {
        HStack(spacing: 6) {
            UsageRing(five: five, week: week, ink: ink)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.6)   // never truncates
                detailLine(tag: "5h", window: five)
                detailLine(tag: "wk", window: week)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func detailLine(tag: String, window: UsageWindow?) -> some View {
        HStack(spacing: 3) {
            Text(tag)
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 12, alignment: .leading)
            Text(window.map { "\(Int(UsageMath.remaining($0).rounded()))%" } ?? "—")
                .font(.system(size: 9, design: .rounded).monospacedDigit().weight(.semibold))
                .foregroundStyle(UsageMath.levelColor(window))
                .frame(width: 27, alignment: .leading)
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                Text(UsageMath.resetText(window, now: ctx.date))
                    .font(.system(size: 8.5, design: .rounded).monospacedDigit())
                    .foregroundStyle(window == nil ? AnyShapeStyle(.tertiary)
                                                   : AnyShapeStyle(ink.opacity(0.78)))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
    }
}

/// Single capsule bar sliced into proportional segments: the top-5
/// largest candidate folders (one color each, left to right by
/// rank), the remaining used space outside the top 5 (dim ink
/// fill), then free space as the uncovered track tail — mirrors
/// macOS System Settings' Storage bar, scaled down to fit the
/// overlay's compact footer idiom.
private struct StorageSegmentedBar: View {
    let capacity: SystemStats.VolumeCapacity?
    let top: [SystemStats.StorageEntry]
    let colors: [Color]
    let ink: Color

    var body: some View {
        GeometryReader { geo in
            let total = Double(max(capacity?.totalBytes ?? 0, 1))
            let used = Double(capacity?.usedBytes ?? 0)
            let topBytes = top.reduce(0.0) { $0 + Double($1.bytes) }
            let restBytes = max(0, used - topBytes)

            ZStack(alignment: .leading) {
                Capsule().fill(ink.opacity(0.08))   // free-space track
                HStack(spacing: 1) {
                    ForEach(Array(top.enumerated()), id: \.element.id) { i, entry in
                        Rectangle()
                            .fill(colors[i % colors.count])
                            .frame(width: geo.size.width * CGFloat(Double(entry.bytes) / total))
                    }
                    if restBytes > 0 {
                        Rectangle()
                            .fill(ink.opacity(0.30))
                            .frame(width: geo.size.width * CGFloat(restBytes / total))
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
    }
}

/// A compact battery glyph: an outlined body with a positive-terminal
/// cap, filled proportional to charge and color-coded — green normally,
/// amber below 35%, red below 15%. A bolt overlays the fill while
/// charging (and the fill stays green regardless of level).
private struct BatteryBar: View {
    let percent: Double      // 0...100
    let charging: Bool
    let ink: Color

    private var fillColor: Color {
        if charging { return .green }
        if percent <= 15 { return .red }
        if percent <= 35 { return .yellow }
        return .green
    }

    var body: some View {
        let level = CGFloat(min(max(percent, 0), 100) / 100)
        HStack(spacing: 1.5) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(ink.opacity(0.5), lineWidth: 1.1)
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(fillColor)
                        .frame(width: max(0, (geo.size.width - 3) * level))
                        .padding(1.5)
                }
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 7, weight: .black))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: 30, height: 13)
            // positive-terminal cap
            RoundedRectangle(cornerRadius: 1)
                .fill(ink.opacity(0.5))
                .frame(width: 2.5, height: 5)
        }
    }
}

private struct GraphCanvas: View {
    let points: [MetricsStore.GraphPoint]
    let window: TimeWindow
    let ink: Color

    var body: some View {
        Canvas { ctx, size in
            let gutter: CGFloat = 30
            let plot = CGSize(width: max(size.width - gutter, 1),
                              height: size.height)

            for pct in [0.0, 25.0, 50.0, 75.0, 100.0] {
                let y = plot.height - CGFloat(pct / 100) * plot.height
                if pct > 0, pct < 100 {
                    var grid = Path()
                    grid.move(to: CGPoint(x: gutter, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(grid, with: .color(ink.opacity(0.10)),
                               lineWidth: 1)
                }
                let label = Text("\(Int(pct))")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                ctx.draw(label,
                         at: CGPoint(x: gutter - 6,
                                     y: min(max(y, 5), plot.height - 5)),
                         anchor: .trailing)
            }

            let now = Date()
            let pts: ArraySlice<MetricsStore.GraphPoint>
            if let s = window.seconds {
                // history is time-ascending → binary-search the cut
                // instead of scanning/allocating the whole array.
                let cut = now.addingTimeInterval(-s)
                var lo = 0, hi = points.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if points[mid].t < cut { lo = mid + 1 } else { hi = mid }
                }
                pts = points[lo...]
            } else {
                pts = points[...]
            }
            guard pts.count > 1 else { return }

            // Bucket-mean decimation: averaging each bucket is both
            // prettier AND more representative than picking one sample.
            // Single-pass accumulation — no per-bucket throwaway arrays.
            let maxN = max(Int(plot.width), 64)
            var ts: [TimeInterval]
            var cpu: [Double]
            var ram: [Double]
            var gpu: [Double]
            if pts.count > maxN {
                ts = []; cpu = []; ram = []; gpu = []
                ts.reserveCapacity(maxN); cpu.reserveCapacity(maxN)
                ram.reserveCapacity(maxN); gpu.reserveCapacity(maxN)
                let per = Double(pts.count) / Double(maxN)
                let base = pts.startIndex          // ArraySlice isn't 0-based
                for b in 0..<maxN {
                    let lo = Int(Double(b) * per)
                    let hi = min(Int(Double(b + 1) * per), pts.count)
                    guard lo < hi else { continue }
                    var st = 0.0, sc = 0.0, sr = 0.0, sg = 0.0
                    for i in (base + lo)..<(base + hi) {
                        let p = pts[i]
                        st += p.t.timeIntervalSinceReferenceDate
                        sc += p.cpu; sr += p.ram; sg += p.gpu
                    }
                    let n = Double(hi - lo)
                    ts.append(st / n); cpu.append(sc / n)
                    ram.append(sr / n); gpu.append(sg / n)
                }
            } else {
                ts = pts.map { $0.t.timeIntervalSinceReferenceDate }
                cpu = pts.map(\.cpu)
                ram = pts.map(\.ram)
                gpu = pts.map(\.gpu)
            }
            guard ts.count > 1 else { return }

            // Light EMA — tames 1Hz jitter without hiding real spikes.
            func ema(_ v: [Double], _ a: Double = 0.3) -> [Double] {
                var out = [v[0]]
                for i in 1..<v.count {
                    out.append(a * v[i] + (1 - a) * out[i - 1])
                }
                return out
            }
            let scpu = ema(cpu)
            let sram = ema(ram)
            let sgpu = ema(gpu)

            let t0 = ts.first!
            let span = max(ts.last! - t0, 1)
            func pt(_ i: Int, _ v: [Double]) -> CGPoint {
                CGPoint(
                    x: gutter + CGFloat((ts[i] - t0) / span) * plot.width,
                    y: plot.height
                        - CGFloat(min(max(v[i], 0), 100) / 100) * plot.height)
            }

            // Catmull-Rom spline through the points for smooth curves.
            func smooth(_ v: [Double]) -> Path {
                let p = (0..<ts.count).map { pt($0, v) }
                var path = Path()
                path.move(to: p[0])
                if p.count == 2 { path.addLine(to: p[1]); return path }
                for i in 0..<p.count - 1 {
                    let p0 = p[max(i - 1, 0)]
                    let p1 = p[i]
                    let p2 = p[i + 1]
                    let p3 = p[min(i + 2, p.count - 1)]
                    let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6,
                                     y: p1.y + (p2.y - p0.y) / 6)
                    let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6,
                                     y: p2.y - (p3.y - p1.y) / 6)
                    path.addCurve(to: p2, control1: c1, control2: c2)
                }
                return path
            }

            func draw(_ v: [Double], _ color: Color) {
                let line = smooth(v)
                var area = line
                area.addLine(to: CGPoint(x: size.width, y: plot.height))
                area.addLine(to: CGPoint(x: gutter, y: plot.height))
                area.closeSubpath()
                ctx.fill(area, with: .color(color.opacity(0.16)))
                ctx.stroke(line, with: .color(color),
                           style: StrokeStyle(lineWidth: 1.8,
                                               lineCap: .round,
                                               lineJoin: .round))
            }

            draw(sram, .green)
            draw(sgpu, Color(red: 0.80, green: 0.05, blue: 0.32))
            draw(scpu, .blue)
        }
    }
}
