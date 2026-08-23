import SwiftUI
import AppKit

/// Resolves the *useful* name of a process — the Chromium role, the
/// script an interpreter is running — off the main thread, and caches
/// it. Chromium helpers all share one comm name, so without this a tab,
/// the GPU process and a storage utility are three identical rows.
@MainActor
final class ProcessNameResolver: ObservableObject {
    @Published private var names: [pid_t: String] = [:]
    @Published private var restartable: [pid_t: Bool] = [:]
    private var inFlight: Set<pid_t> = []

    func name(_ pid: pid_t, fallback: String) -> String {
        if let cached = names[pid] { return cached }
        resolve(pid, fallback: fallback)
        return fallback
    }

    func canRestart(_ pid: pid_t) -> Bool { restartable[pid] ?? false }

    private func resolve(_ pid: pid_t, fallback: String) {
        guard inFlight.insert(pid).inserted else { return }
        Task.detached(priority: .utility) {
            let name = SystemStats.detailedName(pid: pid, fallback: fallback)
            let canRestart = await SystemStats.canRestart(pid)
            await MainActor.run {
                self.names[pid] = name
                self.restartable[pid] = canRestart
                self.inFlight.remove(pid)
            }
        }
    }
}

/// Metric the expanded breakdown is ordered by.
enum DrilldownMetric: String, CaseIterable, Identifiable {
    case cpu = "CPU"
    case ram = "RAM"
    case net = "NET"
    var id: String { rawValue }
}

/// The drop-down that expands under a TOP APPS / TOP PROCESSES row: the
/// selected process plus every descendant, ordered by CPU, RAM or
/// network, each killable on its own.
///
/// The point is surgical: an app like iTerm2 with a runaway child gets
/// fixed by killing the child, not the app. Restart is deliberately not
/// offered here — a child process is owned by its parent (a shell job, a
/// renderer, a helper), and relaunching it detached from that parent
/// would not restore what was running.
struct ProcessDrilldownView: View {
    let rootPid: pid_t
    let index: [pid_t: SystemStats.ProcTreeStat]
    let childrenOf: [pid_t: [pid_t]]
    let rates: [pid_t: NetworkRates.Rate]
    let ink: Color
    @Binding var metric: DrilldownMetric

    @State private var pendingKill: pid_t?
    @State private var pendingRestart: pid_t?
    @StateObject private var resolver = ProcessNameResolver()

    private let rowLimit = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            header
            if rows.isEmpty {
                Text("No child processes")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 3)
            } else {
                ForEach(rows) { node in
                    childRow(node)
                }
                if descendants.count > rowLimit {
                    Text("+\(descendants.count - rowLimit) more")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
            totals
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.vertical, 5)
        .background(ink.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(ink.opacity(0.18))
                .frame(width: 2)
                .padding(.vertical, 4)
        }
    }

    // MARK: Data

    /// The root plus its descendants, breadth-first.
    private var descendants: [SystemStats.ProcTreeStat] {
        var out: [SystemStats.ProcTreeStat] = []
        var frontier = [rootPid]
        var seen: Set<pid_t> = []
        while let pid = frontier.popLast(), out.count < 256 {
            guard seen.insert(pid).inserted else { continue }
            if let node = index[pid] { out.append(node) }
            frontier.append(contentsOf: childrenOf[pid] ?? [])
        }
        return out.sorted(by: ordering)
    }

    private var rows: [SystemStats.ProcTreeStat] {
        Array(descendants.prefix(rowLimit))
    }

    private func ordering(_ a: SystemStats.ProcTreeStat,
                          _ b: SystemStats.ProcTreeStat) -> Bool {
        switch metric {
        case .cpu: return a.cpu > b.cpu
        case .ram: return a.memBytes > b.memBytes
        case .net: return netTotal(a.pid) > netTotal(b.pid)
        }
    }

    private func netTotal(_ pid: pid_t) -> Double {
        guard let r = rates[pid] else { return 0 }
        return r.inBytes + r.outBytes
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 6) {
            Text("\(descendants.count) PROCESS\(descendants.count == 1 ? "" : "ES")")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            ForEach(DrilldownMetric.allCases) { m in
                Button { metric = m } label: {
                    Text(m.rawValue)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(metric == m
                                         ? AnyShapeStyle(.primary)
                                         : AnyShapeStyle(.tertiary))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(metric == m ? ink.opacity(0.12) : .clear,
                                    in: Capsule())
                }
                .buttonStyle(HoverButtonStyle())
                .help("Sort by \(m.rawValue)")
            }
        }
    }

    private func childRow(_ node: SystemStats.ProcTreeStat) -> some View {
        HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 0) {
                Text(node.pid == rootPid
                     ? "\(node.name) (main)"
                     : resolver.name(node.pid, fallback: node.name))
                    .font(.system(size: 10, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("pid \(node.pid)")
                    .font(.system(size: 7.5, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Spacer(minLength: 2)
            if pendingKill == node.pid || pendingRestart == node.pid {
                let killing = pendingKill == node.pid
                Button {
                    if killing {
                        SystemStats.forceQuit(node.pid)
                    } else {
                        let pid = node.pid
                        Task { await SystemStats.hardRestart(pid) }
                    }
                    pendingKill = nil
                    pendingRestart = nil
                } label: {
                    Text(killing ? "Kill" : "Restart")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(killing ? Color.red : Color.orange,
                                    in: Capsule())
                }
                .buttonStyle(HoverButtonStyle())
                Button {
                    pendingKill = nil
                    pendingRestart = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
                .help("Cancel")
            } else {
                Text(String(format: "%.0f%%", node.cpu))
                    .font(.system(size: 10, design: .rounded).monospacedDigit())
                    .foregroundStyle(cpuTint(node.cpu))
                    .frame(width: 38, alignment: .trailing)
                Text(shortBytes(node.memBytes))
                    .font(.system(size: 10, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 50, alignment: .trailing)
                Text(netLabel(node.pid))
                    .font(.system(size: 9, design: .rounded).monospacedDigit())
                    .foregroundStyle(netTotal(node.pid) > 0
                                     ? AnyShapeStyle(.secondary)
                                     : AnyShapeStyle(.tertiary))
                    .frame(width: 68, alignment: .trailing)
                if resolver.canRestart(node.pid) {
                    Button { pendingRestart = node.pid } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange.opacity(0.8))
                            .padding(3)
                    }
                    .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
                    .help("Hard restart pid \(node.pid)")
                }
                Button { pendingKill = node.pid } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red.opacity(0.75))
                        .padding(3)
                }
                .buttonStyle(HoverButtonStyle(shape: AnyShape(Circle())))
                .help("Force quit pid \(node.pid)")
            }
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.12), value: pendingKill)
        .animation(.easeInOut(duration: 0.12), value: pendingRestart)
    }

    private var totals: some View {
        let cpu = descendants.reduce(0) { $0 + $1.cpu }
        let mem = descendants.reduce(UInt64(0)) { $0 + $1.memBytes }
        let net = descendants.reduce(0.0) { $0 + netTotal($1.pid) }
        return HStack(spacing: 5) {
            Text("TREE TOTAL")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(String(format: "%.0f%%", cpu))
                .font(.system(size: 10, design: .rounded).monospacedDigit())
                .foregroundStyle(cpuTint(cpu))
                .frame(width: 38, alignment: .trailing)
            Text(shortBytes(mem))
                .font(.system(size: 10, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .trailing)
            Text(net > 0 ? shortRate(net) : "—")
                .font(.system(size: 9, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .trailing)
            Spacer().frame(width: 18)
        }
        .padding(.top, 2)
    }

    // MARK: Formatting

    private func netLabel(_ pid: pid_t) -> String {
        guard let r = rates[pid], r.inBytes + r.outBytes > 0 else { return "—" }
        return "↓\(shortRate(r.inBytes)) ↑\(shortRate(r.outBytes))"
    }

    private func shortRate(_ bps: Double) -> String {
        let v = max(bps, 0)
        if v >= 1_048_576 { return String(format: "%.1fM", v / 1_048_576) }
        if v >= 1024 { return String(format: "%.0fK", v / 1024) }
        return String(format: "%.0fB", v)
    }

    private func shortBytes(_ b: UInt64) -> String {
        let v = Double(b)
        if v >= 1_073_741_824 {
            return String(format: "%.1f GB", v / 1_073_741_824)
        }
        return String(format: "%.0f MB", v / 1_048_576)
    }

    private func cpuTint(_ cpu: Double) -> Color {
        cpu > 150 ? .orange : (cpu > 60 ? .yellow : .secondary)
    }
}
