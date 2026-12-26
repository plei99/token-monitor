import AppKit
import QuartzCore
import ServiceManagement
import SwiftUI

/// AppKit owns the status item, window placement and login item. The two
/// hosted views observe visibility-gated state and never own a collector.
@MainActor
final class KelvinShell: NSObject, NSWindowDelegate {
    private let panel: MenuPanel
    private let widgetView: AnyView
    private var desktop: DesktopPanel?
    private let refresh: () -> Void
    private var item: NSStatusItem?
    private var title = "Σ"
    private var panelVisible = false
    private var panelPrewarmed = false
    private var visibilityGeneration: UInt64 = 0
    private var lastResignDismissTime: TimeInterval = 0
    private static let widgetKey = "desktopWidgetVisible"
    private static let placementKey = "KelvinDesktopWidget"

    var onPanelVisibilityChanged: ((Bool) -> Void)?
    var onDesktopVisibilityChanged: ((Bool) -> Void)?

    private var desktopVisible: Bool { desktop?.isVisible == true }

    init(panel: AnyView, widget: AnyView, refresh: @escaping () -> Void) {
        self.panel = MenuPanel(view: panel, size: NSSize(width: 360, height: 590))
        self.widgetView = widget
        self.refresh = refresh
        super.init()
        self.panel.title = "Token Monitor"
        self.panel.level = .popUpMenu
        self.panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.panel.delegate = self
        self.panel.refresh = refresh
        self.panel.onDismiss = { [weak self] in self?.dismiss() }
        self.panel.alphaValue = 0
        self.panel.ignoresMouseEvents = true
        self.panel.allowKey = false
    }

    func show() {
        guard item == nil else { return }
        NSApp.setActivationPolicy(.accessory)
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = status
        status.autosaveName = "TokenMonitor"
        if let button = status.button {
            button.target = self
            button.action = #selector(pressed)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.toolTip = "Token Monitor · Right-click for options"
            button.setAccessibilityHelp("Show usage. Control-click for options.")
            button.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Options") { [weak self] in
                    self?.showOptions()
                    return true
                }
            ])
        }
        updateTitle(title)
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(dismiss),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        UserDefaults.standard.register(defaults: [Self.widgetKey: true])
        if UserDefaults.standard.bool(forKey: Self.widgetKey) { presentDesktop() }
    }

    /// Warm the menu panel fonts and layout on the next runloop turn, then order out
    /// cleanly so no invisible window remains in WindowServer/Accessibility while closed.
    func prewarmPanel(_ prepare: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.panelVisible, !self.panelPrewarmed else { return }
            self.panelPrewarmed = true
            prepare()
            self.panel.alphaValue = 0
            self.panel.ignoresMouseEvents = true
            self.panel.allowKey = false
            self.positionPanel()
            self.panel.orderFrontRegardless()
            self.panel.contentView?.layoutSubtreeIfNeeded()
            self.panel.displayIfNeeded()
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.panel.ignoresMouseEvents = false
        }
    }

    func updateTitle(_ title: String) {
        let next = title.isEmpty ? "Σ" : title
        guard let button = item?.button else {
            self.title = next
            return
        }
        guard next != self.title || button.title != next else { return }
        self.title = next
        button.title = next
        button.setAccessibilityLabel("Token Monitor, \(next)")
        if panelVisible { positionPanel() }
    }

    @objc private func pressed() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            showOptions()
        } else if panelVisible {
            dismiss()
        } else if event?.type == .leftMouseDown,
                  ProcessInfo.processInfo.systemUptime - lastResignDismissTime < 0.12 {
            // Dismissed moments ago by resignKey from the same mouse-down on the status button.
            return
        } else {
            presentPanel()
        }
    }

    private func presentPanel() {
        panelVisible = true
        panelPrewarmed = true
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        onPanelVisibilityChanged?(true)
        positionPanel()
        panel.allowKey = true
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        CATransaction.flush()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panelVisible, self.visibilityGeneration == generation else { return }
            self.panel.makeKey()
            self.item?.button?.highlight(true)
        }
    }

    private func positionPanel() {
        guard let screen = item?.button?.window?.screen ?? NSScreen.main else { return }
        // Auto-hidden menu bars and an item awaiting its first layout can
        // report a zero-height frame when opened from the desktop widget.
        guard let button = item?.button, let window = button.window,
              !window.frame.isEmpty, !button.bounds.isEmpty else {
            panel.position(x: screen.visibleFrame.maxX - panel.frame.width - 6,
                           y: screen.visibleFrame.maxY - panel.frame.height - 4, on: screen)
            return
        }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        panel.position(x: anchor.midX - panel.frame.width / 2,
                       y: anchor.minY - panel.frame.height - 4, on: screen)
    }

    @objc private func dismiss() {
        guard panelVisible else { return }
        panelVisible = false
        visibilityGeneration &+= 1
        item?.button?.highlight(false)
        panel.allowKey = false
        panel.orderOut(nil)
        onPanelVisibilityChanged?(false)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard panelVisible else { return }
        // Clicking the status item toggles via mouse-down; avoid closing here
        // and immediately reopening in pressed().
        if let button = item?.button, let window = button.window,
           window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation),
           NSEvent.pressedMouseButtons != 0 { return }
        lastResignDismissTime = ProcessInfo.processInfo.systemUptime
        dismiss()
    }

    private func ensureDesktop() -> DesktopPanel {
        if let desktop { return desktop }
        let panel = DesktopPanel(view: widgetView, size: NSSize(width: 324, height: 184))
        panel.title = "Token Monitor widget"
        panel.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isMovable = true
        panel.openMenu = { [weak self] in self?.showOptions() }
        panel.openPanel = { [weak self] in self?.presentPanel() }
        desktop = panel
        return panel
    }

    private func presentDesktop() {
        guard let screen = NSScreen.main else { return }
        onDesktopVisibilityChanged?(true)
        let desktop = ensureDesktop()
        if !desktop.setFrameUsingName(Self.placementKey) {
            desktop.position(x: screen.visibleFrame.maxX - desktop.frame.width - 18,
                             y: screen.visibleFrame.maxY - desktop.frame.height - 18, on: screen)
        }
        desktop.setFrameAutosaveName(Self.placementKey)
        desktop.orderFrontRegardless()
        constrainDesktop()
    }

    private func constrainDesktop() {
        guard let desktop, let screen = desktop.screen ?? NSScreen.main else { return }
        desktop.position(x: desktop.frame.minX, y: desktop.frame.minY, on: screen)
    }

    @objc private func displaysChanged() {
        if panelVisible { positionPanel() }
        if desktopVisible { constrainDesktop() }
    }

    @objc private func toggleDesktop() {
        let show = !desktopVisible
        UserDefaults.standard.set(show, forKey: Self.widgetKey)
        if show {
            presentDesktop()
        } else {
            desktop?.orderOut(nil)
            onDesktopVisibilityChanged?(false)
        }
    }

    @objc private func requestRefresh() { refresh() }

    private func showOptions() {
        dismiss()
        let menu = NSMenu()
        func add(_ name: String, _ action: Selector, key: String = "", enabled: Bool = false) {
            let entry = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            entry.target = self
            entry.state = enabled ? .on : .off
        }
        add("Refresh", #selector(requestRefresh), key: "r")
        menu.addItem(.separator())
        add("Desktop Widget", #selector(toggleDesktop), enabled: desktopVisible)
        let state = SMAppService.mainApp.status
        add(state == .requiresApproval ? "Approve Open at Login…" : "Open at Login",
            #selector(toggleLogin), enabled: state == .enabled)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Token Monitor", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q").target = NSApp
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private class HostedPanel: NSPanel {
    init(view: AnyView, size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        contentView = host
    }

    func position(x: CGFloat, y: CGFloat, on screen: NSScreen) {
        let area = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        let origin = NSPoint(x: max(area.minX, min(x.rounded(), area.maxX - frame.width)),
                             y: max(area.minY, min(y.rounded(), area.maxY - frame.height)))
        if frame.origin != origin {
            setFrameOrigin(origin)
        }
    }
}

private final class MenuPanel: HostedPanel {
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
    var refresh: (() -> Void)?
    var onDismiss: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "r": refresh?()
            case "w": onDismiss?()
            case "q": NSApp.terminate(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { onDismiss?() }
}

private final class DesktopPanel: HostedPanel {
    override var canBecomeKey: Bool { false }
    var openMenu: (() -> Void)?
    var openPanel: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown: openMenu?()
        case .leftMouseDown:
            if event.modifierFlags.contains(.control) { openMenu?() }
            else if event.clickCount == 2 { openPanel?() }
            else { performDrag(with: event) }
        default: super.sendEvent(event)
        }
    }
}
