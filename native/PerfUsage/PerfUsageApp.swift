import SwiftUI
import AppKit

enum DashboardClickRegion: Equatable {
    case panel
    case statusButton
    case outside
}

func dashboardClickRegion(at location: CGPoint,
                          panelFrame: CGRect?,
                          statusButtonFrame: CGRect?)
    -> DashboardClickRegion
{
    if panelFrame?.contains(location) == true {
        return .panel
    }
    if statusButtonFrame?.contains(location) == true {
        return .statusButton
    }
    return .outside
}
struct DashboardClickDebouncer {
    static let interval: TimeInterval = 0.125
    private(set) var lastClickUptime: TimeInterval?

    mutating func accepts(at uptime: TimeInterval) -> Bool {
        if let lastClickUptime,
           uptime - lastClickUptime < Self.interval {
            return false
        }
        lastClickUptime = uptime
        return true
    }
}


/// Menu-bar agent that shows a live, 1-second-updating performance panel.
@main
struct PerfUsageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene { Settings { EmptyView() } }
}

private final class DashboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var dashboardPanel: DashboardPanel?
    private var dashboardHost: NSHostingController<MenuBarDashboardView>?
    private var localDismissalMonitor: Any?
    private var globalDismissalMonitor: Any?
    private var dashboardPanelIsVisible = false
    private var dashboardInputSuppressionUntil = 0.0
    private var dashboardClickDebouncer = DashboardClickDebouncer()


    private let dashboard = DashboardModel()
    private let dashboardWidth: CGFloat = 410

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpMenuBar()
        dashboard.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        setUpMenuBar()
    }


    // MARK: Menu bar

    private func setUpMenuBar() {
        let item: NSStatusItem
        if let existing = statusItem, existing.button != nil {
            item = existing
        } else {
            item = NSStatusBar.system.statusItem(
                withLength: NSStatusItem.squareLength)
            statusItem = item
        }
        item.isVisible = true

        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "waveform.path.ecg",
                               accessibilityDescription: "perf_usage")
        button.image?.isTemplate = true
        button.imagePosition = .imageOnly
        if button.image == nil {
            button.title = "P"
            button.font = .menuBarFont(ofSize: 0)
        } else {
            button.title = ""
        }
        button.toolTip = "perf_usage"
        button.setAccessibilityLabel("perf_usage")
        item.menu = nil
        button.target = self
        button.action = #selector(toggleDashboardPanel(_:))

        setUpDashboardPanel(for: button)
        if dashboardPanel?.isVisible == true {
            reassertStatusButtonHighlight()
        }
    }

    private func setUpDashboardPanel(for button: NSStatusBarButton) {
        guard dashboardPanel == nil else { return }

        let root = MenuBarDashboardView(
            dashboard: dashboard,
            onQuitApp: { NSApp.terminate(nil) })
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []

        let contentSize = resolvedDashboardSize(for: button)
        host.preferredContentSize = contentSize

        let panel = DashboardPanel(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [
            .transient,
            .moveToActiveSpace,
            .fullScreenAuxiliary
        ]
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.contentViewController = host
        panel.setContentSize(contentSize)

        dashboardHost = host
        dashboardPanel = panel
    }

    private func resolvedDashboardSize(for button: NSStatusBarButton) -> NSSize {
        let fallback = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = button.window?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? fallback
        let height = min(max(420, visible.height - 88), 680)
        return NSSize(width: dashboardWidth, height: height)
    }

    private func reassertStatusButtonHighlight() {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.dashboardPanel?.isVisible == true
            else { return }
            self.statusItem?.button?.highlight(true)
        }
    }

    private var dashboardAppearance: NSAppearance? {
        let usesDarkTheme = UserDefaults.standard.bool(
            forKey: "perfUsageUseDimmedDarkTheme")
        return NSAppearance(named: usesDarkTheme ? .darkAqua : .aqua)
    }

    private func statusButtonScreenRect() -> NSRect? {
        guard let button = statusItem?.button,
              let window = button.window
        else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    @objc private func toggleDashboardPanel(_ sender: NSStatusBarButton) {
        guard let panel = dashboardPanel,
              dashboardClickDebouncer.accepts(
                  at: ProcessInfo.processInfo.systemUptime)
        else { return }
        if panel.isVisible {
            hideDashboardPanel()
        } else {
            showDashboardPanel(relativeTo: sender)
        }
    }


    private func showDashboardPanel(relativeTo button: NSStatusBarButton) {
        guard let panel = dashboardPanel,
              let host = dashboardHost,
              !panel.isVisible
        else { return }

        dashboardInputSuppressionUntil =
            ProcessInfo.processInfo.systemUptime
            + DashboardClickDebouncer.interval
        let contentSize = resolvedDashboardSize(for: button)
        host.preferredContentSize = contentSize
        panel.setContentSize(contentSize)
        positionDashboardPanel(panel, relativeTo: button, size: contentSize)

        let appearance = dashboardAppearance
        host.view.appearance = appearance
        panel.appearance = appearance

        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        _ = panel.makeFirstResponder(nil)
        setDashboardPanelVisible(true)
    }

    private func positionDashboardPanel(
        _ panel: NSPanel,
        relativeTo button: NSStatusBarButton,
        size: NSSize)
    {
        let fallback = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = button.window?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? fallback
        let buttonScreenRect: NSRect
        if let window = button.window {
            buttonScreenRect = window.convertToScreen(
                button.convert(button.bounds, to: nil))
        } else {
            buttonScreenRect = NSRect(
                x: visible.maxX,
                y: visible.maxY,
                width: 0,
                height: 0)
        }

        let maximumX = max(visible.minX, visible.maxX - size.width)
        let maximumY = max(visible.minY, visible.maxY - size.height)
        let originX = min(
            max(buttonScreenRect.maxX - size.width, visible.minX),
            maximumX)
        let originY = min(
            max(buttonScreenRect.minY - size.height, visible.minY),
            maximumY)
        panel.setFrame(
            NSRect(
                x: originX,
                y: originY,
                width: size.width,
                height: size.height),
            display: false,
            animate: false)
    }

    private func setDashboardPanelVisible(_ visible: Bool) {
        guard dashboardPanelIsVisible != visible else { return }
        dashboardPanelIsVisible = visible

        if visible {
            dashboard.start()
            installDismissalMonitors()
            statusItem?.button?.highlight(true)
            reassertStatusButtonHighlight()
        } else {
            removeDismissalMonitors()
            statusItem?.button?.highlight(false)
            dashboardPanel?.resignKey()
        }

        NotificationCenter.default.post(
            name: .coreTopologyPanelVisibilityChanged,
            object: visible)
    }

    private func hideDashboardPanel() {
        dashboardInputSuppressionUntil = 0
        let wasLogicallyVisible = dashboardPanelIsVisible
        if dashboardPanel?.isVisible == true {
            dashboardPanel?.orderOut(nil)
        }
        dashboardPanel?.resignKey()

        if wasLogicallyVisible {
            setDashboardPanelVisible(false)
        } else {
            removeDismissalMonitors()
            statusItem?.button?.highlight(false)
        }
    }

    private func installDismissalMonitors() {
        guard localDismissalMonitor == nil,
              globalDismissalMonitor == nil
        else { return }

        let mouseAndEscape: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .keyDown
        ]
        localDismissalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: mouseAndEscape) { [weak self] event in
                guard let self, self.dashboardPanel?.isVisible == true else {
                    return event
                }

                if event.type == .keyDown {
                    if event.keyCode == 53 {
                        self.hideDashboardPanel()
                    }
                    return event
                }

                if ProcessInfo.processInfo.systemUptime
                    < self.dashboardInputSuppressionUntil {
                    return event
                }

                guard !self.shouldIgnoreMouseEvent(event) else {
                    return event
                }
                self.hideDashboardPanel()
                return event
            }

        globalDismissalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                let location = NSEvent.mouseLocation
                DispatchQueue.main.async { [weak self] in
                    self?.handleGlobalMouseDown(at: location)
                }
            }
    }

    private func removeDismissalMonitors() {
        if let monitor = localDismissalMonitor {
            NSEvent.removeMonitor(monitor)
            localDismissalMonitor = nil
        }
        if let monitor = globalDismissalMonitor {
            NSEvent.removeMonitor(monitor)
            globalDismissalMonitor = nil
        }
    }

    private func shouldIgnoreMouseEvent(_ event: NSEvent) -> Bool {
        let location = screenLocation(for: event)
        let region = dashboardClickRegion(
            at: location,
            panelFrame: dashboardPanel?.isVisible == true
                ? dashboardPanel?.frame
                : nil,
            statusButtonFrame: statusButtonScreenRect())
        if region != .outside {
            return true
        }

        guard let eventWindow = event.window else { return false }
        if let panel = dashboardPanel,
           panel.isVisible,
           isDescendant(eventWindow, of: panel) {
            return true
        }

        // SwiftUI RSS details and other dashboard popovers are separate
        // transient child windows. Keep their clicks in the dashboard.
        let statusWindow = statusItem?.button?.window
        if eventWindow !== dashboardPanel,
           eventWindow !== statusWindow,
           NSApp.windows.contains(where: { $0 === eventWindow }) {
            return true
        }
        return false
    }

    private func handleGlobalMouseDown(at location: NSPoint) {
        guard dashboardPanel?.isVisible == true else { return }
        guard ProcessInfo.processInfo.systemUptime
                >= dashboardInputSuppressionUntil
        else { return }
        guard !shouldIgnoreGlobalMouseLocation(location) else { return }
        hideDashboardPanel()
    }

    private func shouldIgnoreGlobalMouseLocation(_ location: NSPoint) -> Bool {
        let region = dashboardClickRegion(
            at: location,
            panelFrame: dashboardPanel?.isVisible == true
                ? dashboardPanel?.frame
                : nil,
            statusButtonFrame: statusButtonScreenRect())
        if region != .outside {
            return true
        }

        let statusWindow = statusItem?.button?.window
        return NSApp.windows.contains { window in
            window !== dashboardPanel
                && window !== statusWindow
                && window.isVisible
                && window.frame.contains(location)
        }
    }

    private func screenLocation(for event: NSEvent) -> NSPoint {
        if let window = event.window {
            return window.convertToScreen(
                NSRect(origin: event.locationInWindow, size: .zero)).origin
        }
        return NSEvent.mouseLocation
    }

    private func isDescendant(_ window: NSWindow, of ancestor: NSWindow) -> Bool {
        var current: NSWindow? = window
        while let candidate = current {
            if candidate === ancestor {
                return true
            }
            current = candidate.parent
        }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        hideDashboardPanel()
        removeDismissalMonitors()
        dashboardPanel?.resignKey()
        // The toggle lives in this app, so quitting releases its wake lock —
        // never leave a headless caffeinate with no visible off switch.
        dashboard.caffeinate.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let button = self.statusItem?.button
            else { return }
            self.showDashboardPanel(relativeTo: button)
        }
        return false
    }
}
