import AppKit
import Darwin
import Network
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    let manager = WireproxyManager()

    // Menu, top to bottom: header; Connection and Tunnel sections (shown
    // while connected); Configs; versions and Quit.
    private let header = MenuHeaderView()
    private var connectionSection: [NSMenuItem] = []
    private var tunnelSection: [NSMenuItem] = []
    private var structuralItems: [NSMenuItem] = []  // section headers, separators, Check Connection
    private var proxyItem: NSMenuItem!
    private var exitIPItem: NSMenuItem!
    private var locationItem: NSMenuItem!
    private var directIPItem: NSMenuItem!
    private var directLocationItem: NSMenuItem!
    private var exposureItem: NSMenuItem!
    private var usedByItem: NSMenuItem!
    private var systemProxyItem: NSMenuItem!
    private var serverItem: NSMenuItem!
    private var dnsItem: NSMenuItem!
    private var reconnectsItem: NSMenuItem!
    private var handshakeItem: NSMenuItem!
    private var healthItem: NSMenuItem!
    private var trafficItem: NSMenuItem!
    private var speedItem: NSMenuItem!
    private var openConfigItem: NSMenuItem!
    private var configRows: [NSMenuItem] = []   // saved configs, above Open Config…
    private let activeConfigMenu = NSMenu()     // the active config's ▸
    private var versionItem: NSMenuItem!
    private let openAtLoginRow = SwitchRowView(title: "Open at Login")
    private var isMenuOpen = false

    // Connection start (elapsed time is rendered while the menu is open)
    private var connectedSince: Date?
    private var tunnelConfig = TunnelConfigInfo()
    private var menuUpdateTimer: Timer?
    private var menuTicks = 0
    private var systemProxy: SystemProxyStatus = .off
    private var wireproxyVersionText = "wireproxy"
    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    // Re-probe on wake / network change (tunnel is most likely stale then)
    private let pathMonitor = NWPathMonitor()
    private var sawInitialPath = false
    private var probeSettleTask: Task<Void, Never>?

    // Menu bar icon: loaded once; dimmed while off, with an orange dot while
    // the tunnel needs attention. Copying and Check Connection briefly swap
    // in a symbol — the menu has closed by then, so the menu bar is the one
    // place feedback is still visible.
    private let menuBarImage: NSImage? = {
        let image = NSImage(named: "menubar")
        image?.isTemplate = true
        image?.accessibilityDescription = "WireProxyMenu"
        return image
    }()
    private let copiedImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
    private let checkingImage = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Checking connection")
    private let checkPassedImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Connection OK")
    private enum IconState { case off, ok, warning }
    private var iconState = IconState.off
    private let warningDot = WarningDotView()
    private var iconOverride: NSImage?
    private var iconOverrideTask: Task<Void, Never>?
    private var awaitingCheckResult = false

    // Created once rather than on every 1s menu tick. Values use fixed-width
    // digits so their text doesn't shift as numbers change.
    private let menuFont = NSFont.menuFont(ofSize: 0)
    private let tickingFont = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular)
    private let statusFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private let statusDotFont = NSFont.systemFont(ofSize: 9)
    private let transferFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false  // "0 KB", not "Zero KB"
        return formatter
    }()
    private let rateFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
    private let memoryFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter
    }()
    /// Info rows align their values on one tab stop past the widest label.
    /// Tab stops count from the margin, not the indent, so indented rows
    /// (the Location under each IP) share it.
    private static let rowIndent: CGFloat = 12
    private lazy var infoParagraph: NSParagraphStyle = {
        let labels = ["Proxy", "Used by", "System proxy", "Exit IP", "Direct IP", "Server", "DNS",
                      "Handshake", "Health", "Traffic", "Speed", "Reconnects"]
        let width = { (label: String) in (label as NSString).size(withAttributes: [.font: self.menuFont]).width }
        let widest = max(labels.map(width).max() ?? 70, width("Location") + Self.rowIndent)
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: ceil(widest) + 14)]
        return style
    }()
    private lazy var indentedParagraph: NSParagraphStyle = {
        let style = infoParagraph.mutableCopy() as! NSMutableParagraphStyle
        style.firstLineHeadIndent = Self.rowIndent
        return style
    }()

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu = NSMenu()
        super.init()
        setupMenu()
        if let button = statusItem.button {
            button.addSubview(warningDot)
            // At the icon's lower right corner (the icon is 22 pt square).
            NSLayoutConstraint.activate([
                warningDot.widthAnchor.constraint(equalToConstant: 7),
                warningDot.heightAnchor.constraint(equalToConstant: 7),
                warningDot.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 8),
                warningDot.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: 7),
            ])
        }
        renderIcon()
        updateUI()

        manager.onStateChange    = { [weak self] in self?.updateUI() }
        manager.onFatalError     = { [weak self] title, message in self?.showAlert(title, message) }
        manager.onPortConflict   = { [weak self] addr in self?.showPortConflictAlert(addr) }

        manager.reapOrphanedProcess()
        sweepOrphanedCompanions()
        fetchWireproxyVersion()

        // The status is most likely to be lying right after sleep or a
        // network switch — re-run the probes once things settle.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshProbesAfterSettling() }
        }
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.networkPathChanged() }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        manager.isNetworkUp = { [weak self] in self?.pathMonitor.currentPath.status != .unsatisfied }

        restoreConfig()
    }

    /// NWPathMonitor reports the current path immediately on start — not a
    /// change; refreshing then would only restart the probes the launch's
    /// own connect just started.
    private func networkPathChanged() {
        guard sawInitialPath else {
            sawInitialPath = true
            return
        }
        refreshProbesAfterSettling()
    }

    /// Coalesces bursts of wake/path events into one probe refresh (or an
    /// early reconnect attempt), delayed so the network has a moment to
    /// come back up.
    private func refreshProbesAfterSettling() {
        probeSettleTask?.cancel()
        probeSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.manager.networkChanged(pathSatisfied: self.pathMonitor.currentPath.status == .satisfied)
        }
    }

    // MARK: - Menu Setup

    private func setupMenu() {
        // Rows manage their own enabled state. Info rows stay enabled even
        // without an action: macOS 27 dims disabled rows whatever their colors.
        menu.autoenablesItems = false

        // The view's toggle handles clicks; the item's action is there for
        // ⌘K, since Return on a highlighted view row does nothing.
        let headerItem = NSMenuItem(title: "Connection", action: #selector(toggleConnection), keyEquivalent: "k")
        headerItem.target = self
        headerItem.view = header
        header.toggle.target = self
        header.toggle.action = #selector(toggleConnection)
        header.toggle.toolTip = "Connect or disconnect (⌘K)"
        menu.addItem(headerItem)
        menu.addItem(.separator())

        proxyItem = infoItem(#selector(copyProxyAddress), key: "c")
        exposureItem = infoItem(nil)
        usedByItem = infoItem(nil)
        systemProxyItem = infoItem(nil)
        exitIPItem = infoItem(#selector(copyExitIP), key: "c", modifiers: [.command, .shift])
        locationItem = infoItem(nil)
        directIPItem = infoItem(#selector(copyDirectIP))
        // "Direct" is proxy jargon (PAC files' DIRECT): spell it out.
        directIPItem.toolTip = "Your public IPv4 address when apps connect without the proxy. Compare it with the exit IP."
        directLocationItem = infoItem(nil)
        connectionSection = [sectionHeader("Connection"), proxyItem, exposureItem, usedByItem, systemProxyItem,
                             exitIPItem, locationItem, directIPItem, directLocationItem, .separator()]

        serverItem = infoItem(#selector(copyServer))
        dnsItem = infoItem(nil)
        handshakeItem = infoItem(nil)
        healthItem = infoItem(nil)
        trafficItem = infoItem(nil)
        trafficItem.toolTip = "Data through the tunnel since this connection started, including encryption overhead."
        speedItem = infoItem(nil)
        reconnectsItem = infoItem(nil)
        reconnectsItem.toolTip = "Times wireproxy stopped unexpectedly and WireProxyMenu restarted it, since the app "
            + "launched. Turning the switch off and on, or switching configs, doesn't count."
        let checkConnectionItem = NSMenuItem(title: "Check Connection", action: #selector(checkConnection), keyEquivalent: "r")
        checkConnectionItem.target = self
        setSymbol(checkConnectionItem, "arrow.clockwise")
        tunnelSection = [sectionHeader("Tunnel"), serverItem, dnsItem, handshakeItem, healthItem, trafficItem, speedItem,
                         reconnectsItem, checkConnectionItem, .separator()]
        (connectionSection + tunnelSection).forEach(menu.addItem)
        let dataRows: [NSMenuItem] = [proxyItem, exposureItem, usedByItem, systemProxyItem, exitIPItem, locationItem,
                                      directIPItem, directLocationItem, serverItem, dnsItem, handshakeItem, healthItem,
                                      trafficItem, speedItem, reconnectsItem]
        structuralItems = (connectionSection + tunnelSection).filter { item in !dataRows.contains { $0 === item } }

        menu.addItem(sectionHeader("Configs"))
        openConfigItem = NSMenuItem(title: "Open Config…", action: #selector(loadConfig), keyEquivalent: "o")
        openConfigItem.target = self
        setSymbol(openConfigItem, "plus")
        menu.addItem(openConfigItem)
        menu.addItem(.separator())

        let openAtLoginItem = NSMenuItem()
        openAtLoginItem.view = openAtLoginRow
        openAtLoginRow.toggle.target = self
        openAtLoginRow.toggle.action = #selector(toggleOpenAtLogin)
        menu.addItem(openAtLoginItem)
        menu.addItem(.separator())

        let showInFinder = NSMenuItem(title: "Show in Finder", action: #selector(revealConfigInFinder), keyEquivalent: "")
        showInFinder.target = self
        setSymbol(showInFinder, "folder")
        let remove = NSMenuItem(title: "Remove from List…", action: #selector(removeActiveProfile), keyEquivalent: "")
        remove.target = self
        setSymbol(remove, "minus.circle")
        activeConfigMenu.autoenablesItems = false
        activeConfigMenu.addItem(showInFinder)
        activeConfigMenu.addItem(remove)

        let appVersionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        appVersionItem.isEnabled = false
        setTickingInfo(appVersionItem, "WireProxyMenu \(appVersion)")
        menu.addItem(appVersionItem)
        versionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        menu.addItem(NSMenuItem(title: "Quit WireProxyMenu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        menu.delegate = self
        statusItem.menu = menu
        refreshProfilesMenu()
    }

    // The elapsed-time display only ticks while it is visible. The timer
    // must be added in .common modes — menu tracking runs the run loop in
    // eventTracking mode, where a default-mode timer never fires.
    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        menuTicks = 0
        manager.refreshTunnelStats()
        manager.sampleResourceUsage()
        manager.refreshExitIPIfStale()
        refreshSlowProbes()
        refreshOpenAtLogin()
        updateUI()
        // Defensive: an unbalanced menuWillOpen must not orphan a repeating
        // timer — the run loop would retain it firing forever.
        menuUpdateTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.manager.refreshTunnelStats()
                self.manager.sampleResourceUsage()
                self.menuTicks += 1
                if self.menuTicks % 3 == 0 { self.refreshSlowProbes() }
                self.updateUI()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menuUpdateTimer = timer
    }

    // MARK: - Open at Login

    /// Read from macOS on every menu open, so a change made in System
    /// Settings → Login Items shows here too. "Needs approval" means the
    /// item is registered but the user still has to allow it there.
    private func refreshOpenAtLogin() {
        let status = SMAppService.mainApp.status
        openAtLoginRow.toggle.isOn = status == .enabled
        openAtLoginRow.setTitle(status == .requiresApproval ? "Open at Login · needs approval" : "Open at Login")
    }

    /// The switch has already flipped; make macOS match it, then show what
    /// macOS actually did. System Settings and alerts wait for the menu to close.
    @objc private func toggleOpenAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .requiresApproval {
                whenMenuClosed { SMAppService.openSystemSettingsLoginItems() }
            } else if openAtLoginRow.toggle.isOn {
                try service.register()
                if service.status == .requiresApproval {
                    whenMenuClosed { SMAppService.openSystemSettingsLoginItems() }
                }
            } else {
                try service.unregister()
            }
        } catch {
            let message = error.localizedDescription
            whenMenuClosed { [weak self] in self?.showAlert("Couldn't Change Open at Login", message) }
        }
        refreshOpenAtLogin()
    }

    /// Checks too heavy for every tick (a process scan) or that rarely
    /// change: on open, then every 3s while the menu stays open.
    private func refreshSlowProbes() {
        guard case .connected = manager.state else { return }
        manager.refreshProxyClients()
        systemProxy = manager.systemProxyStatus()
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        menuUpdateTimer?.invalidate()
        menuUpdateTimer = nil
    }

    // MARK: - Config Management

    @objc private func loadConfig() {
        let panel = NSOpenPanel()
        panel.title = "Select WireGuard Config"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let confType = UTType(filenameExtension: "conf") {
            panel.allowedContentTypes = [confType]
        }
        activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard let resolved = resolveValidConfig(at: url) else { return }
        // A companion replaced the original — don't keep a profile entry
        // that would re-trigger the fix dialog on every selection.
        if resolved.path != url.path { removeProfileEntry(url.path) }
        setConfig(resolved)
        if managerIsActive { manager.restart() }
    }

    private func setConfig(_ url: URL) {
        // The private key lives in the referenced original when this is a
        // companion config; that's the file whose permissions matter.
        let sensitiveFile = referencedConfigPath(of: url).map { URL(fileURLWithPath: $0) } ?? url
        // At most one modal per config load — the other offers itself next
        // time rather than stacking dialogs on a launch the user didn't ask
        // for. Permissions go first: a leaked private key outranks routing.
        if !warnIfConfigPermissive(sensitiveFile) {
            warnIfIPv6Unroutable(url)
        }
        manager.configURL = url
        UserDefaults.standard.set(url.path, forKey: "lastConfigPath")
        addToProfiles(url.path)
        refreshProfilesMenu()
        updateUI()
    }

    private func restoreConfig() {
        guard let path = UserDefaults.standard.string(forKey: "lastConfigPath") else { return }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return }

        // A companion whose original vanished would otherwise alert at every
        // launch — clean up both, like profile selection does.
        if let ref = referencedConfigPath(of: url), !FileManager.default.fileExists(atPath: ref) {
            showAlert("Original Config Not Found",
                      "The WireGuard config this profile points to is missing, so the profile was removed:\n\(ref)")
            forgetConfig(path)
            UserDefaults.standard.removeObject(forKey: "lastConfigPath")
            return
        }

        guard let resolved = resolveValidConfig(at: url) else { return }

        if resolved.path != url.path { removeProfileEntry(url.path) }
        setConfig(resolved)
        manager.start()
    }

    // MARK: - Profiles

    func savedProfiles() -> [String] {
        UserDefaults.standard.stringArray(forKey: "configProfiles") ?? []
    }

    private func addToProfiles(_ path: String) {
        var profiles = savedProfiles()
        if !profiles.contains(path) {
            profiles.append(path)
            UserDefaults.standard.set(profiles, forKey: "configProfiles")
        }
    }

    /// Saved configs, listed inline under "Configs": clicking one switches to
    /// it; the active one (checked) carries Show in Finder and Remove from List.
    private func refreshProfilesMenu() {
        for row in configRows {
            row.submenu = nil  // frees activeConfigMenu for the new active row
            menu.removeItem(row)
        }
        configRows.removeAll()

        let activePath = UserDefaults.standard.string(forKey: "lastConfigPath")
        let profiles = savedProfiles()
        // Detect duplicate filenames so we can show the parent folder
        let filenames = profiles.map { URL(fileURLWithPath: $0).lastPathComponent }
        let duplicates = Set(filenames.filter { name in filenames.filter { $0 == name }.count > 1 })

        var index = menu.index(of: openConfigItem)
        for path in profiles {
            let url = URL(fileURLWithPath: path)
            let row = NSMenuItem(title: duplicates.contains(url.lastPathComponent)
                                     ? "\(url.lastPathComponent)  — \(url.deletingLastPathComponent().lastPathComponent)"
                                     : url.lastPathComponent,
                                 action: nil, keyEquivalent: "")
            row.representedObject = path
            // For a companion, the file the user knows is the original.
            row.toolTip = referencedConfigPath(of: url) ?? path
            if path == activePath {
                row.state = .on
                row.submenu = activeConfigMenu
            } else {
                row.action = #selector(selectProfile(_:))
                row.target = self
            }
            menu.insertItem(row, at: index)
            index += 1
            configRows.append(row)
        }
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String,
              activateProfile(path) else { return }
        if managerIsActive { manager.restart() }
    }

    /// Validate a saved profile and make it the active config. An unusable
    /// profile is reported and forgotten. Returns false if nothing changed.
    private func activateProfile(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)

        guard FileManager.default.fileExists(atPath: path) else {
            showAlert("Config File Not Found",
                      "\(url.lastPathComponent) is no longer where it was saved, so its profile was removed.")
            forgetConfig(path)
            return false
        }

        // A companion whose original vanished is unusable — clean up both.
        if let ref = referencedConfigPath(of: url), !FileManager.default.fileExists(atPath: ref) {
            showAlert("Original Config Not Found",
                      "The WireGuard config this profile points to is missing, so the profile was removed:\n\(ref)")
            forgetConfig(path)
            return false
        }

        guard let resolved = resolveValidConfig(at: url) else { return false }

        if resolved.path != url.path { removeProfileEntry(url.path) }
        setConfig(resolved)
        return true
    }

    /// Running or about to retry — a config switch must relaunch.
    private var managerIsActive: Bool {
        switch manager.state {
        case .connected, .reconnecting: return true
        case .disconnected:             return false
        }
    }

    private func removeProfileEntry(_ path: String) {
        var profiles = savedProfiles()
        profiles.removeAll { $0 == path }
        UserDefaults.standard.set(profiles, forKey: "configProfiles")
        refreshProfilesMenu()
    }

    /// Forget everything persisted about a config: its profile entry, any
    /// warnings dismissed for it, and the companion file if the app made one.
    /// Never touches a config the user supplied.
    private func forgetConfig(_ path: String) {
        // Resolve the reference before deleting anything — the permissions
        // warning is keyed by the file holding the private key, which is the
        // referenced original when this is a companion.
        var keyed: Set<String> = [path]
        if let ref = referencedConfigPath(of: URL(fileURLWithPath: path)) {
            keyed.insert(ref)
        }

        for key in ["permissionWarningIgnored", "resolveWarningIgnored"] {
            let ignored = UserDefaults.standard.stringArray(forKey: key) ?? []
            UserDefaults.standard.set(ignored.filter { !keyed.contains($0) }, forKey: key)
        }

        deleteCompanionIfOwned(path)
        removeProfileEntry(path)
    }

    @objc private func removeActiveProfile() {
        guard let path = UserDefaults.standard.string(forKey: "lastConfigPath") else { return }
        let url = URL(fileURLWithPath: path)

        let alert = NSAlert()
        alert.messageText = "Remove “\(url.lastPathComponent)”?"
        var info = "WireProxyMenu will forget this profile, along with any warnings you dismissed for it."
        if isCompanion(url) {
            info += "\n\nIts companion file is deleted. Your WireGuard config is not touched."
        } else {
            info += "\n\nThe config file itself is not deleted."
        }
        alert.informativeText = info
        alert.alertStyle = .warning
        // Conventional order: the action is rightmost with Return, Cancel to
        // its left with Escape. Reversing them leaves Return bound to nothing.
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        UserDefaults.standard.removeObject(forKey: "lastConfigPath")
        forgetConfig(path)

        // Fall back to the next profile still on disk, through the same
        // checks as choosing it from the menu; missing ones stay listed and
        // are reported when selected.
        let wasRunning = managerIsActive
        if let next = savedProfiles().first(where: { FileManager.default.fileExists(atPath: $0) }),
           activateProfile(next) {
            if wasRunning { manager.restart() }
        } else {
            manager.stop()
            manager.configURL = nil
            UserDefaults.standard.removeObject(forKey: "lastConfigPath")
            refreshProfilesMenu()
            updateUI()
        }
    }

    // MARK: - Connection

    /// From the header's toggle (the menu stays open, showing the result)
    /// and from ⌘K.
    @objc private func toggleConnection() {
        switch manager.state {
        case .connected, .reconnecting:
            manager.stop()
        case .disconnected:
            manager.start()
        }
        // start() can decline (no config, a restart still pending): put the
        // toggle back in step with the actual state.
        updateUI()
    }

    /// The menu closes when this is chosen, so the menu bar shows the
    /// check: ↻ until the exit IP check is back, then ✓, or the warning dot.
    @objc private func checkConnection() {
        iconOverrideTask?.cancel()
        iconOverrideTask = nil
        iconOverride = checkingImage
        awaitingCheckResult = true
        renderIcon()
        manager.refreshProbes()
        finishConnectionCheckIfDone()
    }

    /// Called from updateUI, which every probe result passes through.
    private func finishConnectionCheckIfDone() {
        guard awaitingCheckResult, !manager.exitIPFetching else { return }
        awaitingCheckResult = false
        var passed = false
        if case .connected = manager.state {
            // SNI-only configs have no exit IP to fetch; CheckAlive is their only evidence.
            passed = connectionProblem == nil && (manager.exitIP != nil || manager.tunnelHealthy == true)
        }
        if passed {
            flashIcon(checkPassedImage)
        } else {
            iconOverride = nil
            renderIcon()
        }
    }

    @objc private func revealConfigInFinder() {
        guard let url = manager.configURL else { return }
        // For a companion, the file the user cares about is the original.
        let target = referencedConfigPath(of: url).map { URL(fileURLWithPath: $0) } ?? url
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    // MARK: - Copy

    @objc private func copyProxyAddress() {
        guard let addr = manager.proxyAddress else { return }
        copyToPasteboard(addr)
    }

    @objc private func copyExitIP() {
        guard let ip = manager.exitIP else {
            // The row reads "Couldn't reach · ⌘R to retry": clicking it retries.
            if manager.exitIPFailed { checkConnection() }
            return
        }
        copyToPasteboard(ip)
    }

    @objc private func copyDirectIP() {
        guard let ip = manager.directIP else { return }
        copyToPasteboard(ip)
    }

    @objc private func copyServer() {
        guard let server = tunnelConfig.server else { return }
        copyToPasteboard(server)
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        showCopiedFeedback()
    }

    /// Choosing an item closes the menu, so a "Copied!" row would go unseen;
    /// the menu bar icon turns into a checkmark for a moment instead.
    private func showCopiedFeedback() {
        awaitingCheckResult = false
        flashIcon(copiedImage)
    }

    /// A symbol in place of the menu bar icon for a second.
    private func flashIcon(_ image: NSImage?) {
        iconOverrideTask?.cancel()
        iconOverride = image
        renderIcon()
        iconOverrideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.iconOverrideTask = nil
            self.iconOverride = nil
            self.renderIcon()
        }
    }

    // MARK: - Menu Rows

    /// A label/value row (see setInfo). Rows without an action are inert but
    /// stay enabled, so they draw at full strength.
    private func infoItem(_ action: Selector?, key: String = "", modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    /// Grey label, value aligned on the shared tab stop. Also shows the row.
    private func setInfo(_ item: NSMenuItem, _ label: String, _ value: String, color: NSColor = .labelColor,
                         indented: Bool = false) {
        let paragraph = indented ? indentedParagraph : infoParagraph
        let title = NSMutableAttributedString(string: label + "\t", attributes: [
            .font: menuFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
        ])
        title.append(NSAttributedString(string: value, attributes: [
            .font: tickingFont, .foregroundColor: color, .paragraphStyle: paragraph,
        ]))
        setTitle(item, title)
        setVisible(item, true)
    }

    /// An indented line without a label, under the row it qualifies.
    private func setNote(_ item: NSMenuItem, _ text: String, color: NSColor) {
        setTitle(item, NSAttributedString(string: text, attributes: [
            .font: menuFont, .foregroundColor: color, .paragraphStyle: indentedParagraph,
        ]))
        setVisible(item, true)
    }

    // Menu items are touched only when something actually changes. NSMenu
    // re-lays out on every change, and a row shown and re-hidden in one pass
    // (a blanket "show all, hide the empty ones" each second did this) left
    // hover tracking one row off from what's drawn below it.
    private func setVisible(_ item: NSMenuItem, _ visible: Bool) {
        if item.isHidden == visible { item.isHidden = !visible }
    }

    private func setTitle(_ item: NSMenuItem, _ title: NSAttributedString) {
        if item.attributedTitle != title { item.attributedTitle = title }
    }

    private func setTip(_ item: NSMenuItem, _ tip: String?) {
        if item.toolTip != tip { item.toolTip = tip }
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return NSMenuItem.sectionHeader(title: title) }
        // macOS 13 has no section headers: a small grey caption instead.
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return item
    }

    /// The footer's version rows: disabled, in the color menus use for
    /// disabled text, with fixed-width digits.
    private func setTickingInfo(_ item: NSMenuItem, _ text: String) {
        setTitle(item, NSAttributedString(string: text, attributes: [
            .font: tickingFont, .foregroundColor: NSColor.disabledControlTextColor,
        ]))
    }

    /// Where the system draws menu item icons (macOS 26 gives Quit one on its
    /// own), these keep the action rows consistent; earlier versions stay
    /// text-only, as their own menus are.
    private func setSymbol(_ item: NSMenuItem, _ name: String) {
        if #available(macOS 26, *) {
            item.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        }
    }

    // MARK: - UI Updates

    private enum StatusTone { case good, warning, idle }

    /// The header's status line: a colored dot, then the state.
    private func setHeaderStatus(_ text: String, tone: StatusTone) {
        let dotColor: NSColor
        switch tone {
        case .good:    dotColor = .systemGreen
        case .warning: dotColor = .systemOrange
        case .idle:    dotColor = .tertiaryLabelColor
        }
        let status = NSMutableAttributedString(string: "●  ", attributes: [
            .font: statusDotFont, .foregroundColor: dotColor, .baselineOffset: 1,
        ])
        status.append(NSAttributedString(string: text, attributes: [
            .font: statusFont, .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        header.setStatus(status)
    }

    /// What's wrong with a connected tunnel, if anything.
    private var connectionProblem: String? {
        if manager.tunnelHealthy == false { return "tunnel down" }
        if manager.handshakeMissing { return "no handshake" }
        if manager.exitIPFailed { return "no traffic through tunnel" }
        return nil
    }

    private var proxyKindLabel: String? {
        switch manager.proxyKind {
        case "socks5": return "SOCKS5"
        case "http":   return "HTTP"
        case "sni":    return "SNI"
        default:       return nil
        }
    }

    private func updateUI() {
        switch manager.state {
        case .connected:
            if connectedSince == nil {
                connectedSince = Date()
                // Re-read at each connect, so edits to the file show up.
                tunnelConfig = manager.configURL.map { tunnelConfigInfo(for: $0) } ?? TunnelConfigInfo()
            }
            if manager.tunnelHealthy == false {
                setHeaderStatus("Connected — tunnel down", tone: .warning)
            } else if manager.handshakeMissing {
                setHeaderStatus("No handshake — check endpoint", tone: .warning)
            } else if manager.exitIPFailed {
                setHeaderStatus("Connected — no traffic through tunnel", tone: .warning)
            } else {
                setHeaderStatus("Connected · " + (connectedSince.map { elapsedString(from: $0) } ?? ""), tone: .good)
            }
            setIconState(connectionProblem == nil ? .ok : .warning)
            updateConnectionRows()
            setTickingInfo(versionItem, versionLine())

        case .reconnecting(let attempt):
            connectedSince = nil
            // Counts down on the menu's existing 1s tick — no timer of its own.
            let remaining = manager.reconnectAt.map { Int($0.timeIntervalSinceNow.rounded(.up)) } ?? 0
            if manager.waitingForNetwork {
                setHeaderStatus("No network · will reconnect when it's back", tone: .warning)
            } else if let host = manager.lookupFailureHost {
                // Offline or DNS down: retried until it resolves, so say why.
                setHeaderStatus(remaining > 0
                                ? "Can't look up \(host) · retry in \(remaining)s"
                                : "Can't look up \(host) · retrying…", tone: .warning)
            } else {
                setHeaderStatus(remaining > 0
                                ? "Reconnecting in \(remaining)s (attempt \(attempt))"
                                : "Reconnecting… (attempt \(attempt))", tone: .warning)
            }
            setIconState(.warning)
            (connectionSection + tunnelSection).forEach { setVisible($0, false) }
            setTickingInfo(versionItem, wireproxyVersionText)

        case .disconnected:
            connectedSince = nil
            // A config switch passes through here while the old process exits.
            setHeaderStatus(manager.pendingRestart ? "Restarting…"
                            : manager.configURL == nil ? "No config — open one below" : "Disconnected", tone: .idle)
            setIconState(.off)
            (connectionSection + tunnelSection).forEach { setVisible($0, false) }
            setTickingInfo(versionItem, wireproxyVersionText)
        }

        // The toggle shows intent: on while connected or retrying. Turning it
        // on waits out a restart whose old process is still exiting — the
        // relaunch is coming, and a manual start would race it.
        switch manager.state {
        case .connected, .reconnecting:
            header.toggle.isOn = true
            header.toggle.isEnabled = true
        case .disconnected:
            header.toggle.isOn = false
            header.toggle.isEnabled = manager.configURL != nil && !manager.pendingRestart
        }
        updateTooltip()
        finishConnectionCheckIfDone()
    }

    /// The Connection and Tunnel sections, while connected. Rows whose data
    /// is still on its way say so rather than appearing later, which would
    /// make the open menu jump.
    private func updateConnectionRows() {
        structuralItems.forEach { setVisible($0, true) }

        if let addr = manager.proxyAddress {
            setInfo(proxyItem, "Proxy", addr + (proxyKindLabel.map { " · \($0)" } ?? ""))
        } else {
            setVisible(proxyItem, false)
        }
        setExposureRow()
        setUsedByRow()
        setSystemProxyRow()

        // Latency is the full request round trip through the proxy and tunnel.
        if let ip = manager.exitIP {
            let latency = manager.exitIPLatencyMs.map { " · \($0) ms" } ?? ""
            setInfo(exitIPItem, "Exit IP", ip + (manager.exitIPFetching ? " · checking…" : latency))
            setTip(exitIPItem, nil)
        } else if manager.exitIPFetching {
            setInfo(exitIPItem, "Exit IP", "checking…", color: .secondaryLabelColor)
            setTip(exitIPItem, nil)
        } else if manager.exitIPFailed {
            setInfo(exitIPItem, "Exit IP", "Couldn't reach · ⌘R to retry", color: .systemOrange)
            setTip(exitIPItem, "Neither ipinfo.io nor ipify answered through the proxy, so traffic most likely "
                + "isn't getting through the tunnel. Click to check again.")
        } else {
            setVisible(exitIPItem, false)
        }
        setLocationRow(locationItem, manager.exitLocation, fetching: manager.exitIPFetching,
                       shown: !exitIPItem.isHidden, isExit: true)

        // A match usually means traffic isn't leaving through the tunnel.
        // Stated, not alarmed — an endpoint on your own network legitimately
        // shares your public IP.
        if let ip = manager.directIP {
            let note = manager.directIPFetching ? " · checking…" : manager.exitIP == ip ? " · same as exit IP" : ""
            setInfo(directIPItem, "Direct IP", ip + note)
        } else if manager.directIPFetching {
            setInfo(directIPItem, "Direct IP", "checking…", color: .secondaryLabelColor)
        } else {
            setVisible(directIPItem, false)
        }
        setLocationRow(directLocationItem, manager.directLocation, fetching: manager.directIPFetching,
                       shown: !directIPItem.isHidden, isExit: false)

        if let server = tunnelConfig.server {
            var value = server
            // The address the name resolved to, from wireproxy's live peer state.
            if let resolved = liveServerAddress(), resolved != server { value += " (\(resolved))" }
            if tunnelConfig.extraPeers > 0 { value += " +\(tunnelConfig.extraPeers) more" }
            setInfo(serverItem, "Server", value)
        } else {
            setVisible(serverItem, false)
        }
        setDNSRow()

        let stats = manager.tunnelStats
        if let stats {
            setInfo(handshakeItem, "Handshake", handshakeText(stats))
        } else {
            setInfo(handshakeItem, "Handshake", "—", color: .secondaryLabelColor)
        }
        setHealthRow()
        if let stats {
            setInfo(trafficItem, "Traffic", "▼ \(transferFormatter.string(fromByteCount: stats.rxBytes))   "
                                            + "▲ \(transferFormatter.string(fromByteCount: stats.txBytes))")
        } else {
            setInfo(trafficItem, "Traffic", "—", color: .secondaryLabelColor)
        }
        // Needs two samples, so it fills in on the menu's second tick.
        if let rates = manager.tunnelRates {
            setInfo(speedItem, "Speed", "▼ \(rateText(rates.rxPerSecond))   ▲ \(rateText(rates.txPerSecond))")
        } else {
            setInfo(speedItem, "Speed", "—", color: .secondaryLabelColor)
        }
        if let last = manager.lastDropAt, manager.reconnectCount > 0 {
            setInfo(reconnectsItem, "Reconnects", "\(manager.reconnectCount) · last \(ageText(last)) ago")
        } else {
            setInfo(reconnectsItem, "Reconnects", "None since launch", color: .secondaryLabelColor)
        }
    }

    /// Indented under its IP: flag, city, provider, UTC offset — and for the
    /// exit, the Mac's own offset when it differs (sites compare the two).
    private func setLocationRow(_ item: NSMenuItem, _ location: IPLocation?, fetching: Bool, shown: Bool, isExit: Bool) {
        guard shown else { setVisible(item, false); return }
        if let location, let text = locationText(location, compareWithMac: isExit) {
            setInfo(item, "Location", text, indented: true)
            setTip(item, locationDetail(location, compareWithMac: isExit))
        } else if fetching {
            setInfo(item, "Location", "checking…", color: .secondaryLabelColor, indented: true)
            setTip(item, nil)
        } else {
            setVisible(item, false)
        }
    }

    /// A proxy bound beyond loopback lets other devices on the network use
    /// the tunnel; without a password, anyone can.
    private func setExposureRow() {
        guard let first = tunnelConfig.exposedAddresses.first else { setVisible(exposureItem, false); return }
        let noPassword = tunnelConfig.exposedWithoutPassword
        setNote(exposureItem, "Open to your network" + (noPassword ? " · no password" : ""), color: .systemOrange)
        let port = WireproxyManager.port(of: first).map { String($0) } ?? "1080"
        setTip(exposureItem, "The proxy listens on \(tunnelConfig.exposedAddresses.joined(separator: ", ")), so other "
            + "devices on your network can connect to it" + (noPassword ? " without a username or password" : "")
            + " and use your tunnel. To keep it to this Mac, set BindAddress = 127.0.0.1:\(port)"
            + (noPassword ? ", or add Username and Password to the proxy section." : "."))
    }

    private func setUsedByRow() {
        guard let apps = manager.proxyClients else {
            setInfo(usedByItem, "Used by", "checking…", color: .secondaryLabelColor)
            setTip(usedByItem, nil)
            return
        }
        guard !apps.isEmpty else {
            setInfo(usedByItem, "Used by", "No apps connected", color: .secondaryLabelColor)
            setTip(usedByItem, "No app on this Mac has a connection open to the proxy right now.")
            return
        }
        let total = apps.reduce(0) { $0 + $1.connections }
        var names = apps.prefix(2).map(\.name).joined(separator: ", ")
        if apps.count > 2 { names += " +\(apps.count - 2) more" }
        setInfo(usedByItem, "Used by", "\(names) · \(total) connection\(total == 1 ? "" : "s")")
        setTip(usedByItem, "Connections open to the proxy now:\n"
            + apps.map { "\($0.name) — \($0.connections)" }.joined(separator: "\n"))
    }

    private func setSystemProxyRow() {
        switch systemProxy {
        case .thisProxy:
            setInfo(systemProxyItem, "System proxy", "Uses this proxy")
            setTip(systemProxyItem, "macOS's proxy settings point here, so Safari and apps that follow them "
                + "go through the tunnel.")
        case .other(let address):
            setInfo(systemProxyItem, "System proxy", "Another proxy · \(address)")
            setTip(systemProxyItem, "macOS's proxy settings point at a different proxy, so Safari and apps "
                + "that follow them don't use this tunnel.")
        case .autoConfig:
            setInfo(systemProxyItem, "System proxy", "Auto-config (PAC)")
            setTip(systemProxyItem, "macOS uses a proxy auto-config file, which decides per site whether "
                + "apps that follow system settings use this proxy.")
        case .off:
            setInfo(systemProxyItem, "System proxy", "Off", color: .secondaryLabelColor)
            setTip(systemProxyItem, "macOS's proxy settings are off: Safari and apps that follow them connect "
                + "directly. Only apps you point at the proxy use the tunnel.")
        }
    }

    private func setDNSRow() {
        if tunnelConfig.dns.isEmpty {
            setInfo(dnsItem, "DNS", "Not set — lookups bypass the tunnel", color: .systemOrange)
            setTip(dnsItem, "With no DNS line in [Interface], wireproxy looks up site names with your Mac's own "
                + "DNS, outside the tunnel, where your network can see them. Add DNS = 1.1.1.1 (or your VPN's "
                + "DNS server) to the [Interface] section of your WireGuard config.")
        } else {
            var servers = tunnelConfig.dns.prefix(2).joined(separator: ", ")
            if tunnelConfig.dns.count > 2 { servers += " +\(tunnelConfig.dns.count - 2)" }
            setInfo(dnsItem, "DNS", servers + " · through the tunnel")
            setTip(dnsItem, "wireproxy looks up site names with these servers, through the tunnel.")
        }
    }

    /// The first peer's current endpoint address, from /metrics.
    private func liveServerAddress() -> String? {
        guard let endpoints = manager.tunnelStats?.endpoints, !endpoints.isEmpty else { return nil }
        let endpoint = tunnelConfig.serverKeyHex.flatMap { endpoints[$0] }
            ?? (endpoints.count == 1 ? endpoints.values.first : nil)
        return endpoint.map(WireproxyManager.host(of:))
    }

    private func setHealthRow() {
        guard tunnelConfig.checkAlive else {
            // A companion exists to keep the original importable elsewhere,
            // and standard WireGuard clients reject CheckAlive — so no nudge.
            if tunnelConfig.isCompanion {
                setInfo(healthItem, "Health", "Not monitored", color: .secondaryLabelColor)
                setTip(healthItem, "Tunnel health needs CheckAlive in your WireGuard config, which standard "
                    + "WireGuard clients reject. Your config is kept compatible, so it isn't monitored.")
            } else {
                setInfo(healthItem, "Health", "Not monitored — add CheckAlive", color: .secondaryLabelColor)
                setTip(healthItem, "Add CheckAlive = 1.1.1.1 to the [Interface] section of your config "
                    + "so WireProxyMenu can tell when the tunnel stops passing traffic.")
            }
            return
        }
        setTip(healthItem, nil)
        switch manager.tunnelHealthy {
        case true?:  setInfo(healthItem, "Health", "OK")
        case false?: setInfo(healthItem, "Health", "Tunnel down", color: .systemOrange)
        case nil:    setInfo(healthItem, "Health", "checking…", color: .secondaryLabelColor)
        }
    }

    private func setIconState(_ state: IconState) {
        guard state != iconState else { return }
        iconState = state
        renderIcon()
    }

    /// Dimmed while off, an orange dot while connected but failing or
    /// reconnecting, and full strength while a feedback symbol shows.
    private func renderIcon() {
        guard let button = statusItem.button else { return }
        let image = iconOverride ?? menuBarImage
        if button.image !== image { button.image = image }
        let dimmed = iconOverride == nil && iconState == .off
        if button.appearsDisabled != dimmed { button.appearsDisabled = dimmed }
        let dotted = iconOverride == nil && iconState == .warning
        if warningDot.isHidden == dotted { warningDot.isHidden = !dotted }
    }

    /// Hover text and VoiceOver label for the menu bar icon, which otherwise
    /// has no description. It changes only with state, so it's set only then.
    private func updateTooltip() {
        let state: String
        switch manager.state {
        case .connected:
            state = "Connected" + (connectionProblem.map { " (\($0))" } ?? "")
                + (manager.proxyAddress.map { " · \($0)" } ?? "")
        case .reconnecting:
            state = manager.waitingForNetwork ? "No network — will reconnect when it's back"
                : manager.lookupFailureHost.map { "Reconnecting — can't look up \($0)" } ?? "Reconnecting…"
        case .disconnected:
            state = "Disconnected"
        }
        let summary = "WireProxyMenu \(appVersion) — \(state)"
        guard let button = statusItem.button, button.toolTip != summary else { return }
        button.toolTip = summary
        button.setAccessibilityLabel(summary)
    }

    // MARK: - Formatting

    private func versionLine() -> String {
        guard let usage = manager.resourceUsage else { return wireproxyVersionText }
        var parts = [wireproxyVersionText]
        if let cpu = usage.cpuPercent {
            parts.append(String(format: "%.1f%% CPU", cpu))
        }
        parts.append(memoryFormatter.string(fromByteCount: usage.residentBytes))
        return parts.joined(separator: " · ")
    }

    private func handshakeText(_ stats: TunnelStats) -> String {
        guard let last = stats.lastHandshake else { return "none yet" }
        return ageText(last) + " ago"
    }

    /// "38s", "4m", "1h 2m", "3d 4h".
    private func ageText(_ date: Date) -> String {
        let age = max(0, Int(-date.timeIntervalSinceNow))
        if age < 60 { return "\(age)s" }
        if age < 3600 { return "\(age / 60)m" }
        if age < 86400 { return "\(age / 3600)h \((age % 3600) / 60)m" }
        return "\(age / 86400)d \((age % 86400) / 3600)h"
    }

    private func rateText(_ bytesPerSecond: Double) -> String {
        rateFormatter.string(fromByteCount: Int64(bytesPerSecond)) + "/s"
    }

    /// "🇳🇱 Amsterdam · Example Net · UTC+1": flag and city, the provider
    /// without its AS number (shortened so a long name can't stretch the
    /// menu), and the UTC offset — plus, for the exit, the Mac's own offset
    /// when it differs.
    private func locationText(_ location: IPLocation, compareWithMac: Bool) -> String? {
        let place = [flagEmoji(location.countryCode), location.city ?? countryName(location.countryCode)]
            .compactMap { $0 }.joined(separator: " ")
        var parts = place.isEmpty ? [] : [place]
        if let provider = location.provider.map(providerName), !provider.isEmpty {
            parts.append(provider.count > 28 ? String(provider.prefix(27)) + "…" : provider)
        }
        if let zone = location.timeZone.flatMap(TimeZone.init(identifier:)) {
            let offset = zone.secondsFromGMT()
            let mac = TimeZone.autoupdatingCurrent.secondsFromGMT()
            parts.append(utcOffsetText(offset)
                         + (compareWithMac && offset != mac ? " (Mac: \(utcOffsetText(mac)))" : ""))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The row's tooltip: everything known, unabridged.
    private func locationDetail(_ location: IPLocation, compareWithMac: Bool) -> String {
        var place: [String] = []
        for part in [location.city, location.region, countryName(location.countryCode)].compactMap({ $0 })
        where !place.contains(part) {  // city-states repeat themselves
            place.append(part)
        }
        var lines = [([place.joined(separator: ", "), location.provider ?? ""].filter { !$0.isEmpty })
            .joined(separator: " · ")]
        if let id = location.timeZone, let zone = TimeZone(identifier: id) {
            lines.append("Time zone: \(id) (\(utcOffsetText(zone.secondsFromGMT())))")
            let mac = TimeZone.autoupdatingCurrent
            if compareWithMac, zone.secondsFromGMT() != mac.secondsFromGMT() {
                lines.append("Your Mac: \(mac.identifier) (\(utcOffsetText(mac.secondsFromGMT()))). Sites can "
                             + "compare your browser's time zone with the exit's to spot a VPN or proxy.")
            }
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// "UTC+1", "UTC−6", "UTC+5:30" (true minus sign).
    private func utcOffsetText(_ seconds: Int) -> String {
        let magnitude = abs(seconds)
        let minutes = (magnitude % 3600) / 60
        return "UTC" + (seconds < 0 ? "−" : "+") + "\(magnitude / 3600)"
            + (minutes > 0 ? String(format: ":%02d", minutes) : "")
    }

    /// "AS64500 Example Net" → "Example Net".
    private func providerName(_ org: String) -> String {
        guard org.hasPrefix("AS"), let space = org.firstIndex(of: " "),
              org[org.index(org.startIndex, offsetBy: 2)..<space].allSatisfy(\.isNumber) else { return org }
        return String(org[org.index(after: space)...])
    }

    /// Regional-indicator pair for an ISO country code: "NL" → 🇳🇱.
    private func flagEmoji(_ code: String?) -> String? {
        guard let code, code.count == 2,
              code.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) }) else { return nil }
        let scalars = code.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }
        return String(String.UnicodeScalarView(scalars))
    }

    private func countryName(_ code: String?) -> String? {
        code.flatMap { Locale.current.localizedString(forRegionCode: $0) }
    }

    // MARK: - Elapsed Time

    private func elapsedString(from date: Date) -> String {
        let elapsed = Int(-date.timeIntervalSinceNow)
        let days    = elapsed / 86400
        let hours   = (elapsed % 86400) / 3600
        let minutes = (elapsed % 3600) / 60
        if days > 0    { return "\(days)d \(hours)h" }
        if hours > 0   { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "just now"
    }

    // MARK: - wireproxy Version

    private func fetchWireproxyVersion() {
        guard let binaryURL = Bundle.main.url(forAuxiliaryExecutable: "wireproxy") else { return }
        DispatchQueue.global(qos: .background).async { [weak self] in
            let proc = Process()
            proc.executableURL = binaryURL
            proc.arguments = ["--version"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            guard (try? proc.run()) != nil else { return }
            proc.waitUntilExit()
            let output = String(
                data: pipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Output format: "wireproxy, version 1.1.3" — take the last token
            let version = output.components(separatedBy: .whitespaces).last ?? ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wireproxyVersionText = version.isEmpty ? "wireproxy" : "wireproxy \(version)"
                self.updateUI()
            }
        }
    }

    // MARK: - Helpers

    func activate() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Dialogs can't run while the menu is tracking, which it can be: the
    /// header's toggle acts without closing the menu. Close it, and present
    /// once tracking has ended (the run loop is back in its default mode).
    private func whenMenuClosed(_ present: @escaping @MainActor @Sendable () -> Void) {
        guard isMenuOpen else { present(); return }
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { present() }
        }
    }

    private func showPortConflictAlert(_ address: String) {
        whenMenuClosed { [weak self] in self?.presentPortConflictAlert(address) }
    }

    /// Names what holds the port before offering to quit it: the old alert
    /// guessed "likely a wireproxy" and killed whatever was listening.
    private func presentPortConflictAlert(_ address: String) {
        let port = WireproxyManager.port(of: address)
        let listeners = port.map(WireproxyManager.portListeners) ?? []
        let portText = port.map(String.init) ?? address

        let alert = NSAlert()
        alert.alertStyle = .warning
        if listeners.isEmpty {
            alert.messageText = "Port \(portText) Is in Use"
            alert.informativeText = "Something is listening on \(address), the proxy's port, but WireProxyMenu can't "
                + "tell what (it may belong to another user or to macOS). Free the port, or change BindAddress "
                + "in your config."
            alert.addButton(withTitle: "Retry")
        } else if listeners.allSatisfy(\.isLeftoverWireproxy) {
            alert.messageText = "Port \(portText) Is Used by an Old wireproxy"
            alert.informativeText = "A wireproxy left over from an earlier run of WireProxyMenu is listening on "
                + "\(address), the proxy's port."
            alert.addButton(withTitle: "Quit It & Retry")
        } else {
            var names: [String] = []
            for listener in listeners where !names.contains(listener.name) { names.append(listener.name) }
            let who = names.joined(separator: " and ")
            alert.messageText = "Port \(portText) Is Used by \(who)"
            alert.informativeText = "\(who) \(names.count == 1 ? "is" : "are") listening on \(address), the proxy's "
                + "port. Quit \(names.count == 1 ? "it" : "them"), or change BindAddress in your config."
            alert.addButton(withTitle: names.count == 1 ? "Quit \(who) & Retry" : "Quit Them & Retry")
        }
        alert.addButton(withTitle: "Cancel")
        activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard !listeners.isEmpty else {
            manager.start()
            return
        }
        for listener in listeners { Darwin.kill(listener.pid, SIGTERM) }
        // A moment for the port to be released, then retry.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.manager.start()
        }
    }

    func showAlert(_ title: String, _ message: String) {
        whenMenuClosed { [weak self] in
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            self?.activate()
            alert.runModal()
        }
    }
}

/// The orange dot on the menu bar icon while the tunnel needs attention.
/// Colored in updateLayer, which runs again when the menu bar's appearance
/// changes, so the orange matches light and dark menu bars.
final class WarningDotView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.systemOrange.cgColor
        layer?.cornerRadius = bounds.width / 2
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 2
    }
}
