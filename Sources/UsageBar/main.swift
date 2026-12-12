import AppKit
import SwiftUI
import Combine
import UsageCore
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var popover = NSPopover()
    private var window: NSWindow?
    private var previewWindow: NSWindow?
    private var subscriptions: Set<AnyCancellable> = []
    private var popoverResizeObserver: NSObjectProtocol?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var notificationDelegate: AllowanceNotificationDelegate?
    private var labelUpdateScheduled = false
    private var renderedEntries: [MenuEntry]?
    private var renderedPreferences: MenuPreferences?
    private let store = AppStore(demo: Bundle.main.object(forInfoDictionaryKey: "AILSamplePreview") as? Bool == true || CommandLine.arguments.contains("--demo") || CommandLine.arguments.contains("--preview") || CommandLine.arguments.contains("--export-preview"), demoAccountCount: Bundle.main.object(forInfoDictionaryKey: "AILSampleAccountCount") as? Int ?? 4)
    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        NSApp.setActivationPolicy((UserDefaults.standard.object(forKey: "hideFromDock") as? Bool ?? true) ? .accessory : .regular)
        if let index = CommandLine.arguments.firstIndex(of: "--export-preview"), CommandLine.arguments.count > index + 1 {
            do { try SharePreview.export(store: store, directory: URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
            catch { fputs("Could not render the sample preview.\n", stderr); exit(1) }
            NSApp.terminate(nil); return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = Brand.menuMark()
            button.imagePosition = .imageLeading
            button.title = " Usage"
            button.target = self; button.action = #selector(togglePopover)
            // Native status-item tooltips can remain above other apps after
            // background title updates. Details belong in the dropdown and AX label.
            button.toolTip = nil
            button.setAccessibilityLabel("Ai-llowance. Open for account limits and reset times.")
        }
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: Dashboard(store: store) { [weak self] in self?.showAccounts() })
        store.objectWillChange.sink { [weak self] _ in
            self?.scheduleLabelUpdate()
        }.store(in: &subscriptions)
        store.$menuPreferences.sink { [weak self] _ in
            DispatchQueue.main.async { self?.applyWindowAppearance() }
        }.store(in: &subscriptions)
        if CommandLine.arguments.contains("--preview") {
            let controller = NSHostingController(rootView: Dashboard(store: store) { [weak self] in self?.showAccounts() })
            let preview = NSWindow(contentViewController: controller)
            preview.title = "Ai-llowance · Sample preview"
            preview.styleMask = [.titled, .closable]
            preview.isReleasedWhenClosed = false
            preview.center(); preview.makeKeyAndOrderFront(nil)
            previewWindow = preview
            NSApp.activate(ignoringOtherApps: true)
        } else if store.accounts.isEmpty || store.demo || CommandLine.arguments.contains("--accounts") { showAccounts() }
        if !store.demo {
            let notifications = AllowanceNotificationDelegate { [weak self] id in
                self?.store.selectedAccountID = id
                self?.showAccounts()
            }
            notificationDelegate = notifications
            UNUserNotificationCenter.current().delegate = notifications
        }
        store.updater.start()
        updateLabel()
        store.refresh()
        if CommandLine.arguments.contains("--show-menu") {
            DispatchQueue.main.async { [weak self] in self?.togglePopover() }
        }
    }
    private func scheduleLabelUpdate() {
        guard !labelUpdateScheduled else { return }
        labelUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.labelUpdateScheduled = false
            self.updateLabel()
        }
    }
    private func updateLabel() {
        guard let button = statusItem?.button else { return }
        let entries = store.menuEntries
        guard renderedEntries != entries || renderedPreferences != store.menuPreferences else { return }
        renderedEntries = entries; renderedPreferences = store.menuPreferences
        guard !entries.isEmpty else {
            button.attributedTitle = NSAttributedString(string: "")
            button.image = Brand.menuMark()
            button.title = " Usage"
            button.toolTip = nil
            button.setAccessibilityLabel("Ai-llowance. Choose accounts in Settings.")
            return
        }
        button.image = nil
        let title = NSMutableAttributedString(string: "")
        let compact = store.menuPreferences.compactMenuBar
        let menuFont = NSFont.monospacedDigitSystemFont(ofSize: compact ? 11 : 12, weight: .medium)
        var descriptions: [String] = []
        for (index, entry) in entries.enumerated() {
            if index > 0 { title.append(NSAttributedString(string: compact ? " " : "   ")) }
            if let image = ProviderImages.menuImage(entry.provider) {
                if compact { image.size = NSSize(width: 13, height: 13) }
                let attachment = NSTextAttachment()
                attachment.attachmentCell = NSTextAttachmentCell(imageCell: image)
                let icon = NSMutableAttributedString(attachment: attachment)
                // Attachments otherwise sit above the text baseline. Align the visible
                // mark with the capital/digit height rather than the font's line box.
                icon.addAttribute(.baselineOffset, value: (menuFont.capHeight - image.size.height) / 2,
                                  range: NSRange(location: 0, length: icon.length))
                title.append(icon)
            }
            let value = MenuEntryPresentation.value(entry, preferences: store.menuPreferences)
            let color: NSColor
            if entry.isLastKnown { color = .secondaryLabelColor }
            else if store.menuPreferences.colorByAllowance, !entry.isBalance, let percent = entry.remainingPercent { color = .allowance(percent) }
            else { color = NSColor.accountHex(entry.colorHex) ?? .labelColor }
            title.append(NSAttributedString(string: (compact ? " " : " ") + MenuEntryPresentation.title(entry, preferences: store.menuPreferences), attributes: [.foregroundColor: color]))
            descriptions.append(entry.isBalance ? "\(entry.label): \(entry.balanceUSD?.formatted(.currency(code: "USD")) ?? "balance unavailable")"
                : entry.isUnlimited ? "\(entry.label): unlimited allowance" : entry.remainingPercent == nil
                ? "\(entry.label): allowance unavailable"
                : "\(entry.label): \(value) allowance remaining")
        }
        title.addAttributes([.font: menuFont], range: NSRange(location: 0, length: title.length))
        button.attributedTitle = title
        button.toolTip = nil
        button.setAccessibilityLabel("Ai-llowance. " + descriptions.joined(separator: ". ") + (store.menuEntries.contains(where: \.isLastKnown) ? ". Last-known readings are awaiting refresh." : ""))
    }
    @objc private func togglePopover() {
        if popover.isShown { closePopover() }
        else if let button = statusItem.button {
            store.setInterfaceVisible(true)
            NSApp.activate(ignoringOtherApps: true)
            if let controller = popover.contentViewController as? NSHostingController<Dashboard> {
                controller.rootView = Dashboard(store: store, maximumHeight: (button.window?.screen?.visibleFrame.height ?? 700) - 24) { [weak self] in self?.showAccounts() }
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            applyWindowAppearance()
            popover.contentViewController?.view.window?.makeKey()
            constrainPopoverToScreen()
            monitorOutsideClicks()
        }
    }
    func popoverDidShow(_ notification: Notification) {
        constrainPopoverToScreen()
        if let popoverWindow = popover.contentViewController?.view.window {
            popoverResizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: popoverWindow, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.constrainPopoverToScreen() }
            }
        }
    }
    private func constrainPopoverToScreen() {
        guard popover.isShown, let panel = popover.contentViewController?.view.window,
              let screen = statusItem.button?.window?.screen ?? panel.screen else { return }
        let available = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let origin = PopoverPlacement.origin(for: panel.frame, inside: available)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }
    private func closePopover() { popover.performClose(nil); removeClickMonitors(); store.setInterfaceVisible(hasVisibleSettings) }
    private func monitorOutsideClicks() {
        removeClickMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.popover.isShown else { return false }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.closePopover(); return true }
                } else if event.window !== self.popover.contentViewController?.view.window,
                          event.window !== self.statusItem.button?.window {
                    self.closePopover()
                }
                return false
            }
            return consumed ? nil : event
        }
    }
    private func removeClickMonitors() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor); self.outsideClickMonitor = nil }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor); self.localClickMonitor = nil }
    }
    func popoverDidClose(_ notification: Notification) {
        if let popoverResizeObserver { NotificationCenter.default.removeObserver(popoverResizeObserver); self.popoverResizeObserver = nil }
        removeClickMonitors(); store.setInterfaceVisible(hasVisibleSettings) }
    private var hasVisibleSettings: Bool {
        window?.isVisible == true && window?.isMiniaturized != true && !NSApp.isHidden
    }
    func applicationDidHide(_ notification: Notification) { closePopover(); store.setDashboardVisible(false) }
    func applicationDidUnhide(_ notification: Notification) { updateWindowVisibility() }
    func windowDidChangeOcclusionState(_ notification: Notification) { updateWindowVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateWindowVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateWindowVisibility() }
    private func updateWindowVisibility() {
        store.setDashboardVisible(hasVisibleSettings)
        let exposed = window?.occlusionState.contains(.visible) == true
        store.setDashboardCovered(!exposed)
        store.setInterfaceVisible(popover.isShown || (hasVisibleSettings && exposed))
    }
    func applicationDidResignActive(_ notification: Notification) { closePopover() }
    func applicationDidBecomeActive(_ notification: Notification) { store.rediscoverTools(force: false); store.refresh(); store.refreshNotificationAccess() }
    func windowWillClose(_ notification: Notification) { store.setDashboardVisible(false); store.setInterfaceVisible(popover.isShown) }
    private func showAccounts() {
        closePopover()
        store.setDashboardVisible(true)
        store.setInterfaceVisible(true)
        if window == nil {
            let controller = NSHostingController(rootView: AccountsView(store: store) { [weak self] in
                self?.window?.orderOut(nil)
                self?.store.setDashboardVisible(false)
                self?.togglePopover()
            })
            let created = NSWindow(contentViewController: controller)
            created.title = "Ai-llowance · Dashboard"; created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.titlebarAppearsTransparent = false
            created.setContentSize(NSSize(width: 1080, height: 720)); created.center()
            created.isReleasedWhenClosed = false; created.delegate = self; window = created
        }
        applyWindowAppearance()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func applyWindowAppearance() {
        let appearance: NSAppearance?
        switch store.menuPreferences.theme {
        case .automatic: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        for panel in [window, popover.contentViewController?.view.window].compactMap({ $0 }) {
            let opaque = !store.menuPreferences.liquidGlass
            if panel.isOpaque != opaque { panel.isOpaque = opaque }
            // The dashboard's material view supplies its own desktop blur. Keep a
            // native backing for the title bar, which sits outside that view;
            // clearing it leaves the traffic lights floating above the dashboard.
            let background: NSColor = panel === window || opaque ? .windowBackgroundColor : .clear
            if panel.backgroundColor != background { panel.backgroundColor = background }
            if panel.appearance?.name != appearance?.name { panel.appearance = appearance }
        }
    }
    private func installMainMenu() {
        let menu = NSMenu()
        let applicationItem = NSMenuItem(title: "Ai-llowance", action: nil, keyEquivalent: "")
        let applicationMenu = NSMenu(title: "Ai-llowance")
        applicationMenu.addItem(withTitle: "About Ai-llowance", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        applicationMenu.addItem(.separator())
        let settings = applicationMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "Quit Ai-llowance", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationItem.submenu = applicationMenu
        menu.addItem(applicationItem)
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        menu.addItem(fileItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        menu.addItem(editItem)
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        menu.addItem(windowItem)
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu
    }
    @objc private func showSettings() { store.requestSettings(); showAccounts() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showAccounts(); return true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        removeClickMonitors()
        Task { await store.shutdown(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
