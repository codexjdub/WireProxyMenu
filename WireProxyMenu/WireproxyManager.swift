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
}

struct ResourceUsage {
    var cpuPercent: Double?  // nil until two samples exist to diff
    var residentBytes: Int64
}

/// Where the exit IP is, per ipinfo.io.
struct ExitLocation {
    var city: String?
    var region: String?
    var countryCode: String?  // ISO 3166-1 alpha-2, uppercased
    var provider: String?     // e.g. "AS64500 Example Net"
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
    private(set) var state: ManagerState = .disconnected
    /// When the pending reconnect attempt launches (for the menu's countdown).
    private(set) var reconnectAt: Date?
    /// nil = unknown (config has no CheckAlive, or not yet polled);
    /// false = wireproxy's /readyz reports the tunnel's pings are stale.
    private(set) var tunnelHealthy: Bool?
    private(set) var exitIP: String?
    private(set) var exitIPLatencyMs: Int?
    private(set) var exitLocation: ExitLocation?
    private(set) var exitIPFetching = false
    private(set) var directIP: String?
    private(set) var directIPFetching = false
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
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAt = nil
        stopProbes()
        terminateProcess()
        proxyAddress = nil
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
        stopProbes()
        proxyAddress = nil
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
        guard Darwin.kill(pid, 0) == 0 else { return }  // no longer running

        var buffer = [UInt8](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return }
        let path = String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
        guard path.hasSuffix("WireProxyMenu.app/Contents/MacOS/wireproxy") else { return }

        Darwin.kill(pid, SIGTERM)
    }

    private func launchProcess(attempt: Int = 0) {
        reconnectAt = nil
        guard let configURL else { return }

        guard let binaryURL = Bundle.main.url(forAuxiliaryExecutable: "wireproxy") else {
            state = .disconnected
            onStateChange?()
            onFatalError?("wireproxy Is Missing", "The wireproxy binary wasn't found inside the app bundle.")
            return
        }

        let proxies = parseProxyAddresses(from: configURL)

        if let conflict = proxies.first(where: { isPortInUse($0.address) }) {
            state = .disconnected
            onStateChange?()
            onPortConflict?(conflict.address)
            return
        }

        // Display the address apps most commonly consume, not file order.
        let preferred = proxies.first(where: { $0.section == "socks5" })
            ?? proxies.first(where: { $0.section == "http" })
            ?? proxies.first
        proxyAddress = preferred?.address
        proxyKind = preferred?.section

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

                let ranBriefly = Date().timeIntervalSince(launchDate) < 3
                if status != 0, ranBriefly, attempt >= 2 {
                    self.proxyAddress = nil
                    self.state = .disconnected
                    self.onStateChange?()
                    let stderr = stderrBuffer.text
                    self.onFatalError?(
                        "wireproxy Keeps Exiting",
                        "wireproxy exits immediately after starting — check the config."
                        + (stderr.isEmpty ? "" : "\n\n\(stderr)")
                    )
                    return
                }

                // A crash after a stable run restarts backoff from the beginning.
                self.scheduleReconnect(attempt: ranBriefly ? attempt : 0)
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
                self.launchProcess(attempt: attempt + 1)
            }
        }
    }

    private func terminateProcess() {
        process?.terminate()
        process = nil
        UserDefaults.standard.removeObject(forKey: "wireproxyPID")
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
        directIPFetching = false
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
        guard proxyKind == "socks5" || proxyKind == "http",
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
                // A completed handshake never un-happens; the watch is done.
                if !missing { return }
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
    /// key=value lines, one block per peer.
    private static func parseTunnelStats(_ text: String) -> TunnelStats {
        var latestHandshake: Int64 = 0
        var rx: Int64 = 0
        var tx: Int64 = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let value = Int64(parts[1]) else { continue }
            switch parts[0] {
            case "last_handshake_time_sec": latestHandshake = max(latestHandshake, value)
            case "rx_bytes":                rx += value
            case "tx_bytes":                tx += value
            default: break
            }
        }
        return TunnelStats(
            lastHandshake: latestHandshake > 0
                ? Date(timeIntervalSince1970: TimeInterval(latestHandshake))
                : nil,
            rxBytes: rx,
            txBytes: tx
        )
    }

    /// Re-run the health poll and exit IP fetch immediately (e.g. from a
    /// user-triggered "Check Connection").
    func refreshProbes() {
        guard case .connected = state else { return }
        startHealthPolling(initialDelayNanos: 0)
        startExitIPFetch(initialDelayNanos: 0)
        startDirectIPFetch()
        refreshTunnelStats()
        onStateChange?()  // the probes reset their values to unknown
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
                if let (data, response) = try? await Self.pollSession.data(for: request),
                   let http = response as? HTTPURLResponse {
                    let body = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    // Empty ping record means no CheckAlive in the config —
                    // /readyz is then always 200 and proves nothing.
                    healthy = (body == "{}" || body == "null") ? nil : (http.statusCode == 200)
                }
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }
                if self.tunnelHealthy != healthy {
                    self.tunnelHealthy = healthy
                    self.onStateChange?()
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    private func startExitIPFetch(initialDelayNanos: UInt64 = 2_000_000_000) {
        exitIPTask?.cancel()
        exitIP = nil
        exitIPLatencyMs = nil
        exitLocation = nil
        exitIPFetching = false
        // SNI proxies can't tunnel arbitrary requests.
        guard proxyKind == "socks5" || proxyKind == "http",
              let address = proxyAddress,
              let lastColon = address.lastIndex(of: ":"),
              let port = Int(address[address.index(after: lastColon)...]) else { return }

        var host = String(address[..<lastColon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host == "0.0.0.0" || host == "::" { host = "127.0.0.1" }

        let socks = proxyKind == "socks5"
        exitIPFetching = true
        exitIPTask = Task { [weak self] in
            // First handshake needs a moment; retry while the tunnel warms up.
            try? await Task.sleep(nanoseconds: initialDelayNanos)
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }
                if let result = await Self.fetchExitIP(host: host, port: port, socks: socks) {
                    guard !Task.isCancelled, case .connected = self.state else { return }
                    self.exitIP = result.ip
                    self.exitIPLatencyMs = result.latencyMs
                    self.exitLocation = result.location
                    self.exitIPFetching = false
                    self.onStateChange?()
                    return
                }
            }
            // All attempts failed — stop advertising a check in progress.
            guard let self, !Task.isCancelled else { return }
            self.exitIPFetching = false
            self.onStateChange?()
        }
    }

    private func startDirectIPFetch() {
        directIPTask?.cancel()
        directIP = nil
        directIPFetching = false
        guard case .connected = state else { return }
        // Only worth showing next to an exit IP to compare against.
        guard proxyKind == "socks5" || proxyKind == "http" else { return }

        directIPFetching = true
        directIPTask = Task { [weak self] in
            for attempt in 0..<2 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state else { return }
                if let result = await Self.fetchPublicIP(proxyDictionary: Self.noProxyDictionary) {
                    guard !Task.isCancelled, case .connected = self.state else { return }
                    self.directIP = result.ip
                    self.directIPFetching = false
                    self.onStateChange?()
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.directIPFetching = false
            self.onStateChange?()
        }
    }

    private static func fetchExitIP(host: String, port: Int, socks: Bool) async -> (ip: String, latencyMs: Int, location: ExitLocation?)? {
        let proxy: [AnyHashable: Any]
        if socks {
            proxy = [
                kCFNetworkProxiesSOCKSEnable as String: 1,
                kCFNetworkProxiesSOCKSProxy as String: host,
                kCFNetworkProxiesSOCKSPort as String: port,
            ]
        } else {
            proxy = [
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: host,
                kCFNetworkProxiesHTTPSPort as String: port,
            ]
        }
        // ipinfo.io returns the IP and where it is in one request; ipify (IP
        // only) is the fallback when ipinfo is unreachable or rate-limited.
        if let info = await fetchIPInfo(proxyDictionary: proxy) { return info }
        return await fetchPublicIP(proxyDictionary: proxy).map { ($0.ip, $0.latencyMs, nil) }
    }

    private static func fetchIPInfo(proxyDictionary: [AnyHashable: Any]) async -> (ip: String, latencyMs: Int, location: ExitLocation?)? {
        let session = oneShotSession(proxyDictionary)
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

        func clean(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
            return value
        }
        let location = ExitLocation(city: clean(info.city), region: clean(info.region),
                                    countryCode: clean(info.country)?.uppercased(), provider: clean(info.org))
        return (info.ip, latencyMs, location)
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
    private static func fetchPublicIP(proxyDictionary: [AnyHashable: Any]) async -> (ip: String, latencyMs: Int)? {
        let session = oneShotSession(proxyDictionary)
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

    private static func oneShotSession(_ proxyDictionary: [AnyHashable: Any]) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.connectionProxyDictionary = proxyDictionary
        return URLSession(configuration: config)
    }

    /// The preferred port if it's free, else the next free port above it
    /// (falling back to a kernel-assigned one). Used to suggest a sensible
    /// default in the proxy-fix dialog.
    func availablePort(preferring preferred: UInt16) -> UInt16 {
        var candidate = preferred
        for _ in 0..<100 {
            if !isPortInUse("127.0.0.1:\(candidate)") { return candidate }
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

    private func isPortInUse(_ address: String) -> Bool {
        guard let lastColon = address.lastIndex(of: ":") else { return false }
        var host = String(address[..<lastColon])
        let portStr = String(address[address.index(after: lastColon)...])
        guard UInt16(portStr) != nil else { return false }

        // IPv6 literals arrive bracketed: [::1]:1080
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host == "0.0.0.0" { host = "127.0.0.1" }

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

        return Darwin.bind(sock, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0
    }

    private func parseProxyAddresses(from url: URL) -> [(section: String, address: String)] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var addresses: [(section: String, address: String)] = []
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
            } else if let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
                if key == "bindaddress" {
                    let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty {
                        addresses.append((currentSection, value))
                    }
                }
            }
        }
        return addresses
    }
}

/// The fields of ipinfo.io's JSON that the menu uses.
private struct IPInfoResponse: Decodable {
    let ip: String
    let city: String?
    let region: String?
    let country: String?
    let org: String?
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
