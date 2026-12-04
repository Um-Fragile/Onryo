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

## **Manage instance with the following commands:** 
sudo onryo -start/stop\
sudo onryo -status or --status or status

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
