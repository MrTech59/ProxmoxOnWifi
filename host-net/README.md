# host-net — persistent host Wi-Fi networking (T6 / Milestone 5)

Host-side persistence for the Wi-Fi connection selected in the installer
stage (`installer/wifi`, T5). Invoked automatically during
`Proxmox::Install::extract_data()` through the T4 target hook
(`pwe-wifi-payload-apply.sh`) when a successful Wi-Fi result exists in
`/run/proxmox-wifi`; an Ethernet-only (or Ethernet-fallback) install has no
result and the hook leaves networking untouched.

Authoritative design, templates, service ordering and verification:
[`docs/wifi-host-networking.md`](../docs/wifi-host-networking.md).

## Components

| Path | Live installer path | Installed target path | Purpose |
|---|---|---|---|
| `bin/pwe-host-net-apply.sh` | `/usr/share/proxmox-wifi/host-net/bin/` | (live only; run manually against `/`) | Validates `result.env`/`psk` and writes all persistent config into `--target-root` |
| `bin/pwe-host-net-recover.sh` | same | `/usr/local/sbin/proxmox-wifi-recover` (symlink) | Bounded boot retry for failed association/DHCP; writes `/run/proxmox-wifi/recover-status.env` |
| `bin/pwe-host-net-firstboot.sh` | same | `/usr/local/sbin/proxmox-wifi-firstboot` (symlink) | Post-recovery verification; writes `/run/proxmox-wifi/host-status.env`; never fails boot |
| `bin/pwe-host-net-repair.sh` | same | `/usr/local/sbin/proxmox-wifi-repair` (symlink) | Console status/reconnect/down/dns-refresh/ethernet recovery tool |
| `lib/pwe-hostnet-common.sh` | `/usr/share/proxmox-wifi/host-net/lib/` | `/usr/local/lib/proxmox-wifi/lib/` | Validation, DNS normalization, `.link`/pin helpers, drop-in/host.env/resolv.conf writers |
| `lib/pwe-hostnet-interfaces.pl` | same | `/usr/local/lib/proxmox-wifi/lib/` | Detects the Wi-Fi role and rewrites only Wi-Fi/bridge stanzas in `/etc/network/interfaces` |
| `templates/interfaces-wifi.tpl` | `/usr/share/proxmox-wifi/host-net/templates/` | `/usr/local/lib/proxmox-wifi/templates/` | ifupdown2 + wpasupplicant Wi-Fi stanza |
| `templates/proxmox-wifi-recover.service` | same | `/etc/systemd/system/` (+ wants link) | oneshot retry unit, `After=networking.service`, `Before=proxmox-wifi-verify.service` |
| `templates/proxmox-wifi-verify.service` | same | `/etc/systemd/system/` (+ wants link) | oneshot verifier, `After=networking.service proxmox-wifi-recover.service` |
| `templates/dhclient-exit-proxmox-wifi.sh` | `/usr/share/proxmox-wifi/host-net/templates/` | `/etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi` (DHCP method) | POSIX-sh dhclient hook: management DHCP DNS, uplink backup restoration and route metric demotion |
| `README.md` | `/usr/share/proxmox-wifi/host-net/README.md` | `/usr/local/lib/proxmox-wifi/README-host-net.md` | Target-side manual recovery reference |

Live injection: `iso/inject-hostnet-live.sh <installer-root>`, called by
`iso/inject-wifi-live.sh` after the T4 payload and T5 installer stage. The
target hook is not patched again: `iso/payload/pwe-wifi-payload-apply.sh`
(the T4 `Install.pm` hook target) delegates to
`/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh --target-root
<targetdir> --state-dir /run/proxmox-wifi` when `result.env` exists, then to
`/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh --target-root
<targetdir> --dhcp` (T7; `--guestnet-no-dhcp` selects static-only; both hooks
are preflighted before any network write).

## What gets written into the target

1. **`/etc/network/interfaces.d/zz-proxmox-wifi`** (mode **0600**): the
   complete Wi-Fi stanza (`auto wlan0` / `iface wlan0 inet static|dhcp`,
   address/gateway, `wpa-*` options including the 64-hex `wpa-psk` hash).
   Both roles use this drop-in; `/etc/network/interfaces` never contains
   credentials.

2. **`/etc/network/interfaces`** (mode preserved, stock 0644): the
   interface rewrite helper removes only the stock Wi-Fi stub and, for a
   Wi-Fi management install, the invalid stock `vmbr0` stanza bridging the
   Wi-Fi NIC. Loopback, Ethernet stanzas, `vmbr0` over Ethernet, comments and
   `source /etc/network/interfaces.d/*` are preserved. Unsupported layouts
   (Wi-Fi in a mixed bridge, bond member, VLAN on Wi-Fi) fail closed.

3. **Stable interface naming**: `/etc/systemd/network/10-proxmox-wifi.link`
   (mode 0644, `MACAddress=...`, `Type=wlan`, `Name=wlan0`). `Type=wlan`
   matches wireless netdevs (`DEVTYPE=wlan`); `Type=ether` never would. If
   the installer already wrote a PVE pin (`/usr/local/lib/systemd/network/50-pmx-*.link`
   for the same MAC), that name is adopted and no conflicting link file is
   created. Proxmox 9.3 writes those stock pins with `Type=ether` for every
   NIC, so when the adopted pin has `Type=ether`, only that line in `[Match]`
   is corrected to `Type=wlan` (mode, MAC, Name and comments preserved;
   idempotent). `Type=wlan`/no-`Type=` stock pins are left untouched; any
   other `Type=` value fails closed.

4. **`/etc/pve-wifi/host.env`** (mode 0644, non-secret): role
   (`mngmt`/`uplink`), canonical/kernel name, MAC, SSID, method, IP/prefix,
   gateway, normalized DNS list, open flag, pin source and DHCP-DNS flag.
   Never contains the PSK or its hash. Deterministic (no timestamp).

5. **DNS**:
   - Wi-Fi management: `/etc/resolv.conf` is written from the selected Wi-Fi
     DNS list (preserving the installer's `search` line), with the original
     saved once as `/etc/resolv.conf.pve-static`. DHCP management enables
     `/etc/pve-wifi/dns-from-dhcp`; the dhclient hook follows lease DNS.
   - Auxiliary uplink (Ethernet management): `/etc/resolv.conf` stays the
     Ethernet one. For DHCP, the hook restores it from
     `/etc/resolv.conf.pve-static` after `dhclient-script` rewrites it, and
     demotes the Wi-Fi default route to metric 100. Static uplink stanzas use
     `metric 100` directly. `--dhcp-dns` opts an uplink into lease DNS.
   - Uplink link-down failover: `/etc/sysctl.d/90-pve-wifi-uplink-route.conf`
     sets `net.ipv4.conf.all.ignore_routes_with_linkdown = 1`. When the
     Ethernet cable is unplugged, its stale metric-0 default route is ignored
     and the Wi-Fi metric-100 route carries traffic (host and NATed guests);
     Ethernet becomes preferred again as soon as its link is up. Applied
     immediately when the apply runs against a live root (`--target-root /`).

6. **Boot units** (enabled for `multi-user.target`):
   `proxmox-wifi-recover.service` then `proxmox-wifi-verify.service`.
   Ordering: `networking.service` → `proxmox-wifi-recover.service` →
   `proxmox-wifi-verify.service` → `proxmox-wifi-guestnat.service` →
   `proxmox-wifi-guestdhcp.service` (T7, dedicated dnsmasq, condition-skipped
   without `/usr/sbin/dnsmasq`). The T6 verify unit keeps the name
   `proxmox-wifi-verify.service`; T7 NAT orders `After=network-online.target
   networking.service proxmox-wifi-verify.service`. Both T6 units use
   `SuccessExitStatus=0 1 2` so a failed Wi-Fi link never fails boot or
   blocks Ethernet management networking.

7. **Runtime tools/payload** under `/usr/local/lib/proxmox-wifi/` and
   `/usr/local/sbin/`.

## Credentials and permissions

- PSK source: `/run/proxmox-wifi/psk` (mode 0600, tmpfs) written by the T5
  stage; absent for open networks.
- The plaintext passphrase is never written into the target. `wpa_passphrase`
  (from the T4 live payload / target `wpasupplicant`) derives the 64-hex PSK
  hash; if it is unavailable, apply fails closed.
- The drop-in containing `wpa-psk` is mode **0600**; `/etc/network/interfaces`
  (0644), `host.env` (0644) and the backup resolv.conf contain no secrets.
- Open networks emit `wpa-key-mgmt NONE` and no `wpa-psk`.

## Boot reconnect, recovery and Ethernet fallback

- **Normal boot:** `networking.service` runs `ifup -a` (ifupdown2); the
  `wpasupplicant` ifupdown hooks start the supplicant for `wpa-*` options and
  the stanza's `inet dhcp|static` brings up addressing. Association can finish
  several seconds after addressing is applied; recovery/verification treat
  the link as usable only when `wpa_cli -i <iface> status` reports
  `wpa_state=COMPLETED` (or, without `wpa_cli`, sysfs `carrier=1` /
  `operstate=up`) in addition to IPv4 (and a default route for management).
- **Failed association / DHCP:** `proxmox-wifi-recover` first waits up to
  15 s (`PWE_HN_RECOVER_GRACE`) for an in-progress association when IPv4 is
  already present, without tearing down `wpa_supplicant`. If still not usable:
  tries `rfkill unblock wifi` + `modprobe wl` when the interface is absent,
  then `ifdown --force <iface>` + `ifup <iface>` up to 2 attempts (45 s ifup
  timeout, 20 s wait per attempt for association + IPv4 + route, 5 s delay),
  writes `/run/proxmox-wifi/recover-status.env` and journals every attempt.
  Exit 1 is recorded but tolerated by the unit.
- **Verification:** `proxmox-wifi-firstboot` waits up to 20 s
  (`PWE_HN_FIRSTBOOT_WAIT`) for association + IPv4 (+ default route for
  management), retries the gateway ping up to 3 times
  (`PWE_HN_FIRSTBOOT_GW_TRIES`), checks nameserver presence, writes
  `/run/proxmox-wifi/host-status.env` (detail includes `assoc=yes|no`),
  journals, exits 0.
- **Ethernet fallback is inherent:** Ethernet management installs keep their
  `eth0`/`vmbr0` config byte-for-byte and Wi-Fi is additive; a failed Wi-Fi
  link never fails `networking.service`'s Ethernet configuration or the boot
  transaction. With Wi-Fi as management, the stock Ethernet `inet manual`
  stanza is preserved; `proxmox-wifi-repair ethernet` prints the exact wired
  recovery steps.

### Manual recovery commands (installed host)

```bash
proxmox-wifi-repair status                  # config, link, association, IP, routes, resolv.conf, status files
proxmox-wifi-repair reconnect               # ifdown --force + ifup + re-verify
proxmox-wifi-repair up | down
proxmox-wifi-repair dns-refresh             # rewrite mgmt resolv.conf from host.env DNS
proxmox-wifi-repair ethernet                # print Ethernet fallback procedure/commands

journalctl -b -t proxmox-wifi
journalctl -b -u networking.service -u proxmox-wifi-recover.service -u proxmox-wifi-verify.service
cat /run/proxmox-wifi/recover-status.env /run/proxmox-wifi/host-status.env
ip -br addr; ip route; iw dev
cp /etc/resolv.conf.pve-static /etc/resolv.conf     # restore pre-Wi-Fi DNS
```

Switch a Wi-Fi-management host to Ethernet (from `proxmox-wifi-repair
ethernet`):

```bash
ip -br link                                  # identify the wired NIC, e.g. eth0/enp...
# add to /etc/network/interfaces:
#   auto <eth>
#   iface <eth> inet dhcp        (or inet static + address/gateway)
ifreload -a
# optionally disable Wi-Fi persistence:
mv /etc/network/interfaces.d/zz-proxmox-wifi /root/zz-proxmox-wifi.disabled
ifreload -a
```

Remove the uplink failover sysctl with the Wi-Fi drop-in (optional):

```bash
rm -f /etc/sysctl.d/90-pve-wifi-uplink-route.conf
sysctl -w net.ipv4.conf.all.ignore_routes_with_linkdown=0
```

## Exact commands (WSL Debian 13.5)

```bash
cd /mnt/g/Dev/ProxmoxWifiEdition
bash tests/run-component-tests.sh
bash host-net/tests/test-pwe-host-net.sh          # apply/boot/recovery/repair/DNS hook
bash iso/tests/test-hostnet-hook.sh               # live injection + payload-hook integration

# Inject into an extracted pve-installer.squashfs tree (also done by inject-wifi-live.sh):
bash iso/inject-hostnet-live.sh /var/tmp/pwe-t8/installer-sqfs

# Re-apply manually against an extracted/mounted target root:
bash host-net/bin/pwe-host-net-apply.sh --target-root /target --state-dir /run/proxmox-wifi

# On an installed host, re-apply selected config from a saved state dir:
bash host-net/bin/pwe-host-net-apply.sh --target-root / --state-dir /path/to/state
```

The payload must be rebuilt (`iso/build-wifi-payload.sh`) after updating
`iso/payload/pwe-wifi-payload-apply.sh`; `inject-hostnet-live.sh` fails closed
if the staged payload hook lacks the T6 host-net invocation.

## Known limitations

- WPA2-PSK (or open) only; IPv4 only; no WPA3/802.1X/static IPv6.
- Real boot/association/DHCP/recovery behavior on ifupdown2 + wpasupplicant is
  covered by mocked tests plus T9 QEMU runs; the T9 rework fixes here (F1
  `/dev/fd`-absent live paths, F3 `Type=wlan` pins, F4 association-aware boot
  waits) require the rebuilt ISO and a T9 re-run to confirm end-to-end. T10
  remains the physical Mac mini/BCM4360 gate. The driver advertises
  cfg80211/nl80211; if hardware association fails, test legacy
  `wpa-driver wext` as a diagnostic fallback (see `docs/wifi-driver.md`).
- A kernel upgrade orphans the out-of-tree `wl.ko` for `7.0.14-30-pve`;
  recovery reports the missing interface. Rebuild/reinstall
  `pve-broadcom-sta-wl` for the new kernel.
- Wi-Fi as management moves its stanza to `interfaces.d` (PVE's network API
  preserves the `source` directive but does not manage sourced interfaces in
  its GUI); Ethernet management installs keep their stock stanzas and Wi-Fi is
  additive.
- Bond/VLAN/mixed-bridge layouts containing the Wi-Fi NIC are rejected rather
  than rendered invalid.
- TUI/auto-installer frontends do not create `/run/proxmox-wifi/result.env`;
  their installs leave networking untouched.
- Guest NAT (`vmbr100` with `bridge-ports none`, ip_forward, nftables
  `pve-wifi-nat`, dedicated dnsmasq DHCP) is T7 (`guest-net/`,
  `docs/wifi-guest-networking.md`); the T4 target hook runs T7 after host-net
  apply when `result.env` exists. This component never bridges Wi-Fi.
