# Changelog

All notable changes to WireProxyMenu are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [1.10.0] - 2027-01-01

### Added
- **Open at Login** switch in the menu, under Configs, using macOS's login
  items. It follows changes made in System Settings → Login Items, and
  opens that page when macOS wants you to approve the item

### Fixed
- Connecting no longer freezes the menu while a `BindAddress` host name is
  looked up (a slow or unreachable DNS could stall it for seconds). IP
  addresses and `localhost` are checked as before

## [1.9.0] - 2026-12-24

### Added
- **A dead tunnel shows up when you look.** Opening the menu re-checks the
  exit IP if the last check is more than 5 minutes old (or failed). When
  nothing gets through, the status reads "Connected — no traffic through
  tunnel" — previously, without `CheckAlive`, a tunnel that died after
  connecting still showed a green "Connected"
- **An orange dot on the menu bar icon** while connected but failing, or
  while reconnecting. Before, a broken tunnel dimmed the icon exactly like
  being off
- **Check Connection shows its result in the menu bar**: ↻ while checking,
  then a checkmark, or the orange dot. The menu closes when you choose it,
  so the result used to go unseen

### Changed
- A failed exit IP check now says so ("Couldn't reach · ⌘R to retry";
  click to retry) instead of hiding the row, which left Direct IP with
  nothing to compare against
- Re-checks keep showing the last exit and direct IPs, marked "checking…",
  instead of blanking them
- **Port conflicts name the app holding the port** ("Port 1080 Is Used by
  Docker") and offer to quit that app, instead of guessing "likely a
  wireproxy" and killing whatever was listening. The lookup uses libproc,
  no longer an `lsof` subprocess
- Config files are read by one shared parser instead of six, and the
  config handling moved out of `StatusBarController.swift` into its own file
- **A dead tunnel's verdict comes sooner**: about 25 s after opening the
  menu or choosing Check Connection, and 45 s after connecting. The exit IP
  check starts its fallback service if the first hasn't answered in 3 s,
  instead of waiting for it to time out
- The no-handshake check runs once, 15 s after connecting, instead of
  every 15 s for as long as a broken tunnel stays connected

### Fixed
- **Reconnecting no longer reports "Port Is in Use" for half a minute.**
  When an app was connected through the proxy, the old connections kept
  the port in a closing state for ~30 s after a disconnect or restart, and
  the port check counted them as a conflict. It now binds the way
  wireproxy does, so only a real listener counts
- **Password-protected proxies**: the exit IP check now signs in with the
  config's `Username` and `Password`, instead of always reporting "no
  traffic through tunnel". With an HTTP proxy it also raised macOS's
  "Proxy Authentication Required" dialog after every connect; the app now
  never hands a proxy login to the system
- **Split tunnels** (`AllowedIPs` covering only some networks, such as a
  home LAN) no longer show "no traffic through tunnel" and "No handshake":
  public lookup services can't be reached through such a tunnel, so the
  exit IP check is skipped for them
- **Starting while offline keeps retrying** instead of giving up with
  "wireproxy Keeps Exiting" after three tries. The status names the server
  it can't look up; with no network at all it waits ("No network · will
  reconnect when it's back") and reconnects as soon as the network returns
- Relaunching after a crash waits for the leftover wireproxy to exit, so
  its port no longer shows as in use
- Symlinked configs: the permissions check reads the file the link points
  to (it warned about the link itself every time), and adding a proxy
  section writes through the link instead of replacing it with a copy

## [1.8.0] - 2026-12-07

### Added
- **Location for the direct IP** too, under each IP as an indented row,
  and the **UTC offset** for both. When the exit's offset differs from
  your Mac's, the exit row shows the Mac's as well ("UTC+1 (Mac: UTC−6)"):
  sites can compare the two to spot a VPN or proxy
- **Used by**: the apps on this Mac with connections open to the proxy,
  scanned only while the menu is open
- **System proxy**: whether macOS's proxy settings point at this proxy,
  another one, or a PAC file, or are off
- A warning under the proxy address when it's **open to your network**
  (bound beyond 127.0.0.1), and whether it has no password
- **DNS**: the tunnel's DNS servers, or an orange warning when the config
  has none — wireproxy then looks up names with the Mac's own DNS, outside
  the tunnel
- **Server** shows the address its name resolved to, from wireproxy's
  live peer state
- **Reconnects**: how many times wireproxy stopped unexpectedly and was
  restarted since launch, and when the last time was
- Tooltips on Direct IP and Traffic explaining what they show

### Changed
- The direct IP comes from GeoJS (IPv4-only host) instead of ipify, so it
  arrives with its location; ipify remains the fallback. ipinfo still
  handles the exit IP, so no single service sees both addresses
- Without `CheckAlive` in the config, the health check runs once per
  connection (and on Check Connection or wake) instead of every 30
  seconds: wireproxy has nothing to report, so the requests were wasted
- The menu updates a row only when its text, tooltip or visibility
  changes, instead of rewriting every row each second

### Fixed
- Hovering a menu row could highlight the row below it, so the row's
  tooltip never appeared. Rows were shown and re-hidden every second
  while the menu was open, which threw off AppKit's hover tracking

## [1.7.0] - 2026-12-06

### Changed
- Redesigned menu, in the style of the system's Wi-Fi and Bluetooth menus.
  A header shows the app icon, the connection status with a colored dot,
  and an on/off switch that replaces the Connect/Disconnect row. The menu
  stays open when you flip it, so you can watch it connect
- Information is grouped under Connection (proxy, exit IP, location,
  direct IP) and Tunnel (server, handshake, health, traffic, speed)
  headings, as label/value rows aligned in two columns. The sections show
  only while connected
- Saved configs are listed directly in the menu instead of under a
  Profiles submenu; click one to switch. The active config's submenu has
  Show in Finder and Remove from List…, replacing the Config row and
  Remove Active Profile
- "Load Config…" / "Change Config…" is now "Open Config…" (⌘O)
- Info rows draw at full strength: macOS 27 dims disabled menu rows whatever
  their colors, so they are now enabled rows that do nothing when clicked
- Alerts that come up while the menu is open (such as a port conflict
  after turning the switch on) close the menu first

### Added
- The app's own version, as a row above wireproxy's
- **Location**: the exit IP's country flag, city, and provider, from
  ipinfo.io queried through the tunnel (it sees only the exit IP). Falls
  back to ipify, without a location, if ipinfo is unreachable
- **Server**: the first peer's endpoint host, with a count of any other
  peers; click to copy
- **Health**: OK, Tunnel down, or Not monitored, from CheckAlive, with a
  tooltip on how to enable it
- **Speed**: current download and upload rates while the menu is open,
  from the same per-second stats as Traffic
- ⌘K connects or disconnects while the menu is open
- The header's switch works with VoiceOver

## [1.6.3] - 2026-12-06

### Changed
- About 4–5 MB less memory: the app no longer loads SwiftUI, which it used
  only to host an empty Settings scene. A hidden Edit menu keeps ⌘C/⌘V/⌘A
  working in dialog text fields
- Built in the Swift 6 language mode, so the compiler enforces data-race
  safety
- The status row leads with a colored dot — green when connected, orange
  when the tunnel is down, has no handshake, or is reconnecting, grey when
  disconnected — instead of a "Status:" prefix
- While reconnecting, the status counts down to the next attempt
  ("Reconnecting in 8s (attempt 3)")
- The proxy row names the proxy type (SOCKS5, HTTP, or SNI)
- Copying an address turns the menu bar icon into a checkmark for a moment.
  This replaces the "Copied!" row text, which appeared in a menu that had
  already closed
- Rows that update every second (status, tunnel stats, CPU and memory) use
  fixed-width digits, so their text no longer shifts as numbers change
- Alerts have titles that say what went wrong (e.g. "Invalid Port", "Config
  File Not Found") instead of "WireProxyMenu"
- The menu bar icon and the byte-count formatters are created once instead
  of on every one-second menu update

### Fixed
- Each launch ran a second, redundant round of connection probes about two
  seconds in, because the network monitor's initial report was treated as
  a network change
- Removing the active profile switched to the next saved profile without
  checking it; it now picks the next one that still exists and runs the
  same checks as selecting it from the menu
- The README's build instructions pointed at a Homebrew formula that
  doesn't exist; they now use the wireproxy release download or `go install`

### Added
- ⌘O for Change Config… and ⌘R for Check Connection while the menu is open
- The menu bar icon has a tooltip and VoiceOver label with the connection
  state and proxy address
- Action rows carry SF Symbol icons on macOS versions that draw menu icons
- README screenshot of the menu (rendered by AppKit over a generated
  backdrop, with documentation-range IPs)

## [1.6.2] - 2026-12-06

### Changed
- Release builds are signed with a self-signed `codexjdub` certificate
  instead of ad-hoc, so macOS recognizes each update as the same app and
  privacy permissions (such as access to a config in iCloud Drive) no longer
  reset with every build; expect one last prompt when updating from 1.6.1.
  Downloads still need the `xattr -cr` step, since the app isn't notarized.
  `build.sh` falls back to ad-hoc when the certificate isn't in the keychain,
  and `SIGN_IDENTITY` overrides it

### Fixed
- The background task that reads the bundled wireproxy's version no longer
  holds the menu controller strongly; newer Swift toolchains flagged it, and
  the build is warning-free again

## [1.6.1] - 2026-08-10

### Fixed
- The remove-profile confirmation had Cancel on the right and left Return
  bound to nothing; it now follows the macOS convention — Remove rightmost
  with Return and destructive styling, Cancel with Escape
- The Direct IP fetch is deliberately unproxied by disabling each proxy type
  by name, rather than relying on how an empty proxy dictionary is
  interpreted
- Adding a `BindAddress` and a `[Resolve]` section in one repair now commits
  as a single write, so a failure can't leave the file half-updated
- At most one warning dialog per config load; the other offers itself on the
  next load instead of stacking at launch

### Added
- The Direct IP line shows "checking…" while its fetch is in flight, matching
  the Exit IP line

## [1.6.0] - 2026-08-10

### Fixed
- The "Prefer IPv4" checkbox label was clipped by a hardcoded width, cutting
  off "(recommended)"; the control now sizes itself

### Changed
- "Keep File Untouched" is now the default button in the proxy-fix dialog, so
  pressing Return leaves the user's WireGuard config alone
- Removing a profile now forgets everything about that config — including
  warnings you had dismissed for it, which previously survived and silently
  applied again if the same file was re-added. Removing and re-adding a config
  is therefore a complete reset
- Removing a profile asks first, stating whether a companion file will be
  deleted and making clear the WireGuard config itself is never touched

## [1.5.0] - 2026-08-10

### Added
- Detects tunnels whose only IPv6 address is a private ULA (`fc00::/7`), which
  can't reach the internet: wireproxy's default resolve strategy prefers AAAA
  answers, so every dual-stack site fails whenever an app uses proxy-side DNS
  (e.g. Firefox's "Proxy DNS requests"). The proxy-fix dialog gains a "Prefer
  IPv4 when resolving hostnames" checkbox that writes a `[Resolve]` section
  into whichever file you chose, and configs already set up get a one-time
  offer to add it — always naming the file it writes to, and never touching
  your WireGuard config when a companion is in use
- Regenerating a companion now preserves sections added by hand (such as a
  `[Resolve]` block) instead of overwriting them

## [1.4.0] - 2026-08-02

### Added
- "Direct IP" line under Exit IP while connected: the public IP fetched
  deliberately outside the tunnel (bypassing system proxy settings too), so
  the two can be compared at a glance. When it matches the exit IP the row
  says so — usually meaning traffic isn't leaving through the tunnel, though
  a WireGuard endpoint on your own network shares your public IP legitimately.
  Click to copy. Note: this fetch contacts api.ipify.org from the real IP

### Changed
- Localhost health/stats polling uses a dedicated cache-free, memory-only
  URLSession: guarantees zero cache accumulation or disk I/O over long
  24/7 runs, and a health probe can never be answered from cache
- Defensive: an unbalanced menuWillOpen can no longer orphan the repeating
  menu timer

## [1.3.0] - 2026-07-16

### Added
- Tunnel stats line in the menu while connected: last handshake age and
  bytes received/sent through the tunnel (from wireproxy's /metrics),
  refreshed each second while the menu is open. A recent handshake proves
  the tunnel is alive even without `CheckAlive`; on an idle tunnel a
  growing age is normal
- The wireproxy version row shows the process's live CPU and memory usage
  while connected (e.g. "wireproxy 1.1.3 · 0.2% CPU · 28 MB"), sampled via
  libproc only while the menu is open
- Probes re-run automatically after wake from sleep and on network changes
  (debounced 2s), so the status is honest at the moments it's most likely
  to be stale
- The Config row is clickable: reveals the config in Finder (the original,
  for companion configs)
- The Exit IP line appends the fetch round-trip latency (e.g. "· 230ms");
  copying still copies only the IP
- A tunnel that completes no handshake within 15s of connecting shows
  "Connected (no handshake — check endpoint)" and dims the icon — catches
  wrong endpoints, bad keys, and blocked UDP without needing `CheckAlive`.
  The status clears itself the moment a handshake lands. SOCKS5/HTTP configs
  only (SNI tunnels carry no traffic to force a handshake)

### Changed
- The Exit IP line shows "checking…" while a fetch is in flight (after
  connecting or clicking Check Connection), so a manual check is visibly
  doing something when the menu is reopened

## [1.2.0] - 2026-07-16

### Fixed
- Choosing "Keep File Untouched" for a config that was already a profile no
  longer leaves the original as a duplicate entry that re-prompts the fix
  dialog on every selection
- A companion whose original config vanished no longer alerts at every
  launch; it is cleaned up on launch the same way profile selection does
- Connect is disabled during the brief window where a restart waits for the
  old process to exit, preventing a spurious port-conflict alert
- The exit IP line only ever displays a valid IP literal
- Alert titles consistently say "WireProxyMenu"

### Changed
- wireproxy runs with `-s`, silencing verbose WireGuard device logging
  (fatal config errors still reach the error reporting)

### Added
- Tunnel health monitoring: wireproxy is launched with its health endpoint
  (`-i`) on a free localhost port and `/readyz` is polled every 30s; when the
  config has `CheckAlive`, a stale tunnel shows "Connected (tunnel down)" and
  dims the menu bar icon (without `CheckAlive`, health is reported as unknown,
  never falsely OK)
- Exit IP display: after connecting, the public IP is fetched through the
  proxy itself (SOCKS5 or HTTP) and shown in the menu; ⇧⌘C or click copies it.
  Skipped for SNI-only configs, which can't proxy arbitrary requests
- "Check Connection" menu item to re-run the health poll and exit IP fetch
  on demand while connected
- Loading a config that other users on the Mac can read offers a one-click
  permissions fix (chmod 600), since configs contain WireGuard private keys;
  "Ignore" is remembered per file
- README documents tunnel health, `CheckAlive` setup, and the exit IP line
- Loading a plain WireGuard config (no proxy section) now offers to add a
  `[Socks5]` section with a chosen port instead of just rejecting the file;
  a proxy section missing its `BindAddress` gets the same treatment. The
  suggested port is 1080 only if it's actually free, otherwise the next
  free port
- The fix dialog offers two paths: write into the file, or keep it untouched
  and store the proxy settings in an app-managed companion config that
  references the original via wireproxy's `WGConfig` include — the original
  keeps working with standard WireGuard clients. Companions live in
  Application Support, contain no secrets, are deleted with their profile,
  and a launch-time sweep removes any orphans

## [1.1.0] - 2026-07-16

### Added
- Support for wireproxy's new `[SNI]` proxy section in config validation
- Leftover wireproxy processes from a crash or force-quit are detected and
  killed at next launch (PID tracked across runs, binary path verified)
- Single-instance guard: a second copy of the app quits with an explanation
- `build.sh` produces a release-ready `WireProxyMenu.zip` from the pristine
  pre-iCloud copy, so the archived signature always verifies
- Connection elapsed time shows days once past 24h
- `CHANGELOG.md`

### Changed
- Bundled wireproxy updated from 1.1.2 to 1.1.3
- Config validation is now section-aware: commented-out keys no longer count,
  and error messages name the section a key is missing from
- "Change Config…" now reconnects automatically if the app was connected,
  matching profile-switch behavior
- "Kill & Retry" now kills only the process listening on the conflicting port
  (via `lsof`, run asynchronously) instead of every wireproxy on the machine,
  and no longer blocks the main thread
- Connection elapsed time updates live while the menu is open instead of on
  a 60s timer that couldn't fire during menu tracking
- Port conflict detection now checks every `BindAddress` in the config (not
  just the first) and handles IPv6 literals and hostnames via getaddrinfo
- The menu shows the `[Socks5]` bind address when a config has several proxy
  sections (falling back to `[Http]`, then file order)
- A restart that wireproxy's SIGTERM handling ignores escalates to SIGKILL
  after 3 seconds instead of waiting forever
- Reconnect backoff restarts from 2s after a connection that was stable,
  instead of resuming the previous attempt count
- `build.sh`: unique temp build directory per run, `set -euo pipefail`, and
  inside-out code signing instead of deprecated `--deep`

### Fixed
- Switching profiles while connected could orphan the new wireproxy process
  and trigger a spurious reconnect/port-conflict alert
- Switching between profiles that bind the same port raced the dying old
  process and could show a spurious port-conflict alert; the relaunch now
  waits for the old process to fully exit
- A port conflict or launch failure during auto-reconnect left the app stuck
  showing "Reconnecting…" with "Kill & Retry" silently doing nothing
- A config that wireproxy itself rejects caused a silent infinite reconnect
  loop; the app now gives up after three rapid failures and shows wireproxy's
  error output
- Copying the proxy address and disconnecting within 1.5s could permanently
  hide the proxy address line

## [1.0.1] - 2026-04-05

### Fixed
- Redundant `isRunning` check; state enum is now used consistently
- Copy feedback uses a proper boolean flag instead of string comparison
- `start()` was callable while already connected
- Config filename label separated from the Load Config action in the menu

## [1.0.0] - 2026-04-05

Initial release.

- Connect/disconnect wireproxy from the menu bar
- Auto-connect on launch using the last config
- Multiple config profiles
- Auto-reconnect with exponential backoff
- Proxy address display with ⌘C copy
- Config validation and port conflict detection

[Unreleased]: https://github.com/codexjdub/WireProxyMenu/compare/v1.10.0...HEAD
[1.10.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.10.0
[1.9.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.9.0
[1.8.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.8.0
[1.7.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.7.0
[1.6.3]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.6.3
[1.6.2]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.6.2
[1.6.1]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.6.1
[1.6.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.6.0
[1.5.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.5.0
[1.4.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.4.0
[1.3.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.3.0
[1.2.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.2.0
[1.1.0]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.1.0
[1.0.1]: https://github.com/codexjdub/WireProxyMenu/releases/tag/v1.0.1
[1.0.0]: https://github.com/codexjdub/WireProxyMenu/tree/v1.0.0
