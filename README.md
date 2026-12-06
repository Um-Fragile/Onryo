# Onryo

Self-hosted homelab server management framework.
It provides a web UI and REST/WebSocket API for:

  - Plugin/container discovery and management
  - Systemd service control (start, stop, enable, disable, live logs)
  - Network adapter role assignment, bridge creation, Wi-Fi client networks
  - Wireless Access Point management (hostapd + dnsmasq)
  - Docker container lifecycle management with live log streaming
  - Optional components (Docker, MEGAcmd) toggleable at setup or later
    from the web GUI's System page
  - Input device lockout (EVIOCGRAB) for headless kiosk use
  - System resource monitoring (CPU, RAM, disk, temperature)
  - Settings versioning with rotating backups

---

## Quick start (single command)

    sudo bash install.sh

The installer is interactive by default.
For unattended install, copy preseed.json.example to preseed.json,
fill in your values, then run:

    sudo bash install.sh --non-interactive --config preseed.json

After install the web UI is reachable at:

    http://<your-server-ip>:8080

Default credentials are printed at the end of the install run and
stored in /etc/onryo/credentials (readable only by root and the onryo user).

## Command reference

The same commands, grouped by problem ("devices get no IP", "adapter not recognised", ...) with copy buttons and a search box, are in the web GUI under **Help** at the bottom of the left sidebar.

### The `onryo` command (controls Onryo itself)

    sudo onryo -status          show services, web GUI, network, uplink, AP, pentest and MEGA state
    sudo onryo -start           start everything: network setup, scanner, core, input guard, enabled plugin services
    sudo onryo -stop            stop everything, including the AP daemons and a running pentest recording
    sudo onryo -restart         -stop, then -start
    sudo onryo -diag            collect a report on why the AP / network setup fails; saved under /var/log/onryo/
    onryo -drivers              list wireless adapters and whether each has a working driver (no root needed)
    sudo onryo -repair-drivers  fix adapters that have no working driver
    onryo -help                 print this list

  - Each command also works as `--status` or plain `status` (likewise for the others).
  - `-start`, `-stop`, `-restart`, `-diag` and `-repair-drivers` re-run themselves through `sudo`.
  - `-status` exits 0 when everything expected is up and 1 when a problem was found, so it works in scripts.
  - `sudo onryo -diag` is the first thing to run (and send) when the AP, DHCP or internet sharing misbehaves.

### Services (systemd)

| Unit | What it is |
|---|---|
| `onryo-core` | API server and web GUI (port 8080) |
| `onryo-netmgr` | network setup at boot: roles, bridges, uplink, AP, pentest autostart |
| `onryo-hostapd` | the access point |
| `onryo-dnsmasq` | DHCP and DNS for the access point |
| `onryo-scan.service` / `onryo-scan.timer` | service scanner, one-shot, re-run by the timer (also known as `onryo-scanner`) |
| `onryo-input-guard` | keyboard / mouse lockout on display hotplug |
| `onryo-megacmd` | MEGAcmd server (only used when MEGA sync is enabled) |
| `onryo-pentest-capture`, `onryo-pentest-hop` | exist only while a pentest recording / channel hopping runs |

    sudo systemctl status onryo-core                 # state of one service
    sudo systemctl restart onryo-core                # restart just the web GUI / API
    sudo systemctl start onryo-scan.service          # rescan now (the GUI's Rescan button does the same)
    systemctl list-timers onryo-scan.timer           # when the next scan runs
    sudo journalctl -u onryo-core -f                 # follow the live log of a service
    sudo journalctl -u onryo-netmgr -u onryo-hostapd -u onryo-dnsmasq -b    # network + AP logs since boot
    sudo tail -f /var/log/onryo/netmgr.log           # network manager log (also scanner.log, install.log)

### Network and access point

    sudo onryo -diag                                 # full network / AP / DHCP / sharing report
    sudo ss -lunp 'sport = :67'                      # is dnsmasq listening for DHCP?
    ip -4 addr show dev <ap-adapter>                 # the AP interface must hold the AP address (default 192.168.42.1)
    sudo iptables -S ONRYO-FWD                       # AP forwarding rules (also ONRYO-IN, ONRYO-OUT)
    sudo iptables -t nat -S ONRYO-NAT                # internet sharing (NAT) rule
    sudo journalctl -u onryo-dnsmasq -b -o cat       # DHCP exchanges (DISCOVER / OFFER / REQUEST / ACK)

Adapter roles, AP settings, bridging and the AP network are set in the web GUI under Network.

### Wireless drivers

    onryo -drivers                                   # what was found, per adapter, and what would be done
    sudo onryo -repair-drivers                       # repair adapters with no working driver
    sudo ./driver_setup.sh [options]                 # the same script with every option:
        --detect            only print what was found (no root needed)
        --repair            unblock, load, re-probe, firmware, DKMS as a last resort
        --dkms              prefer the out-of-tree DKMS drivers (88x2bu / 88XXau)
        --purge | --no-purge          purge old out-of-tree drivers first (default: ask)
        --no-auto-repair    do not roll back / repair regressions automatically at the end
        --force             ignore "already working" checks
        --skip-88x2bu  --skip-88xxau  --skip-mediatek  --skip-realtek     skip a driver family

### Pentest

Controlled from the Pentest page. From a shell:

    sudo onryo -status                               # Pentest section: monitor mode, recording
    sudo systemctl status onryo-pentest-capture      # a recording is running (tcpdump)
    sudo systemctl status onryo-pentest-hop          # channel hopping is running
    ls -lh /var/lib/onryo-captures                   # recordings (.pcap, open in Wireshark)

### MEGA sync

Set up in the web GUI under Services > MEGA.

    sudo systemctl status onryo-megacmd              # the MEGAcmd server
    sudo -u onryo env HOME=/opt/onryo mega-whoami    # MEGAcmd's own tools, run as the onryo user
    sudo -u onryo env HOME=/opt/onryo mega-sync      # (these come from MEGAcmd itself, not from Onryo)

### Install, update, uninstall

    sudo bash install.sh                                          # interactive install (also used to update)
    sudo bash install.sh --non-interactive --config preseed.json  # unattended, answers from preseed.json
    sudo bash uninstall.sh [--keep-config] [--keep-logs] [--remove-docker]

---

## Directory layout

    Onryo/
      backend/
        api/               FastAPI server (REST + WebSocket)
        auth/              Session token + password management
        db/                SQLite schema + helpers
        docker_manager/    Docker Engine API wrapper
        input_guard/       evdev EVIOCGRAB daemon 
        network_manager/   Adapter roles, bridge, Wi-Fi, hostapd/dnsmasq AP
        privileged_helper/ Root-owned narrow-scope bash helper
        scanner/           Plugin discovery, inotify watcher
        service_manager/   Systemd unit generator + settings versioning
        system_resources/  psutil-based resource metrics
        requirements.txt
      containers/
        minecraft/         Example Docker-based container plugin
      docs/
        architecture.md
        plugin-author-guide.md
      frontend/
        index.html         SPA shell
        static/
          app.css          Base styles
          app.js           Router + auth gate + API client
          themes/          dark.css  light.css  high-contrast.css
          dashboard/
          docker/
          login/
          network/
          services/
          system/
      plugins/
        example-script/    Starter utility plugin
      systemd/
        onryo-core.service
        onryo-scan.service + .timer
        onryo-netmgr.service
        onryo-input-guard.service
        99-onryo-input.rules
      install.sh
      uninstall.sh
      preseed.json.example

---

## Architecture overview

See docs/architecture.md for the full description.
Key points:

  - The main service runs as the unprivileged user "onryo".
  - All privileged operations (network config, AP start/stop, input grab,
    systemd unit install) go through backend/privileged_helper/helper.sh,
    which is owned by root and installed setuid or invoked via sudo with a
    tight sudoers rule written by install.sh.
  - Docker operations go through docker_manager.py; the Docker socket is
    never exposed directly to the frontend.
  - The SQLite database at /var/lib/onryo/onryo.db is a cache.
    info.json files on disk are the canonical source of truth.
    Dropping or rebuilding the DB is safe at any time; the scanner recreates it.

---

## Plugin authoring

See docs/plugin-author-guide.md.
The minimum required file in a plugin directory is info.json:

    {
      "name":        "my-plugin",
      "version":     "1.0.0",
      "description": "What it does",
      "type":        "utility",
      "entrypoint":  "run.sh"
    }

Supported types: service, docker, utility, network, pentest-adapter.

---

## API

The REST API is documented at http://<server>:8080/docs (Swagger UI, auto-generated).
Authentication: all endpoints (except POST /api/auth/login) require the header:

    X-Onryo-Token: <token>

Obtain a token via:

    POST /api/auth/login  {"password": "your-password"}

WebSocket endpoints require the same token, passed as a query parameter
(browsers cannot set headers on a WebSocket handshake); the session cookie
is also accepted:

    ws://<server>:8080/ws/logs/<service-id>?token=<token>
    ws://<server>:8080/ws/docker/<container-id>/logs?token=<token>

---

## Security notes

  - All /api/* routes except POST /api/auth/login require a valid token
    (Bearer header, X-Onryo-Token header, or the httponly session cookie).
    WebSocket endpoints authenticate via the ?token= query param or cookie.
  - Authentication can be disabled for trusted local development by setting
    ONRYO_AUTH_ENABLED=0 (default is enabled). This turns OFF every check,
    REST and WebSocket — never do this on an untrusted network.
  - The admin password is stored as a salted PBKDF2-HMAC-SHA256 hash. Hashes
    from older installs (unsalted SHA-256) are upgraded automatically on the
    next successful login. Tune cost with ONRYO_PBKDF2_ROUNDS.
  - The session token is signed with ONRYO_SESSION_SECRET. install.sh generates a
    random per-install value in /etc/onryo/onryo.env (mode 0640, loaded by
    onryo-core). The built-in default is only a dev placeholder.
  - Onryo serves plain HTTP. The token/cookie protect against casual access
    but are sent in the clear, so on any untrusted network put Onryo behind a
    TLS-terminating reverse proxy (or an SSH tunnel/VPN). App-level auth over
    plain HTTP is not a substitute for HTTPS.

---

## Uninstall

    sudo bash uninstall.sh

Flags:
  --keep-config     Preserve /etc/onryo/
  --keep-logs       Preserve /var/log/onryo/
  --remove-docker   Also remove Docker itself (use with caution)

---

## Themes

Three themes ship out of the box: dark (default), light, high-contrast.
Toggle via the button in the top-right corner of the UI.
Theme preference is saved in localStorage.

---

## Development

    cd backend
    python -m venv .venv
    source .venv/bin/activate
    pip install -r requirements.txt
    ONRYO_FRONTEND=../frontend uvicorn api.app:app --reload --port 8080

The API docs live at http://localhost:8080/docs.

## Management AP (optional)

Network > **Management AP**. A second, **optional** access point used only to manage this server (web GUI and
SSH), for when you do not want to use the uplink. Give a second Wi-Fi adapter the **`mgmt`** role (Adapters &
Wi-Fi tab); without that role nothing runs. It starts with Onryo, independently of the uplink and of the OnryoAP.

- **Hidden by default** (SSID not broadcast; devices must be given the exact name + the WPA2 password). Hiding the
  name is not security by itself, the password is: it is generated randomly the first time.
- **No internet**: nothing is forwarded or NATed, no DNS service, no default router is handed out, IPv6 is dropped.
- **Host only**: its clients can reach DHCP, ping, the web GUI (port 8080) and SSH on this host, each switchable;
  everything else is dropped (own `ONRYO-MFWD/-MIN/-MOUT` firewall chains, applied before the radio starts; if the
  firewall cannot be applied the AP is not started). Clients are isolated from each other by default.
- **No VPN**: the VPN feature never applies to it (the GUI does not offer it and the helper refuses it).
- Own subnet (default `192.168.43.0/24`), units `onryo-mgmt-hostapd` / `onryo-mgmt-dnsmasq`, configs
  `/etc/onryo/mgmt-ap.json`, `hostapd-mgmt.conf`, `dnsmasq-mgmt.conf`.

Commands: `sudo onryo -status` (Management AP section), `sudo iptables -S ONRYO-MIN`,
`journalctl -u onryo-mgmt-hostapd -u onryo-mgmt-dnsmasq -b`.

## VPN (WireGuard)

Network > **VPN**. Optional and **off by default**; WireGuard only (`sudo apt install wireguard-tools`,
the installer tries it as an optional package).

- **Profiles**: paste or load a standard WireGuard `.conf`. Stored `0600` in `/etc/onryo/vpn/`, the
  private key is never sent back to the browser. `PreUp/PostUp/PreDown/PostDown` hooks are refused
  (they would run commands as root).
- **Uplink VPN**: pick a profile per adapter that has the `uplink` or `client` role. While that adapter
  carries the default route, the server's traffic (and anything it forwards) goes through the tunnel;
  an adapter set to "no VPN" connects directly. The tunnel follows the default route (checked every
  15 s). Policy routing like `wg-quick` (fwmark 51820, table 51820).
- **Access Point clients**: send the AP's clients through a profile of their own (`ip rule from <AP subnet>`,
  table 51821; the AP's dnsmasq sends its upstream DNS queries from the AP address so DNS takes the tunnel
  too). Only forwarded client traffic moves: the AP address, the web GUI and SSH are not routed through it.
  The profile must send all IPv4 (`AllowedIPs` includes `0.0.0.0/0`). Needs "Share internet" on.
- **Kill switch** (per tunnel, on by default): an `unreachable default` route in the tunnel's table, so a
  tunnel that is down or fails to start blocks that traffic instead of leaking it.
- **Never applied** to the pentest adapter or to the AP adapter as an uplink: the GUI does not offer it and
  the privileged helper refuses it.

Commands: `sudo onryo -status` (VPN section), `sudo wg show`, `ip rule`, `ip route show table 51820`
(uplink) / `table 51821` (AP clients).

## Pentest

Sidebar > **Pentest**. Switches the adapter with the `pentest` role into passive **monitor mode** and
strips every uplink function from it: no Wi-Fi connection, IP address, routes, DHCP, bridge port, IPv6
or NetworkManager profile, and nothing is transmitted. It never touches the main uplink or the Onryo
access point. Off by default; needs a Wi-Fi adapter whose driver supports monitor mode.

- Optional channel and width (0 = stay on the adapter's current channel).
- Channel hopping (off by default): while recording, the adapter steps through a channel list
  (default 1, 6, 11) every N seconds. Channels the adapter or regulatory domain refuses are skipped.
- Time limit: stop the recording automatically after N minutes (0 = never).
- Recording: tcpdump ring buffers in `/var/lib/onryo-captures` (download as .pcap for Wireshark).
  The ring size is capped, so a recording can never fill the disk.
- "Monitor mode off" returns the adapter to managed mode, idle. `onryo -status` shows the state;
  `onryo -stop` also releases the adapter.

Use it only on networks you own or are explicitly authorised to test.
