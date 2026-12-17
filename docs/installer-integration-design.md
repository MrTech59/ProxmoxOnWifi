# Installer Integration Design — Wi-Fi for Proxmox Wi-Fi Edition

**Date:** 2026-11-26 · Based on direct inspection of `proxmox-ve_9.3-1.iso`

## 1. How the stock installer works (verified)

### Boot chain

1. GRUB → kernel `linux26` (7.0.14-30-pve) + `initrd.img` → switch_root into `pve-installer.squashfs`.
2. `usr/sbin/unconfigured.sh` (PID 1 of live env): mounts proc/sys/dev, starts udev, runs `dhclient` on **all** carrier-up links (10 s timeout), optional `proxmox-vlan=<id>` creates tagged VLAN links first, optional IPv6 RS, then `proxmox-low-level-installer dump-env`.
3. Installer front-end selected by kernel cmdline: default GUI (`xinit` → `proxinstall`, Gtk3+WebKit2), `proxtui` → `proxmox-tui-installer`, `proxauto` → `proxmox-auto-installer` + `proxmox-fetch-answer`.

### Environment discovery

- `dump-env` writes `iso-info.json` + a run-env cache built by `Proxmox::Install::RunEnv::query_installation_environment()`.
- `dump-udev` (auto-install path) writes `run-env-udev.json` with `disks` and `nics` from `Proxmox::Sys::Net::udevadm_netdev_details()`.
- `query_netdevs()` uses `ip -details -json address show`; "pinnable/physical" = `link_type == ether` and no `linkinfo.info_kind`, minus VFs. **A `wlan*` interface satisfies this test** — it will appear in NIC lists once it exists, but nothing can associate it today.

### UI flow (GUI `proxinstall`)

`intro → hdsel (target disk) → country → password → ipconf → ack → extract/reboot`

- `ipconf` offers **static** management config only: IP/CIDR, gateway, DNS — prefilled from the live DHCP/RA state of the selected interface.
- Bond and VLAN options for the management interface were added in 9.3 (`network_bonding_enabled`, `network_vlan_enabled` GTK state).
- Final step generates `/etc/network/interfaces` (ifupdown2) via `generate_ifupdown2_config()` and installs the 554-deb package set + `pve-base.squashfs` into `/target`.

### Dead wireless hook

`unconfigured.sh::handle_wireless()` scans `/sys/class/net/*/wireless` and would start `/usr/libexec/iwd` — but (a) it only runs under `proxdebug`, and (b) `iwd`/`iwctl` are **absent** from the squashfs. Treat as a stub to build on, not a feature.

## 2. Gap analysis

| Capability needed | Stock state |
|---|---|
| `wl.ko` for BCM4360 | Absent (no driver, no headers to build one in-env) |
| Kernel headers for DKMS | Absent (`proxmox-headers-*` not on ISO) |
| Supplicant (iwd/wpa_supplicant) | Absent |
| `iw`, `rfkill`, `wireless-tools` | Absent |
| Wi-Fi scan/connect UI | Absent in GUI, TUI, auto-installer |
| ifupdown2 wireless stanza output | Absent (`generate_ifupdown2_config` is L2-only) |
| Persistence plumbing | Present: target gets ifupdown2 + ISC DHCP; `/etc/network/interfaces` is ours to extend |

## 3. Proposed architecture (two phases)

### Phase A — install-time Wi-Fi (ISO modification, required for Wi-Fi-only installs)

Modify the installer squashfs (rebuild with `mksquashfs`; keep a hash manifest of changes):

1. **Packages to add** (from Debian trixie + PVE repos, all redistributable except noted):
   - `proxmox-headers-7.0.14-30` (or matching series) — *enables in-env DKMS build*
   - `dkms`, toolchain bits needed (`gcc`, `make`, `bc`, headers already cover kernel side)
   - `broadcom-sta-dkms` **or** a prebuilt-for-this-kernel `wl.ko` + `depmod` — *licensing decision required; see risk register*
   - `iwd` (preferred: modern, D-Bus API, already referenced by `handle_wireless`) **or** `wpa_supplicant` + `iw` + `rfkill`
2. **Boot script**: extend `unconfigured.sh` — after udev settle, if a wireless phy exists: `modprobe wl` (or `brcmfmac` for future chipsets), start `iwd`, run `iwctl station wlan0 scan`/`connect`. Gate behind kernel cmdline `proxmox-wifi` or auto-detect; keep wired path untouched.
3. **GUI**: new step or extension of `ipconf` — SSID picker (from `iwctl station scan get-networks`), PSK entry (masked), hidden-SSID option. Persist choice into the same run-env config object (`Config.pm`) so `generate_ifupdown2_config()` can emit:
   ```
   auto wlx<mac>
   iface wlx<mac> inet dhcp
       wpa-ssid <ssid>
       wpa-psk <psk-or-hash>
   ```
   (ifupdown2 supports `wpa-*` via the wpasupplicant hook; if iwd is chosen instead, write `/var/lib/iwd/<ssid>.psk` into the target — iwd roaming is then automatic.)
4. **TUI/auto-installer**: mirror the same fields in `proxmox-tui-installer` prompts and the auto-install answer-file schema (`network.wifi` section: `ssid`, `psk`, `hidden`).
5. **Post-install hook**: ensure `broadcom-sta-dkms`, `wpasupplicant`/`iwd`, `non-free` component, and `proxmox-default-headers` are installed on the target (via package list in `Install.pm` or a `proxmox-post-install` hook script), so the first real boot has Wi-Fi.

### Phase B — installed-system Wi-Fi (works today, no ISO change)

For users who install with Ethernet then move to Wi-Fi, or for the recommended first milestone:

```bash
# on installed PVE 9.3 node
# 1. enable non-free
echo 'non-free' >> /etc/apt/sources.list.d/debian.sources   # add to Components lines
apt update
# 2. headers + driver + supplicant
apt install proxmox-default-headers dkms build-essential dwarves \
            broadcom-sta-dkms wpasupplicant iw wireless-tools rfkill
# 3. verify
dkms status        # wl must show "installed" for running kernel
modprobe wl && iw dev
# 4. persistent config (chmod 600!)
$EDITOR /etc/network/interfaces
#   auto wlx<mac>
#   iface wlx<mac> inet dhcp
#       wpa-ssid "MySSID"
#       wpa-psk "plaintext-or-64hex-hash"
ifreload -a
```

Kernel upgrades: DKMS auto-rebuilds; **only** works while the packaged `wl` builds on the new kernel — this is the project's central fragility (see risk register).

### Field-validated recipe (community guide, corrected)

A Wi-Fi-on-PVE guide used successfully on a production node (proxmox host, Ethernet unplugged, GUI reachable over Wi-Fi) was reviewed and corrected for this project. Its architecture — supplicant-managed station + ifupdown2 static config + separate NAT bridge for guests — matches §Phase B and `networking-design.md`. Corrections applied below; use this as the reference post-install procedure.

**Corrections to the original guide:**

- The guide omitted the driver entirely — on Macmini7,1 `broadcom-sta-dkms` + `proxmox-default-headers` must be installed **first** (Phase B steps above); without `wl` no `wlx*`/`wlp*` interface ever appears.
- `ssid="*Home*"` in `wpa_supplicant.conf` was a literal-string bug — SSIDs are exact matches; remove the asterisks.
- Drop the custom `wpa_supplicant@.service` unit: Debian's `wpasupplicant` package already provides ifupdown hooks — `wpa-ssid`/`wpa-psk` in the `interfaces` stanza start the supplicant automatically. Two supplicants on one interface conflict.
- `dns-nameservers` needs `resolvconf`/`openresolv`, absent on stock PVE — set `/etc/resolv.conf` directly instead.
- Replace `post-up echo 1 > /proc/sys/net/ipv4/ip_forward` with `sysctl -w net.ipv4.ip_forward=1` (or a `/etc/sysctl.d/` drop-in).
- Do not combine the raw-bridge iptables MASQUERADE with an SDN zone/SNAT for the same subnet — that double-NATs. For a single Wi-Fi node use the bridge + masquerade only; SDN is optional complexity.
- Add `key_mgmt=WPA-PSK` (and `scan_ssid=1` for hidden networks) to the supplicant config if using a standalone `wpa_supplicant.conf`; WPA3-only/802.1X networks need explicit `key_mgmt` lines.
- Interface name will be `wlx<mac>` on this target (predictable MAC naming), not `wlp3s0` — confirm with `ip link`.

**Validated configuration shape (static IP variant of the guide):**

```
# /etc/network/interfaces
auto lo
iface lo inet loopback

auto wlx<mac>
iface wlx<mac> inet static
    address 192.168.1.247/24
    gateway 192.168.1.1
    # dns handled via /etc/resolv.conf — dns-nameservers requires resolvconf
    wpa-ssid "Home"
    wpa-psk "YOUR_WIFI_PASSWORD"

auto eno1
iface eno1 inet manual

auto vmbr0
iface vmbr0 inet static
    address 192.168.1.252/24
    bridge-ports eno1
    bridge-stp off
    bridge-fd 0

auto vnet1
iface vnet1 inet static
    address 192.168.3.1/24
    bridge-ports none
    bridge-stp off
    bridge-fd 0
    post-up   sysctl -w net.ipv4.ip_forward=1
    post-up   iptables -t nat -A POSTROUTING -s 192.168.3.0/24 -o wlx<mac> -j MASQUERADE
    post-down iptables -t nat -D POSTROUTING -s 192.168.3.0/24 -o wlx<mac> -j MASQUERADE
```

Notes: keep the **only** default gateway on the Wi-Fi iface; `vmbr0`/`eno1` manual is correct when Ethernet may be unplugged. `chmod 600 /etc/network/interfaces` (contains PSK). Prefer nftables masquerade on PVE 9 if `iptables` is not wanted. Verify with `wpa_cli -i wlx<mac> status` → `wpa_state=COMPLETED`, `ip route` → single `default via <gw> dev wlx<mac>`, then the unplug-Ethernet retest.

## 4. Credential security

- PSK must never appear in logs, ISO manifests, answer files committed to git, or the audit script output. Use masked GTK entries; write target config with `0600`.
- `proxmox-fetch-answer` already fetches the auto-install answer file over HTTPS with cert-fingerprint pinning — Wi-Fi credentials for auto-install should ride that channel, not kernel cmdline or DHCP options.
- `iwd` stores PSKs in `/var/lib/iwd/*.psk` (0600) — acceptable; `wpa_supplicant` via ifupdown keeps PSK in `/etc/network/interfaces` (must chmod 600).
- Hidden SSIDs: support `wpa-scan-ssid 1` / iwd hidden-network flag.

## 5. Testing plan

1. G1 gate: build `wl` on a PVE 9.3 install (or hardware) — **before** any ISO work.
2. Live-env smoke test: boot modified ISO on the Mac mini with Ethernet **disconnected**; verify scan→connect→DHCP→`dump-env` sees the wlan NIC.
3. Install with Wi-Fi-only; verify first boot brings `wlx*` up via ifupdown2 and `https://<ip>:8006` answers.
4. Upgrade kernel (`proxmox-kernel-7.3` or next 7.0 point release); verify DKMS rebuild + reconnect.
5. Ethernet fallback: re-run install/boot with cable — confirm no regression.

## 6. What we are NOT doing

- No ISO modification yet (per task restrictions).
- No claim that Wi-Fi can serve as a bridge for guests — see `networking-design.md`.
- No prebuilt proprietary blobs in the repo or ISO without legal sign-off.
