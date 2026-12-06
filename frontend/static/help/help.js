/* Onryo - Help page: commands for troubleshooting Onryo and its features.
 *
 * Static reference (no backend). Commands are run in a terminal on the Onryo server, not in the browser.
 * Keep in step with the "Command reference" section of the README.
 */

const HELP_SECTIONS = [
  {
    id: 'symptoms', title: 'Something is wrong - what do I run?',
    intro: 'Start with the first command of the matching problem. <code>sudo onryo -diag</code> collects most of what is needed in one report (saved under /var/log/onryo/) - send it along when asking for help.',
    groups: [
      { name: 'The web GUI does not load, or Onryo core will not start', cmds: [
        ['sudo onryo -status', 'Shows which services are up and what is wrong.'],
        ['sudo systemctl status onryo-core', 'State of the web GUI / API service.'],
        ['sudo journalctl -u onryo-core -n 80 --no-pager', 'The last 80 log lines of the core (the error is usually at the end).'],
        ['sudo ss -ltnp \'sport = :8080\'', 'Is anything listening on the GUI port 8080?'],
        ['sudo systemctl status onryo-scan', 'The scanner. If it fails, core can still start, but no services are listed.'],
        ['sudo onryo -restart', 'Stop everything and start it again.'],
      ]},
      { name: 'Access point is up, but devices get no IP address', cmds: [
        ['sudo onryo -status', 'The Access point section checks the AP address, bridge membership and the DHCP listener.'],
        ['ip -4 addr show dev <ap-adapter>', 'The AP adapter must hold the AP address (default 192.168.42.1). No address = no DHCP.'],
        ['ip link show master br0', 'Lists bridge members. The AP adapter must NOT be one of them.'],
        ['sudo ss -lunp \'sport = :67\'', 'dnsmasq must be listening for DHCP on UDP 67.'],
        ['sudo journalctl -u onryo-dnsmasq -b -o cat | tail -40', 'DHCPDISCOVER without DHCPOFFER = the offer is not leaving; no DISCOVER at all = requests never arrive.'],
        ['sudo onryo -diag', 'Full report incl. a DHCP section.'],
      ]},
      { name: 'Devices on the AP have no internet', cmds: [
        ['ip -4 route show default', 'The server needs an uplink (default route) for internet sharing.'],
        ['sysctl net.ipv4.ip_forward', 'Must be 1 while sharing is on.'],
        ['sudo iptables -t nat -S ONRYO-NAT', 'The internet-sharing (NAT) rule.'],
        ['sudo iptables -S ONRYO-FWD', 'The AP forwarding rules (also ONRYO-IN and ONRYO-OUT for client isolation).'],
        ['sudo onryo -diag', 'Full report incl. an internet-sharing section.'],
      ]},
      { name: 'onryo-netmgr failed, or onryo-dnsmasq / onryo-hostapd is inactive', cmds: [
        ['sudo systemctl status onryo-netmgr onryo-hostapd onryo-dnsmasq', 'State of the three network services.'],
        ['sudo journalctl -u onryo-netmgr -u onryo-hostapd -u onryo-dnsmasq -b --no-pager | tail -80', 'Their logs since boot.'],
        ['sudo tail -n 80 /var/log/onryo/netmgr.log', 'The network manager log.'],
        ['sudo onryo -diag', 'Names the likely cause (for example the adapter rejecting HT/VHT settings).'],
      ]},
      { name: 'A Wi-Fi adapter is not recognised / has no wlan interface', cmds: [
        ['onryo -drivers', 'Lists adapters and whether each has a working driver.'],
        ['sudo onryo -repair-drivers', 'Unblocks, loads, re-probes and installs firmware / drivers.'],
        ['lsusb', 'Is the adapter visible to the system at all?'],
        ['sudo dmesg | tail -40', 'Kernel messages about the adapter and its driver.'],
        ['rfkill list', 'Is a radio blocked (soft / hard)?'],
        ['iw dev', 'All wireless interfaces and their types.'],
      ]},
      { name: 'Pentest will not switch the adapter to monitor mode', cmds: [
        ['sudo onryo -status', 'The Pentest section: enabled? monitor mode on? recording?'],
        ['iw list | grep -A10 "Supported interface modes"', 'Does the adapter / driver support monitor mode? ("monitor" must be in the list.)'],
        ['iw dev', 'Shows the current type of each interface (managed / monitor).'],
        ['sudo dmesg | tail -40', 'Driver errors.'],
        ['iw reg get', 'Regulatory domain - a channel can be refused by it.'],
      ]},
      { name: 'MEGA sync is not working', cmds: [
        ['sudo systemctl status onryo-megacmd', 'The MEGAcmd server must be running.'],
        ['sudo journalctl -u onryo-megacmd -n 60 --no-pager', 'Its log.'],
        ['sudo -u onryo env HOME=/opt/onryo mega-whoami', 'Logged in? (MEGAcmd tool, run as the onryo user.)'],
        ['sudo -u onryo env HOME=/opt/onryo mega-sync', 'State of each sync.'],
      ]},
      { name: 'Services are missing from the Services page', cmds: [
        ['sudo systemctl start onryo-scan.service', 'Rescan now (same as the Rescan button).'],
        ['sudo systemctl status onryo-scan.service', 'Did the scan succeed?'],
        ['sudo tail -n 60 /var/log/onryo/scanner.log', 'The scanner log.'],
        ['systemctl list-timers onryo-scan.timer', 'When the next automatic scan runs.'],
      ]},
    ],
  },
  {
    id: 'onryo', title: 'The onryo command',
    intro: 'Controls Onryo itself. Every command also works as <code>--status</code> or plain <code>status</code>. Commands that need root re-run themselves through sudo.',
    groups: [{ name: '', cmds: [
      ['sudo onryo -status', 'Services, web GUI, network, uplink, AP, pentest and MEGA state. Exit code 0 = all fine, 1 = problem found.'],
      ['sudo onryo -start', 'Start everything: network setup, scanner, core, input guard, enabled plugin services.'],
      ['sudo onryo -stop', 'Stop everything, including the AP daemons and a running pentest recording.'],
      ['sudo onryo -restart', 'Stop, then start.'],
      ['sudo onryo -diag', 'Collect a report on why the AP / network setup fails; saved under /var/log/onryo/.'],
      ['onryo -drivers', 'List wireless adapters and whether each has a working driver (no root needed).'],
      ['sudo onryo -repair-drivers', 'Fix adapters that have no working driver.'],
      ['onryo -help', 'Short command list in the terminal.'],
    ]}],
  },
  {
    id: 'services', title: 'Services and logs',
    intro: 'Onryo units: <code>onryo-core</code> (web GUI / API, port 8080), <code>onryo-netmgr</code> (network setup), <code>onryo-hostapd</code> (access point), <code>onryo-dnsmasq</code> (AP DHCP/DNS), <code>onryo-scan</code> (+ <code>.timer</code>, scanner), <code>onryo-input-guard</code> (input lockout), <code>onryo-megacmd</code> (MEGA). <code>onryo-pentest-capture</code> and <code>onryo-pentest-hop</code> exist only while a recording / channel hopping runs.',
    groups: [{ name: '', cmds: [
      ['sudo systemctl status onryo-core', 'State of one service (replace the name for the others).'],
      ['sudo systemctl restart onryo-core', 'Restart only the web GUI / API.'],
      ['sudo systemctl status onryo-input-guard', 'The keyboard / mouse lockout service.'],
      ['sudo journalctl -u onryo-core -f', 'Follow a service log live (Ctrl+C to stop).'],
      ['sudo journalctl -u onryo-core -b --no-pager | tail -100', 'A service log since boot.'],
      ['sudo tail -f /var/log/onryo/netmgr.log', 'Network manager log (also scanner.log and install.log in /var/log/onryo/).'],
      ['ls -l /etc/onryo', 'Configuration files: ap-config.json, network-roles.json, hostapd-ap.conf, dnsmasq-ap.conf, pentest-uplink.json, ...'],
      ['systemctl list-units \'onryo-*\' --all', 'Every Onryo unit and its state.'],
    ]}],
  },
  {
    id: 'network', title: 'Network and access point',
    intro: 'Adapter roles, AP settings, bridging and the AP network are configured on the Network page.',
    groups: [{ name: '', cmds: [
      ['sudo onryo -diag', 'Full network / AP / DHCP / sharing report.'],
      ['ip -br addr', 'All interfaces with their addresses at a glance.'],
      ['ip -4 route show', 'Routing table (the default route is the uplink).'],
      ['nmcli device status', 'What NetworkManager manages (the AP and pentest adapters should be unmanaged).'],
      ['iw dev', 'Wireless interfaces, types, channels.'],
      ['sudo ss -lunp \'sport = :67\'', 'DHCP listener.'],
      ['ip link show master br0', 'Members of the bridge br0.'],
      ['sudo iptables -S ONRYO-FWD', 'AP forwarding rules (also ONRYO-IN, ONRYO-OUT).'],
      ['sudo iptables -t nat -S ONRYO-NAT', 'Internet-sharing rule.'],
      ['sudo journalctl -u onryo-dnsmasq -b -o cat', 'DHCP exchanges (DISCOVER / OFFER / REQUEST / ACK).'],
    ]}],
  },
  {
    id: 'drivers', title: 'Wireless drivers',
    intro: '<code>driver_setup.sh</code> is installed in /opt/onryo.',
    groups: [{ name: '', cmds: [
      ['onryo -drivers', 'What was found, per adapter, and what would be done.'],
      ['sudo onryo -repair-drivers', 'Repair adapters with no working driver.'],
      ['sudo /opt/onryo/driver_setup.sh --detect', 'Same detection, without changing anything.'],
      ['sudo /opt/onryo/driver_setup.sh --repair', 'Unblock, load, re-probe, firmware, DKMS as a last resort.'],
      ['sudo /opt/onryo/driver_setup.sh --repair --dkms', 'Prefer the out-of-tree DKMS drivers (88x2bu / 88XXau).'],
      ['sudo /opt/onryo/driver_setup.sh --repair --skip-88xxau', 'Skip a driver family (also --skip-88x2bu, --skip-mediatek, --skip-realtek).'],
      ['sudo /opt/onryo/driver_setup.sh --repair --no-auto-repair', 'Do not roll back / repair regressions automatically at the end.'],
      ['lsusb ; lsmod | grep -E "rtw|88|mt79|cfg80211"', 'USB devices and the loaded Wi-Fi driver modules.'],
    ]}],
  },
  {
    id: 'mgmt', title: 'Management AP',
    intro: 'Optional host-only access point (adapter role <code>mgmt</code>): hidden by default, no internet, no VPN. Units <code>onryo-mgmt-hostapd</code> and <code>onryo-mgmt-dnsmasq</code>; it is started by <code>onryo-netmgr</code> or from Network &gt; Management AP.',
    groups: [{ name: '', cmds: [
      ['sudo onryo -status', 'Management AP section: units, AP mode, hidden/broadcast, firewall rules, clients.'],
      ['sudo systemctl status onryo-mgmt-hostapd onryo-mgmt-dnsmasq', 'Is the radio / DHCP running?'],
      ['sudo journalctl -u onryo-mgmt-hostapd -u onryo-mgmt-dnsmasq -b --no-pager | tail -40', 'Why it did not start / DHCP exchanges.'],
      ['sudo iptables -S ONRYO-MIN', 'What its clients may reach on this host (DHCP, ping, GUI port, SSH). Everything else is dropped.'],
      ['sudo iptables -S ONRYO-MFWD', 'Forwarding is dropped both ways: no internet, no LAN.'],
      ['ip -4 addr show dev <mgmt-adapter>', 'The adapter must hold the management address (default 192.168.43.1).'],
      ['sudo cat /var/lib/misc/dnsmasq-mgmt.leases', 'Devices that received an address.'],
      ['sudo tail -n 30 /var/log/onryo/helper.log', 'Helper errors (role refused, iptables missing, AP mode unsupported).'],
    ]}],
  },
  {
    id: 'vpn', title: 'VPN (WireGuard)',
    intro: 'Network &gt; VPN. Tunnels <code>onryo-vpn0</code> (uplink) and <code>onryo-vpn1</code> (AP clients) exist only while enabled. Routing tables: 51820 = uplink, 51821 = AP clients.',
    groups: [{ name: '', cmds: [
      ['sudo onryo -status', 'VPN section: which profile is up on the uplink / for the AP clients.'],
      ['sudo wg show', 'Handshake time and transfer counters (no handshake = wrong keys/endpoint or the server is unreachable).'],
      ['ip rule', 'Policy rules: pref 95/96 = uplink VPN, pref 85/90 = AP clients VPN.'],
      ['ip route show table 51820', 'Uplink tunnel routes (an "unreachable default" line is the kill switch).'],
      ['ip route show table 51821', 'AP clients tunnel routes.'],
      ['sudo apt install wireguard-tools', 'The wg command is missing.'],
      ['sudo tail -n 30 /var/log/onryo/helper.log', 'Why a tunnel did not come up (bad profile, no wireguard module, ...).'],
      ['curl -s https://ifconfig.me ; echo', 'Your public address as the server sees it (should be the VPN\'s when the uplink VPN is on).'],
    ]}],
  },
  {
    id: 'pentest', title: 'Pentest',
    intro: 'Controlled from the Pentest page. Monitor mode strips every uplink function from the adapter; recordings are .pcap files you can open in Wireshark.',
    groups: [{ name: '', cmds: [
      ['sudo onryo -status', 'Pentest section: monitor mode and recording state.'],
      ['sudo systemctl status onryo-pentest-capture', 'A recording is running (tcpdump).'],
      ['sudo systemctl status onryo-pentest-hop', 'Channel hopping is running.'],
      ['ls -lh /var/lib/onryo-captures', 'The recordings.'],
      ['sudo tcpdump -nn -r /var/lib/onryo-captures/<file>.pcap | head', 'Look into a recording from the terminal.'],
      ['iw dev', 'Is the adapter in "type monitor"?'],
      ['iw list | grep -A10 "Supported interface modes"', 'Does the driver support monitor mode?'],
    ]}],
  },
  {
    id: 'mega', title: 'MEGA sync',
    intro: 'Set up on the Services page > MEGA tab. The <code>mega-*</code> tools come from MEGAcmd itself.',
    groups: [{ name: '', cmds: [
      ['sudo systemctl status onryo-megacmd', 'The MEGAcmd server.'],
      ['sudo journalctl -u onryo-megacmd -n 60 --no-pager', 'Its log.'],
      ['sudo -u onryo env HOME=/opt/onryo mega-whoami', 'Who is logged in.'],
      ['sudo -u onryo env HOME=/opt/onryo mega-sync', 'List the syncs and their state.'],
    ]}],
  },
  {
    id: 'docker', title: 'Docker',
    intro: 'Containers are managed on the Docker page.',
    groups: [{ name: '', cmds: [
      ['sudo systemctl status docker', 'Is the Docker engine running?'],
      ['sudo docker ps -a', 'All containers and their state.'],
      ['sudo docker logs --tail 80 <container>', 'The last log lines of a container.'],
      ['sudo docker stats --no-stream', 'CPU / memory use per container.'],
    ]}],
  },
  {
    id: 'install', title: 'Install, update, uninstall',
    intro: 'Run from the Onryo folder you downloaded.',
    groups: [{ name: '', cmds: [
      ['sudo bash install.sh', 'Interactive install (also used to update).'],
      ['sudo bash install.sh --non-interactive --config preseed.json', 'Unattended install; answers come from preseed.json.'],
      ['sudo tail -n 60 /var/log/onryo/install.log', 'What the installer did / where it failed.'],
      ['sudo bash uninstall.sh', 'Uninstall. Flags: --keep-config, --keep-logs, --remove-docker.'],
    ]}],
  },
];

function helpEsc(t) {
  return String(t ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

// navigator.clipboard only exists on https/localhost; Onryo is usually plain http on a LAN address.
function helpCopy(btn) {
  const text = btn.dataset.cmd;
  const label = btn.dataset.label || 'Copy';
  const done = ok => { btn.textContent = ok ? 'Copied' : 'Copy failed'; setTimeout(() => { btn.textContent = label; }, 1400); };
  const legacy = () => {
    const ta = document.createElement('textarea');
    ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta); ta.select();
    let ok = false;
    try { ok = document.execCommand('copy'); } catch (_) {}
    ta.remove();
    return ok;
  };
  if (navigator.clipboard && window.isSecureContext) {
    navigator.clipboard.writeText(text).then(() => done(true), () => done(legacy()));
  } else {
    done(legacy());
  }
}

function helpSectionHtml(sec) {
  const groups = sec.groups.map(g => `
    <div class="help-group">
      ${g.name ? `<h3 class="help-group-title">${helpEsc(g.name)}</h3>` : ''}
      ${g.cmds.map(([cmd, desc]) => `
        <div class="help-cmd" data-search="${helpEsc((cmd + ' ' + desc + ' ' + g.name + ' ' + sec.title).toLowerCase())}">
          <div class="help-cmd-line"><code>${helpEsc(cmd)}</code>
            <button class="btn btn-ghost help-copy" data-cmd="${helpEsc(cmd)}" onclick="helpCopy(this)" title="Copy to clipboard">Copy</button></div>
          <div class="help-cmd-desc">${helpEsc(desc)}</div>
        </div>`).join('')}
    </div>`).join('');
  return `<section class="help-section" id="help-${sec.id}">
    <div class="section-heading">${helpEsc(sec.title)}</div>
    ${sec.intro ? `<p class="help-intro">${sec.intro}</p>` : ''}
    ${groups}
  </section>`;
}

function helpFilter(q) {
  q = (q || '').trim().toLowerCase();
  let shown = 0;
  document.querySelectorAll('#page-help .help-cmd').forEach(el => {
    const hit = !q || el.dataset.search.includes(q);
    el.style.display = hit ? '' : 'none';
    if (hit) shown++;
  });
  document.querySelectorAll('#page-help .help-group').forEach(g => {
    g.style.display = [...g.querySelectorAll('.help-cmd')].some(c => c.style.display !== 'none') ? '' : 'none';
  });
  document.querySelectorAll('#page-help .help-section').forEach(s => {
    s.style.display = [...s.querySelectorAll('.help-cmd')].some(c => c.style.display !== 'none') ? '' : 'none';
  });
  const none = document.getElementById('help-none');
  if (none) none.style.display = shown ? 'none' : '';
}

function renderHelpPage() {
  const page = document.getElementById('page-help');
  if (!page) return;
  page.innerHTML = `
    <div class="page-header"><h1 class="page-title">Help</h1></div>
    <p class="help-intro">Commands for troubleshooting Onryo and its features. Run them in a terminal <strong>on the Onryo server</strong> (SSH or a local console), not in the browser.
      <code>&lt;like-this&gt;</code> marks something you replace with your own value, for example the name of your AP adapter.</p>
    <input id="help-search" class="form-input" type="search" placeholder="Search commands, e.g. dhcp, monitor, mega, logs..." oninput="helpFilter(this.value)" style="max-width:34rem;margin:.5rem 0 1rem" />
    <div class="help-toc">${HELP_SECTIONS.map(s => `<a href="#help" onclick="document.getElementById('help-${s.id}').scrollIntoView({behavior:'smooth'});return false">${helpEsc(s.title)}</a>`).join('')}</div>
    ${HELP_SECTIONS.map(helpSectionHtml).join('')}
    <p id="help-none" class="help-intro" style="display:none">No command matches your search.</p>`;
}
