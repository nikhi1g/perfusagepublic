import XCTest
@testable import PerfUsage

final class GoogleStatusParserTests: XCTestCase {
    func testParsesOnlyGeminiIncidentsIntoReadableEvents() throws {
        let payload = """
        [
          {
            "id": "gemini-incident",
            "begin": "2026-07-24T18:30:00+00:00",
            "end": "2026-07-24T19:45:00+00:00",
            "external_desc": "Gemini API requests experienced elevated errors.",
            "affected_products": [
              {"title": "Vertex Gemini API", "id": "Z0FZJAMvEB4j3NbCJs6B"}
            ],
            "updates": [
              {
                "when": "2026-07-24T19:45:00+00:00",
                "text": "**Description**\\nThe issue has been resolved.\\n\\n**Customer Symptoms**\\nRequests returned 500 errors.",
                "status": "AVAILABLE"
              }
            ]
          },
          {
            "id": "unrelated",
            "begin": "2026-07-24T18:30:00+00:00",
            "external_desc": "An unrelated Cloud service incident.",
            "affected_products": [
              {"title": "Cloud Storage", "id": "storage"}
            ],
            "updates": []
          }
        ]
        """
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-25T12:00:00Z"))

        let events = try UsageStats.parseGoogleCloudIncidents(Data(payload.utf8), now: now)

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].title, "Gemini API requests experienced elevated errors.")
        XCTAssertEqual(
            events[0].summary,
            "Resolved · Jul 24, 19:45 UTC\nDescription\nThe issue has been resolved."
                + "\n\nCustomer Symptoms\nRequests returned 500 errors."
        )
        XCTAssertEqual(events[0].link?.absoluteString,
                       "https://status.cloud.google.com/incidents/gemini-incident")
        XCTAssertEqual(events[1].title, "Gemini API operational")
        XCTAssertFalse(events.map(\.summary).joined().contains("affected_products"))
        XCTAssertFalse(events.map(\.summary).joined().contains("unrelated Cloud"))
    }

    func testKeepsAnOlderActiveIncidentVisibleToday() throws {
        let payload = """
        [{
          "id": "active-gemini-incident",
          "begin": "2026-07-01T18:30:00+00:00",
          "external_desc": "Gemini API is experiencing a disruption.",
          "affected_products": [
            {"title": "Vertex Gemini API", "id": "Z0FZJAMvEB4j3NbCJs6B"}
          ],
          "updates": [{
            "when": "2026-07-25T11:30:00+00:00",
            "text": "**Description**\\nEngineers are investigating.",
            "status": "SERVICE_DISRUPTION"
          }]
        }]
        """
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-25T12:00:00Z"))

        let events = try UsageStats.parseGoogleCloudIncidents(Data(payload.utf8), now: now)

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].publishedAt, now)
        XCTAssertTrue(events[0].summary.hasPrefix("Service Disruption ·"))
        XCTAssertFalse(events[0].summary.contains("operational"))
    }
}

final class DashboardTimerTests: XCTestCase {
    @MainActor
    func testTimerFiresWhileMenuIsTrackingEvents() {
        var fired = false
        let timer = scheduleDashboardTimer(interval: 0.01, tolerance: 0) {
            fired = true
        }
        defer { timer.invalidate() }

        let deadline = Date().addingTimeInterval(0.2)
        while !fired && RunLoop.main.run(mode: .eventTracking,
                                          before: deadline) {}

        XCTAssertTrue(fired)
    }
}

final class CoreUtilizationTrailTests: XCTestCase {
    func testTrailRetainsTheLatestTenOneSecondSamples() {
        var trail: [[Double]] = []

        for value in 0..<12 {
            trail = updatedCoreUtilizationTrail(
                trail, appending: [Double(value)])
        }

        XCTAssertEqual(trail.count, 10)
        XCTAssertEqual(trail.first, [2])
        XCTAssertEqual(trail.last, [11])
    }

    func testTrailResetsWhenCoreCountChanges() {
        let trail = updatedCoreUtilizationTrail(
            [[10, 20], [30, 40]], appending: [50, 60, 70])

        XCTAssertEqual(trail, [[50, 60, 70]])
    }
}

// MARK: - Caffeinate OMP toggle

final class FakeGovernorController: GovernorControlling {
    /// What `isRunning()` reports; tests flip this to simulate death.
    var running: Bool
    /// False simulates a spawn failure.
    var startResult = true
    private(set) var startedDurations: [TimeInterval?] = []
    private(set) var stopCalls = 0

    init(running: Bool = false) {
        self.running = running
    }

    var startCalls: Int { startedDurations.count }

    func isRunning() -> Bool { running }

    func start(maxDuration: TimeInterval?) -> Bool {
        startedDurations.append(maxDuration)
        running = startResult
        return startResult
    }

    func stop() {
        stopCalls += 1
        running = false
    }
}

final class FakeCaffeinateDeadlineStore: CaffeinateDeadlineStoring {
    var deadline: Date?
}

final class CaffeinateGovernorTests: XCTestCase {
    @MainActor
    func testInitAdoptsAnAlreadyRunningGovernorAsOn() {
        let fake = FakeGovernorController(running: true)
        let deadlines = FakeCaffeinateDeadlineStore()
        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines)

        XCTAssertTrue(governor.isOn)
        XCTAssertEqual(fake.startCalls, 0)
        XCTAssertNil(governor.deadline)
    }

    @MainActor
    func testToggleOnSpawnsOnceAndToggleOffStops() {
        let fake = FakeGovernorController()
        let deadlines = FakeCaffeinateDeadlineStore()
        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines)

        governor.toggle()
        XCTAssertTrue(governor.isOn)
        XCTAssertEqual(fake.startCalls, 1)
        XCTAssertNil(fake.startedDurations[0])

        governor.toggle()
        XCTAssertFalse(governor.isOn)
        XCTAssertEqual(fake.stopCalls, 1)
    }

    @MainActor
    func testTimedStartRoundsUpAndPersistsTheExactDeadline() {
        let fake = FakeGovernorController()
        let deadlines = FakeCaffeinateDeadlineStore()
        let now = Date(timeIntervalSince1970: 1_000)
        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines,
                                          clock: { now })

        governor.start(maxDuration: 90.2)

        XCTAssertTrue(governor.isOn)
        XCTAssertEqual(fake.startedDurations[0], 91)
        XCTAssertEqual(governor.remainingSeconds, 91)
        XCTAssertEqual(governor.deadline, now.addingTimeInterval(91))
        XCTAssertEqual(deadlines.deadline, now.addingTimeInterval(91))

        governor.stop()
        XCTAssertNil(deadlines.deadline)
        XCTAssertNil(governor.remainingSeconds)
    }

    @MainActor
    func testInitRestoresAFuturePersistedDeadline() {
        let fake = FakeGovernorController(running: true)
        let deadlines = FakeCaffeinateDeadlineStore()
        let now = Date(timeIntervalSince1970: 2_000)
        deadlines.deadline = now.addingTimeInterval(120)

        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines,
                                          clock: { now })

        XCTAssertTrue(governor.isOn)
        XCTAssertEqual(governor.remainingSeconds, 120)
        XCTAssertEqual(governor.deadline, deadlines.deadline)
    }

    @MainActor
    func testInitStopsAGovernorWhosePersistedDeadlineExpired() {
        let fake = FakeGovernorController(running: true)
        let deadlines = FakeCaffeinateDeadlineStore()
        let now = Date(timeIntervalSince1970: 3_000)
        deadlines.deadline = now.addingTimeInterval(-1)

        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines,
                                          clock: { now })

        XCTAssertFalse(governor.isOn)
        XCTAssertEqual(fake.stopCalls, 1)
        XCTAssertNil(deadlines.deadline)
    }

    @MainActor
    func testSpawnFailureLeavesTheToggleOff() {
        let fake = FakeGovernorController()
        fake.startResult = false
        let deadlines = FakeCaffeinateDeadlineStore()
        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines)

        governor.toggle()

        XCTAssertFalse(governor.isOn)
        XCTAssertEqual(fake.startCalls, 1)
        XCTAssertNil(deadlines.deadline)
    }

    @MainActor
    func testInstantDeathReconcilesTheToggleBackToOff() async {
        let fake = FakeGovernorController()
        let deadlines = FakeCaffeinateDeadlineStore()
        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines,
                                          reconcileDelay: 0.05)

        governor.toggle()
        XCTAssertTrue(governor.isOn)

        // The spawned script died instantly and nothing external took over.
        fake.running = false

        let reconciled = expectation(description: "reconciled to off")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if !governor.isOn { reconciled.fulfill() }
        }
        await fulfillment(of: [reconciled], timeout: 2)
        XCTAssertFalse(governor.isOn)
    }

    @MainActor
    func testAppDeadlineTimerStopsAndClearsState() async {
        let fake = FakeGovernorController()
        let deadlines = FakeCaffeinateDeadlineStore()
        let governor = CaffeinateGovernor(governor: fake,
                                          deadlineStore: deadlines,
                                          reconcileDelay: 5)

        governor.start(maxDuration: 1)

        let expired = expectation(description: "deadline stopped governor")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if !governor.isOn { expired.fulfill() }
        }
        await fulfillment(of: [expired], timeout: 3)
        XCTAssertEqual(fake.stopCalls, 1)
        XCTAssertNil(deadlines.deadline)
        XCTAssertNil(governor.remainingSeconds)
    }
}

final class CaffeinateDurationTests: XCTestCase {
    func testParsesEverySupportedUnit() {
        XCTAssertEqual(parseCaffeinateDuration("1.5", unit: .seconds),
                       .timed(1.5))
        XCTAssertEqual(parseCaffeinateDuration("1.5", unit: .minutes),
                       .timed(90))
        XCTAssertEqual(parseCaffeinateDuration("2", unit: .hours),
                       .timed(7_200))
        XCTAssertEqual(parseCaffeinateDuration("2", unit: .days),
                       .timed(172_800))
    }

    func testUnitControlsUseFullNamesInDisplayOrder() {
        XCTAssertEqual(
            CaffeinateDurationUnit.allCases.map(\.label),
            ["Seconds", "Minutes", "Hours", "Days", "No limit"])
    }

    func testIntegerAmountParsesAndNormalizesPositiveWholeNumbers() {
        XCTAssertEqual(parsePositiveCaffeinateDurationAmount("1"), 1)
        XCTAssertEqual(parsePositiveCaffeinateDurationAmount(" 00042 "), 42)
        XCTAssertEqual(parsePositiveCaffeinateDurationAmount("10000"), 10_000)
        XCTAssertEqual(
            parsePositiveCaffeinateDurationAmount(String(Int.max)),
            Int.max)
    }

    func testIntegerAmountRejectsInvalidNonpositiveAndOverflowInput() {
        let invalid = [
            "", " ", "0", "-1", "1.5", "abc", String(Int.max) + "0",
        ]

        for value in invalid {
            XCTAssertNil(parsePositiveCaffeinateDurationAmount(value))
        }
    }

    func testIntegerDurationAcceptsValuesBeyondFormerStepperLimit() {
        let timedUnits: [CaffeinateDurationUnit] = [
            .seconds, .minutes, .hours, .days,
        ]

        for unit in timedUnits {
            XCTAssertNotNil(
                parseCaffeinateIntegerDuration("10000", unit: unit),
                "\(unit.label) should accept values beyond 9999")
        }
    }

    func testIntegerDurationEnforcesBackendRangeButNoLimitNeedsNoAmount() {
        XCTAssertNil(
            parseCaffeinateIntegerDuration(
                String(Int.max), unit: .seconds))
        XCTAssertEqual(
            parseCaffeinateIntegerDuration("garbage", unit: .noLimit),
            .noLimit)
    }

    func testNoLimitIgnoresTheNumericField() {
        XCTAssertEqual(parseCaffeinateDuration("garbage", unit: .noLimit),
                       .noLimit)
    }

    func testRejectsInvalidAndSubsecondDurations() {
        XCTAssertNil(parseCaffeinateDuration("", unit: .seconds))
        XCTAssertNil(parseCaffeinateDuration("0", unit: .minutes))
        XCTAssertNil(parseCaffeinateDuration("-2", unit: .hours))
        XCTAssertNil(parseCaffeinateDuration("0.5", unit: .seconds))
        XCTAssertNil(parseCaffeinateDuration("infinity", unit: .days))
    }

    func testNormalizesFractionalSecondsUpward() {
        XCTAssertEqual(normalizedCaffeinateSeconds(1.01), 2)
        XCTAssertEqual(normalizedCaffeinateSeconds(60), 60)
        XCTAssertNil(normalizedCaffeinateSeconds(.infinity))
    }

    func testCountdownFormattingStaysCompact() {
        XCTAssertEqual(formatCaffeinateCountdown(5), "0:05")
        XCTAssertEqual(formatCaffeinateCountdown(65), "1:05")
        XCTAssertEqual(formatCaffeinateCountdown(3_661), "1:01:01")
        XCTAssertEqual(formatCaffeinateCountdown(90_061), "1d 01:01:01")
    }
}

final class OmpSessionLogMonitorTests: XCTestCase {
    private let sessionID = "01a02321-6a81-7000-b834-f6f203ba4887"

    private func message(
        _ role: String,
        at timestamp: String = "2026-08-21T10:00:00.000Z"
    ) -> String {
        """
        {"type":"message","timestamp":"\(timestamp)","message":{"role":"\(role)"}}
        """
        + "\n"
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    func testLatestAssistantMeansIdleEvenWhenTheSessionProcessExists() {
        let data = Data((
            message("user")
            + message("assistant")
            + "{\"type\":\"thinking_level_change\"}\n"
        ).utf8)
        XCTAssertEqual(
            OmpSessionLogMonitor.pendingModelResponse(in: data),
            false)
    }

    func testUserAndToolResultAwaitingAssistantMeanStreaming() {
        XCTAssertEqual(
            OmpSessionLogMonitor.pendingModelResponse(
                in: Data(message("user").utf8)),
            true)
        XCTAssertEqual(
            OmpSessionLogMonitor.pendingModelResponse(
                in: Data((
                    message("assistant") + message("toolResult")
                ).utf8)),
            true)
    }

    func testRootSessionIDUsesRepeatedTitleGeneratorRecords() {
        let other = "01a00000-0000-7000-8000-000000000000"
        let data = Data((
            "{\"message\":\"title-generator: start\",\"sessionId\":\"\(other)\"}\n"
            + "{\"message\":\"title-generator: start\",\"sessionId\":\"\(sessionID)\"}\n"
            + "{\"message\":\"title-generator: start\",\"sessionId\":\"\(sessionID)\"}\n"
        ).utf8)
        XCTAssertEqual(
            OmpSessionLogMonitor.rootSessionID(in: data),
            sessionID)
    }

    func testMonitorUsesCurrentTurnOrderingAndInvalidatesCachedFiles() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logs = temp.appendingPathComponent("logs")
        let sessions = temp.appendingPathComponent("sessions")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        let processLog = logs.appendingPathComponent("omp.2026-08-21.42.log")
        try Data((
            "{\"message\":\"title-generator: start\",\"sessionId\":\"\(sessionID)\"}\n"
        ).utf8).write(to: processLog)

        let project = sessions.appendingPathComponent("project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let root = project.appendingPathComponent("turn_\(sessionID).jsonl")
        try Data((
            message("user", at: "2026-08-21T10:00:00.000Z")
            + message("assistant", at: "2026-08-21T10:00:01.000Z")
        ).utf8).write(to: root)

        let children = root.deletingPathExtension()
        try fm.createDirectory(at: children, withIntermediateDirectories: true)
        let child = children.appendingPathComponent("worker.jsonl")
        try Data(message(
            "toolResult",
            at: "2026-08-21T09:00:00.000Z"
        ).utf8).write(to: child)

        // Even a misleadingly recent filesystem touch cannot move an old
        // persisted child record into the current root turn.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let misleadingMtime = try XCTUnwrap(
            formatter.date(from: "2026-08-21T10:00:02.000Z"))
        try fm.setAttributes(
            [.modificationDate: misleadingMtime],
            ofItemAtPath: child.path)

        let monitor = OmpSessionLogMonitor(
            logsDirectory: logs,
            sessionsDirectory: sessions)

        XCTAssertEqual(monitor.activeSessionPIDs([42]), [])

        try append(
            message("user", at: "2026-08-21T10:01:00.000Z"),
            to: root)
        XCTAssertEqual(monitor.activeSessionPIDs([42]), Set([42]))

        try append(
            message("assistant", at: "2026-08-21T10:01:01.000Z"),
            to: root)
        XCTAssertEqual(monitor.activeSessionPIDs([42]), [])

        // Reusing the cached child path in this turn must invalidate its
        // parsed summary and reactivate the parent.
        try append(
            message("toolResult", at: "2026-08-21T10:01:02.000Z"),
            to: child)
        XCTAssertEqual(monitor.activeSessionPIDs([42]), Set([42]))

        try append(
            message("assistant", at: "2026-08-21T10:01:03.000Z"),
            to: child)
        XCTAssertEqual(monitor.activeSessionPIDs([42]), [])

        try append(
            message("toolResult", at: "2026-08-21T10:01:04.000Z"),
            to: root)
        XCTAssertEqual(monitor.activeSessionPIDs([42]), Set([42]))

        try append(
            message("assistant", at: "2026-08-21T10:01:05.000Z"),
            to: root)
        XCTAssertEqual(monitor.activeSessionPIDs([42]), [])
    }
}

final class OmpSessionActivityTests: XCTestCase {

    func testDynamicSessionDescriptionsUseRequestedStates() {
        XCTAssertEqual(
            caffeinateSessionStateDescription(
                isOn: true, holdingWakeLock: true,
                active: 2, total: 3),
            "Caffeinating 2 out of 3 sessions")
        XCTAssertEqual(
            caffeinateSessionStateDescription(
                isOn: true, holdingWakeLock: false,
                active: 2, total: 3),
            "Starting caffeinate for 2 out of 3 sessions")
        XCTAssertEqual(
            caffeinateSessionStateDescription(
                isOn: true, holdingWakeLock: true,
                active: 0, total: 3),
            "No sessions active · caffeinate grace hold is active")
        XCTAssertEqual(
            caffeinateSessionStateDescription(
                isOn: true, holdingWakeLock: false,
                active: 0, total: 3),
            "No sessions active, waiting for next session to caffeinate")
        XCTAssertEqual(
            caffeinateSessionStateDescription(
                isOn: false, holdingWakeLock: false,
                active: 1, total: 3),
            "Caffeinate off · 1 out of 3 sessions active")
    }

    func testCompactPIDTextRetainsEveryExactPID() {
        XCTAssertEqual(compactCaffeinatePIDText([]), "P—")
        XCTAssertEqual(compactCaffeinatePIDText([9, 54_600]),
                       "P9,54600")
    }
}

final class OmpSessionCountingTests: XCTestCase {
    private func proc(_ pid: pid_t, _ name: String) -> SystemStats.ProcTreeStat {
        SystemStats.ProcTreeStat(pid: pid, ppid: 1, name: name,
                                 cpu: 0, memBytes: 1)
    }

    func testCountsRealSessionsAndExcludesWorkerDaemons() {
        let procs = [
            proc(10101, "omp"),
            proc(13049, "omp"),
            proc(14997, "omp"),
            proc(38306, "caffeinate"),
        ]

        let sessions = countOmpSessions(
            in: procs.map { (pid: $0.pid, comm: $0.name) }) { pid in
                pid == 13049
                    ? ["omp", "__omp_worker_daemon_broker"]
                    : ["omp"]
            }

        XCTAssertEqual(sessions, 2)
    }

    func testUnreadableArgvCountsAsSessionNotDaemon() {
        let procs = [(pid: pid_t(7), comm: "omp")]
        XCTAssertEqual(countOmpSessions(in: procs) { _ in [] }, 1)
    }

    func testNoProcessesMeansZeroSessions() {
        XCTAssertEqual(countOmpSessions(in: []) { _ in ["omp"] }, 0)
    }

    func testPidsNamedSortsAscendingAndFiltersByExactName() {
        let procs = [
            proc(38306, "caffeinate"),
            proc(9, "caffeinate"),
            proc(4, "caffeinate-is"),
        ]

        XCTAssertEqual(pidsNamed("caffeinate", in: procs), [9, 38306])
    }
}

final class CaffeinateStatusTextTests: XCTestCase {
    func testOffWithNoPIDsShowsDash() {
        XCTAssertEqual(
            caffeinateStatusText(pids: [], isOn: false, sessions: 5),
            "PID — · 5 open omp sessions")
    }

    func testWaitingStateWhileOnBeforeFirstSample() {
        XCTAssertEqual(
            caffeinateStatusText(pids: [], isOn: true, sessions: 0),
            "PID waiting… · 0 open omp sessions")
    }

    func testSinglePIDUsesSingularForms() {
        XCTAssertEqual(
            caffeinateStatusText(pids: [38306], isOn: true, sessions: 1),
            "PID 38306 · 1 open omp session")
    }

    func testMultiplePIDsAreCommaSeparated() {
        XCTAssertEqual(
            caffeinateStatusText(pids: [9, 38306], isOn: true, sessions: 2),
            "PIDs 9, 38306 · 2 open omp sessions")
    }
}
final class DashboardClickRegionTests: XCTestCase {
    func testPanelAndStatusButtonClicksStayInsideDashboard() {
        let panel = CGRect(x: 100, y: 200, width: 410, height: 680)
        let statusButton = CGRect(x: 480, y: 900, width: 24, height: 24)

        XCTAssertEqual(
            dashboardClickRegion(at: CGPoint(x: 200, y: 300),
                                 panelFrame: panel,
                                 statusButtonFrame: statusButton),
            .panel)
        XCTAssertEqual(
            dashboardClickRegion(at: CGPoint(x: 490, y: 910),
                                 panelFrame: panel,
                                 statusButtonFrame: statusButton),
            .statusButton)
    }

    func testOutsideClickIsDismissible() {
        let panel = CGRect(x: 100, y: 200, width: 410, height: 680)
        let statusButton = CGRect(x: 480, y: 900, width: 24, height: 24)

        XCTAssertEqual(
            dashboardClickRegion(at: CGPoint(x: 40, y: 40),
                                 panelFrame: panel,
                                 statusButtonFrame: statusButton),
            .outside)
    }
}
final class DashboardClickDebouncerTests: XCTestCase {
    func testClicksWithin125MillisecondsAreIgnored() {
        var debouncer = DashboardClickDebouncer()

        XCTAssertTrue(debouncer.accepts(at: 10.0))
        XCTAssertFalse(debouncer.accepts(at: 10.124))
        XCTAssertTrue(debouncer.accepts(at: 10.125))
    }
}
