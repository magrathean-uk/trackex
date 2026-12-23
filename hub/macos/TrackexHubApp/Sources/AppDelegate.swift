import AppKit

extension HubSnapshot {
    /// Reads everything the menu shows, off the main thread. The status read only runs for a loaded service,
    /// and a failed or timed-out read is `.failed`, never an empty answer.
    static func gather(_ service: HubService, now: Date = Date()) -> HubSnapshot {
        let job = service.job()
        let loaded = job != nil
        let failing = job?.isFailing == true
        let configExists = service.configExists
        var statusRead = HubStatusRead.notAsked
        if loaded && configExists {
            statusRead = service.status().map(HubStatusRead.answered) ?? .failed
        }
        return HubSnapshot(read: true, configExists: configExists, installed: service.isInstalled, loaded: loaded,
                           keepAwake: service.keepAwakeInstalled, foreignOwner: service.foreignOwner(),
                           statusRead: statusRead, failing: failing,
                           lastLogLine: failing ? service.lastLogLine() : nil, checkedAt: now)
    }

    /// Reads until a hub that was just started answers, or `HubStart` says that it will not.
    static func afterStart(_ service: HubService) -> (snapshot: HubSnapshot, start: HubStart) {
        let began = Date()
        while true {
            let snapshot = gather(service)
            let start = HubStart.judge(snapshot, waited: Date().timeIntervalSince(began))
            if start != .waiting { return (snapshot, start) }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var service: HubService?
    private var statusItem: NSStatusItem?
    private var snapshot = HubSnapshot()
    /// One status read at a time, and none that an action has since made stale.
    private var gate = HubRefreshGate()
    /// What the hub action under way is called, for the menu; nil when there is none.
    private var working: String?
    private var menuIsOpen = false
    private var shownPlan: HubMenuPlan?
    private var refreshTimer: Timer?
    private var pairWindow: PairWindowController?
    /// Every launchctl and hub call runs here, one at a time, never on the main thread.
    private let work = DispatchQueue(label: "com.magrathean.trackex.hub.app.work")
    /// Status reads only, so a slow `trackex-hub status` never holds up an action or New Code behind it.
    private let reads = DispatchQueue(label: "com.magrathean.trackex.hub.app.reads")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "location.circle", accessibilityDescription: "Trackex Hub")
        item.button?.image?.isTemplate = true
        let menu = NSMenu()
        menu.delegate = self
        // The menu sets each item's isEnabled itself (Pair needs a running hub, and so on).
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        NSApp.mainMenu = Self.keyMenu()

        do {
            let service = HubService(env: try HubEnvironment.current())
            self.service = service
            if let problem = service.env.locationProblem() {
                alert("Trackex Hub cannot run from here", problem)
                return
            }
            work.async {
                // An app moved or updated in place refreshes the LaunchAgent and restarts a running
                // hub on the new binary; a stopped hub stays stopped, and a service another install
                // runs (trackex-hub setup) is left alone.
                let owner = service.foreignOwner()
                var refreshed = Result<Void, Error>.success(())
                if owner == nil && service.isInstalled && service.installedPlistIsStale {
                    DispatchQueue.main.async { self.show(working: "Updating the hub service…") }
                    // The refresh stops a running hub first, so a failure can leave it stopped.
                    refreshed = Result { try service.setKeepAwake(service.keepAwakeInstalled) }
                }
                let first = HubSnapshot.gather(service)
                DispatchQueue.main.async { [refreshed] in
                    self.working = nil
                    self.publish(first)
                    if let owner {
                        self.alert("The hub is managed elsewhere", owner)
                    } else if case .failure(let error) = refreshed {
                        self.alert("Updating the hub service failed", "\(error)")
                    } else if !first.configExists && !first.installed {
                        self.offerSetUp()
                    }
                }
            }
        } catch {
            alert("Trackex Hub cannot start", "\(error)")
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            // The timer runs on the main run loop, which is where it was scheduled.
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        rebuild(menu)
    }

    func menuWillOpen(_ menu: NSMenu) { menuIsOpen = true }

    func menuDidClose(_ menu: NSMenu) { menuIsOpen = false }

    /// Builds the menu from the latest snapshot (`HubMenuPlan` decides what it says).
    private func rebuild(_ menu: NSMenu) {
        let plan = menuPlan()
        shownPlan = plan
        menu.removeAllItems()
        for entry in plan.entries {
            if entry.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let item: NSMenuItem
            if let selector = Self.selector(for: entry.id) {
                item = action(entry.title, selector)
                if !entry.keyEquivalent.isEmpty {
                    item.keyEquivalent = entry.keyEquivalent
                    item.keyEquivalentModifierMask = .command
                }
            } else {
                item = disabled(entry.title)
            }
            item.isEnabled = entry.enabled
            item.state = entry.checked ? .on : .off
            item.toolTip = entry.detail
            menu.addItem(item)
        }
    }

    /// The selector each actionable entry runs; a note has none.
    private static let selectors: [HubMenuPlan.EntryID: Selector] = [
        .pair: #selector(AppDelegate.pairPhone), .setUp: #selector(AppDelegate.setUp),
        .managed: #selector(AppDelegate.explainOwner), .startOrStop: #selector(AppDelegate.toggleHub),
        .keepAwake: #selector(AppDelegate.toggleKeepAwake), .openLog: #selector(AppDelegate.openLog),
        .showData: #selector(AppDelegate.showData), .removeService: #selector(AppDelegate.removeService),
        .deleteData: #selector(AppDelegate.deleteData), .about: #selector(AppDelegate.about),
        .quit: #selector(AppDelegate.quit)
    ]

    private static func selector(for id: HubMenuPlan.EntryID) -> Selector? { selectors[id] }

    /// A result landed: an open menu follows it at once, only when what it says changed.
    private func publish(_ next: HubSnapshot) {
        snapshot = next
        guard menuIsOpen, let menu = statusItem?.menu, menuPlan() != shownPlan else { return }
        rebuild(menu)
    }

    private func menuPlan() -> HubMenuPlan {
        HubMenuPlan.make(snapshot, refreshing: gate.isRefreshing).whileWorking(working)
    }

    private func show(working title: String?) {
        working = title
        publish(snapshot)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    /// Starts a status read unless one is running; its answer is shown only if no action has come since.
    private func refresh() {
        guard let service, let token = gate.begin() else { return }
        reads.async {
            let next = HubSnapshot.gather(service)
            DispatchQueue.main.async {
                if self.gate.finish(token) { self.publish(next) } else { self.publishRefreshState() }
            }
        }
    }

    /// An open menu drops its "Checking again…" line when a superseded read ends.
    private func publishRefreshState() { publish(snapshot) }

    /// Runs a hub action off the main thread, then reads again; an error becomes an alert.
    /// The menu names the action `working` and offers no other meanwhile.
    private func perform(_ title: String, working name: String, _ body: @escaping @Sendable (HubService) throws -> Void,
                         then: (@MainActor () -> Void)? = nil) {
        guard let service else { return }
        gate.supersede()
        show(working: name)
        work.async {
            let result = Result { try body(service) }
            let next = HubSnapshot.gather(service)
            DispatchQueue.main.async {
                self.gate.supersede()
                self.working = nil
                self.publish(next)
                switch result {
                case .success: then?()
                case .failure(let error): self.alert(title, "\(error)")
                }
            }
        }
    }

    // MARK: Actions

    private func offerSetUp() {
        let port = HubEnvironment.defaultPort
        let answer = confirm("Set up Trackex Hub on this Mac?",
                             "The hub runs in the background for your user account and keeps your location history "
                                + "on this Mac. It listens on port \(port) and answers only devices on your local network. "
                                + "The Mac must be awake and you must be logged in for phones to upload.",
                             button: "Set Up")
        if answer { setUp() }
    }

    @objc private func setUp() {
        perform("The hub did not start", working: "Setting up the hub…", { try $0.start() },
                then: { [weak self] in self?.pairOnceReady() })
    }

    /// A pairing code needs the certificate and the database that the hub makes on its first start. The wait is
    /// not on the work queue, so Quit does not have to sit it out.
    private func pairOnceReady() {
        guard let service else { return }
        show(working: "Starting the hub…")
        reads.async {
            let (snapshot, start) = HubSnapshot.afterStart(service)
            DispatchQueue.main.async {
                self.working = nil
                self.publish(snapshot)
                if case .failed(let reason) = start {
                    self.alert("The hub did not start", reason)
                } else {
                    self.pairPhone()
                }
            }
        }
    }

    @objc private func toggleHub() {
        if snapshot.loaded {
            perform("The hub did not stop", working: "Stopping the hub…", { try $0.stop() })
        } else {
            perform("The hub did not start", working: "Starting the hub…", { try $0.start() })
        }
    }

    @objc private func toggleKeepAwake() {
        let next = !snapshot.keepAwake
        perform("Changing keep-awake failed", working: snapshot.loaded ? "Restarting the hub…" : "Changing keep-awake…",
                { try $0.setKeepAwake(next) })
    }

    @objc private func explainOwner() {
        if let owner = snapshot.foreignOwner { alert("The hub is managed elsewhere", owner) }
    }

    @objc private func pairPhone() {
        guard let service else { return }
        if pairWindow == nil {
            pairWindow = PairWindowController(service: service, queue: work)
        }
        pairWindow?.present()
    }

    @objc private func openLog() {
        guard let env = service?.env else { return }
        if FileManager.default.fileExists(atPath: env.standardErrorLog.path) {
            NSWorkspace.shared.open(env.standardErrorLog)
        } else {
            alert("No hub log yet", "The hub writes its log once it has started.")
        }
    }

    @objc private func showData() {
        guard let env = service?.env else { return }
        if FileManager.default.fileExists(atPath: env.dataDirectory.path) {
            NSWorkspace.shared.activateFileViewerSelecting([env.dataDirectory])
        } else {
            alert("No hub data yet", "The hub creates its data folder when it is set up.")
        }
    }

    @objc private func removeService() {
        guard confirm("Remove the hub service?",
                      "The hub stops and no longer starts at login. Your location history stays on this Mac; "
                        + "Start Hub sets the service up again.",
                      button: "Remove Service") else { return }
        perform("Removing the hub service failed", working: "Removing the hub service…", { try $0.removeService() })
    }

    @objc private func deleteData() {
        guard let env = service?.env else { return }
        guard confirm("Delete the hub and all its data?",
                      "This stops the hub, removes its service and permanently deletes the hub's location history, "
                        + "certificate and paired devices in \(env.dataDirectory.path). Paired phones must pair again "
                        + "with a new hub. This cannot be undone.",
                      button: "Delete", destructive: true) else { return }
        pairWindow?.close()
        perform("Deleting the hub data failed", working: "Deleting the hub and its data…", { try $0.deleteData() })
    }

    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    /// Waits for the action under way: a restart cut off between its stop and its start would leave the hub
    /// stopped. The work queue runs in order, so the block added here comes after everything asked for before,
    /// the cancelling of a code still in the pairing window included.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An open alert holds the main queue, so the answer below would never come.
        guard NSApp.modalWindow == nil else { return .terminateNow }
        pairWindow?.close()
        work.async {
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

}

// MARK: Alerts

extension AppDelegate {
    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func confirm(_ title: String, _ text: String, button: String, destructive: Bool = false) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = destructive ? .critical : .informational
        let primary = alert.addButton(withTitle: button)
        primary.hasDestructiveAction = destructive
        let cancel = alert.addButton(withTitle: "Cancel")
        var escapeMonitor: Any?
        if destructive {
            // Return means Cancel here. A button has one key equivalent, so Escape is mapped by hand.
            primary.keyEquivalent = ""
            cancel.keyEquivalent = "\r"
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }
                cancel.performClick(nil)
                return nil
            }
        }
        defer {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        }
        return alert.runModal() == .alertFirstButtonReturn
    }
}
