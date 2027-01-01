# WireProxyMenu

A native macOS menu bar wrapper for [wireproxy](https://github.com/windtf/wireproxy) — run a WireGuard tunnel as a SOCKS5/HTTP proxy without root, controlled from your menu bar.

> **wireproxy** ([github.com/windtf/wireproxy](https://github.com/windtf/wireproxy)) is an open-source tool that exposes a WireGuard tunnel as a local SOCKS5/HTTP proxy without requiring root or a system-level VPN. WireProxyMenu is a Mac GUI wrapper around it.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
    <img src="docs/screenshot-light.png" width="567" alt="The WireProxyMenu menu while connected: a header with the connection status, uptime and an on/off switch; a Connection section with the proxy address and type, the apps using it, the system proxy setting, and the exit and direct IPs each with its location, provider and UTC offset; a Tunnel section with the server and its address, DNS, last handshake, health, traffic, speed and reconnects; the list of saved configs; and the app and wireproxy versions with wireproxy's CPU and memory use">
  </picture>
</p>

## Features

- Connect/disconnect wireproxy from the menu bar, with a switch like the system's Wi-Fi menu
- Auto-connects on launch using the last config, and auto-reconnects if wireproxy exits unexpectedly, including after starting offline
- Keeps a list of your configs; switch between them in one click
- Optionally opens at login, from a switch in the menu
- Shows the proxy address and connection time
- Shows your exit IP — fetched through the tunnel itself, with latency — next to your direct IP, so traffic leaking outside the tunnel is obvious at a glance
- Shows where both addresses are: country, city, provider, and UTC offset — and notes when the exit's time zone differs from your Mac's, which sites can use to spot a VPN
- Shows which apps are using the proxy right now, and whether macOS's own proxy settings point at it
- Warns when the proxy is reachable from other devices on your network (and has no password), and when your config has no DNS server, so name lookups bypass the tunnel
- Live tunnel stats while the menu is open: server and its address, DNS, last handshake, health, traffic and speed in and out, reconnects since launch, and wireproxy's CPU and memory use
- Flags a dead tunnel, or one that never completed a handshake (see [Tunnel health](#tunnel-health))
- Re-checks the connection after waking from sleep and on network changes
- Adds the proxy section to plain WireGuard configs for you — in the file, or in a companion file that leaves your config untouched (see [Config format](#config-format))
- Detects tunnels whose private IPv6 address breaks some sites under proxy-side DNS, and offers the fix
- Validates configs before connecting, and warns if one is readable by other users
- Detects port conflicts, names the app holding the port, and offers to quit it

## Download

[Download the latest release](https://github.com/codexjdub/WireProxyMenu/releases/latest) — no need to build from source.

After downloading, unzip and run:
```bash
xattr -cr WireProxyMenu.app
open WireProxyMenu.app
```

> The `xattr` step is required because the app is self-signed, not notarized by Apple. macOS will block it otherwise.

## Requirements

- macOS 13 or later (Apple Silicon)
- Xcode Command Line Tools (`xcode-select --install`)
- wireproxy binary

## Setup

**1. Get the wireproxy binary**

Download `wireproxy_darwin_arm64.tar.gz` from the [wireproxy releases page](https://github.com/windtf/wireproxy/releases) and extract it into the `WireProxyMenu/` folder:

```bash
tar -xzf ~/Downloads/wireproxy_darwin_arm64.tar.gz -C WireProxyMenu wireproxy
```

Or build it with Go:

```bash
go install github.com/windtf/wireproxy/cmd/wireproxy@v1.1.3
cp "$(go env GOPATH)/bin/wireproxy" WireProxyMenu/wireproxy
```

**2. Build**

```bash
bash build.sh
```

**3. Run**

```bash
open build/WireProxyMenu.app
```

If macOS blocks the app, go to System Settings → Privacy & Security and click Open Anyway. Or run:

```bash
xattr -cr build/WireProxyMenu.app
open build/WireProxyMenu.app
```

## Usage

1. Click the menu bar icon
2. Click **Open Config…** and select your WireGuard `.conf` file
3. Turn on the switch at the top of the menu (or press ⌘K with the menu open)

The menu stays open when you flip the switch, so you can watch it connect. The **Connection** section then shows the proxy address (e.g. `127.0.0.1:1080`). Press ⌘C with the menu open to copy it to the clipboard; the menu bar icon turns into a checkmark for a moment to confirm.

A few seconds after connecting, the menu also shows your exit IP — the public address your traffic leaves from, fetched through the tunnel itself — and where it is. Press ⇧⌘C to copy the exit IP; click the direct IP or the server to copy those. Use **Check Connection** (⌘R) to re-fetch them and re-check tunnel health on demand; the menu bar icon shows ↻ while it checks, then a checkmark if all is well.

Every config you open is listed under **Configs**; click one to switch to it. The active config (checked) has a submenu with **Show in Finder** and **Remove from List…**.

The exit IP and its location come from [ipinfo.io](https://ipinfo.io), queried through the tunnel, so it sees only the exit IP, never your own address. The direct IP and its location come from [GeoJS](https://www.geojs.io), with [ipify](https://www.ipify.org) as a fallback, so no single service sees both addresses. Locations are database estimates of where an address is registered, not where a server physically sits.

**Used by** lists the apps on this Mac with connections open to the proxy (checked only while the menu is open). **System proxy** shows whether macOS's proxy settings — which Safari and many apps follow — point at this proxy; when they're off, only apps you configure yourself use the tunnel.

## Tunnel health

"Connected" means the wireproxy process is running. To tell whether traffic actually gets through, the app checks the exit IP through the tunnel: at connect, after sleep or a network change, on **Check Connection**, and when you open the menu if the last check is more than 5 minutes old. When the check fails, the menu shows **Connected — no traffic through tunnel**, the Exit IP row reads **Couldn't reach**, and the menu bar icon gets an orange dot.

A split tunnel — `AllowedIPs` covering only some networks, such as your home LAN — can't reach the public services the exit IP comes from, so for those configs the app skips that check; add `CheckAlive` with an address inside the tunnel to monitor them.

For continuous monitoring between those checks, add these lines to the `[Interface]` section of your config:

```ini
CheckAlive = 1.1.1.1
CheckAliveInterval = 30
```

wireproxy will ping that address through the tunnel, and the app polls the result every 30 seconds. If the pings go stale, the menu shows **Connected — tunnel down**, the Health row turns orange, and the menu bar icon gets an orange dot. Without `CheckAlive`, the Health row reads **Not monitored**.

## Config format

Your `.conf` file must be a valid WireGuard config with a wireproxy proxy section. If you load a plain WireGuard config (e.g. one exported by your VPN provider), the app offers to add the `[Socks5]` section for you — pick a port and choose where it goes:

- **Add to This File** writes the section into your config. Simplest, but the file will no longer import into standard WireGuard clients (they reject wireproxy's extra sections).
- **Keep File Untouched** stores the proxy settings in a small companion file managed by the app (in `~/Library/Application Support/WireProxyMenu/`), which references your original via wireproxy's `WGConfig` include. Your original keeps working everywhere, and edits to it are picked up automatically on the next connect. Note: tunnel health monitoring (`CheckAlive`) isn't available this way, since wireproxy reads that setting from the original file.

Keep a `DNS` line in `[Interface]`: without one, wireproxy looks up site names with your Mac's own DNS, outside the tunnel, and the menu's DNS row turns orange. Keep `BindAddress` on `127.0.0.1` unless other devices should use the proxy; if they should, set a `Username` and `Password` in the proxy section.

Example:

```ini
[Interface]
PrivateKey = <your private key>
Address = 10.0.0.2/32
DNS = 1.1.1.1

[Peer]
PublicKey = <server public key>
Endpoint = example.com:51820
AllowedIPs = 0.0.0.0/0

[Socks5]
BindAddress = 127.0.0.1:1080
```

## Credits

Built with [Claude](https://claude.ai)
