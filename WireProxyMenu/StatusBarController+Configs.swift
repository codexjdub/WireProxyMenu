import AppKit
import Darwin

// Config files: validation, the proxy-section fix, companion configs, the
// permissions and IPv6 warnings, and what the menu shows about a tunnel.

/// What the menu shows about a config's tunnel, read from its WireGuard file
/// (the referenced original for a companion) when it connects.
struct TunnelConfigInfo {
    var server: String?      // the first peer's endpoint host
    var serverKeyHex: String? // that peer's public key, to find its live endpoint
    var extraPeers = 0
    var checkAlive = false   // wireproxy reads CheckAlive from this file too
    var dns: [String] = []   // empty: wireproxy resolves with the Mac's own DNS
    var isCompanion = false
    /// Proxy BindAddresses reachable from other devices (from the running
    /// config's proxy sections), and whether any of them lacks a password.
    var exposedAddresses: [String] = []
    var exposedWithoutPassword = false
}

extension StatusBarController {
    private enum ConfigIssue {
        case fatal(String)                 // structurally broken; user must fix
        case missingProxy                  // no proxy section at all
        case missingBindAddress(String)    // proxy section exists but has no BindAddress
    }

    /// Validate the config, offering to fix a missing/incomplete proxy
    /// section. Returns the config URL to actually use — the original when
    /// fixed in place, a companion when the user keeps the file untouched —
    /// or nil when unusable.
    func resolveValidConfig(at url: URL) -> URL? {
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
            let stripped = INIFile.stripComment(rawLine).trimmingCharacters(in: .whitespaces).lowercased()
            if stripped == "[\(section)]" {
                lines.insert(line, at: index + 1)
                return lines.joined(separator: "\n")
            }
        }
        showAlert("Section Not Found", "Could not find the [\(section.capitalized)] section in \(url.lastPathComponent).")
        return nil
    }

    private func writeConfig(_ content: String, to url: URL) -> Bool {
        // Write through a symlink to the file it names: an atomic write
        // would replace the link with a new file, and its permissions with
        // the link's own (0755: world-readable, private key included).
        let target = url.resolvingSymlinksInPath()
        // Atomic writes replace the file, so re-apply its permissions.
        let perms = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber
        do {
            try content.write(to: target, atomically: true, encoding: .utf8)
            if let perms {
                try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: target.path)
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
        guard let config = INIFile(contentsOf: wgURL) else { return nil }
        for value in config.values(of: "address", in: "interface") {
            for part in value.split(separator: ",") {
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
        INIFile(contentsOf: url)?.hasSection("resolve") ?? false
    }

    private var companionDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WireProxyMenu", isDirectory: true)
    }

    func isCompanion(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(companionDirectory.standardizedFileURL.path + "/")
    }

    /// The root-level WGConfig value, resolved the way wireproxy resolves it
    /// (a bare filename is relative to the config's own directory).
    func referencedConfigPath(of url: URL) -> String? {
        WireproxyConfig.referencedPath(of: url)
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

    func deleteCompanionIfOwned(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if isCompanion(url) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Delete any companion no profile points at — makes accumulation
    /// structurally impossible regardless of how a reference was lost.
    func sweepOrphanedCompanions() {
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
    func warnIfIPv6Unroutable(_ runURL: URL) {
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
    func warnIfConfigPermissive(_ url: URL) -> Bool {
        // The file a symlink names: the link's own mode is always 0755.
        // The ignore list stays keyed by the path as configured.
        let file = url.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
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
                ofItemAtPath: file.path
            )
        } catch {
            showAlert("Couldn't Change Permissions", error.localizedDescription)
        }
        return true
    }

    private func configIssue(at url: URL) -> ConfigIssue? {
        guard let config = INIFile(contentsOf: url) else { return .fatal("Could not read file.") }

        // A companion config points at the real WireGuard config via
        // wireproxy's WGConfig include — [Interface]/[Peer] live there.
        var wg = config
        if let refPath = referencedConfigPath(of: url) {
            guard let referenced = INIFile(contentsOf: URL(fileURLWithPath: refPath)) else {
                return .fatal("Referenced WireGuard config not found:\n\(refPath)")
            }
            wg = referenced
        }

        guard wg.hasSection("interface") else { return .fatal("Missing [Interface] section.") }
        guard wg.keys(in: "interface").contains("privatekey") else { return .fatal("Missing PrivateKey in [Interface].") }
        guard wg.hasSection("peer") else { return .fatal("Missing [Peer] section.") }
        guard wg.keys(in: "peer").contains("endpoint") else { return .fatal("Missing Endpoint in [Peer].") }

        // Proxy sections are always read from the outer file.
        let proxySections = ["socks5", "http", "sni"].filter(config.hasSection)
        if proxySections.isEmpty {
            return .missingProxy
        }
        if !proxySections.contains(where: { config.keys(in: $0).contains("bindaddress") }) {
            return .missingBindAddress(proxySections[0])
        }
        return nil
    }

    /// What the menu shows about a config's tunnel, read at each connect.
    /// Peers, CheckAlive and DNS come from the WireGuard file — the
    /// referenced original for a companion, where wireproxy reads them —
    /// and proxy exposure from the running file's proxy sections.
    func tunnelConfigInfo(for url: URL) -> TunnelConfigInfo {
        let wgURL = referencedConfigPath(of: url).map { URL(fileURLWithPath: $0) } ?? url
        var info = TunnelConfigInfo()
        info.isCompanion = wgURL != url

        if let content = try? String(contentsOf: wgURL, encoding: .utf8) {
            var peerBlocks: [Int] = []
            for entry in INIFile(content).entries {
                switch (entry.section, entry.key) {
                case ("peer", let key):
                    if !peerBlocks.contains(entry.block) { peerBlocks.append(entry.block) }
                    guard entry.block == peerBlocks.first else { continue }
                    if key == "endpoint", !entry.value.isEmpty {
                        info.server = Self.endpointHost(entry.value)
                    } else if key == "publickey" {
                        // UAPI lists peers by hex key; configs use base64.
                        info.serverKeyHex = Data(base64Encoded: entry.value)?
                            .map { String(format: "%02x", $0) }.joined()
                    }
                case ("interface", "checkalive"):
                    info.checkAlive = info.checkAlive || !entry.value.isEmpty
                case ("interface", "dns"):
                    // wg-quick also allows search domains here; wireproxy uses addresses.
                    info.dns += entry.value.split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { Self.isIPAddress($0) }
                default:
                    break
                }
            }
            info.extraPeers = max(0, peerBlocks.count - 1)
        }

        if let content = try? String(contentsOf: url, encoding: .utf8) {
            var bind: [Int: (section: String, address: String)] = [:]
            var withPassword: Set<Int> = []
            for entry in INIFile(content).entries where ["socks5", "http", "sni"].contains(entry.section) {
                if entry.key == "bindaddress", !entry.value.isEmpty {
                    bind[entry.block] = (entry.section, entry.value)
                } else if entry.key == "username", !entry.value.isEmpty {
                    withPassword.insert(entry.block)
                }
            }
            for (block, proxy) in bind.sorted(by: { $0.key < $1.key })
            where !WireproxyManager.isLoopbackHost(WireproxyManager.host(of: proxy.address)) {
                info.exposedAddresses.append(proxy.address)
                // SNI proxies have no authentication to set.
                if proxy.section != "sni", !withPassword.contains(block) { info.exposedWithoutPassword = true }
            }
        }
        return info
    }

    private static func isIPAddress(_ text: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }

    /// "vpn.example.com:51820" → "vpn.example.com"; "[2001:db8::1]:51820" → "2001:db8::1".
    private static func endpointHost(_ endpoint: String) -> String {
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            return String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
        }
        if endpoint.filter({ $0 == ":" }).count == 1, let colon = endpoint.firstIndex(of: ":") {
            return String(endpoint[..<colon])
        }
        return endpoint
    }
}
