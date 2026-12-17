# host-net — persistent host wireless configuration (T5)

Host-side persistence for the Wi-Fi configured by the installer stage
(`installer/wifi`, T4). Runs **after** `extract_data()` in the installer
environment and writes everything the installed Proxmox VE host needs to
reconnect to Wi-Fi on every boot.

## Components

| Path | Installed to | Purpose |
|---|---|---|
| `bin/pwe-host-net-apply.sh` | `/usr/share/proxmox-wifi/bin/` (installer env only) | Writes all persistent config into `--target-root` |
| `bin/pwe-host-net-firstboot.sh` | `/usr/local/sbin/proxmox-wifi-firstboot` (symlink) | Boot-time verification; logs to journal, writes `/run/proxmox-wifi/host-status.env` |
| `bin/pwe-host-net-repair.sh` | `/usr/local/sbin/proxmox-wifi-repair` (symlink) | Runtime status/reconnect/recovery tool |
| `lib/pwe-hostnet-common.sh` | `/usr/local/lib/proxmox-wifi/lib/` | Validation, rendering, host.env writer |
| `templates/interfaces-wifi.tpl` | `/usr/local/lib/proxmox-wifi/templates/` | ifupdown2 drop-in template |
| `templates/proxmox-wifi-verify.service` | `/etc/systemd/system/` | oneshot unit running firstboot after `networking.service` |
| `templates/dhclient-exit-proxmox-wifi.sh` | `/etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi` | Optional DHCP→resolv.conf bridge (inert unless marker exists) |

## What gets written into the target

1. **`/etc/systemd/network/10-proxmox-wifi.link`** — pins the wireless MAC
   to a stable name (`wlan0`, or `wlanN` if taken). The `wl` driver names
   interfaces `wlx<mac>`; this `.link` file renames it, using the same
   mechanism Proxmox uses for NIC pinning. All other config refers to the
   canonical name.

2. **Role detection** — two cases:

   - **Wi-Fi is the management interface** (user picked it on the ipconf
     page): the generated `iface <kernel-name> inet static` stanza in
     `/etc/network/interfaces` is rewritten in place — device renamed to
     `wlan0` and the ifupdown2 wireless options (`wireless-mode managed`,
     `wpa-driver nl80211`, `wpa-key-mgmt`, `wpa-proto RSN`, `wpa-pairwise
     CCMP`, `wpa-group CCMP`, `wpa-scan-ssid 1`, `wpa-psk "<hash>",
     `wpa-ssid`) appended inside the stanza. Addressing stays exactly as
     ipconf generated it (static — same rule as Ethernet installs).
   - **Wi-Fi is an additional uplink** (Ethernet is mgmt): the dead
     `iface <kernel-name> inet manual` line the installer emitted is
     removed and `/etc/network/interfaces.d/zz-proxmox-wifi` (mode 600) is
     written with `auto wlan0` + `inet dhcp` or `inet static` + the same
     wpa options. This file is picked up by the
     `source /etc/network/interfaces.d/*` line in the generated
     `/etc/network/interfaces`.

3. **`/etc/pve-wifi/host.env`** (mode 644, non-secret) — metadata for the
   firstboot verifier, the repair tool, and the guest-networking (T6) NAT
   setup: role, canonical/kernel names, MAC, SSID, method, IP/prefix,
   gateway, DNS, open flag. **Never contains the PSK.**

4. **`/etc/pve-wifi/dns-from-dhcp`** — only with `--dhcp-dns`; enables the
   dhclient hook to manage `/etc/resolv.conf` (see DNS below).

5. **Runtime payload** — `/usr/local/lib/proxmox-wifi/{bin,lib,templates}`
   plus `/usr/local/sbin/proxmox-wifi-{firstboot,repair}` symlinks,
   `/etc/systemd/system/proxmox-wifi-verify.service` (+ wants symlink),
   and the dhclient hook.

## Configuration format

PSK storage: `wpa-psk` always prefers the 64-hex PSK hash produced by
`wpa_passphrase` (installed by the `wpasupplicant` target package). If
`wpa_passphrase` is unavailable, the plaintext passphrase is written —
acceptable because both config files are mode 600, but the hash is
preferred. Open networks get `wpa-key-mgmt NONE` and no `wpa-psk`.

`host.env` uses shell-quoted `KEY=value` pairs (`%q`), safe to `source`.

## DHCP vs static

- **Management role**: always static, because the Proxmox installer ipconf
  page only offers static addressing (same constraint as Ethernet
  installs). The Wi-Fi stage's own DHCP/static choice configures the
  *installer-time* connection; persistence follows ipconf.
- **Uplink role**: honors the Wi-Fi stage result — `inet dhcp` or
  `inet static` with `address`/`gateway` from the result.

## DNS handling

- PVE writes a **static** `/etc/resolv.conf` at install time and ships no
  resolvconf/rdnssd on the target, so ifupdown2 `dns-nameservers` options
  do **not** work. Consequences:
  - Mgmt role: DNS comes from the ipconf page — already correct.
  - Uplink role static: `dns` is recorded in `host.env` for T6/NAT use;
    host resolution stays on the mgmt interface's DNS.
  - Uplink role DHCP: run `pwe-host-net-apply.sh --dhcp-dns` to install the
    opt-in marker. The dhclient exit hook then writes
    `/etc/resolv.conf` from the lease (first lease backs up the static
    file to `/etc/resolv.conf.pve-static`). Remove
    `/etc/pve-wifi/dns-from-dhcp` to opt out.

## Failure recovery

- `proxmox-wifi-verify.service` runs `proxmox-wifi-firstboot` after
  `networking.service`: waits for an IPv4 address, pings the gateway when
  known, checks the default route for the mgmt role, writes
  `/run/proxmox-wifi/host-status.env`, and logs to the journal
  (`journalctl -t proxmox-wifi`). It never blocks or fails the boot.
- `proxmox-wifi-repair status|reconnect|up|down|dns-refresh|ethernet`
  is the console recovery tool. `ethernet` prints the fallback procedure.
- Ethernet fallback is inherent: the mgmt Ethernet stanza is untouched;
  Wi-Fi is additive. If Wi-Fi was mgmt, plug in Ethernet and edit
  `/etc/network/interfaces` (see `proxmox-wifi-repair ethernet`).

## Survviving updates

All files live under `/etc`, `/etc/systemd`, `/etc/dhcp`, and
`/usr/local/{sbin,lib}` — paths PVE package updates do not manage.
`/etc/network/interfaces` is only regenerated by the installer or the
PVE network API (which preserves `source interfaces.d/*`); API edits to
the mgmt interface do not touch the Wi-Fi stanza/drop-in.

Caveat inherited from T3: a **kernel update** orphans the out-of-tree
`wl.ko`; rebuild/reinstall `pve-broadcom-sta-wl` for the new kernel
(`drivers/broadcom-wl/build-wl.sh`).

## Installer integration (T7)

1. Install `installer/wifi` to `/usr/share/proxmox-wifi` (T4 layout).
2. Install `host-net` next to it: `/usr/share/proxmox-wifi/{bin,lib,templates}`
   — i.e. copy `host-net/*` into the same `/usr/share/proxmox-wifi` tree
   (`bin/pwe-host-net-apply.sh`, `lib/pwe-hostnet-common.sh`,
   `templates/*`). The apply script resolves its lib relative to its own
   location, so keep `bin/`+`lib/`+`templates/` together.
3. Apply `patches/proxinstall-hostnet-hook.patch` to `usr/bin/proxinstall`
   in `pve-installer.squashfs` (runs apply after `extract_data()`).
4. Add `wpasupplicant` (+ `iw`/`wireless-tools`, `rfkill` for the
   installer env) `.deb`s to `/proxmox/packages` so `dpkg` installs them
   on the target. Apply warns if `wpasupplicant` is missing from the
   target dpkg status.
5. TUI/auto installers do not run the proxinstall hook — Wi-Fi persistence
   there requires an equivalent post-extract step (documented limitation,
   same as T4).

## Known limitations

- Interface name pinning of the Wi-Fi NIC in ipconf Advanced Options is
  unsupported: apply matches the kernel name (`wlx<mac>`/`wlan0`) in the
  generated stanza. Do not pin the wireless interface.
- WPA2-PSK only; no WPA3/enterprise. IPv4 only.
- `wpa-driver nl80211` is emitted; if the `wl` build requires the legacy
  wext backend, change one line in the generated stanza/drop-in.
- If the AP is unreachable at boot, `ifup wlan0` can add boot delay;
  Ethernet mgmt is unaffected. Tune via interfaces options if needed.
- Bond/VLAN management configs are not expected to include the Wi-Fi NIC.
