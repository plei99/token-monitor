import AppKit
import ServiceManagement
import SwiftUI

/// AppKit owns the status item, window placement and login item. The two
/// hosted views observe the same snapshot and never own a collector.
@MainActor
final class KelvinShell: NSObject, NSWindowDelegate {
    private let panel: MenuPanel
    private let desktop: DesktopPanel
    private let refresh: () -> Void
    private var item: NSStatusItem?
    private var title = "Σ"
    private static let widgetKey = "desktopWidgetVisible"
    private static let placementKey = "KelvinDesktopWidget"

    init(panel: AnyView, widget: AnyView, refresh: @escaping () -> Void) {
        self.panel = MenuPanel(view: panel, size: NSSize(width: 360, height: 590))
        self.desktop = DesktopPanel(view: widget, size: NSSize(width: 324, height: 184))
        self.refresh = refresh
        super.init()
        self.panel.title = "Kelvin"
        self.panel.level = .popUpMenu
        self.panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.panel.delegate = self
        self.panel.refresh = refresh

        desktop.title = "Kelvin widget"
        desktop.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        desktop.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        desktop.isMovable = true
        desktop.openMenu = { [weak self] in self?.showOptions() }
        desktop.openPanel = { [weak self] in self?.presentPanel() }
    }

    func show() {
        guard item == nil else { return }
        NSApp.setActivationPolicy(.accessory)
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = status
        status.autosaveName = "Kelvin"
        if let button = status.button {
            button.target = self
            button.action = #selector(pressed)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Kelvin · Right-click for options"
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

    func updateTitle(_ title: String) {
        self.title = title.isEmpty ? "Σ" : title
        guard let button = item?.button else { return }
        button.title = self.title
        button.setAccessibilityLabel("Kelvin, \(self.title)")
        if panel.isVisible { positionPanel() }
    }

    @objc private func pressed() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showOptions()
        } else if panel.isVisible {
            dismiss()
        } else {
            presentPanel()
        }
    }

    private func presentPanel() {
        positionPanel()
        item?.button?.highlight(true)
        panel.makeKeyAndOrderFront(nil)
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
        panel.orderOut(nil)
        item?.button?.highlight(false)
    }

    func windowDidResignKey(_ notification: Notification) {
        // A click on the status item is handled on mouse-up. Closing on
        // mouse-down as well would immediately reopen the panel.
        if let button = item?.button, let window = button.window,
           window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation),
           NSEvent.pressedMouseButtons != 0 { return }
        dismiss()
    }

    private func presentDesktop() {
        guard let screen = NSScreen.main else { return }
        if !desktop.setFrameUsingName(Self.placementKey) {
            desktop.position(x: screen.visibleFrame.maxX - desktop.frame.width - 18,
                             y: screen.visibleFrame.maxY - desktop.frame.height - 18, on: screen)
        }
        desktop.setFrameAutosaveName(Self.placementKey)
        desktop.orderFrontRegardless()
        constrainDesktop()
    }

    private func constrainDesktop() {
        guard let screen = desktop.screen ?? NSScreen.main else { return }
        desktop.position(x: desktop.frame.minX, y: desktop.frame.minY, on: screen)
    }

    @objc private func displaysChanged() {
        if panel.isVisible { positionPanel() }
        if desktop.isVisible { constrainDesktop() }
    }

    @objc private func toggleDesktop() {
        let show = !desktop.isVisible
        UserDefaults.standard.set(show, forKey: Self.widgetKey)
        if show { presentDesktop() }
        else { desktop.orderOut(nil) }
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
        add("Desktop Widget", #selector(toggleDesktop), enabled: desktop.isVisible)
        let state = SMAppService.mainApp.status
        add(state == .requiresApproval ? "Approve Open at Login…" : "Open at Login",
            #selector(toggleLogin), enabled: state == .enabled)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Kelvin", action: #selector(NSApplication.terminate(_:)),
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
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        contentView = host
    }

    func position(x: CGFloat, y: CGFloat, on screen: NSScreen) {
        let area = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        setFrameOrigin(NSPoint(x: max(area.minX, min(x.rounded(), area.maxX - frame.width)),
                               y: max(area.minY, min(y.rounded(), area.maxY - frame.height))))
    }
}

private final class MenuPanel: HostedPanel {
    override var canBecomeKey: Bool { true }
    var refresh: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "r": refresh?()
            case "w": orderOut(nil)
            case "q": NSApp.terminate(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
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
