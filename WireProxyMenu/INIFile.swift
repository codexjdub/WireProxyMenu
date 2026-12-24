import Foundation

/// The INI dialect of WireGuard and wireproxy configs: [Section] headers,
/// Key = Value lines, # and ; comments. Section and key names are
/// case-insensitive and stored lowercased; values keep their case.
struct INIFile {
    struct Entry {
        let section: String  // "" for root keys, before the first header
        let block: Int       // which header occurrence (-1 for root keys), so repeated [Peer]s stay apart
        let key: String
        let value: String
    }

    private(set) var entries: [Entry] = []
    /// Every section header in file order, repeats and empty sections included.
    private(set) var sections: [String] = []

    init(_ content: String) {
        var section = ""
        var block = -1
        for rawLine in content.components(separatedBy: .newlines) {
            let line = Self.stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
                block += 1
                sections.append(section)
            } else if let eq = line.firstIndex(of: "=") {
                entries.append(Entry(section: section, block: block,
                                     key: String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased(),
                                     value: String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)))
            }
        }
    }

    init?(contentsOf url: URL) {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        self.init(content)
    }

    func hasSection(_ name: String) -> Bool {
        sections.contains(name)
    }

    /// The keys set in a section, across all of its blocks.
    func keys(in section: String) -> Set<String> {
        Set(entries.lazy.filter { $0.section == section }.map(\.key))
    }

    func values(of key: String, in section: String) -> [String] {
        entries.filter { $0.section == section && $0.key == key }.map(\.value)
    }

    /// The line up to its comment, if it has one.
    static func stripComment(_ line: String) -> String {
        guard let mark = line.firstIndex(where: { $0 == "#" || $0 == ";" }) else { return line }
        return String(line[..<mark])
    }
}

/// How wireproxy reads a config, on top of INIFile.
enum WireproxyConfig {
    struct Proxy {
        let section: String   // "socks5", "http", "sni", or a tunnel section
        let address: String   // its BindAddress
        let username: String?
        let password: String?

        /// The login wireproxy requires on this section, if any: its HTTP
        /// proxy asks when either Username or Password is set, its SOCKS5
        /// proxy only with a Username.
        var credentials: ProxyCredentials? {
            let user = username ?? "", pass = password ?? ""
            let required = section == "http" ? !(user.isEmpty && pass.isEmpty) : !user.isEmpty
            return required ? ProxyCredentials(user: user, password: pass) : nil
        }
    }

    /// The root-level WGConfig value, resolved the way wireproxy resolves it
    /// (a bare filename is relative to the config's own directory).
    static func referencedPath(of url: URL) -> String? {
        guard var value = INIFile(contentsOf: url)?.values(of: "wgconfig", in: "").first(where: { !$0.isEmpty })
        else { return nil }
        if !value.contains("/") {
            value = url.deletingLastPathComponent().appendingPathComponent(value).path
        }
        return value
    }

    /// Where wireproxy reads [Interface] and [Peer]: the WGConfig-referenced
    /// file, else the config itself.
    static func wireGuardURL(for url: URL) -> URL {
        referencedPath(of: url).map { URL(fileURLWithPath: $0) } ?? url
    }

    /// Every section with a BindAddress, in file order, with its credentials.
    static func proxies(in config: INIFile) -> [Proxy] {
        var blocks: [Int: (section: String, values: [String: String])] = [:]
        for entry in config.entries where entry.block >= 0 {
            blocks[entry.block, default: (entry.section, [:])].values[entry.key] = entry.value
        }
        return blocks.sorted { $0.key < $1.key }.compactMap { _, block in
            guard let address = block.values["bindaddress"], !address.isEmpty else { return nil }
            return Proxy(section: block.section, address: address,
                         username: block.values["username"].flatMap { $0.isEmpty ? nil : $0 },
                         password: block.values["password"])
        }
    }

    /// The peers' Endpoint hostnames, lowercased; IP literals are left out
    /// since they need no lookup.
    static func endpointHosts(_ wireGuard: INIFile) -> Set<String> {
        Set(wireGuard.values(of: "endpoint", in: "peer").compactMap { endpoint in
            guard let colon = endpoint.lastIndex(of: ":") else { return nil }
            let host = endpoint[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            var v4 = in_addr(), v6 = in6_addr()
            if host.isEmpty || inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 { return nil }
            return host.lowercased()
        })
    }

    /// Whether the peers' AllowedIPs send most of the IPv4 internet through
    /// the tunnel. A split tunnel (say, only a home network's 10.8.0.0/24)
    /// drops packets for anywhere else, so a probe of a public service can't
    /// get through even when the tunnel works. Counted by coverage rather
    /// than looking for 0.0.0.0/0, since "everything but private ranges"
    /// lists (0.0.0.0/5, 8.0.0.0/7, …) and 0.0.0.0/1 + 128.0.0.0/1 are full
    /// tunnels too. A peer without AllowedIPs gets 0.0.0.0/0 from wireproxy.
    static func routesInternet(_ wireGuard: INIFile) -> Bool {
        var peerBlocks: Set<Int> = []
        var ranges: [(start: UInt64, end: UInt64)] = []
        var listed: Set<Int> = []
        for entry in wireGuard.entries where entry.section == "peer" {
            peerBlocks.insert(entry.block)
            guard entry.key == "allowedips" else { continue }
            for item in entry.value.split(separator: ",") {
                let parts = item.trimmingCharacters(in: .whitespaces).split(separator: "/")
                var addr = in_addr()
                guard let ip = parts.first, inet_pton(AF_INET, String(ip), &addr) == 1 else { continue }
                let bits = parts.count > 1 ? min(32, max(0, Int(parts[1]) ?? 32)) : 32
                let size = UInt64(1) << UInt64(32 - bits)
                let start = UInt64(UInt32(bigEndian: addr.s_addr)) & ~(size - 1)
                ranges.append((start, start + size))
            }
            // Any non-empty list counts as set, IPv6-only included (IPv4 then goes nowhere).
            if !entry.value.trimmingCharacters(in: .whitespaces).isEmpty { listed.insert(entry.block) }
        }
        if peerBlocks.isEmpty || !peerBlocks.isSubset(of: listed) { return true }
        var covered: UInt64 = 0
        var reach: UInt64 = 0
        for range in ranges.sorted(by: { $0.start < $1.start }) {
            let start = max(range.start, reach)
            if range.end > start { covered += range.end - start }
            reach = max(reach, range.end)
        }
        return covered >= UInt64(1) << 31
    }
}
