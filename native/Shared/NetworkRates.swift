import Foundation

/// Per-process network throughput, sampled from `nettop`.
///
/// macOS exposes no per-pid byte counters to an unprivileged process,
/// but `nettop` does, so this shells out and diffs its cumulative
/// counters between samples. `-n` (skip DNS) is what keeps a one-shot
/// sample at ~15 ms instead of ~30 s, and `-x` gives parseable rows.
///
/// It is only running while a row is expanded in the dashboard —
/// `start()` on expand, `stop()` on collapse — so the steady-state
/// cost when nothing is expanded is zero.
@MainActor
final class NetworkRates: ObservableObject {
    struct Rate: Equatable {
        var inBytes: Double = 0
        var outBytes: Double = 0
    }

    @Published private(set) var rates: [pid_t: Rate] = [:]

    private var previous: [pid_t: (inB: UInt64, outB: UInt64)] = [:]
    private var previousAt: Date?
    private var timer: Timer?
    private let interval: TimeInterval = 2

    func start() {
        guard timer == nil else { return }
        sample()
        // The dashboard lives in an NSMenu, so the run loop is in
        // event-tracking mode while it is open — a default-mode timer
        // would never fire. Same scheduling as the metrics timer.
        timer = scheduleDashboardTimer(interval: interval,
                                       tolerance: 0.3) { [weak self] in
            self?.sample()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        previous = [:]
        previousAt = nil
        rates = [:]
    }

    /// Total for a pid and all of `descendants`.
    func total(for pids: [pid_t]) -> Rate {
        pids.reduce(into: Rate()) { sum, pid in
            guard let r = rates[pid] else { return }
            sum.inBytes += r.inBytes
            sum.outBytes += r.outBytes
        }
    }

    private func sample() {
        let now = Date()
        Task.detached(priority: .utility) {
            let counters = Self.readCounters()
            await MainActor.run { self.apply(counters, at: now) }
        }
    }

    private func apply(_ counters: [pid_t: (inB: UInt64, outB: UInt64)],
                       at now: Date) {
        defer {
            previous = counters
            previousAt = now
        }
        guard let previousAt else { return }
        let dt = max(now.timeIntervalSince(previousAt), 0.001)
        var next: [pid_t: Rate] = [:]
        next.reserveCapacity(counters.count)
        for (pid, current) in counters {
            guard let old = previous[pid] else { continue }
            let dIn = current.inB > old.inB ? current.inB - old.inB : 0
            let dOut = current.outB > old.outB ? current.outB - old.outB : 0
            guard dIn > 0 || dOut > 0 else { continue }
            next[pid] = Rate(inBytes: Double(dIn) / dt,
                             outBytes: Double(dOut) / dt)
        }
        rates = next
    }

    /// One `nettop` sample: cumulative bytes in/out keyed by pid.
    /// Runs off-main — spawning the tool blocks for tens of ms.
    nonisolated private static func readCounters() -> [pid_t: (inB: UInt64, outB: UInt64)] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        proc.arguments = ["-P", "-x", "-n", "-J", "bytes_in,bytes_out",
                          "-l", "1"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        var out: [pid_t: (inB: UInt64, outB: UInt64)] = [:]
        for line in String(decoding: data, as: UTF8.self).split(
            separator: "\n").dropFirst() {
            // "<time> <name>.<pid>  <bytes_in>  <bytes_out>"; the name
            // itself can contain spaces ("Google Chrome H.72742"), so
            // read the numbers off the end and the pid off the token
            // that precedes them.
            let fields = line.split(separator: " ",
                                    omittingEmptySubsequences: true)
            guard fields.count >= 4,
                  let outB = UInt64(fields[fields.count - 1]),
                  let inB = UInt64(fields[fields.count - 2]),
                  let dotted = fields[1..<(fields.count - 2)].last,
                  let pidText = dotted.split(separator: ".").last,
                  let pid = pid_t(pidText)
            else { continue }
            out[pid] = (inB: inB, outB: outB)
        }
        return out
    }
}
