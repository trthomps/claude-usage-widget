import AppKit
import Combine
import SwiftUI

/// Draws the menu bar gauge. Sits on top of the status button and lets clicks through.
final class StatusGaugeView: NSView {
    var model = MenuBarModel() {
        didSet { if model != oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// True when this menu bar belongs to a display that doesn't have focus.
    private(set) var inactive = false { didSet { if inactive != oldValue { needsDisplay = true } } }
    private var observers: [NSObjectProtocol] = []
    private var poll: Timer?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        poll?.invalidate()
        poll = nil
        guard window != nil else { return }
        let refresh: (Notification) -> Void = { [weak self] _ in
            // The new key window / screen is applied after the notification, so look next tick.
            DispatchQueue.main.async { self?.updateInactive() }
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main, using: refresh))
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: refresh))
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateInactive() }
        }
        updateInactive()
    }

    private func updateInactive() {
        guard NSScreen.screens.count > 1, let screen = window?.screen,
              let focused = Self.focusedScreen() else {
            inactive = false
            return
        }
        inactive = screen != focused
    }

    /// The display that has focus. `NSScreen.main` is no use here: this app never has a key
    /// window, so it just returns the display with the menu bar. Instead, take the frontmost
    /// app's topmost window; with no window, fall back to the display under the mouse.
    private static func focusedScreen() -> NSScreen? {
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] {
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            for info in list {   // front to back
                guard (info[kCGWindowOwnerPID as String] as? Int32) == pid,
                      (info[kCGWindowLayer as String] as? Int) == 0,
                      let dict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: dict),
                      bounds.width > 50, bounds.height > 50 else { continue }
                // CG uses a top-left origin; AppKit's origin is bottom-left of the primary display.
                let rect = CGRect(x: bounds.minX, y: primaryHeight - bounds.maxY,
                                  width: bounds.width, height: bounds.height)
                let best = NSScreen.screens.max {
                    $0.frame.intersection(rect).width * $0.frame.intersection(rect).height
                        < $1.frame.intersection(rect).width * $1.frame.intersection(rect).height
                }
                if let best, best.frame.intersects(rect) { return best }
            }
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        Debug.log("draw \(model.style.rawValue) \(model.items.map(\.text)) appearance=\(effectiveAppearance.name.rawValue) bounds=\(bounds) window=\(window?.frame ?? .zero)")
        var model = model
        model.inactive = inactive
        MenuBarRenderer.draw(model, in: ctx, bounds: bounds, appearance: effectiveAppearance)
    }
}

@MainActor
final class StatusItemController: NSObject {
    private let store: UsageStore
    private let actions: AppActions
    private let statusItem: NSStatusItem
    private let gaugeView = StatusGaugeView()
    private let popover = NSPopover()
    private var cancellable: AnyCancellable?

    init(store: UsageStore, actions: AppActions) {
        self.store = store
        self.actions = actions
        statusItem = NSStatusBar.system.statusItem(withLength: 40)
        super.init()

        statusItem.autosaveName = "ClaudeUsageStatusItem"
        if let button = statusItem.button {
            gaugeView.frame = button.bounds
            gaugeView.autoresizingMask = [.width, .height]
            button.addSubview(gaugeView)
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        var popoverActions = actions
        popoverActions.openSettings = { [weak self] in
            self?.popover.performClose(nil)
            actions.openSettings()
        }
        let host = NSHostingController(rootView: PopoverView(store: store, actions: popoverActions))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true

        cancellable = store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
        update()
    }

    func update() {
        let model = MenuBarModel.make(store: store)
        gaugeView.model = model
        let width = MenuBarRenderer.width(for: model)
        if abs(statusItem.length - width) > 0.5 { statusItem.length = width }

        // Monochrome states are shown as a template image so the system dims them with the
        // rest of the menu bar. Colored states (orange/red/Claude clay) are drawn by hand.
        if let button = statusItem.button {
            if MenuBarRenderer.isMonochrome(model) {
                button.image = MenuBarRenderer.templateImage(for: model)
                button.imagePosition = .imageOnly
                gaugeView.isHidden = true
            } else {
                button.image = nil
                gaugeView.isHidden = false
            }
        }

        let summary = tooltip()
        statusItem.button?.toolTip = summary
        statusItem.button?.setAccessibilityLabel(summary)
    }

    private func tooltip() -> String {
        var lines = store.effectiveLimits.map {
            "\($0.title): \(Fmt.percent($0.percent)) · \(Fmt.resetPhrase($0, now: store.now))"
        }
        if let error = store.error { lines.append("⚠︎ \(error.title)") }
        if lines.isEmpty { lines = ["Claude usage: loading…"] }
        if store.isStale, let fetched = store.snapshot?.fetchedAt {
            lines.append("Last updated \(Fmt.ago(fetched, now: store.now))")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Clicks

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        if store.shouldRefreshOnOpen {
            Task { await store.refresh() }
        }
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(item("Refresh Now", #selector(menuRefresh), key: "r"))
        let widget = item("Show Desktop Widget", #selector(menuToggleWidget))
        widget.state = Prefs.showWidget ? .on : .off
        menu.addItem(widget)
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(menuSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit Claude Usage", #selector(menuQuit), key: "q"))

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func menuRefresh() { actions.refresh() }
    @objc private func menuToggleWidget() { actions.toggleWidget() }
    @objc private func menuSettings() { actions.openSettings() }
    @objc private func menuQuit() { actions.quit() }
}
