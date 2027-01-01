import Foundation
import Darwin
import CFNetwork

enum ManagerState {
    case disconnected
    case connected
    case reconnecting(attempt: Int)
}

struct TunnelStats {
    var lastHandshake: Date?  // nil = no handshake completed yet
    var rxBytes: Int64
    var txBytes: Int64
    /// Each peer's current endpoint ("203.0.113.9:51820"), keyed by its
    /// public key in hex, as the UAPI dump lists them.
    var endpoints: [String: String] = [:]
}

struct ResourceUsage {
    var cpuPercent: Double?  // nil until two samples exist to diff
    var residentBytes: Int64
}

/// Where an IP address is: ipinfo.io for the exit IP, GeoJS for the direct one.
struct IPLocation {
    var city: String?
    var region: String?
    var countryCode: String?  // ISO 3166-1 alpha-2, uppercased
    var provider: String?     // e.g. "AS64500 Example Net" or "Example Net"
    var timeZone: String?     // IANA identifier, e.g. "Europe/Amsterdam"
}

/// An app on this Mac with connections open to the proxy.
struct ProxyClientApp: Sendable {
    let name: String
    let connections: Int
}

/// What macOS's own proxy settings point at — the settings Safari and
/// most apps follow.
enum SystemProxyStatus {
    case off
    case thisProxy
    case other(String)   // "host:port"
    case autoConfig      // PAC file or auto-discovery; not evaluated
}

/// A process listening on a TCP port: what's in the way when a proxy's
/// port is taken.
struct PortListener {
    let pid: pid_t
    let name: String
    /// A wireproxy from this app's bundle, left over from an earlier run.
    let isLeftoverWireproxy: Bool
}

/// A proxy section's login, for the app's own probes through it.
struct ProxyCredentials: Sendable {
    let user: String
    let password: String
}

struct TunnelRates {
    var rxPerSecond: Double
    var txPerSecond: Double
}

@MainActor
class WireproxyManager {
    var configURL: URL?
    var onStateChange: (() -> Void)?
    var onFatalError: ((_ title: String, _ message: String) -> Void)?
    var onPortConflict: ((String) -> Void)?  // passes the conflicting address

    private(set) var proxyAddress: String?
    private(set) var proxyKind: String?  // "socks5" | "http" | "sni"
    /// Every proxy section's BindAddress in the running config.
    private(set) var proxyEndpoints: [(section: String, address: String)] = []
    /// The displayed proxy's login, if it has one: the exit IP probe must
    /// sign in like any other client.
    private var proxyCredentials: ProxyCredentials?
    /// Whether the peers' AllowedIPs route the internet. A split tunnel
    /// can't reach the exit IP services, so the probes that need them are
    /// skipped rather than reporting a working tunnel as broken.
    private(set) var routesInternet = true
    /// The Endpoint host wireproxy couldn't look up on its last exit
    /// (offline, or DNS down): shown while reconnecting.
    private(set) var lookupFailureHost: String?
    /// Reconnecting is paused until the network is back: with no network,
    /// every launch would fail the same lookup. networkChanged() resumes it.
    private(set) var waitingForNetwork = false
    /// Whether the Mac has a usable network path; set by the controller,
    /// which owns the path monitor.
    var isNetworkUp: () -> Bool = { true }
    private(set) var state: ManagerState = .disconnected
    /// When the pending reconnect attempt launches (for the menu's countdown).
    private(set) var reconnectAt: Date?
    /// nil = unknown (config has no CheckAlive, or not yet polled);
    /// false = wireproxy's /readyz reports the tunnel's pings are stale.
    private(set) var tunnelHealthy: Bool?
    private(set) var exitIP: String?
    private(set) var exitIPLatencyMs: Int?
    private(set) var exitLocation: IPLocation?
    private(set) var exitIPFetching = false
    /// Every attempt of the last exit IP check failed: nothing is getting
    /// through the tunnel (or both lookup services are down).
    private(set) var exitIPFailed = false
    /// When the last exit IP check finished, either way.
    private var exitIPCheckedAt: Date?
    /// How old an exit IP check may be before opening the menu re-runs it.
    private static let exitIPMaxAge: TimeInterval = 300
    private(set) var directIP: String?
    private(set) var directLocation: IPLocation?
    private(set) var directIPFetching = false
    /// Apps connected to the proxy; nil until the first scan. Scanned only
    /// while the menu is open.
    private(set) var proxyClients: [ProxyClientApp]?
    private var clientsTask: Task<Void, Never>?
    /// Unexpected wireproxy exits since launch (each one starts a
    /// reconnect; a failed retry of the same outage isn't counted again).
    private(set) var reconnectCount = 0
    private(set) var lastDropAt: Date?
    private(set) var tunnelStats: TunnelStats?
    /// True when the tunnel has completed no handshake well after launch —
    /// a near-certain sign of a wrong endpoint/key or blocked UDP.
    private(set) var handshakeMissing = false
    private(set) var resourceUsage: ResourceUsage?
    private var lastCPUSample: (time: Date, cpuNanos: Double)?
    /// Download/upload rates between the last two /metrics samples. Samples
    /// are only taken while the menu is open (each 1s tick), so rates older
    /// than a few seconds date from an earlier opening: reported as nil.
    var tunnelRates: TunnelRates? {
        guard let rates = lastRates, Date().timeIntervalSince(rates.at) < 3 else { return nil }
        return rates.value
    }
    private var lastRates: (at: Date, value: TunnelRates)?
    private var lastStatsSample: (at: Date, rx: Int64, tx: Int64)?
    private var healthPort: UInt16?
    private var healthTask: Task<Void, Never>?
    private var exitIPTask: Task<Void, Never>?
    private var directIPTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var process: Process?
    private var reconnectTask: Task<Void, Never>?
    private var intentionallyStopped = false
    private(set) var pendingRestart = false
    /// Bumped by every launch and by stop(): a background BindAddress lookup
    /// that finishes after either belongs to a superseded launch and is dropped.
    private var launchGeneration = 0
    private let maxReconnectDelay: TimeInterval = 30

    /// Session for localhost polls (/readyz, /metrics): no cache, no
    /// cookies, memory-only — a health probe must never be answered from
    /// cache, and 24/7 polling must never accumulate cache state or disk
    /// I/O. One long-lived session so connection reuse is preserved.
    private static let pollSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }()

    func start() {
        // While a restart waits for the old process to die, launching now
        // could race it for the port — the termination handler will launch.
        guard case .disconnected = state, !pendingRestart else { return }
        intentionallyStopped = false
        launchProcess()
    }

    func stop() {
        intentionallyStopped = true
        pendingRestart = false
        launchGeneration += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAt = nil
        lookupFailureHost = nil
        waitingForNetwork = false
        stopProbes()
        terminateProcess()
        proxyAddress = nil
        proxyEndpoints = []
        proxyCredentials = nil
        state = .disconnected
        onStateChange?()
    }

    /// Stop the current process and relaunch with the current config once the
    /// old process has fully exited — guarantees its port is released before
    /// the new launch's port check runs.
    func restart() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAt = nil

        guard let proc = process else {
            // Disconnected, or waiting out a reconnect delay — nothing holds
            // a port, so start immediately.
            state = .disconnected
            start()
            return
        }

        pendingRestart = true
        intentionallyStopped = true
        lookupFailureHost = nil
        waitingForNetwork = false
        stopProbes()
        proxyAddress = nil
        proxyEndpoints = []
        proxyCredentials = nil
        state = .disconnected
        onStateChange?()
        proc.terminate()

        // Escalate to SIGKILL if the process ignores SIGTERM, so the
        // pending relaunch can't wait forever.
        let pid = proc.processIdentifier
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.pendingRestart, self.process === proc else { return }
            Darwin.kill(pid, SIGKILL)
        }
    }

    /// Kill a wireproxy left over from a previous run that ended without
    /// cleanup (crash or force-quit). Only touches a live PID whose binary
    /// is this app's bundled wireproxy — never an unrelated process.
    func reapOrphanedProcess() {
        let stored = UserDefaults.standard.integer(forKey: "wireproxyPID")
        guard stored > 0 else { return }
        UserDefaults.standard.removeObject(forKey: "wireproxyPID")

        let pid = pid_t(stored)
        guard Darwin.kill(pid, 0) == 0,  // still running
              Self.isBundledWireproxy(pid) else { return }
        Darwin.kill(pid, SIGTERM)
        // The launch's port check runs right after this, and the listener
        // outlives the signal by a few ms (measured ~3 ms): wait for the
        // exit, then SIGKILL one that lingers. Blocks only at launch, and
        // only when an orphan was found.
        if !Self.waitForExit(pid, seconds: 1) {
            Darwin.kill(pid, SIGKILL)
            _ = Self.waitForExit(pid, seconds: 0.5)
        }
    }

    nonisolated private static func waitForExit(_ pid: pid_t, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if Darwin.kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(5_000)
        }
        return false
    }

    private func launchProcess(attempt: Int = 0, portsChecked: Bool = false) {
        reconnectAt = nil
        waitingForNetwork = false
        launchGeneration += 1
        guard let configURL else { return }

        guard let binaryURL = Bundle.main.url(forAuxiliaryExecutable: "wireproxy") else {
            state = .disconnected
            onStateChange?()
            onFatalError?("wireproxy Is Missing", "The wireproxy binary wasn't found inside the app bundle.")
            return
        }

        let config = INIFile(contentsOf: configURL)
        let proxies = config.map(WireproxyConfig.proxies(in:)) ?? []

        if !portsChecked {
            let addresses = proxies.map(\.address)
            // A BindAddress naming a host needs a DNS lookup, which can take
            // seconds off-network: check those ports in the background, then
            // continue. IP literals and localhost resolve instantly, as before.
            if addresses.contains(where: Self.needsLookup) {
                let generation = launchGeneration
                Task.detached(priority: .userInitiated) { [weak self] in
                    let conflict = addresses.first(where: Self.isPortInUse)
                    await MainActor.run {
                        guard let self, self.launchGeneration == generation else { return }
                        if let conflict {
                            self.reportPortConflict(conflict)
                        } else {
                            self.launchProcess(attempt: attempt, portsChecked: true)
                        }
                    }
                }
                return
            }
            if let conflict = addresses.first(where: Self.isPortInUse) {
                reportPortConflict(conflict)
                return
            }
        }

        // Display the address apps most commonly consume, not file order.
        let preferred = proxies.first(where: { $0.section == "socks5" })
            ?? proxies.first(where: { $0.section == "http" })
            ?? proxies.first
        proxyAddress = preferred?.address
        proxyKind = preferred?.section
        proxyEndpoints = proxies.map { ($0.section, $0.address) }
        proxyCredentials = preferred?.credentials
        let wireGuard = INIFile(contentsOf: WireproxyConfig.wireGuardURL(for: configURL))
        routesInternet = wireGuard.map(WireproxyConfig.routesInternet) ?? true
        let endpointHosts = wireGuard.map(WireproxyConfig.endpointHosts) ?? []

        let proc = Process()
        proc.executableURL = binaryURL
        // -s silences the verbose WireGuard device log; fatal config errors
        // still reach stderr for the fast-exit error report.
        proc.arguments = ["-c", configURL.path, "-s"]

        // Expose wireproxy's health endpoint on a free localhost port so
        // /readyz can report real tunnel state (needs CheckAlive in config).
        healthPort = findFreePort()
        if let healthPort {
            proc.arguments?.append(contentsOf: ["-i", "127.0.0.1:\(healthPort)"])
        }

        // Drain stderr continuously so a chatty process can't fill the pipe
        // buffer and stall; keep only the tail for error reporting.
        let stderrBuffer = OutputBuffer()
        let errPipe = Pipe()
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrBuffer.append(chunk)
            }
        }

        let launchDate = Date()
        proc.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { @MainActor [weak self] in
                // A stale handler from a process this manager already replaced
                // (stop() → start() before the old process finished dying)
                // must not touch state or trigger a reconnect.
                guard let self, self.process === proc else { return }
                self.process = nil
                self.stopProbes()
                UserDefaults.standard.removeObject(forKey: "wireproxyPID")

                if self.pendingRestart {
                    // The old process is confirmed dead, so its port is free —
                    // safe to launch with the current config now.
                    self.pendingRestart = false
                    self.intentionallyStopped = false
                    self.launchProcess()
                    return
                }

                if self.intentionallyStopped {
                    self.state = .disconnected
                    self.onStateChange?()
                    return
                }

                let stderr = stderrBuffer.text
                // wireproxy looks up the Endpoint at startup and exits when it
                // can't — offline, or DNS down. That's a startup failure however
                // long the lookup took, and is retried until the network is
                // back (networkChanged() retries at once), never given up on.
                // Only the Endpoint's own lookup: after a long run, the output
                // may hold some client's failed lookup of an unrelated site.
                let lookupHost = Self.failedLookupHost(in: stderr)
                    .flatMap { endpointHosts.contains($0.lowercased()) ? $0 : nil }
                self.lookupFailureHost = lookupHost
                let failedAtStartup = Date().timeIntervalSince(launchDate) < 3 || lookupHost != nil
                if status != 0, failedAtStartup, attempt >= 2, lookupHost == nil {
                    self.proxyAddress = nil
                    self.proxyEndpoints = []
                    self.proxyCredentials = nil
                    self.state = .disconnected
                    self.onStateChange?()
                    self.onFatalError?(
                        "wireproxy Keeps Exiting",
                        "wireproxy exits immediately after starting — check the config."
                        + (stderr.isEmpty ? "" : "\n\n\(stderr)")
                    )
                    return
                }

                // A new outage, not a retry of the current one failing again.
                if attempt == 0 || !failedAtStartup {
                    self.reconnectCount += 1
                    self.lastDropAt = Date()
                }
                // A crash after a stable run restarts backoff from the beginning.
                self.scheduleReconnect(attempt: failedAtStartup ? attempt : 0)
            }
        }

        do {
            try proc.run()
            process = proc
            // Remembered across runs so a crash/force-quit orphan can be
            // reaped at next launch.
            UserDefaults.standard.set(Int(proc.processIdentifier), forKey: "wireproxyPID")
            state = .connected
            onStateChange?()
            startHealthPolling()
            startExitIPFetch()
            startDirectIPFetch()
            startHandshakeWatch()
        } catch {
            proxyAddress = nil
            proxyEndpoints = []
            proxyCredentials = nil
            state = .disconnected
            onStateChange?()
            onFatalError?("wireproxy Couldn't Start", error.localizedDescription)
        }
    }

    private func scheduleReconnect(attempt: Int) {
        guard !intentionallyStopped else { return }

        // Exponential backoff: 2, 4, 8, 16, 30 seconds
        let delay = min(pow(2.0, Double(attempt + 1)), maxReconnectDelay)
        reconnectAt = Date().addingTimeInterval(delay)
        state = .reconnecting(attempt: attempt + 1)
        onStateChange?()

        reconnectTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.intentionallyStopped else { return }
                // Offline, the lookup can only fail again: wait for the
                // network instead of relaunching every 30 s for hours.
                if self.lookupFailureHost != nil, !self.isNetworkUp() {
                    self.reconnectAt = nil
                    self.waitingForNetwork = true
                    self.onStateChange?()
                    return
                }
                self.launchProcess(attempt: attempt + 1)
            }
        }
    }

    private func terminateProcess() {
        guard let proc = process else { return }
        proc.terminate()
        process = nil
        UserDefaults.standard.removeObject(forKey: "wireproxyPID")
        // Like restart(): one that ignores SIGTERM would keep the port.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGKILL) }
        }
    }

    // MARK: - Tunnel health & exit IP

    private func stopProbes() {
        healthTask?.cancel()
        healthTask = nil
        exitIPTask?.cancel()
        exitIPTask = nil
        directIPTask?.cancel()
        directIPTask = nil
        directIP = nil
        directLocation = nil
        directIPFetching = false
        clientsTask?.cancel()
        clientsTask = nil
        proxyClients = nil
        statsTask?.cancel()
        statsTask = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        handshakeMissing = false
        tunnelHealthy = nil
        exitIP = nil
        exitIPLatencyMs = nil
        exitLocation = nil
        exitIPFetching = false
        exitIPFailed = false
        exitIPCheckedAt = nil
        tunnelStats = nil
        lastRates = nil
        lastStatsSample = nil
        resourceUsage = nil
        lastCPUSample = nil
    }

    /// Sample wireproxy's CPU and memory via libproc. Synchronous and cheap;
    /// called on the menu's 1s tick, so CPU% is the usage over the last tick.
    func sampleResourceUsage() {
        guard case .connected = state, let pid = process?.processIdentifier else { return }

        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return }

        // ri_*_time is in mach absolute time units, not nanoseconds.
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let cpuNanos = Double(usage.ri_user_time &+ usage.ri_system_time)
            * Double(timebase.numer) / Double(timebase.denom)

        var cpuPercent: Double?
        let now = Date()
        if let last = lastCPUSample {
            let wall = now.timeIntervalSince(last.time)
            // Only trust a delta from a recent sample; after a gap (menu was
            // closed) this tick just re-baselines.
            if wall > 0.2, wall < 5 {
                cpuPercent = max(0, (cpuNanos - last.cpuNanos) / (wall * 1_000_000_000) * 100)
            }
        }
        lastCPUSample = (now, cpuNanos)
        resourceUsage = ResourceUsage(
            cpuPercent: cpuPercent,
            residentBytes: Int64(usage.ri_resident_size)
        )
    }

    /// Watch for the first handshake after launch. WireGuard handshakes
    /// lazily — only when traffic flows — so this is meaningful only for
    /// socks5/http configs, where our own exit IP fetch pushes traffic
    /// through the tunnel right after connect. No handshake 15s in means
    /// the tunnel never established (endpoint, key, or blocked UDP).
    private func startHandshakeWatch() {
        handshakeTask?.cancel()
        handshakeMissing = false
        // Only the exit IP probe guarantees traffic into the tunnel, and it
        // runs only for socks5/http configs that route the internet.
        guard proxyKind == "socks5" || proxyKind == "http", routesInternet,
              let healthPort,
              let url = URL(string: "http://127.0.0.1:\(healthPort)/metrics") else { return }

        handshakeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }

                var request = URLRequest(url: url)
                request.timeoutInterval = 3
                guard let (data, response) = try? await Self.pollSession.data(for: request),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let text = String(data: data, encoding: .utf8) else { continue }
                guard !Task.isCancelled, case .connected = self.state else { return }

                let missing = Self.parseTunnelStats(text).lastHandshake == nil
                if missing != self.handshakeMissing {
                    self.handshakeMissing = missing
                    self.onStateChange?()
                }
                // One verdict, then done: no background polling of a dead
                // tunnel. A later handshake is picked up when someone looks
                // (the menu's stats refresh) or by a successful exit IP check.
                return
            }
        }
    }

    /// One-shot fetch of handshake/traffic counters from wireproxy's
    /// /metrics endpoint. Called on menu open and each tick while the menu
    /// is visible — the stats line only renders when eyes are on it.
    func refreshTunnelStats() {
        guard case .connected = state, let healthPort,
              let url = URL(string: "http://127.0.0.1:\(healthPort)/metrics") else { return }
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = 3
            guard let (data, response) = try? await Self.pollSession.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return }
            guard let self, !Task.isCancelled else { return }
            guard case .connected = self.state else { return }
            let stats = Self.parseTunnelStats(text)
            self.recordRates(stats)
            self.tunnelStats = stats
            if stats.lastHandshake != nil {
                self.handshakeMissing = false
            }
            self.onStateChange?()
        }
    }

    /// Rates from the byte counters' change since the previous sample. A
    /// sample after a gap (the menu was closed) or a counter reset only
    /// re-baselines.
    private func recordRates(_ stats: TunnelStats) {
        let now = Date()
        if let last = lastStatsSample {
            let wall = now.timeIntervalSince(last.at)
            let rx = stats.rxBytes - last.rx
            let tx = stats.txBytes - last.tx
            if wall > 0.2, wall < 5, rx >= 0, tx >= 0 {
                lastRates = (now, TunnelRates(rxPerSecond: Double(rx) / wall, txPerSecond: Double(tx) / wall))
            }
        }
        lastStatsSample = (now, stats.rxBytes, stats.txBytes)
    }

    /// wireproxy's /metrics is WireGuard's UAPI dump (secrets redacted):
    /// key=value lines, one block per peer, each starting with public_key.
    static func parseTunnelStats(_ text: String) -> TunnelStats {
        var latestHandshake: Int64 = 0
        var rx: Int64 = 0
        var tx: Int64 = 0
        var endpoints: [String: String] = [:]
        var peer: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = String(parts[1])
            switch parts[0] {
            case "public_key":              peer = value
            case "endpoint":                if let peer { endpoints[peer] = value }
            case "last_handshake_time_sec": latestHandshake = max(latestHandshake, Int64(value) ?? 0)
            case "rx_bytes":                rx += Int64(value) ?? 0
            case "tx_bytes":                tx += Int64(value) ?? 0
            default: break
            }
        }
        return TunnelStats(
            lastHandshake: latestHandshake > 0
                ? Date(timeIntervalSince1970: TimeInterval(latestHandshake))
                : nil,
            rxBytes: rx,
            txBytes: tx,
            endpoints: endpoints
        )
    }

    // MARK: - Proxy clients & system proxy

    /// Scan for apps connected to the proxy, off the main thread. Called on
    /// menu open and every few seconds while it's open — never in the
    /// background.
    func refreshProxyClients() {
        guard case .connected = state, clientsTask == nil else { return }
        let ports = Set(proxyEndpoints.compactMap { Self.port(of: $0.address) })
        guard !ports.isEmpty else { return }
        // Our own probes go through the proxy; wireproxy holds the far ends.
        let excluded = Set([getpid()] + [process?.processIdentifier].compactMap { $0 })
        clientsTask = Task { [weak self] in
            let apps = await Task.detached(priority: .utility) {
                Self.scanProxyClients(ports: ports, excluding: excluded)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.clientsTask = nil
            guard case .connected = self.state else { return }
            self.proxyClients = apps
            self.onStateChange?()
        }
    }

    /// Established TCP connections from this user's processes to a proxy
    /// port on this Mac, grouped by app (helpers count toward the app whose
    /// bundle contains them).
    nonisolated static func scanProxyClients(ports: Set<UInt16>, excluding: Set<pid_t>) -> [ProxyClientApp] {
        let local = localAddresses()
        var byPID: [pid_t: Int] = [:]
        forEachTCPSocket { pid, tcp in
            guard !excluding.contains(pid), tcp.tcpsi_state == Int32(TSI_S_ESTABLISHED) else { return }
            let ini = tcp.tcpsi_ini
            guard ports.contains(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))) else { return }
            // Only connections to this Mac: a server elsewhere on the same
            // port number isn't our proxy.
            var remote = Data()
            if ini.insi_vflag & UInt8(INI_IPV4) != 0 {
                var v4 = ini.insi_faddr.ina_46.i46a_addr4
                remote = withUnsafeBytes(of: &v4) { Data($0) }
            } else {
                var v6 = ini.insi_faddr.ina_6
                remote = withUnsafeBytes(of: &v6) { Data($0) }
            }
            let loopbackV4 = remote.count == 4 && remote.first == 127
            guard loopbackV4 || local.contains(remote) else { return }
            byPID[pid, default: 0] += 1
        }
        var byApp: [String: Int] = [:]
        for (pid, connections) in byPID { byApp[appName(for: pid), default: 0] += connections }
        return byApp.map { ProxyClientApp(name: $0.key, connections: $0.value) }
            .sorted { $0.connections != $1.connections ? $0.connections > $1.connections : $0.name < $1.name }
    }

    /// The processes listening on a TCP port, to name what holds a proxy's
    /// port. Empty when the listener belongs to another user or the system.
    nonisolated static func portListeners(_ port: UInt16) -> [PortListener] {
        var pids: Set<pid_t> = []
        forEachTCPSocket { pid, tcp in
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN),
                  UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == port else { return }
            pids.insert(pid)
        }
        return pids.sorted().map {
            PortListener(pid: $0, name: appName(for: $0), isLeftoverWireproxy: isBundledWireproxy($0))
        }
    }

    /// Every TCP socket of this user's processes, via libproc (no lsof
    /// subprocess). Other users' processes can't be inspected and are skipped.
    nonisolated private static func forEachTCPSocket(_ body: (pid_t, tcp_sockinfo) -> Void) {
        let pidCount = proc_listallpids(nil, 0)
        guard pidCount > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(pidCount) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return }

        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let socketInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { continue }  // gone, or not ours to inspect
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / fdStride + 16)
            let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            guard used > 0 else { continue }
            for fd in fds.prefix(Int(used) / fdStride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, socketInfoSize) == socketInfoSize,
                      info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                body(pid, info.psi.soi_proto.pri_tcp)
            }
        }
    }

    /// This Mac's interface addresses as raw bytes (4 for IPv4, 16 for IPv6).
    nonisolated private static func localAddresses() -> Set<Data> {
        var result: Set<Data> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return result }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            if let addr = entry.pointee.ifa_addr {
                switch Int32(addr.pointee.sa_family) {
                case AF_INET:
                    var v4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    result.insert(withUnsafeBytes(of: &v4) { Data($0) })
                case AF_INET6:
                    var v6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    result.insert(withUnsafeBytes(of: &v6) { Data($0) })
                default: break
                }
            }
            cursor = entry.pointee.ifa_next
        }
        return result
    }

    /// The outermost app bundle in the process's path ("Google Chrome" for
    /// its helpers), else the executable's name ("curl").
    nonisolated private static func appName(for pid: pid_t) -> String {
        guard let path = executablePath(pid) else { return "pid \(pid)" }
        if let bundle = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(bundle.dropLast(4))
        }
        return (path as NSString).lastPathComponent
    }

    nonisolated private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    /// The wireproxy inside a WireProxyMenu app bundle (this copy or another).
    nonisolated private static func isBundledWireproxy(_ pid: pid_t) -> Bool {
        executablePath(pid)?.hasSuffix("WireProxyMenu.app/Contents/MacOS/wireproxy") == true
    }

    /// Read on menu open; cheap (an in-memory dictionary from configd).
    func systemProxyStatus() -> SystemProxyStatus {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return .off }
        func flag(_ key: CFString) -> Bool { (settings[key as String] as? NSNumber)?.boolValue == true }

        let ours = proxyEndpoints.compactMap { entry -> (section: String, host: String, port: Int)? in
            guard let port = Self.port(of: entry.address) else { return nil }
            return (entry.section, Self.host(of: entry.address), Int(port))
        }
        let kinds: [(enable: CFString, host: CFString, port: CFString, section: String)] = [
            (kCFNetworkProxiesSOCKSEnable, kCFNetworkProxiesSOCKSProxy, kCFNetworkProxiesSOCKSPort, "socks5"),
            (kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesHTTPSProxy, kCFNetworkProxiesHTTPSPort, "http"),
            (kCFNetworkProxiesHTTPEnable, kCFNetworkProxiesHTTPProxy, kCFNetworkProxiesHTTPPort, "http"),
        ]
        var other: String?
        for kind in kinds where flag(kind.enable) {
            guard let host = settings[kind.host as String] as? String,
                  let port = (settings[kind.port as String] as? NSNumber)?.intValue else { continue }
            let isOurs = ours.contains { proxy in
                proxy.section == kind.section && proxy.port == port
                    && (Self.isLoopbackHost(host) || host.caseInsensitiveCompare(proxy.host) == .orderedSame)
            }
            if isOurs { return .thisProxy }
            other = other ?? "\(host):\(port)"
        }
        if let other { return .other(other) }
        if flag(kCFNetworkProxiesProxyAutoConfigEnable)
            || (settings["ProxyAutoDiscoveryEnable"] as? NSNumber)?.boolValue == true {
            return .autoConfig
        }
        return .off
    }

    nonisolated static func port(of address: String) -> UInt16? {
        guard let colon = address.lastIndex(of: ":") else { return nil }
        return UInt16(address[address.index(after: colon)...])
    }

    /// "[::1]:1080" → "::1"; ":1080" → "" (all interfaces).
    nonisolated static func host(of address: String) -> String {
        guard let colon = address.lastIndex(of: ":") else { return address }
        var host = String(address[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host
    }

    nonisolated static func isLoopbackHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    /// Re-run the health poll and exit IP fetch immediately (e.g. from a
    /// user-triggered "Check Connection").
    func refreshProbes() {
        guard case .connected = state else { return }
        startHealthPolling(initialDelayNanos: 0)
        // Re-checks keep showing the last answers until new ones arrive.
        startExitIPFetch(initialDelayNanos: 0, keepCurrent: true)
        startDirectIPFetch(keepCurrent: true)
        refreshTunnelStats()
        onStateChange?()  // health resets to unknown; the IP rows say "checking…"
    }

    /// After wake or a network change: re-check a running tunnel, or retry a
    /// pending reconnect now instead of waiting out its backoff, when the
    /// network is up (a failed lookup is likely to work now).
    func networkChanged(pathSatisfied: Bool) {
        switch state {
        case .connected:
            refreshProbes()
        case .reconnecting(let nextAttempt):
            // Only between attempts (waiting out a backoff, or for the
            // network), never over a running process.
            guard pathSatisfied, process == nil else { return }
            reconnectTask?.cancel()
            reconnectTask = nil
            launchProcess(attempt: nextAttempt)
        case .disconnected:
            break
        }
    }

    /// The host in a Go DNS error, as wireproxy prints it when the Endpoint
    /// lookup fails: "lookup vpn.example.com: no such host", or
    /// "lookup vpn.example.com on 192.168.1.1:53: …".
    nonisolated static func failedLookupHost(in stderr: String) -> String? {
        guard let range = stderr.range(of: "lookup ", options: .backwards) else { return nil }
        let host = stderr[range.upperBound...].prefix { $0 != ":" && $0 != " " && !$0.isNewline }
        return host.isEmpty ? nil : String(host)
    }

    /// On menu open: re-check the exit IP when the last check is over 5
    /// minutes old, or failed. Without CheckAlive in the config, this is the
    /// only way a tunnel that died after connecting shows up — and it runs
    /// only when someone looks.
    func refreshExitIPIfStale() {
        guard case .connected = state, !exitIPFetching, let checked = exitIPCheckedAt,
              exitIPFailed || Date().timeIntervalSince(checked) >= Self.exitIPMaxAge else { return }
        startExitIPFetch(initialDelayNanos: 0, keepCurrent: true)
        onStateChange?()
    }

    private func startHealthPolling(initialDelayNanos: UInt64 = 5_000_000_000) {
        healthTask?.cancel()
        tunnelHealthy = nil
        guard let healthPort,
              let url = URL(string: "http://127.0.0.1:\(healthPort)/readyz") else { return }

        healthTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: initialDelayNanos)
            while !Task.isCancelled {
                var request = URLRequest(url: url)
                request.timeoutInterval = 5
                var healthy: Bool?
                var noCheckAlive = false
                if let (data, response) = try? await Self.pollSession.data(for: request),
                   let http = response as? HTTPURLResponse {
                    let body = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    // Empty ping record means no CheckAlive in the config —
                    // /readyz is then always 200 and proves nothing.
                    noCheckAlive = body == "{}" || body == "null"
                    healthy = noCheckAlive ? nil : (http.statusCode == 200)
                }
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }
                if self.tunnelHealthy != healthy {
                    self.tunnelHealthy = healthy
                    self.onStateChange?()
                }
                // wireproxy seeds the record with every CheckAlive address
                // before it starts serving, so empty means none for the life
                // of this process: polling on would be 2,880 wasted requests
                // a day. Check Connection and wake still run one check.
                if noCheckAlive { return }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    private func startExitIPFetch(initialDelayNanos: UInt64 = 2_000_000_000, keepCurrent: Bool = false) {
        exitIPTask?.cancel()
        if !keepCurrent {
            exitIP = nil
            exitIPLatencyMs = nil
            exitLocation = nil
            exitIPFailed = false
        }
        exitIPFetching = false
        // SNI proxies can't tunnel arbitrary requests, and a split tunnel
        // doesn't route the lookup services.
        guard proxyKind == "socks5" || proxyKind == "http", routesInternet,
              let address = proxyAddress,
              let lastColon = address.lastIndex(of: ":"),
              let port = Int(address[address.index(after: lastColon)...]) else { return }

        var host = String(address[..<lastColon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host == "0.0.0.0" || host == "::" { host = "127.0.0.1" }

        let socks = proxyKind == "socks5"
        let credentials = proxyCredentials
        // At connect the first handshake may still be under way, so retry
        // while the tunnel warms up; a re-check of a running tunnel needs
        // only one retry, so a dead one is reported sooner.
        let attempts = keepCurrent ? 2 : 3
        exitIPFetching = true
        exitIPTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: initialDelayNanos)
            for attempt in 0..<attempts {
                if attempt > 0 { try? await Task.sleep(nanoseconds: keepCurrent ? 3_000_000_000 : 5_000_000_000) }
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }
                if let result = await Self.fetchExitIP(host: host, port: port, socks: socks, credentials: credentials) {
                    guard !Task.isCancelled, case .connected = self.state else { return }
                    self.exitIP = result.ip
                    self.exitIPLatencyMs = result.latencyMs
                    self.exitLocation = result.location
                    self.exitIPFailed = false
                    // Traffic got through the tunnel, so it has a handshake.
                    self.handshakeMissing = false
                    self.exitIPFetching = false
                    self.exitIPCheckedAt = Date()
                    self.onStateChange?()
                    return
                }
            }
            // All attempts failed: what was shown is no longer confirmed.
            guard let self, !Task.isCancelled, case .connected = self.state else { return }
            self.exitIP = nil
            self.exitIPLatencyMs = nil
            self.exitLocation = nil
            self.exitIPFailed = true
            self.exitIPFetching = false
            self.exitIPCheckedAt = Date()
            self.onStateChange?()
        }
    }

    private func startDirectIPFetch(keepCurrent: Bool = false) {
        directIPTask?.cancel()
        if !keepCurrent {
            directIP = nil
            directLocation = nil
        }
        directIPFetching = false
        guard case .connected = state else { return }
        // Only worth showing next to an exit IP to compare against.
        guard proxyKind == "socks5" || proxyKind == "http", routesInternet else { return }

        directIPFetching = true
        directIPTask = Task { [weak self] in
            for attempt in 0..<2 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }
                if let result = await Self.fetchDirectIP() {
                    guard !Task.isCancelled, case .connected = self.state else { return }
                    self.directIP = result.ip
                    self.directLocation = result.location
                    self.directIPFetching = false
                    self.onStateChange?()
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.directIP = nil
            self.directLocation = nil
            self.directIPFetching = false
            self.onStateChange?()
        }
    }

    private static func fetchExitIP(host: String, port: Int, socks: Bool,
                                    credentials: ProxyCredentials?) async -> (ip: String, latencyMs: Int, location: IPLocation?)? {
        var proxy: [AnyHashable: Any]
        if socks {
            proxy = [
                kCFNetworkProxiesSOCKSEnable as String: 1,
                kCFNetworkProxiesSOCKSProxy as String: host,
                kCFNetworkProxiesSOCKSPort as String: port,
            ]
            // CFNetwork signs in to a SOCKS proxy from these keys; an HTTP
            // proxy's login goes through ProxyLoginDelegate instead (the
            // equivalent dictionary keys are ignored — tested).
            if let credentials {
                proxy[kCFStreamPropertySOCKSUser as String] = credentials.user
                proxy[kCFStreamPropertySOCKSPassword as String] = credentials.password
            }
        } else {
            proxy = [
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: host,
                kCFNetworkProxiesHTTPSPort as String: port,
            ]
        }
        // ipinfo.io returns the IP and where it is in one request; ipify (IP
        // only) is the fallback when ipinfo is unreachable or rate-limited.
        // ipify starts if ipinfo hasn't answered in 3 s (it takes ~1.5 s
        // through a working tunnel), so a dead tunnel's attempt ends when both
        // time out (~11 s) rather than one after the other (16 s). ipinfo's
        // answer is used whenever it has one, for the location.
        let started = ContinuousClock.now
        let fallback = Task { () -> (ip: String, latencyMs: Int)? in
            try? await Task.sleep(nanoseconds: ipifyHedgeNanos)
            guard !Task.isCancelled else { return nil }
            return await fetchPublicIP(proxyDictionary: proxy, credentials: credentials)
        }
        return await withTaskCancellationHandler {
            if let info = await fetchIPInfo(proxyDictionary: proxy, credentials: credentials) {
                fallback.cancel()
                return info
            }
            // ipinfo failed fast (rate-limited, say): start ipify now rather
            // than when its wait ends.
            if ContinuousClock.now - started < .nanoseconds(Int64(ipifyHedgeNanos)) {
                fallback.cancel()
                return await fetchPublicIP(proxyDictionary: proxy, credentials: credentials)
                    .map { ($0.ip, $0.latencyMs, nil) }
            }
            return await fallback.value.map { ($0.ip, $0.latencyMs, nil) }
        } onCancel: {
            fallback.cancel()
        }
    }

    /// How long ipinfo gets before ipify starts alongside it.
    private static let ipifyHedgeNanos: UInt64 = 3_000_000_000

    private static func fetchIPInfo(proxyDictionary: [AnyHashable: Any],
                                    credentials: ProxyCredentials?) async -> (ip: String, latencyMs: Int, location: IPLocation?)? {
        let session = oneShotSession(proxyDictionary, credentials: credentials)
        defer { session.finishTasksAndInvalidate() }
        guard let url = URL(string: "https://ipinfo.io/json") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let started = Date()
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let info = try? JSONDecoder().decode(IPInfoResponse.self, from: data),
              isIPLiteral(info.ip) else { return nil }
        let latencyMs = Int(Date().timeIntervalSince(started) * 1000)

        let location = IPLocation(city: clean(info.city), region: clean(info.region),
                                  countryCode: clean(info.country)?.uppercased(), provider: clean(info.org),
                                  timeZone: clean(info.timezone))
        return (info.ip, latencyMs, location)
    }

    /// The direct IP and where it is, from GeoJS rather than ipinfo, so that
    /// no one service sees both this Mac's address and the exit address
    /// (which, seconds apart from the same app, it could link). Its IPv4-only
    /// host keeps the answer comparable with the exit IP; ipify is the fallback.
    private static func fetchDirectIP() async -> (ip: String, location: IPLocation?)? {
        let session = oneShotSession(noProxyDictionary)
        defer { session.finishTasksAndInvalidate() }
        if let url = URL(string: "https://ipv4.geojs.io/v1/ip/geo.json"),
           let (data, response) = try? await session.data(from: url),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let geo = try? JSONDecoder().decode(GeoJSResponse.self, from: data),
           isIPLiteral(geo.ip) {
            let location = IPLocation(city: clean(geo.city), region: clean(geo.region),
                                      countryCode: clean(geo.country_code)?.uppercased(),
                                      provider: clean(geo.organization_name), timeZone: clean(geo.timezone))
            return (geo.ip, location)
        }
        return await fetchPublicIP(proxyDictionary: noProxyDictionary).map { ($0.ip, nil) }
    }

    private static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return value
    }

    /// Every proxy type explicitly disabled, rather than relying on how an
    /// empty dictionary is interpreted. nil would inherit the *system* proxy
    /// settings, which for this app's users may well point back at the
    /// tunnel and invert the Direct IP comparison.
    private static let noProxyDictionary: [AnyHashable: Any] = [
        kCFNetworkProxiesHTTPEnable as String: 0,
        kCFNetworkProxiesHTTPSEnable as String: 0,
        kCFNetworkProxiesSOCKSEnable as String: 0,
        kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
    ]

    /// Pass `noProxyDictionary` for a deliberately unproxied fetch.
    private static func fetchPublicIP(proxyDictionary: [AnyHashable: Any],
                                      credentials: ProxyCredentials? = nil) async -> (ip: String, latencyMs: Int)? {
        let session = oneShotSession(proxyDictionary, credentials: credentials)
        defer { session.finishTasksAndInvalidate() }

        let started = Date()
        guard let url = URL(string: "https://api.ipify.org"),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let ip = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty, ip.count <= 45 else { return nil }
        let latencyMs = Int(Date().timeIntervalSince(started) * 1000)
        guard isIPLiteral(ip) else { return nil }
        return (ip, latencyMs)
    }

    /// Only ever display an actual IP literal, never response junk.
    private static func isIPLiteral(_ text: String) -> Bool {
        guard text.count <= 45 else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }

    /// Every one-shot session gets ProxyLoginDelegate, with or without
    /// credentials, so a proxy login request never reaches macOS. Callers
    /// invalidate the session, which releases the delegate.
    private static func oneShotSession(_ proxyDictionary: [AnyHashable: Any],
                                       credentials: ProxyCredentials? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.connectionProxyDictionary = proxyDictionary
        return URLSession(configuration: config, delegate: ProxyLoginDelegate(credentials), delegateQueue: nil)
    }

    /// The preferred port if it's free, else the next free port above it
    /// (falling back to a kernel-assigned one). Used to suggest a sensible
    /// default in the proxy-fix dialog.
    func availablePort(preferring preferred: UInt16) -> UInt16 {
        var candidate = preferred
        for _ in 0..<100 {
            if !Self.isPortInUse("127.0.0.1:\(candidate)") { return candidate }
            guard candidate < UInt16.max else { break }
            candidate += 1
        }
        return findFreePort() ?? preferred
    }

    private func findFreePort() -> UInt16? {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }

        var addr = sockaddr_in()
        memset(&addr, 0, MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0  // kernel assigns a free port
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard got == 0 else { return nil }
        return UInt16(bigEndian: addr.sin_port)
    }

    private func reportPortConflict(_ address: String) {
        state = .disconnected
        onStateChange?()
        onPortConflict?(address)
    }

    /// Host and port of a BindAddress, the host as the port check binds it.
    nonisolated private static func bindTarget(_ address: String) -> (host: String, port: String)? {
        guard let lastColon = address.lastIndex(of: ":") else { return nil }
        var host = String(address[..<lastColon])
        let port = String(address[address.index(after: lastColon)...])
        guard UInt16(port) != nil else { return nil }

        // IPv6 literals arrive bracketed: [::1]:1080
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host == "0.0.0.0" { host = "127.0.0.1" }
        return (host, port)
    }

    /// Whether checking this BindAddress means a DNS lookup: true for a host
    /// name, false for IP literals and localhost.
    nonisolated private static func needsLookup(_ address: String) -> Bool {
        guard let host = bindTarget(address)?.host, host.lowercased() != "localhost" else { return false }
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) != 1 && inet_pton(AF_INET6, host, &v6) != 1
    }

    nonisolated private static func isPortInUse(_ address: String) -> Bool {
        guard let (host, portStr) = bindTarget(address) else { return false }

        // getaddrinfo handles IPv4/IPv6 literals and local hostnames alike.
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, portStr, &hints, &result) == 0, let info = result else {
            return false
        }
        defer { freeaddrinfo(result) }

        let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }

        // Bind the way wireproxy will: Go listens with SO_REUSEADDR, so the
        // previous wireproxy's closed connections, lingering in TIME_WAIT for
        // ~30 s after a restart, don't block it. A plain bind would fail on
        // them (measured: 31 s with one app connected); a live listener
        // still fails this one.
        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        return Darwin.bind(sock, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0
    }
}

/// The fields of ipinfo.io's JSON that the menu uses.
private struct IPInfoResponse: Decodable {
    let ip: String
    let city: String?
    let region: String?
    let country: String?
    let org: String?
    let timezone: String?
}

/// The fields of GeoJS's geo.json that the menu uses.
private struct GeoJSResponse: Decodable {
    let ip: String
    let city: String?
    let region: String?
    let country_code: String?
    let organization_name: String?
    let timezone: String?
}

/// Answers an HTTP proxy's login challenge with the config's credentials,
/// once (a second challenge means they were refused), and cancels any it
/// can't answer. Left to the system, an unanswered proxy login shows a
/// "Proxy Authentication Required" dialog sending the user to System
/// Settings, during a background check, for a password that belongs in the
/// config (seen in testing). A cancelled check fails like any other.
private final class ProxyLoginDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let credentials: ProxyCredentials?

    init(_ credentials: ProxyCredentials?) {
        self.credentials = credentials
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.isProxy() else { return (.performDefaultHandling, nil) }
        guard let credentials, challenge.previousFailureCount == 0 else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(user: credentials.user, password: credentials.password, persistence: .none))
    }
}

/// Rolling tail of process output, appendable from the pipe's readability
/// handler (background queue) and readable from the main actor.
private final class OutputBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    private let maxBytes = 4096

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > maxBytes {
            data.removeFirst(data.count - maxBytes)
        }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
