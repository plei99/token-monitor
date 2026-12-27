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
    private let popoutView: AnyView
    private let sideHistoryView: AnyView
    private var desktop: DesktopPanel?
    private var popout: PopoutWindow?
    private var sidePanel: SideHistoryPanel?
    private var sideAnchorSource: HoverAnchorSource = .popover
    private let refresh: () -> Void
    private var item: NSStatusItem?
    private var lastStatusContent: MenuBarContent?
    private var panelVisible = false
    private var panelPrewarmed = false
    private var visibilityGeneration: UInt64 = 0
    private var lastResignDismissTime: TimeInterval = 0
    private static let widgetKey = "desktopWidgetVisible"
    private static let placementKey = "KelvinDesktopWidget"
    private static let popoutPlacementKey = "TokenMonitorPopoutWindow"

    var onPanelVisibilityChanged: ((Bool) -> Void)?
    var onDesktopVisibilityChanged: ((Bool) -> Void)?
    var onPopoutVisibilityChanged: ((Bool) -> Void)?
    var onSideHistoryDismissed: (() -> Void)?
    var onSelectView: ((MainView) -> Void)?
    var onStepPeriod: ((Int) -> Void)?
    var onEscapeSettings: (() -> Bool)?
    var currentMenuBarMode: (() -> MenuBarMode)?
    var onSelectMenuBarMode: ((MenuBarMode) -> Void)?
    var currentMenuBarProviders: (() -> [String])?
    var availableMenuBarProviders: (() -> [String])?
    var onToggleMenuBarProvider: ((String) -> Void)?
    var onClearMenuBarProviders: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onImportHistory: (() -> Void)?
    var onLoginStatusChanged: (() -> Void)?

    private var desktopVisible: Bool { desktop?.isVisible == true }

    init(panel: AnyView, widget: AnyView, popout: AnyView, sideHistory: AnyView, refresh: @escaping () -> Void) {
        self.panel = MenuPanel(view: panel, size: NSSize(width: 360, height: 590), cornerRadius: 14, material: .popover)
        self.widgetView = widget
        self.popoutView = popout
        self.sideHistoryView = sideHistory
        self.refresh = refresh
        super.init()
        self.panel.title = "Token Monitor"
        self.panel.level = .popUpMenu
        self.panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.panel.delegate = self
        self.panel.refresh = refresh
        self.panel.onOpenSettings = { [weak self] in self?.openSettings() }
        self.panel.onDismiss = { [weak self] in self?.dismiss() }
        self.panel.onEscape = { [weak self] in
            guard let self else { return }
            if self.onEscapeSettings?() == true { return }
            self.dismiss()
        }
        self.panel.onSelectView = { [weak self] view in self?.onSelectView?(view) }
        self.panel.onStepPeriod = { [weak self] delta in self?.onStepPeriod?(delta) }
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
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            button.toolTip = "Token Monitor · Right-click for options"
            button.setAccessibilityHelp("Show usage. Control-click for options.")
            button.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Options") { [weak self] in
                    self?.showOptions()
                    return true
                }
            ])
        }
        updateStatusItem(MenuBarContent(
            title: "Σ",
            bars: nil,
            tooltip: "Token Monitor · Right-click for options",
            accessibilityLabel: "Token Monitor"
        ))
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

    func updateStatusItem(_ content: MenuBarContent) {
        guard let button = item?.button else {
            lastStatusContent = content
            return
        }
        guard content != lastStatusContent else { return }
        lastStatusContent = content
        if let pair = content.bars {
            button.image = MenuBarRenderer.barsImage(pair)
            button.imagePosition = .imageOnly
            button.title = ""
        } else {
            button.image = nil
            button.imagePosition = .noImage
            button.title = content.title.isEmpty ? "Σ" : content.title
        }
        button.toolTip = content.tooltip
        button.setAccessibilityLabel(content.accessibilityLabel)
        if panelVisible { positionPanel() }
    }

    func openSettings() {
        onOpenSettings?()
        if !panelVisible {
            presentPanel()
        }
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
                       y: anchor.minY - panel.frame.height - 6, on: screen)
    }

    @objc private func dismiss() {
        guard panelVisible else { return }
        panelVisible = false
        visibilityGeneration &+= 1
        item?.button?.highlight(false)
        if sideAnchorSource == .popover {
            hideSideHistory()
            onSideHistoryDismissed?()
        }
        panel.allowKey = false
        panel.orderOut(nil)
        onPanelVisibilityChanged?(false)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === panel, panelVisible else { return }
        // Clicking the status item toggles via mouse-down; avoid closing here
        // and immediately reopening in pressed().
        if let button = item?.button, let window = button.window,
           window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation),
           NSEvent.pressedMouseButtons != 0 { return }
        lastResignDismissTime = ProcessInfo.processInfo.systemUptime
        dismiss()
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === popout {
            if sideAnchorSource == .popout {
                hideSideHistory()
                onSideHistoryDismissed?()
            }
            onPopoutVisibilityChanged?(false)
        }
    }

    func windowWillMiniaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === popout, sideAnchorSource == .popout {
            hideSideHistory()
            onSideHistoryDismissed?()
        }
    }

    func windowDidMove(_ notification: Notification) {
        if (notification.object as? NSWindow) === popout,
           sideAnchorSource == .popout,
           sidePanel?.isVisible == true {
            positionSideHistory(for: .popout)
        }
    }

    func windowDidResize(_ notification: Notification) {
        if (notification.object as? NSWindow) === popout,
           sideAnchorSource == .popout,
           sidePanel?.isVisible == true {
            positionSideHistory(for: .popout)
        }
    }

    private func ensureSidePanel() -> SideHistoryPanel {
        if let sidePanel { return sidePanel }
        let panel = SideHistoryPanel(view: sideHistoryView, size: NSSize(width: 320, height: 430), cornerRadius: 14, material: .popover)
        panel.title = "Quota History"
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        sidePanel = panel
        return panel
    }

    private func anchorWindow(for source: HoverAnchorSource) -> NSWindow? {
        switch source {
        case .popover: return panelVisible ? panel : nil
        case .popout: return (popout?.isVisible == true) ? popout : nil
        }
    }

    func showSideHistory(for source: HoverAnchorSource) {
        guard anchorWindow(for: source) != nil else {
            hideSideHistory()
            return
        }
        sideAnchorSource = source
        let side = ensureSidePanel()
        positionSideHistory(for: source)
        if !side.isVisible {
            side.orderFrontRegardless()
            CATransaction.flush()
        }
    }

    func hideSideHistory() {
        guard let sidePanel, sidePanel.isVisible else { return }
        sidePanel.orderOut(nil)
    }

    private func positionSideHistory(for source: HoverAnchorSource) {
        guard let side = sidePanel,
              let anchor = anchorWindow(for: source),
              let screen = anchor.screen ?? item?.button?.window?.screen ?? NSScreen.main else { return }
        let anchorFrame = anchor.frame
        let visible = screen.visibleFrame
        let sideWidth = side.frame.width
        let sideHeight = side.frame.height
        let x: CGFloat
        if anchorFrame.maxX + 8 + sideWidth <= visible.maxX {
            x = anchorFrame.maxX + 8
        } else {
            x = anchorFrame.minX - sideWidth - 8
        }
        let y = anchorFrame.maxY - sideHeight - 36
        side.position(x: x, y: y, on: screen)
    }

    private func ensurePopout() -> PopoutWindow {
        if let popout { return popout }
        let window = PopoutWindow(view: popoutView, size: NSSize(width: 380, height: 620))
        window.title = "Token Monitor"
        window.delegate = self
        window.refresh = refresh
        window.onOpenSettings = { [weak self] in
            self?.onOpenSettings?()
        }
        window.onSelectView = { [weak self] view in
            self?.onSelectView?(view)
        }
        window.onStepPeriod = { [weak self] delta in
            self?.onStepPeriod?(delta)
        }
        window.onEscapeSettings = { [weak self] in
            self?.onEscapeSettings?() ?? false
        }
        popout = window
        return window
    }

    func presentPopout() {
        let anchorFrame = panelVisible ? panel.frame : nil
        dismiss()
        onPopoutVisibilityChanged?(true)
        let window = ensurePopout()
        if !window.isVisible {
            if !window.setFrameUsingName(Self.popoutPlacementKey) {
                let screen = item?.button?.window?.screen ?? NSScreen.main
                if let anchorFrame, let screen {
                    let area = screen.visibleFrame.insetBy(dx: 12, dy: 12)
                    let x = max(area.minX, min(anchorFrame.minX, area.maxX - window.frame.width))
                    let y = max(area.minY, min(anchorFrame.maxY - window.frame.height, area.maxY - window.frame.height))
                    window.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
                } else {
                    window.center()
                }
            }
            window.setFrameAutosaveName(Self.popoutPlacementKey)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func ensureDesktop() -> DesktopPanel {
        if let desktop { return desktop }
        let panel = DesktopPanel(view: widgetView, size: NSSize(width: 324, height: 184), cornerRadius: 16, material: .hudWindow)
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
        if sidePanel?.isVisible == true { positionSideHistory(for: sideAnchorSource) }
    }

    func setDesktopVisible(_ show: Bool) {
        guard show != desktopVisible else { return }
        UserDefaults.standard.set(show, forKey: Self.widgetKey)
        if show {
            presentDesktop()
        } else {
            desktop?.orderOut(nil)
            onDesktopVisibilityChanged?(false)
        }
    }

    @objc private func toggleDesktop() {
        setDesktopVisible(!desktopVisible)
    }

    @objc private func requestRefresh() { refresh() }

    @objc private func openSettingsFromMenu() {
        openSettings()
    }

    @objc private func importHistoryFromMenu() {
        onImportHistory?()
    }

    @objc private func openPopoutFromMenu() {
        presentPopout()
    }

    @objc private func selectMenuBarMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = MenuBarMode(rawValue: raw) else { return }
        onSelectMenuBarMode?(mode)
    }

    @objc private func clearMenuBarProviders() {
        onClearMenuBarProviders?()
    }

    @objc private func toggleMenuBarProvider(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        onToggleMenuBarProvider?(name)
    }

    private func showOptions() {
        dismiss()
        let menu = NSMenu()
        func add(_ name: String, _ action: Selector, key: String = "", enabled: Bool = false) {
            let entry = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            entry.target = self
            entry.state = enabled ? .on : .off
        }
        add("Refresh", #selector(requestRefresh), key: "r")
        add("Open Window", #selector(openPopoutFromMenu))
        add("Settings…", #selector(openSettingsFromMenu), key: ",")
        add("Import Quota History…", #selector(importHistoryFromMenu))
        menu.addItem(.separator())

        let barItem = NSMenuItem(title: "Menu Bar Display", action: nil, keyEquivalent: "")
        let barSubmenu = NSMenu()
        let activeMode = currentMenuBarMode?() ?? .tokens
        for (groupIdx, group) in MenuBarMode.Group.allCases.enumerated() {
            if groupIdx > 0 { barSubmenu.addItem(.separator()) }
            for mode in MenuBarMode.allCases where mode.group == group {
                let entry = barSubmenu.addItem(withTitle: mode.title, action: #selector(selectMenuBarMode(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = mode.rawValue
                entry.state = mode == activeMode ? .on : .off
            }
        }
        barItem.submenu = barSubmenu
        menu.addItem(barItem)

        let provItem = NSMenuItem(title: "Menu Bar Limits Provider", action: nil, keyEquivalent: "")
        let provSubmenu = NSMenu()
        let selectedProviders = currentMenuBarProviders?() ?? []
        let autoEntry = provSubmenu.addItem(withTitle: "Auto (All Providers)", action: #selector(clearMenuBarProviders), keyEquivalent: "")
        autoEntry.target = self
        autoEntry.state = selectedProviders.isEmpty ? .on : .off
        var providers = availableMenuBarProviders?() ?? []
        for selected in selectedProviders where !providers.contains(where: { $0.lowercased() == selected.lowercased() }) {
            providers.append(selected)
        }
        if !providers.isEmpty {
            provSubmenu.addItem(.separator())
            for name in providers {
                let entry = provSubmenu.addItem(withTitle: name, action: #selector(toggleMenuBarProvider(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = name
                entry.state = selectedProviders.contains(where: { $0.lowercased() == name.lowercased() }) ? .on : .off
            }
        }
        provItem.submenu = provSubmenu
        menu.addItem(provItem)

        add("Desktop Widget", #selector(toggleDesktop), enabled: desktopVisible)
        let state = SMAppService.mainApp.status
        add(state == .requiresApproval ? "Approve Open at Login…" : "Open at Login",
            #selector(toggleLogin), enabled: state == .enabled)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Token Monitor", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q").target = NSApp
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc func toggleLogin() {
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
        onLoginStatusChanged?()
    }
}

private func continuousCornerMaskImage(radius: CGFloat) -> NSImage {
    let edge = radius * 2 + 2
    let size = NSSize(width: edge, height: edge)
    let image = NSImage(size: size, flipped: false) { rect in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        let shape = CALayer()
        shape.frame = rect
        shape.backgroundColor = NSColor.black.cgColor
        shape.cornerRadius = radius
        shape.cornerCurve = .continuous
        shape.render(in: ctx)
        return true
    }
    image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    image.resizingMode = .stretch
    return image
}

private func makeVibrantContainer(
    hosting view: AnyView,
    size: NSSize,
    material: NSVisualEffectView.Material,
    state: NSVisualEffectView.State,
    cornerRadius: CGFloat
) -> NSVisualEffectView {
    let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
    effect.material = material
    effect.blendingMode = .behindWindow
    effect.state = state
    effect.autoresizingMask = [.width, .height]
    if cornerRadius > 0 {
        effect.maskImage = continuousCornerMaskImage(radius: cornerRadius)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
    }
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    host.frame = effect.bounds
    host.autoresizingMask = [.width, .height]
    effect.addSubview(host)
    return effect
}

private class HostedPanel: NSPanel {
    init(view: AnyView, size: NSSize, cornerRadius: CGFloat = 14, material: NSVisualEffectView.Material = .popover) {
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        contentView = makeVibrantContainer(
            hosting: view,
            size: size,
            material: material,
            state: .active,
            cornerRadius: cornerRadius
        )
        invalidateShadow()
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
    var onOpenSettings: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onEscape: (() -> Void)?
    var onSelectView: ((MainView) -> Void)?
    var onStepPeriod: ((Int) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let chars = event.charactersIgnoringModifiers {
            if let view = MainView.fromShortcut(chars) {
                onSelectView?(view)
                return true
            }
            switch chars {
            case "[": onStepPeriod?(-1)
            case "]": onStepPeriod?(1)
            case "r": refresh?()
            case ",": onOpenSettings?()
            case "w": onDismiss?()
            case "q": NSApp.terminate(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let onEscape { onEscape() } else { onDismiss?() }
    }
}

private final class SideHistoryPanel: HostedPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override init(view: AnyView, size: NSSize, cornerRadius: CGFloat = 14, material: NSVisualEffectView.Material = .popover) {
        super.init(view: view, size: size, cornerRadius: cornerRadius, material: material)
        acceptsMouseMovedEvents = true
    }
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

private final class PopoutWindow: NSWindow {
    var refresh: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onSelectView: ((MainView) -> Void)?
    var onStepPeriod: ((Int) -> Void)?
    var onEscapeSettings: (() -> Bool)?

    init(view: AnyView, size: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        titlebarSeparatorStyle = .none
        isMovableByWindowBackground = true
        hasShadow = true
        acceptsMouseMovedEvents = true
        minSize = NSSize(width: 340, height: 480)
        contentView = makeVibrantContainer(
            hosting: view,
            size: size,
            material: .windowBackground,
            state: .followsWindowActiveState,
            cornerRadius: 0
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let chars = event.charactersIgnoringModifiers {
            if let view = MainView.fromShortcut(chars) {
                onSelectView?(view)
                return true
            }
            switch chars {
            case "[": onStepPeriod?(-1)
            case "]": onStepPeriod?(1)
            case "r": refresh?()
            case ",": onOpenSettings?()
            case "w": performClose(nil)
            case "q": NSApp.terminate(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        _ = onEscapeSettings?()
    }
}
