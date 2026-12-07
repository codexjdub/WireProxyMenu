import AppKit
import Darwin
import Network
import UniformTypeIdentifiers

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    let manager = WireproxyManager()

    // Menu items
    private var statusMenuItem: NSMenuItem!
    private var proxyMenuItem: NSMenuItem!
    private var exitIPMenuItem: NSMenuItem!
    private var directIPMenuItem: NSMenuItem!
    private var statsMenuItem: NSMenuItem!
    private var connectMenuItem: NSMenuItem!
    private var checkConnectionMenuItem: NSMenuItem!
    private var configNameMenuItem: NSMenuItem!   // disabled label: "Config: file.conf"
    private var loadConfigMenuItem: NSMenuItem!   // "Load Config…", or "Change Config…" once one is set
    private var profilesMenuItem: NSMenuItem!
    private var versionMenuItem: NSMenuItem!

    // Connection start (elapsed time is rendered while the menu is open)
    private var connectedSince: Date?
    private var menuUpdateTimer: Timer?
    private var wireproxyVersionText = "wireproxy"
    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    // Re-probe on wake / network change (tunnel is most likely stale then)
    private let pathMonitor = NWPathMonitor()
    private var sawInitialPath = false
    private var probeSettleTask: Task<Void, Never>?

    // Menu bar icon: loaded once; state changes only flip its dimming. A copy
    // briefly swaps in a checkmark — the menu has closed by then, so the menu
    // bar is the one place feedback is still visible.
    private let menuBarImage: NSImage? = {
        let image = NSImage(named: "menubar")
        image?.isTemplate = true
        image?.accessibilityDescription = "WireProxyMenu"
        return image
    }()
    private let copiedImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
    private var iconConnected = false
    private var copiedFeedbackTask: Task<Void, Never>?

    // Created once rather than on every 1s menu tick. Rows that tick use
    // fixed-width digits so their text doesn't shift as numbers change.
    private let tickingFont = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular)
    private let statusDotFont = NSFont.systemFont(ofSize: 10)
    private let transferFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private let memoryFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter
    }()

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu = NSMenu()
        super.init()
        setupMenu()
        statusItem.button?.image = menuBarImage
        statusItem.button?.appearsDisabled = true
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

    /// Coalesces bursts of wake/path events into one probe refresh, delayed
    /// so the network has a moment to come back up.
    private func refreshProbesAfterSettling() {
        probeSettleTask?.cancel()
        probeSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.manager.refreshProbes()
        }
    }

    // MARK: - Menu Setup

    private func setupMenu() {
        statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        proxyMenuItem = NSMenuItem(title: "", action: #selector(copyProxyAddress), keyEquivalent: "c")
        proxyMenuItem.keyEquivalentModifierMask = .command
        proxyMenuItem.target = self
        proxyMenuItem.isHidden = true
        menu.addItem(proxyMenuItem)

        exitIPMenuItem = NSMenuItem(title: "", action: #selector(copyExitIP), keyEquivalent: "c")
        exitIPMenuItem.keyEquivalentModifierMask = [.command, .shift]
        exitIPMenuItem.target = self
        exitIPMenuItem.isHidden = true
        menu.addItem(exitIPMenuItem)

        directIPMenuItem = NSMenuItem(title: "", action: #selector(copyDirectIP), keyEquivalent: "")
        directIPMenuItem.target = self
        directIPMenuItem.isHidden = true
        menu.addItem(directIPMenuItem)

        statsMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statsMenuItem.isEnabled = false
        statsMenuItem.isHidden = true
        menu.addItem(statsMenuItem)

        menu.addItem(.separator())

        configNameMenuItem = NSMenuItem(title: "", action: #selector(revealConfigInFinder), keyEquivalent: "")
        configNameMenuItem.target = self
        configNameMenuItem.toolTip = "Reveal in Finder"
        configNameMenuItem.isHidden = true
        menu.addItem(configNameMenuItem)

        loadConfigMenuItem = NSMenuItem(title: "", action: #selector(loadConfig), keyEquivalent: "o")
        loadConfigMenuItem.target = self
        setTitle(loadConfigMenuItem, "Load Config…", symbol: "folder")
        menu.addItem(loadConfigMenuItem)

        profilesMenuItem = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profilesMenuItem.submenu = NSMenu()
        setSymbol(profilesMenuItem, "list.bullet")
        menu.addItem(profilesMenuItem)

        // Title and icon follow the connection state (updateUI).
        connectMenuItem = NSMenuItem(title: "", action: #selector(toggleConnection), keyEquivalent: "")
        connectMenuItem.target = self
        connectMenuItem.isEnabled = false
        menu.addItem(connectMenuItem)

        checkConnectionMenuItem = NSMenuItem(title: "Check Connection", action: #selector(checkConnection), keyEquivalent: "r")
        checkConnectionMenuItem.target = self
        checkConnectionMenuItem.isHidden = true
        setSymbol(checkConnectionMenuItem, "arrow.clockwise")
        menu.addItem(checkConnectionMenuItem)

        menu.addItem(.separator())

        versionMenuItem = NSMenuItem(title: "wireproxy", action: nil, keyEquivalent: "")
        versionMenuItem.isEnabled = false
        menu.addItem(versionMenuItem)

        let quitItem = NSMenuItem(title: "Quit WireProxyMenu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
        refreshProfilesMenu()
    }

    // The elapsed-time display only ticks while it is visible. The timer
    // must be added in .common modes — menu tracking runs the run loop in
    // eventTracking mode, where a default-mode timer never fires.
    func menuWillOpen(_ menu: NSMenu) {
        manager.refreshTunnelStats()
        manager.sampleResourceUsage()
        updateUI()
        // Defensive: an unbalanced menuWillOpen must not orphan a repeating
        // timer — the run loop would retain it firing forever.
        menuUpdateTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.manager.refreshTunnelStats()
                self?.manager.sampleResourceUsage()
                self?.updateUI()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menuUpdateTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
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
        // Keep the label look (secondary color) even though the row is
        // clickable — it reveals the config in Finder.
        configNameMenuItem.attributedTitle = NSAttributedString(
            string: "Config: \(url.lastPathComponent)",
            attributes: [.foregroundColor: NSColor.secondaryLabelColor]
        )
        configNameMenuItem.isHidden = false
        setTitle(loadConfigMenuItem, "Change Config…", symbol: "folder")
        connectMenuItem.isEnabled = true
        UserDefaults.standard.set(url.path, forKey: "lastConfigPath")
        addToProfiles(url.path)
        refreshProfilesMenu()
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

    private func savedProfiles() -> [String] {
        UserDefaults.standard.stringArray(forKey: "configProfiles") ?? []
    }

    private func addToProfiles(_ path: String) {
        var profiles = savedProfiles()
        if !profiles.contains(path) {
            profiles.append(path)
            UserDefaults.standard.set(profiles, forKey: "configProfiles")
        }
    }

    private func refreshProfilesMenu() {
        guard let submenu = profilesMenuItem.submenu else { return }
        submenu.removeAllItems()

        let activePath = UserDefaults.standard.string(forKey: "lastConfigPath")
        let profiles = savedProfiles()

        if profiles.isEmpty {
            let empty = NSMenuItem(title: "No profiles saved", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            // Detect duplicate filenames so we can show the parent folder
            let filenames = profiles.map { URL(fileURLWithPath: $0).lastPathComponent }
            let duplicates = Set(filenames.filter { name in filenames.filter { $0 == name }.count > 1 })

            for path in profiles {
                let url = URL(fileURLWithPath: path)
                let title = duplicates.contains(url.lastPathComponent)
                    ? "\(url.lastPathComponent)  — \(url.deletingLastPathComponent().lastPathComponent)"
                    : url.lastPathComponent
                let item = NSMenuItem(title: title, action: #selector(selectProfile(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = path
                item.state = (path == activePath) ? .on : .off
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            let remove = NSMenuItem(title: "Remove Active Profile", action: #selector(removeActiveProfile), keyEquivalent: "")
            remove.target = self
            remove.isEnabled = activePath != nil
            submenu.addItem(remove)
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
            connectMenuItem.isEnabled = false
            configNameMenuItem.isHidden = true
            setTitle(loadConfigMenuItem, "Load Config…", symbol: "folder")
            UserDefaults.standard.removeObject(forKey: "lastConfigPath")
            refreshProfilesMenu()
        }
    }

    // MARK: - Connection

    @objc private func toggleConnection() {
        switch manager.state {
        case .connected, .reconnecting:
            manager.stop()
        case .disconnected:
            manager.start()
        }
    }

    @objc private func checkConnection() {
        manager.refreshProbes()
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
        guard let ip = manager.exitIP else { return }
        copyToPasteboard(ip)
    }

    @objc private func copyDirectIP() {
        guard let ip = manager.directIP else { return }
        copyToPasteboard(ip)
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        showCopiedFeedback()
    }

    /// Choosing an item closes the menu, so a "Copied!" row would go unseen;
    /// the menu bar icon turns into a checkmark for a moment instead.
    private func showCopiedFeedback() {
        copiedFeedbackTask?.cancel()
        statusItem.button?.image = copiedImage
        statusItem.button?.appearsDisabled = false
        copiedFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.copiedFeedbackTask = nil
            self.statusItem.button?.image = self.menuBarImage
            self.statusItem.button?.appearsDisabled = !self.iconConnected
        }
    }

    // MARK: - UI Updates

    private enum StatusTone { case good, warning, idle }

    /// "● Connected · 2h 14m", on a disabled (non-clickable) row. The colors
    /// are explicit for releases that draw a disabled row's colors as given;
    /// macOS 27 dims the row regardless (text to about half strength, the dot
    /// toward a pastel), and the dot's hue still reads.
    private func setStatus(_ text: String, tone: StatusTone) {
        let dotColor: NSColor
        switch tone {
        case .good:    dotColor = .systemGreen
        case .warning: dotColor = .systemOrange
        case .idle:    dotColor = .tertiaryLabelColor
        }
        let title = NSMutableAttributedString(string: "●", attributes: [
            .font: statusDotFont, .foregroundColor: dotColor, .baselineOffset: 1,
        ])
        title.append(NSAttributedString(string: "  " + text, attributes: [
            .font: tickingFont, .foregroundColor: NSColor.labelColor,
        ]))
        statusMenuItem.attributedTitle = title
    }

    /// Disabled info rows that tick (stats, resource usage): fixed-width
    /// digits, in the color menus use for disabled text.
    private func setTickingInfo(_ item: NSMenuItem, _ text: String) {
        item.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: tickingFont, .foregroundColor: NSColor.disabledControlTextColor,
        ])
    }

    /// Where the system draws menu item icons (macOS 26 gives Quit one on its
    /// own), these keep the action rows consistent; earlier versions stay
    /// text-only, as their own menus are.
    private func setSymbol(_ item: NSMenuItem, _ name: String) {
        if #available(macOS 26, *) {
            item.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        }
    }

    /// Retitle an action row along with its icon. No-op when unchanged —
    /// updateUI runs every second while the menu is open.
    private func setTitle(_ item: NSMenuItem, _ title: String, symbol: String) {
        guard item.title != title else { return }
        item.title = title
        setSymbol(item, symbol)
    }

    /// "" when healthy, else the problem shown after "Connected".
    private var connectionProblem: String {
        if manager.tunnelHealthy == false { return " (tunnel down)" }
        if manager.handshakeMissing { return " (no handshake — check endpoint)" }
        return ""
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
            if connectedSince == nil { connectedSince = Date() }
            let elapsed = connectedSince.map { " · " + elapsedString(from: $0) } ?? ""
            let problem = connectionProblem
            setStatus("Connected\(problem)\(elapsed)", tone: problem.isEmpty ? .good : .warning)
            setTitle(connectMenuItem, "Disconnect", symbol: "stop.circle")
            connectMenuItem.isEnabled = true
            checkConnectionMenuItem.isHidden = false
            updateIcon(connected: problem.isEmpty)
            if let addr = manager.proxyAddress {
                proxyMenuItem.title = "Proxy: \(addr)" + (proxyKindLabel.map { " · \($0)" } ?? "")
                proxyMenuItem.isHidden = false
            }
            if let title = exitIPTitle() {
                exitIPMenuItem.title = title
                exitIPMenuItem.isHidden = false
            } else if manager.exitIPFetching {
                exitIPMenuItem.title = "Exit IP: checking…"
                exitIPMenuItem.isHidden = false
            } else {
                exitIPMenuItem.isHidden = true
            }
            if let title = directIPTitle() {
                directIPMenuItem.title = title
                directIPMenuItem.isHidden = false
            } else if manager.directIPFetching {
                directIPMenuItem.title = "Direct IP: checking…"
                directIPMenuItem.isHidden = false
            } else {
                directIPMenuItem.isHidden = true
            }
            if let stats = manager.tunnelStats {
                setTickingInfo(statsMenuItem, statsLine(stats))
                statsMenuItem.isHidden = false
            } else {
                statsMenuItem.isHidden = true
            }
            setTickingInfo(versionMenuItem, versionLine())

        case .reconnecting(let attempt):
            connectedSince = nil
            // Counts down on the menu's existing 1s tick — no timer of its own.
            let remaining = manager.reconnectAt.map { Int($0.timeIntervalSinceNow.rounded(.up)) } ?? 0
            setStatus(remaining > 0
                      ? "Reconnecting in \(remaining)s (attempt \(attempt))"
                      : "Reconnecting… (attempt \(attempt))", tone: .warning)
            setTitle(connectMenuItem, "Cancel Reconnect", symbol: "xmark.circle")
            connectMenuItem.isEnabled = true
            checkConnectionMenuItem.isHidden = true
            updateIcon(connected: false)
            proxyMenuItem.isHidden = true
            exitIPMenuItem.isHidden = true
            directIPMenuItem.isHidden = true
            statsMenuItem.isHidden = true
            setTickingInfo(versionMenuItem, wireproxyVersionText)

        case .disconnected:
            connectedSince = nil
            setStatus("Disconnected", tone: .idle)
            setTitle(connectMenuItem, "Connect", symbol: "play.circle")
            // Disabled while a pending restart waits for the old process to
            // exit — the relaunch is coming; a manual start would race it.
            connectMenuItem.isEnabled = manager.configURL != nil && !manager.pendingRestart
            checkConnectionMenuItem.isHidden = true
            updateIcon(connected: false)
            proxyMenuItem.isHidden = true
            exitIPMenuItem.isHidden = true
            directIPMenuItem.isHidden = true
            statsMenuItem.isHidden = true
            setTickingInfo(versionMenuItem, wireproxyVersionText)
        }
        updateTooltip()
    }

    private func updateIcon(connected: Bool) {
        guard connected != iconConnected else { return }
        iconConnected = connected
        // A showing copy checkmark stays undimmed; its restore applies this.
        if copiedFeedbackTask == nil {
            statusItem.button?.appearsDisabled = !connected
        }
    }

    /// Hover text and VoiceOver label for the menu bar icon, which otherwise
    /// has no description. It changes only with state, so it's set only then.
    private func updateTooltip() {
        let state: String
        switch manager.state {
        case .connected:
            state = "Connected\(connectionProblem)" + (manager.proxyAddress.map { " · \($0)" } ?? "")
        case .reconnecting:
            state = "Reconnecting…"
        case .disconnected:
            state = "Disconnected"
        }
        let summary = "WireProxyMenu \(appVersion) — \(state)"
        guard let button = statusItem.button, button.toolTip != summary else { return }
        button.toolTip = summary
        button.setAccessibilityLabel(summary)
    }

    /// Flags a direct IP identical to the exit IP: usually means traffic
    /// isn't leaving through the tunnel. Stated, not alarmed — a WireGuard
    /// endpoint on your own network legitimately shares your public IP.
    private func directIPTitle() -> String? {
        guard let ip = manager.directIP else { return nil }
        if let exit = manager.exitIP, exit == ip {
            return "Direct IP: \(ip) · same as exit IP"
        }
        return "Direct IP: \(ip)"
    }

    /// "Exit IP: 1.2.3.4 · 230ms" — latency is the full request round trip
    /// through the proxy and tunnel. Copying still copies only the IP.
    private func exitIPTitle() -> String? {
        guard let ip = manager.exitIP else { return nil }
        if let ms = manager.exitIPLatencyMs {
            return "Exit IP: \(ip) · \(ms)ms"
        }
        return "Exit IP: \(ip)"
    }

    private func versionLine() -> String {
        guard let usage = manager.resourceUsage else { return wireproxyVersionText }
        var parts = [wireproxyVersionText]
        if let cpu = usage.cpuPercent {
            parts.append(String(format: "%.1f%% CPU", cpu))
        }
        parts.append(memoryFormatter.string(fromByteCount: usage.residentBytes))
        return parts.joined(separator: " · ")
    }

    private func statsLine(_ stats: TunnelStats) -> String {
        let handshake: String
        if let last = stats.lastHandshake {
            let age = max(0, Int(-last.timeIntervalSinceNow))
            if age < 60 {
                handshake = "Handshake \(age)s ago"
            } else if age < 3600 {
                handshake = "Handshake \(age / 60)m ago"
            } else {
                handshake = "Handshake \(age / 3600)h \((age % 3600) / 60)m ago"
            }
        } else {
            handshake = "No handshake yet"
        }
        let down = transferFormatter.string(fromByteCount: stats.rxBytes)
        let up = transferFormatter.string(fromByteCount: stats.txBytes)
        return "\(handshake) · ▼ \(down) ▲ \(up)"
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

    private func activate() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func showPortConflictAlert(_ address: String) {
        let alert = NSAlert()
        alert.messageText = "Port Already in Use"
        alert.informativeText = "\(address) is occupied by another process — likely a wireproxy that didn't shut down cleanly."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Kill & Retry")
        alert.addButton(withTitle: "Cancel")
        activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard let lastColon = address.lastIndex(of: ":"),
              let port = UInt16(address[address.index(after: lastColon)...]) else {
            manager.start()
            return
        }

        // Kill only the process(es) listening on the conflicting port,
        // asynchronously so the main thread never blocks on lsof.
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-ti", "tcp:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        lsof.terminationHandler = { [weak self] _ in
            let output = String(
                data: pipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""
            for pid in output.split(whereSeparator: \.isNewline).compactMap({ pid_t($0) }) {
                Darwin.kill(pid, SIGTERM)
            }
            // Brief pause for the port to be released, then retry
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.manager.start()
            }
        }
        guard (try? lsof.run()) != nil else {
            manager.start()
            return
        }
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        activate()
        alert.runModal()
    }

    private enum ConfigIssue {
        case fatal(String)                 // structurally broken; user must fix
        case missingProxy                  // no proxy section at all
        case missingBindAddress(String)    // proxy section exists but has no BindAddress
    }

    /// Validate the config, offering to fix a missing/incomplete proxy
    /// section. Returns the config URL to actually use — the original when
    /// fixed in place, a companion when the user keeps the file untouched —
    /// or nil when unusable.
    private func resolveValidConfig(at url: URL) -> URL? {
        switch configIssue(at: url) {
        case nil:
            return url
        case .fatal(let message):
            showAlert("Invalid Config", "\(url.lastPathComponent): \(message)")
            return nil
        case .missingProxy:
            guard let fixed = offerProxyFix(at: url, existingSection: nil) else { return nil }
            return resolveValidConfig(at: fixed)
        case .missingBindAddress(let section):
            guard let fixed = offerProxyFix(at: url, existingSection: section) else { return nil }
            return resolveValidConfig(at: fixed)
        }
    }

    /// Returns the config URL to use after the fix, or nil if cancelled.
    private func offerProxyFix(at url: URL, existingSection: String?) -> URL? {
        // Never offer a companion for a file the app already manages.
        let offerCompanion = !isCompanion(url)

        let alert = NSAlert()
        if let existingSection {
            alert.messageText = "Proxy Section Incomplete"
            alert.informativeText = "The [\(existingSection.capitalized)] section in \(url.lastPathComponent) has no BindAddress, which wireproxy requires. WireProxyMenu can add one so apps can connect through 127.0.0.1 on the port below."
        } else {
            alert.messageText = "No Proxy Section"
            alert.informativeText = "\(url.lastPathComponent) is a plain WireGuard config with no proxy section. WireProxyMenu can add a SOCKS5 proxy so apps can connect through 127.0.0.1 on the port below."
        }
        if offerCompanion {
            alert.informativeText += "\n\n“Add to This File” writes it into the config — the file will then no longer import into standard WireGuard apps. “Keep File Untouched” stores the proxy settings in a small companion file managed by this app."
        }
        alert.alertStyle = .informational

        // A ULA IPv6 address means the tunnel's v6 can't reach the internet,
        // so offer the [Resolve] section alongside the proxy fix — it lands
        // in whichever file the user picks below.
        let ulaDetected = interfaceULAv6Address(at: url) != nil
        if ulaDetected {
            alert.informativeText += "\n\nAlso, this tunnel's IPv6 address is private — the IPv6 equivalent of 192.168.x.x — so it can't reach the internet. If an app later asks the proxy to look up website names, some sites won't load. Leaving “Prefer IPv4” checked avoids that."
        }

        let portField = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        // Suggest 1080 only if it's actually free right now.
        portField.stringValue = String(manager.availablePort(preferring: 1080))
        portField.placeholderString = "Port (1–65535)"

        var preferIPv4Box: NSButton?
        if ulaDetected {
            let box = NSButton(
                checkboxWithTitle: "Prefer IPv4 when looking up website names (recommended)",
                target: nil, action: nil
            )
            box.state = .on
            // Let the control measure its own label; a fixed width clips it.
            box.sizeToFit()

            let gap: CGFloat = 8
            box.setFrameOrigin(NSPoint(x: 0, y: 0))
            portField.setFrameOrigin(NSPoint(x: 0, y: box.frame.height + gap))

            let container = NSView(frame: NSRect(
                x: 0, y: 0,
                width: max(portField.frame.width, box.frame.width),
                height: box.frame.height + gap + portField.frame.height
            ))
            container.addSubview(portField)
            container.addSubview(box)
            alert.accessoryView = container
            preferIPv4Box = box
        } else {
            alert.accessoryView = portField
        }

        // First button added is the default (rightmost, Return-activated), so
        // the option that leaves the user's config alone goes first.
        if offerCompanion {
            alert.addButton(withTitle: "Keep File Untouched")
        }
        alert.addButton(withTitle: "Add to This File")
        alert.addButton(withTitle: "Cancel")
        activate()
        alert.window.initialFirstResponder = portField
        let response = alert.runModal()

        let useCompanion = offerCompanion && response == .alertFirstButtonReturn
        let addInPlace = offerCompanion
            ? response == .alertSecondButtonReturn
            : response == .alertFirstButtonReturn
        guard addInPlace || useCompanion else { return nil }

        guard let port = UInt16(portField.stringValue.trimmingCharacters(in: .whitespaces)), port > 0 else {
            showAlert("Invalid Port", "“\(portField.stringValue)” isn't a port number. Use a number from 1 to 65535.")
            return nil
        }

        let preferIPv4 = preferIPv4Box?.state == .on

        if useCompanion {
            return createCompanion(for: url, port: port, preferIPv4: preferIPv4)
        }

        let bindLine = "BindAddress = 127.0.0.1:\(port)"
        let resolve = preferIPv4 ? Self.resolveBlock : ""
        if let existingSection {
            // Both edits land in one write so a failure can't leave the
            // BindAddress written but the [Resolve] section missing.
            guard var updated = insertingLine(bindLine, afterSectionHeader: existingSection, in: url) else {
                return nil
            }
            if !resolve.isEmpty {
                if !updated.hasSuffix("\n") { updated += "\n" }
                updated += resolve
            }
            return writeConfig(updated, to: url) ? url : nil
        } else {
            return appendToConfig("\n[Socks5]\n\(bindLine)\n" + resolve, at: url) ? url : nil
        }
    }

    private func appendToConfig(_ block: String, at url: URL) -> Bool {
        guard var content = try? String(contentsOf: url, encoding: .utf8) else {
            showAlert("Couldn't Read Config", "\(url.lastPathComponent) could not be read.")
            return false
        }
        if !content.hasSuffix("\n") { content += "\n" }
        content += block
        return writeConfig(content, to: url)
    }

    /// The file's contents with `line` inserted after the section header, or
    /// nil if that section isn't present. Deliberately doesn't write, so a
    /// caller making several edits can commit them in one atomic write.
    private func insertingLine(_ line: String, afterSectionHeader section: String, in url: URL) -> String? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            showAlert("Couldn't Read Config", "\(url.lastPathComponent) could not be read.")
            return nil
        }
        var lines = content.components(separatedBy: "\n")
        for (index, rawLine) in lines.enumerated() {
            var stripped = rawLine
            if let comment = stripped.firstIndex(where: { $0 == "#" || $0 == ";" }) {
                stripped = String(stripped[..<comment])
            }
            stripped = stripped.trimmingCharacters(in: .whitespaces).lowercased()
            if stripped == "[\(section)]" {
                lines.insert(line, at: index + 1)
                return lines.joined(separator: "\n")
            }
        }
        showAlert("Section Not Found", "Could not find the [\(section.capitalized)] section in \(url.lastPathComponent).")
        return nil
    }

    private func writeConfig(_ content: String, to url: URL) -> Bool {
        // Atomic writes replace the file, so re-apply its permissions.
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            if let perms {
                try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
            }
            return true
        } catch {
            showAlert("Couldn't Update Config", "\(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Companion configs
    //
    // A companion is a small app-managed wireproxy config that references
    // the user's untouched WireGuard config via wireproxy's WGConfig
    // include, and adds the proxy section. Companions contain no secrets.
    // Invariant: a companion exists only while a profile points at it.

    /// wireproxy reads [Resolve] only from the file passed to -c, never from
    /// a WGConfig-referenced file.
    private static let resolveBlock = """

    # Prefer IPv4 when wireproxy resolves hostnames itself (SOCKS5 remote DNS).
    # This tunnel's IPv6 is a private ULA with no route to the internet.
    [Resolve]
    ResolveStrategy = ipv4

    """

    /// The tunnel's own IPv6 address when it's a ULA (fc00::/7) — private and
    /// unroutable, so AAAA answers picked by wireproxy's default "auto"
    /// resolve strategy can never be reached. nil when there is no such
    /// address. Returned rather than a Bool so dialogs can show it.
    private func interfaceULAv6Address(at url: URL) -> String? {
        let wgURL = referencedConfigPath(of: url).map { URL(fileURLWithPath: $0) } ?? url
        guard let content = try? String(contentsOf: wgURL, encoding: .utf8) else { return nil }

        var currentSection = ""
        for rawLine in content.components(separatedBy: .newlines) {
            var line = rawLine
            if let comment = line.firstIndex(where: { $0 == "#" || $0 == ";" }) {
                line = String(line[..<comment])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("["), line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                continue
            }
            guard currentSection == "interface", let eq = line.firstIndex(of: "=") else { continue }
            guard String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased() == "address" else { continue }

            for part in String(line[line.index(after: eq)...]).split(separator: ",") {
                let addr = part.split(separator: "/").first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                var v6 = in6_addr()
                guard inet_pton(AF_INET6, addr, &v6) == 1 else { continue }
                let firstByte = withUnsafeBytes(of: &v6) { $0[0] }
                if firstByte & 0xFE == 0xFC { return addr }
            }
        }
        return nil
    }

    private func hasResolveSection(at url: URL) -> Bool {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return sectionKeys(of: content)["resolve"] != nil
    }

    private var companionDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WireProxyMenu", isDirectory: true)
    }

    private func isCompanion(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(companionDirectory.standardizedFileURL.path + "/")
    }

    /// The root-level WGConfig value, resolved the way wireproxy resolves it
    /// (a bare filename is relative to the config's own directory).
    private func referencedConfigPath(of url: URL) -> String? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for rawLine in content.components(separatedBy: .newlines) {
            var line = rawLine
            if let comment = line.firstIndex(where: { $0 == "#" || $0 == ";" }) {
                line = String(line[..<comment])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") { return nil }  // sections begin; root keys are over
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
            if key == "wgconfig" {
                var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if !value.contains("/") {
                    value = url.deletingLastPathComponent().appendingPathComponent(value).path
                }
                return value
            }
        }
        return nil
    }

    /// Companion path for an original config: named after it, reused when it
    /// already references the same original, uniqued otherwise.
    private func companionURL(for original: URL) -> URL {
        let base = original.deletingPathExtension().lastPathComponent
        let ext = original.pathExtension.isEmpty ? "conf" : original.pathExtension
        var candidate = companionDirectory.appendingPathComponent("\(base).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path),
              referencedConfigPath(of: candidate) != original.path {
            candidate = companionDirectory.appendingPathComponent("\(base)-\(index).\(ext)")
            index += 1
        }
        return candidate
    }

    private func createCompanion(for original: URL, port: UInt16, preferIPv4: Bool) -> URL? {
        do {
            try FileManager.default.createDirectory(at: companionDirectory, withIntermediateDirectories: true)
            let companion = companionURL(for: original)

            var content = "WGConfig = \(original.path)\n\n[Socks5]\nBindAddress = 127.0.0.1:\(port)\n"
            if preferIPv4 { content += Self.resolveBlock }

            // Regenerating must not silently discard sections a user added by
            // hand to an existing companion.
            var generated: Set<String> = ["socks5", "http", "sni"]
            if preferIPv4 { generated.insert("resolve") }
            content += preservedSections(from: companion, excluding: generated)

            try content.write(to: companion, atomically: true, encoding: .utf8)
            return companion
        } catch {
            showAlert("Couldn't Create Companion File", error.localizedDescription)
            return nil
        }
    }

    /// Section blocks (with their comments) from an existing companion that
    /// this app doesn't generate itself — e.g. a hand-added [Resolve].
    private func preservedSections(from url: URL, excluding excluded: Set<String>) -> String {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return "" }

        var kept: [String] = []
        var pending: [String] = []   // comments/blanks that may precede a kept header
        var keeping = false

        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                let name = String(trimmed.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                keeping = !excluded.contains(name)
                if keeping {
                    kept.append(contentsOf: pending)
                    kept.append(rawLine)
                }
                pending = []
            } else if keeping {
                kept.append(rawLine)
            } else if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                pending.append(rawLine)
            }
        }

        let text = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "" : "\n" + text + "\n"
    }

    private func deleteCompanionIfOwned(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if isCompanion(url) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Delete any companion no profile points at — makes accumulation
    /// structurally impossible regardless of how a reference was lost.
    private func sweepOrphanedCompanions() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: companionDirectory, includingPropertiesForKeys: nil) else { return }
        let referenced = Set(savedProfiles().map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        for file in files where !referenced.contains(file.standardizedFileURL.path) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// A tunnel whose only IPv6 is a ULA can't reach v6 hosts, but wireproxy's
    /// default resolve strategy still prefers AAAA answers — every dual-stack
    /// site then fails under proxy-side DNS. Offer the [Resolve] fix, writing
    /// only to the file wireproxy actually reads.
    private func warnIfIPv6Unroutable(_ runURL: URL) {
        guard let ulaAddress = interfaceULAv6Address(at: runURL),
              !hasResolveSection(at: runURL) else { return }

        let ignoredKey = "resolveWarningIgnored"
        let ignored = UserDefaults.standard.stringArray(forKey: ignoredKey) ?? []
        guard !ignored.contains(runURL.path) else { return }

        let alert = NSAlert()
        alert.messageText = "Some Websites May Not Load Through This Tunnel"
        var info = "This tunnel's IPv6 address (\(ulaAddress)) is private — the IPv6 equivalent of 192.168.x.x — so it can't reach the internet.\n\n"
            + "When an app asks the proxy to look up website names itself (SOCKS5 remote DNS, such as Firefox's “Proxy DNS requests”), wireproxy may return an IPv6 address that goes nowhere and the site won't load. Sites without IPv6 keep working, which makes the failures look random.\n\n"
            + "Adding a [Resolve] section tells wireproxy to prefer IPv4. IPv6-only sites are still tried as a fallback."
        if isCompanion(runURL) {
            info += "\n\nThe section is written to WireProxyMenu's companion file — your WireGuard config is not modified."
        } else {
            info += "\n\nThe section is added to \(runURL.lastPathComponent), the config this profile runs."
        }
        alert.informativeText = info
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Add [Resolve] Section")
        alert.addButton(withTitle: "Ignore")
        activate()

        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(ignored + [runURL.path], forKey: ignoredKey)
            return
        }
        _ = appendToConfig(Self.resolveBlock, at: runURL)
    }

    /// Configs contain WireGuard private keys; offer to lock down files that
    /// other users on the machine can read. "Ignore" is remembered per path.
    /// Returns true when a dialog was presented, so callers can avoid
    /// stacking a second modal on the same config load.
    @discardableResult
    private func warnIfConfigPermissive(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let perms = attrs[.posixPermissions] as? NSNumber else { return false }
        let mode = perms.uint16Value
        guard mode & 0o077 != 0 else { return false }  // group/other already have no access

        let ignoredKey = "permissionWarningIgnored"
        let ignored = UserDefaults.standard.stringArray(forKey: ignoredKey) ?? []
        guard !ignored.contains(url.path) else { return false }

        let alert = NSAlert()
        alert.messageText = "Config Readable by Other Users"
        alert.informativeText = "\(url.lastPathComponent) contains your WireGuard private key, but its permissions (\(String(format: "%o", mode))) allow other users on this Mac to read it. Restrict it to your user only?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Fix Permissions")
        alert.addButton(withTitle: "Ignore")
        activate()

        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(ignored + [url.path], forKey: ignoredKey)
            return true
        }

        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: url.path
            )
        } catch {
            showAlert("Couldn't Change Permissions", error.localizedDescription)
        }
        return true
    }

    private func configIssue(at url: URL) -> ConfigIssue? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return .fatal("Could not read file.")
        }
        let keysBySection = sectionKeys(of: content)

        // A companion config points at the real WireGuard config via
        // wireproxy's WGConfig include — [Interface]/[Peer] live there.
        var wgKeys = keysBySection
        if let refPath = referencedConfigPath(of: url) {
            guard let refContent = try? String(contentsOf: URL(fileURLWithPath: refPath), encoding: .utf8) else {
                return .fatal("Referenced WireGuard config not found:\n\(refPath)")
            }
            wgKeys = sectionKeys(of: refContent)
        }

        guard let interface = wgKeys["interface"] else { return .fatal("Missing [Interface] section.") }
        guard interface.contains("privatekey") else { return .fatal("Missing PrivateKey in [Interface].") }
        guard let peer = wgKeys["peer"] else { return .fatal("Missing [Peer] section.") }
        guard peer.contains("endpoint") else { return .fatal("Missing Endpoint in [Peer].") }

        // Proxy sections are always read from the outer file.
        let proxySections = ["socks5", "http", "sni"].filter { keysBySection[$0] != nil }
        if proxySections.isEmpty {
            return .missingProxy
        }
        if !proxySections.contains(where: { keysBySection[$0]?.contains("bindaddress") == true }) {
            return .missingBindAddress(proxySections[0])
        }
        return nil
    }

    /// Section-aware INI walk so commented-out keys don't count.
    private func sectionKeys(of content: String) -> [String: Set<String>] {
        var keysBySection = [String: Set<String>]()
        var currentSection = ""
        for rawLine in content.components(separatedBy: .newlines) {
            var line = rawLine
            if let comment = line.firstIndex(where: { $0 == "#" || $0 == ";" }) {
                line = String(line[..<comment])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("["), line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                if keysBySection[currentSection] == nil {
                    keysBySection[currentSection] = []
                }
            } else if let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
                keysBySection[currentSection, default: []].insert(key)
            }
        }
        return keysBySection
    }
}
