import AppKit

/// What the menu shows, gathered off the main thread in one go.
struct HubSnapshot {
    var configExists = false
    var installed = false
    var loaded = false
    var keepAwake = false
    /// Set when another install runs the hub (see `HubService.foreignOwner`).
    var foreignOwner: String?
    var status: HubStatus?

    static func gather(_ service: HubService) -> HubSnapshot {
        HubSnapshot(configExists: service.configExists,
                    installed: service.isInstalled,
                    loaded: service.isLoaded,
                    keepAwake: service.keepAwakeInstalled,
                    foreignOwner: service.foreignOwner(),
                    status: service.status())
    }

    var summary: String {
        if !configExists && !installed { return "Hub not set up" }
        if foreignOwner != nil { return loaded ? "Hub running (managed elsewhere)" : "Hub stopped (managed elsewhere)" }
        if !loaded { return "Hub stopped" }
        return status?.running == true ? "Hub running" : "Hub starting or not answering"
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var service: HubService?
    private var statusItem: NSStatusItem?
    private var snapshot = HubSnapshot()
    private var refreshTimer: Timer?
    private var pairWindow: PairWindowController?
    /// Every launchctl and hub call runs here, one at a time, never on the main thread.
    private let work = DispatchQueue(label: "com.magrathean.trackex.hub.app.work")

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

        do {
            let service = HubService(env: try HubEnvironment.current())
            self.service = service
            if let problem = service.env.locationProblem() {
                alert("Trackex Hub cannot run from here", problem)
                return
            }
            work.async {
                // An app moved or updated in place points the LaunchAgent at its new binary; a
                // service another install runs (trackex-hub setup) is left alone.
                let owner = service.foreignOwner()
                if owner == nil && service.isInstalled && service.installedPlistIsStale {
                    try? service.start()
                }
                let first = HubSnapshot.gather(service)
                DispatchQueue.main.async {
                    self.snapshot = first
                    if let owner {
                        self.alert("The hub is managed elsewhere", owner)
                    } else if !first.configExists && !first.installed {
                        self.offerSetUp()
                    }
                }
            }
        } catch {
            alert("Trackex Hub cannot start", "\(error)")
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        let state = snapshot
        menu.addItem(disabled(state.summary))
        if let status = state.status {
            menu.addItem(disabled("Address: \(status.hubUrl)"))
            if let devices = status.devicesActive {
                menu.addItem(disabled(devices == 1 ? "1 paired device" : "\(devices) paired devices"))
            }
        }
        menu.addItem(.separator())
        if let owner = state.foreignOwner {
            let pair = action("Pair a Phone…", #selector(pairPhone))
            pair.isEnabled = state.loaded
            menu.addItem(pair)
            let byApp = owner.hasPrefix("Another copy")
            let managed = action(byApp ? "Managed by Another Copy of Trackex Hub…" : "Managed by trackex-hub setup…",
                                 #selector(explainOwner))
            managed.toolTip = owner
            menu.addItem(managed)
        } else if !state.configExists && !state.installed {
            menu.addItem(action("Set Up Hub…", #selector(setUp)))
        } else {
            let pair = action("Pair a Phone…", #selector(pairPhone))
            pair.isEnabled = state.loaded
            menu.addItem(pair)
            menu.addItem(state.loaded ? action("Stop Hub", #selector(stopHub)) : action("Start Hub", #selector(startHub)))
            let awake = action("Keep Mac Awake While Hub Runs", #selector(toggleKeepAwake))
            awake.state = state.keepAwake ? .on : .off
            awake.isEnabled = state.installed
            menu.addItem(awake)
        }
        menu.addItem(.separator())
        menu.addItem(action("Open Hub Log", #selector(openLog)))
        menu.addItem(action("Show Hub Data in Finder", #selector(showData)))
        let remove = action("Remove Hub Service…", #selector(removeService))
        remove.isEnabled = state.installed && state.foreignOwner == nil
        menu.addItem(remove)
        let delete = action("Delete Hub and Data…", #selector(deleteData))
        delete.isEnabled = state.foreignOwner == nil
        menu.addItem(delete)
        menu.addItem(.separator())
        menu.addItem(action("About Trackex Hub", #selector(about)))
        let quit = action("Quit Trackex Hub", #selector(quit))
        quit.toolTip = "The hub keeps running in the background; use Stop Hub to stop it."
        menu.addItem(quit)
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

    private func refresh() {
        guard let service else { return }
        work.async {
            let next = HubSnapshot.gather(service)
            DispatchQueue.main.async { self.snapshot = next }
        }
    }

    /// Runs a hub action off the main thread, then refreshes; an error becomes an alert.
    private func perform(_ title: String, _ body: @escaping (HubService) throws -> Void,
                         then: (() -> Void)? = nil) {
        guard let service else { return }
        work.async {
            var failure: Error?
            do { try body(service) } catch { failure = error }
            let next = HubSnapshot.gather(service)
            DispatchQueue.main.async {
                self.snapshot = next
                if let failure {
                    self.alert(title, "\(failure)")
                } else {
                    then?()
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
        perform("Setting up the hub failed", { try $0.start() }, then: { [weak self] in self?.pairPhone() })
    }

    @objc private func startHub() { perform("The hub did not start", { try $0.start() }) }

    @objc private func stopHub() { perform("The hub did not stop", { try $0.stop() }) }

    @objc private func toggleKeepAwake() {
        let next = !snapshot.keepAwake
        perform("Changing keep-awake failed", { try $0.setKeepAwake(next) })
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
        perform("Removing the hub service failed", { try $0.removeService() })
    }

    @objc private func deleteData() {
        guard let env = service?.env else { return }
        guard confirm("Delete the hub and all its data?",
                      "This stops the hub, removes its service and permanently deletes the hub's location history, "
                        + "certificate and paired devices in \(env.dataDirectory.path). Paired phones must pair again "
                        + "with a new hub. This cannot be undone.",
                      button: "Delete", destructive: true) else { return }
        pairWindow?.close()
        perform("Deleting the hub data failed", { try $0.deleteData() })
    }

    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Alerts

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
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
