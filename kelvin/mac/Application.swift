import AppKit
import CoreText
import Darwin
import SwiftUI

private struct DisplayState: Equatable {
    var snapshot = Snapshot()
    var now: Int64 = Int64(Date().timeIntervalSince1970)
}

private final class Display: ObservableObject {
    @Published private(set) var state = DisplayState()

    func update(snapshot: Snapshot, now: Int64) {
        if snapshot == state.snapshot {
            // Relative ages and reset countdowns only change at minute granularity,
            // except when a quota crosses its reset boundary.
            let elapsed = now - state.now
            let crossedReset = snapshot.accounts.contains { account in
                account.windows.contains { $0.reset > state.now && $0.reset <= now }
            }
            let crossedDay = !Calendar.current.isDate(
                Date(timeIntervalSince1970: Double(state.now)),
                inSameDayAs: Date(timeIntervalSince1970: Double(now))
            )
            if elapsed >= 0 && elapsed < 30 && !crossedReset && !crossedDay { return }
        }
        let next = DisplayState(snapshot: snapshot, now: now)
        guard next != state else { return }
        state = next
    }
}

private enum SurfaceKind {
    case popover
    case desktop
    case popout
}

private struct Surface: View {
    @ObservedObject var display: Display
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var navigation: NavigationState
    @ObservedObject var hoverState: HoverPopoutState
    let kind: SurfaceKind
    let refresh: () -> Void
    var onPopOut: (() -> Void)? = nil

    var body: some View {
        switch kind {
        case .desktop:
            KelvinWidget(snapshot: display.state.snapshot, now: display.state.now)
        case .popover:
            KelvinPanel(
                snapshot: display.state.snapshot,
                now: display.state.now,
                preferences: preferences,
                navigation: navigation,
                hoverState: hoverState,
                isPopout: false,
                refresh: refresh,
                onPopOut: onPopOut
            )
        case .popout:
            KelvinPanel(
                snapshot: display.state.snapshot,
                now: display.state.now,
                preferences: preferences,
                navigation: navigation,
                hoverState: hoverState,
                isPopout: true,
                refresh: refresh,
                onPopOut: nil
            )
        }
    }
}

private struct FileStamp: Equatable {
    let ino: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    static func read(path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
    }
}

@MainActor
private final class MenuHost: NSObject, NSApplicationDelegate {
    private let panelDisplay = Display()
    private let widgetDisplay = Display()
    private let popoutDisplay = Display()
    private let preferences = PreferencesStore()
    private let navigation = NavigationState()
    private let hoverState = HoverPopoutState()
    private var latestSnapshot = Snapshot()
    private var panelVisible = false
    private var desktopVisible = false
    private var popoutVisible = false
    private var panelTimer: Timer?
    private var popoutTimer: Timer?
    private var widgetBoundaryTimer: Timer?
    private var shell: KelvinShell?
    private var child: Process?
    private var source: DispatchSourceFileSystemObject?
    private var stopping = false
    private var lastSnapshotStamp: FileStamp?
    private var lastData: Data?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let refresh: () -> Void = { [weak self] in
            try? Data().write(to: Storage.refresh, options: .atomic)
            self?.setStatus("Updating")
        }
        let popOut: () -> Void = { [weak self] in
            self?.hoverState.hideImmediately()
            self?.shell?.presentPopout()
        }
        let shell = KelvinShell(
            panel: AnyView(Surface(display: panelDisplay, preferences: preferences, navigation: navigation, hoverState: hoverState, kind: .popover, refresh: refresh, onPopOut: popOut)),
            widget: AnyView(Surface(display: widgetDisplay, preferences: preferences, navigation: navigation, hoverState: hoverState, kind: .desktop, refresh: refresh)),
            popout: AnyView(Surface(display: popoutDisplay, preferences: preferences, navigation: navigation, hoverState: hoverState, kind: .popout, refresh: refresh)),
            sideHistory: AnyView(QuotaSidePopoutView(state: hoverState)),
            refresh: refresh
        )
        hoverState.onShowRequested = { [weak self] source in
            self?.shell?.showSideHistory(for: source)
        }
        hoverState.onHideRequested = { [weak self] in
            self?.shell?.hideSideHistory()
        }
        shell.onSideHistoryDismissed = { [weak self] in
            self?.hoverState.clearWithoutCallback()
        }
        shell.onSelectView = { [weak self] view in
            guard let self else { return }
            self.preferences.showingSettings = false
            self.navigation.select(view)
            if view != .limits && view != .home {
                self.hoverState.hideImmediately()
            }
        }
        shell.onStepPeriod = { [weak self] delta in
            guard let self else { return }
            self.preferences.showingSettings = false
            self.navigation.stepPeriod(delta)
        }
        shell.onEscapeSettings = { [weak self] in
            guard let self, self.preferences.showingSettings else { return false }
            self.preferences.showingSettings = false
            return true
        }
        shell.onPanelVisibilityChanged = { [weak self] visible in
            self?.setPanelVisible(visible)
        }
        shell.onDesktopVisibilityChanged = { [weak self] visible in
            self?.setDesktopVisible(visible)
        }
        shell.onPopoutVisibilityChanged = { [weak self] visible in
            self?.setPopoutVisible(visible)
        }
        shell.currentMenuBarMode = { [weak self] in
            self?.preferences.menuBarMode ?? .tokens
        }
        shell.onSelectMenuBarMode = { [weak self] mode in
            self?.preferences.setMenuBarMode(mode)
        }
        shell.currentMenuBarProviders = { [weak self] in
            self?.preferences.menuBarProviders ?? []
        }
        shell.availableMenuBarProviders = { [weak self] in
            guard let self else { return [] }
            return MenuBarRenderer.availableProviders(in: self.latestSnapshot)
        }
        shell.onToggleMenuBarProvider = { [weak self] name in
            guard let self else { return }
            if !self.preferences.menuBarMode.isLimitsMode {
                self.preferences.setMenuBarMode(.barsAllSessions)
            }
            self.preferences.toggleMenuBarProvider(name)
        }
        shell.onClearMenuBarProviders = { [weak self] in
            self?.preferences.setMenuBarProviders([])
        }
        shell.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.hoverState.hideImmediately()
            self.preferences.refreshRuntimeInfo()
            self.preferences.showingSettings = true
        }
        shell.onImportHistory = { [weak self] in
            self?.runImportHistory()
        }
        shell.onLoginStatusChanged = { [weak self] in
            self?.preferences.refreshRuntimeInfo()
        }
        preferences.onMenuBarModeChanged = { [weak self] _ in
            self?.updateStatusItem()
        }
        preferences.onMenuBarProvidersChanged = { [weak self] _ in
            self?.updateStatusItem()
        }
        preferences.onDesktopWidgetToggled = { [weak self] show in
            self?.shell?.setDesktopVisible(show)
        }
        preferences.onLoginToggled = { [weak self] in
            self?.shell?.toggleLogin()
        }
        preferences.onImportHistory = { [weak self] in
            self?.runImportHistory()
        }
        self.shell = shell
        shell.show()
        updateStatusItem()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(calendarDayChanged),
            name: .NSCalendarDayChanged,
            object: nil
        )

        let descriptor = open(Storage.directory.path, O_EVTONLY)
        if descriptor >= 0 {
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .rename], queue: .main)
            watch.setCancelHandler { close(descriptor) }
            watch.setEventHandler { [weak self] in self?.reload() }
            source = watch
            watch.resume()
        }
        reload()
        shell.prewarmPanel { [weak self] in
            guard let self else { return }
            KelvinFonts.warmUp()
            self.panelDisplay.update(snapshot: self.latestSnapshot,
                                     now: Int64(Date().timeIntervalSince1970))
        }
        startDaemon()
    }

    private func runImportHistory() {
        guard !preferences.isImporting else { return }
        preferences.isImporting = true
        preferences.importStatus = "Importing…"
        let snap = latestSnapshot
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let report = QuotaImporter.importAll(currentSnapshot: snap, triggerRefresh: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.preferences.isImporting = false
                self.preferences.importStatus = report.summary
            }
        }
    }

    private func setStatus(_ status: String) {
        guard latestSnapshot.status != status else { return }
        latestSnapshot.status = status
        lastData = nil
        lastSnapshotStamp = nil
        let now = Int64(Date().timeIntervalSince1970)
        if panelVisible { panelDisplay.update(snapshot: latestSnapshot, now: now) }
        if popoutVisible { popoutDisplay.update(snapshot: latestSnapshot, now: now) }
        if desktopVisible { widgetDisplay.update(snapshot: latestSnapshot, now: now) }
        if hoverState.accountID != nil { hoverState.update(snapshot: latestSnapshot, now: now) }
    }

    private func setPopoutVisible(_ visible: Bool) {
        popoutVisible = visible
        if visible {
            popoutDisplay.update(snapshot: latestSnapshot, now: Int64(Date().timeIntervalSince1970))
            if popoutTimer == nil {
                let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.popoutVisible else { return }
                        let now = Int64(Date().timeIntervalSince1970)
                        self.popoutDisplay.update(snapshot: self.latestSnapshot, now: now)
                        if self.hoverState.accountID != nil, self.hoverState.anchorSource == .popout {
                            self.hoverState.update(snapshot: self.latestSnapshot, now: now)
                        }
                    }
                }
                timer.tolerance = 3
                RunLoop.main.add(timer, forMode: .common)
                popoutTimer = timer
            }
        } else {
            popoutTimer?.invalidate()
            popoutTimer = nil
            if hoverState.anchorSource == .popout {
                hoverState.hideImmediately()
            }
        }
    }

    private func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        if visible {
            panelDisplay.update(snapshot: latestSnapshot, now: Int64(Date().timeIntervalSince1970))
            if panelTimer == nil {
                let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.panelVisible else { return }
                        let now = Int64(Date().timeIntervalSince1970)
                        self.panelDisplay.update(snapshot: self.latestSnapshot, now: now)
                        if self.hoverState.accountID != nil, self.hoverState.anchorSource == .popover {
                            self.hoverState.update(snapshot: self.latestSnapshot, now: now)
                        }
                    }
                }
                timer.tolerance = 3
                RunLoop.main.add(timer, forMode: .common)
                panelTimer = timer
            }
        } else {
            panelTimer?.invalidate()
            panelTimer = nil
            if hoverState.anchorSource == .popover {
                hoverState.hideImmediately()
            }
        }
    }

    private func setDesktopVisible(_ visible: Bool) {
        desktopVisible = visible
        if preferences.desktopWidgetVisible != visible {
            preferences.desktopWidgetVisible = visible
        }
        if visible {
            widgetDisplay.update(snapshot: latestSnapshot, now: Int64(Date().timeIntervalSince1970))
            scheduleWidgetBoundaryTimer()
        } else {
            widgetBoundaryTimer?.invalidate()
            widgetBoundaryTimer = nil
        }
    }

    private func updateStatusItem(now: Int64 = Int64(Date().timeIntervalSince1970)) {
        let content = MenuBarRenderer.content(
            for: latestSnapshot,
            mode: preferences.menuBarMode,
            providers: preferences.menuBarProviders,
            now: now
        )
        shell?.updateStatusItem(content)
    }

    @objc private func calendarDayChanged() {
        let now = Int64(Date().timeIntervalSince1970)
        updateStatusItem(now: now)
        guard desktopVisible else { return }
        widgetDisplay.update(snapshot: latestSnapshot, now: now)
        scheduleWidgetBoundaryTimer()
    }

    private func scheduleWidgetBoundaryTimer() {
        widgetBoundaryTimer?.invalidate()
        widgetBoundaryTimer = nil
        guard desktopVisible else { return }
        let nowDate = Date()
        let now = Int64(nowDate.timeIntervalSince1970)
        var nextBoundary: Date?
        if let midnight = Calendar.current.dateInterval(of: .day, for: nowDate)?.end,
           midnight > nowDate {
            nextBoundary = midnight
        }
        for account in latestSnapshot.accounts {
            for quota in account.windows where quota.reset > now {
                let resetDate = Date(timeIntervalSince1970: Double(quota.reset))
                if nextBoundary == nil || resetDate < nextBoundary! {
                    nextBoundary = resetDate
                }
            }
        }
        guard let fireDate = nextBoundary else { return }
        let delay = max(1, fireDate.timeIntervalSince(nowDate) + 1)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWidgetBoundary()
            }
        }
        timer.tolerance = min(5, delay * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        widgetBoundaryTimer = timer
    }

    private func handleWidgetBoundary() {
        widgetBoundaryTimer = nil
        let now = Int64(Date().timeIntervalSince1970)
        updateStatusItem(now: now)
        guard desktopVisible else { return }
        widgetDisplay.update(snapshot: latestSnapshot, now: now)
        scheduleWidgetBoundaryTimer()
    }

    private func reload() {
        let path = Storage.snapshot.path
        guard let stamp = FileStamp.read(path: path), stamp != lastSnapshotStamp else { return }
        guard let data = try? Data(contentsOf: Storage.snapshot) else { return }
        lastSnapshotStamp = stamp
        guard lastData != data else { return }
        lastData = data
        guard let value = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        guard value != latestSnapshot else { return }
        latestSnapshot = value
        let now = Int64(Date().timeIntervalSince1970)
        updateStatusItem(now: now)
        if panelVisible { panelDisplay.update(snapshot: value, now: now) }
        if popoutVisible { popoutDisplay.update(snapshot: value, now: now) }
        if hoverState.accountID != nil { hoverState.update(snapshot: value, now: now) }
        if desktopVisible {
            widgetDisplay.update(snapshot: value, now: now)
            scheduleWidgetBoundaryTimer()
        }
        publishWidget(value)
    }

    private func startDaemon() {
        guard !stopping, let executable = Bundle.main.executableURL else { return }
        let task = Process()
        task.executableURL = executable
        task.arguments = ["--daemon", "--parent", String(getpid())]
        if CommandLine.arguments.contains("--viewer") { task.arguments?.append("--viewer") }
        task.standardInput = FileHandle.nullDevice
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                self?.startDaemon()
            }
        }
        do { try task.run(); child = task } catch { setStatus("Daemon unavailable") }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopping = true
        hoverState.hideImmediately()
        panelTimer?.invalidate()
        panelTimer = nil
        popoutTimer?.invalidate()
        popoutTimer = nil
        widgetBoundaryTimer?.invalidate()
        widgetBoundaryTimer = nil
        source?.cancel()
        if child?.isRunning == true { child?.terminate() }
    }
}

@main
struct Kelvin {
    @MainActor static func main() throws {
        umask(0o077)
        let args = CommandLine.arguments
        if args.contains("--import-history") {
            try Storage.prepare()
            let report = QuotaImporter.importAll(currentSnapshot: Storage.current(), triggerRefresh: true)
            print(report.summary)
            exit(0)
        }
        if args.contains("--inspect") || args.contains("--daemon") || args.contains("--once") {
            if !args.contains("--inspect") { try Storage.prepare() }
            let status = kelvin_daemon(args.contains("--daemon") && !args.contains("--inspect") ? 0 : 1)
            if blood_last_trap_code() != 0 { exit(70) }
            exit(status)
        }
        try Storage.prepare()
        let app = NSApplication.shared
        let host = MenuHost()
        app.delegate = host
        withExtendedLifetime(host) { app.run() }
    }
}
