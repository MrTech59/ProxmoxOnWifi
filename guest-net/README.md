# guest-net — routed/NAT networking for guests over the Wi-Fi uplink (T7)

Gives VMs and LXCs internet access on a Proxmox VE host whose uplink is an
802.11 **client-mode** link — e.g. the Broadcom `wl` interface `wlan0` on the
Mac mini — without bridging Wi-Fi.

Authoritative design, installer integration, verification and rollback:
[`docs/wifi-guest-networking.md`](../docs/wifi-guest-networking.md).

## Why routing/NAT and not bridging

A Wi-Fi interface in station (client) mode **cannot bridge**: access points
only accept frames whose source MAC is the associated station's MAC. Bridging
`wlan0` into a Linux bridge produces a link that associates but passes no
guest traffic (and `wl` does not support 4addr/WDS). The correct design is a
routed guest bridge plus masquerading:

```
guest VM/CT --tap--> vmbr100 (Linux bridge, bridge-ports none)
                        |
                   host routes + net.ipv4.ip_forward=1
                        |
                   nftables masquerade (inet pve-wifi-nat; iptables fallback)
                        |
        wlan0 (Wi-Fi client)  or  eth0 (Ethernet fallback)
                        |
                      AP/ISP --> Internet
```

Guests get private RFC1918 addresses; the host rewrites their source to the
uplink's address. The AP/ISP sees only the host, which also avoids per-client
isolation and single-IP-per-station limits.

## Components

| Path | Live installer path | Installed target path | Purpose |
|---|---|---|---|
| `bin/pwe-guest-net-apply.sh` | `/usr/share/proxmox-wifi/guest-net/bin/` | (live only; run manually against `/`) | Validates and provisions the guest bridge, forwarding, NAT service, optional DHCP and runtime payload into `--target-root` |
| `bin/pwe-guestnat-apply.sh` | same | `/usr/local/lib/proxmox-wifi/bin/` | Runtime NAT activator: `start/stop/reload/status`; nftables table `pve-wifi-nat` with iptables fallback |
| `lib/pwe-guestnet-common.sh` | `/usr/share/proxmox-wifi/guest-net/lib/` | `/usr/local/lib/proxmox-wifi/lib/` | Validation, CIDR/DHCP range math, deterministic `guest.env` writer, template rendering |
| `templates/interfaces-guests.tpl` | `/usr/share/proxmox-wifi/guest-net/templates/` | `/usr/local/lib/proxmox-wifi/templates/` (+ rendered drop-in) | Bridge stanza (`bridge-ports none`) |
| `templates/sysctl-guest-nat.conf` | same | `/etc/sysctl.d/90-pve-wifi-guest-nat.conf` (+ runtime copy) | `net.ipv4.ip_forward=1` |
| `templates/pve-wifi-guestnat.nft.tpl` | same | `/usr/local/lib/proxmox-wifi/templates/` | nftables forward + postrouting masquerade ruleset |
| `templates/proxmox-wifi-guestnat.service` | same | `/etc/systemd/system/` (+ wants symlink) | oneshot NAT activator, ordered after networking/verify |
| `templates/proxmox-wifi-guestdhcp.service` | same | `/etc/systemd/system/` (+ wants symlink, `--dhcp`) | Dedicated dnsmasq DHCP instance, condition-skipped when `/usr/sbin/dnsmasq` is absent |
| `templates/dnsmasq-pve-wifi-guests.conf.tpl` | same | `/etc/pve-wifi/dnsmasq-guests.conf` (`--dhcp`) | DHCP-only dnsmasq config bound to the guest bridge (`port=0`) |
| `README.md` | `/usr/share/proxmox-wifi/guest-net/README.md` | `/usr/local/lib/proxmox-wifi/README-guest-net.md` | Target-side operator reference |
| `tests/test-pwe-guest-net.sh` | — | — | Mocked apply/runtime/validation/conflict/iptables/teardown tests plus `/dev/fd`-absent live-environment regressions (227 checks) |
| `tests/test-guest-net-sim.sh` | — | — | Real Linux network-namespace simulated-uplink data-path test (28 checks; runs as root when netns/nft/dnsmasq/curl/python3 exist, otherwise SKIP) |
| `tests/lib/netns_{probe,servers}.py` | — | — | Stdlib helpers for the simulated-uplink test (DHCP/DNS probes, HTTP/DNS servers) |

The provisioning script and runtime library avoid bash process substitution so
they work in the live installer environment, where the initrd mounts devtmpfs
over `/dev` and hides `/dev/fd` (T9 F1). Bridge-port scanning captures `awk`
output and iterates it with a here-string instead.

## What gets provisioned into the target

1. **Managed bridge block in `/etc/network/interfaces`** (mode preserved):
   `auto vmbr100` + `iface vmbr100 inet static`, `address 10.10.10.1/24`,
   `bridge-ports none`, `bridge-stp off`, `bridge-fd 0`, wrapped in
   `# BEGIN/END Proxmox Wi-Fi Edition guest bridge` markers. Proxmox VE's
   network API/GUI does not parse sourced `interfaces.d` files, so the bridge
   lives in the PVE-managed main file; that makes `vmbr100` appear in the
   VM/CT bridge selector and `pvesh get /nodes/<node>/network`. The
   `source /etc/network/interfaces.d/*` line is still ensured (for the Wi-Fi
   drop-in). Other stanzas are preserved byte-for-byte; re-apply replaces the
   managed block idempotently. A legacy
   `/etc/network/interfaces.d/zz-proxmox-wifi-guests` from older builds is
   removed after migration. Provisioning fails closed if the chosen bridge
   name already exists as a foreign stanza in `/etc/network/interfaces` /
   `interfaces.d`, or if any bridge there has a Wi-Fi interface in
   `bridge-ports` (stock `vmbr0`-over-Wi-Fi must be fixed by T6 host-net
   first).
2. **`/etc/sysctl.d/90-pve-wifi-guest-nat.conf`** (0644):
   `net.ipv4.ip_forward=1`.
3. **`/etc/pve-wifi/guest.env`** (0644, deterministic non-secret metadata):
   bridge, CIDR, host IP/prefix, DHCP flag/range/lease, DNS, optional uplink
   pin, nft table name. No timestamp, no credentials; byte-identical on
   re-apply.
4. **`/etc/pve-wifi/dnsmasq-guests.conf`** + **`proxmox-wifi-guestdhcp.service`**
   (only with `--dhcp`): a dedicated DHCP-only dnsmasq instance bound to
   `vmbr100` (`port=0`, `bind-interfaces`, no DNS server). It is isolated from
   `/etc/dnsmasq.conf` and `/etc/dnsmasq.d/` so PVE/SDN or distro dnsmasq
   configuration is never affected. The unit has
   `ConditionPathExists=/usr/sbin/dnsmasq`: the stock PVE target pool does
   **not** ship dnsmasq, so the unit is skipped until `dnsmasq-base`/`dnsmasq`
   is installed; static guest addressing works immediately. It runs as the
   unprivileged `dnsmasq` package user with only
   `CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN`, a private systemd
   `RuntimeDirectory=proxmox-wifi-guestdhcp` (mode 0750) holding the pid and
   lease file (`/run/proxmox-wifi-guestdhcp/dnsmasq.leases`), and
   `--log-facility=-` (journald). Re-applying without `--dhcp` removes only
   our DHCP config/unit/symlink.
5. **Runtime payload** under `/usr/local/lib/proxmox-wifi/` and units:
   `proxmox-wifi-guestnat.service` (`After=network-online.target
   networking.service proxmox-wifi-verify.service`,
   `ConditionPathExists=/etc/pve-wifi/guest.env`) and, with `--dhcp`,
   `proxmox-wifi-guestdhcp.service` (`After=... guestnat.service`). Both are
   enabled via `multi-user.target.wants` symlinks. Boot order:
   `networking.service` → `proxmox-wifi-recover.service` →
   `proxmox-wifi-verify.service` (T6) → `proxmox-wifi-guestnat.service` →
   `proxmox-wifi-guestdhcp.service`.
6. **Optional runtime NAT state** (kernel, rebuilt every boot):
   nftables table `inet pve-wifi-nat`:
   ```nft
   table inet pve-wifi-nat {
       chain forward {
           type filter hook forward priority filter; policy accept;
           iifname "vmbr100" oifname != "vmbr100" counter accept
           oifname "vmbr100" iifname != "vmbr100" ct state established,related counter accept
       }
       chain postrouting {
           type nat hook postrouting priority srcnat; policy accept;
           iifname "vmbr100" oifname != "vmbr100" masquerade
       }
   }
   ```
   `oifname != vmbr100` keeps NAT uplink-agnostic: Wi-Fi, Ethernet fallback,
   or any default-route interface is masqueraded automatically without a
   service restart. `--uplink <iface>` optionally pins egress with an extra
   `oifname "<iface>"` match (not used by the installer, to preserve Ethernet
   fallback). If `nft` is unavailable, `pwe-guestnat-apply.sh` installs
   equivalent tagged iptables rules (`-m comment --comment
   pwe-wifi-guest-nat`): `POSTROUTING -s <cidr> [-o <uplink>] -j MASQUERADE`
   and `FORWARD` accept rules for in/out of the bridge, checked with `-C`
   before adding and removed idempotently by `-D`.

## Installer integration (T7)

`iso/inject-wifi-live.sh` injects T4 payload + T5 Wi-Fi stage + T6 host-net +
T7 guest-net (`iso/inject-guestnet-live.sh` copies this tree to
`/usr/share/proxmox-wifi/guest-net/`). During
`Proxmox::Install::extract_data()`, the T4 target hook
(`iso/payload/pwe-wifi-payload-apply.sh`) runs after target package
configuration and package/data payload verification. When a successful T5
Wi-Fi result exists (`/run/proxmox-wifi/result.env`):

1. It preflights both the T6 host-net hook and the T7 guest-net hook (missing
   hooks fail closed before any network write).
2. It invokes `host-net/bin/pwe-host-net-apply.sh --target-root /target
   --state-dir /run/proxmox-wifi` (unbridged Wi-Fi host config, DNS, recovery
   units; removes stock `vmbr0`-over-Wi-Fi for Wi-Fi management).
3. It invokes `guest-net/bin/pwe-guest-net-apply.sh --target-root /target
   --dhcp` (guest bridge/NAT/forwarding + dedicated dnsmasq DHCP config/unit).
   `--guestnet-no-dhcp` on the hook selects static-only guest provisioning.

Without a Wi-Fi result (Ethernet-only install or the T5 **Use Ethernet**
fallback), the hook logs and leaves all networking files untouched: stock PVE
Ethernet networking remains, and guest-net is not provisioned. It can be
applied manually later with `pwe-guest-net-apply.sh --target-root /`.

## Provisioning and manual commands

On the installed host (root):

```bash
# defaults: vmbr100, 10.10.10.0/24, static guests
/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh --target-root / 2>/dev/null || \
  bash guest-net/bin/pwe-guest-net-apply.sh --target-root /      # from repo checkout

# with dedicated guest DHCP (config/unit enabled; active once dnsmasq exists):
bash guest-net/bin/pwe-guest-net-apply.sh --target-root / --dhcp

# custom subnet / pinned uplink / explicit DNS / custom range:
bash guest-net/bin/pwe-guest-net-apply.sh --target-root / --cidr 10.77.0.0/24 --uplink wlan0
bash guest-net/bin/pwe-guest-net-apply.sh --target-root / --dhcp --dns 9.9.9.9 \
    --dhcp-range 10.10.10.120-10.10.10.180 --dhcp-lease 6h

# after provisioning (or reboot):
systemctl daemon-reload && ifreload -a
systemctl restart proxmox-wifi-guestnat
# only if dnsmasq is installed:
systemctl restart proxmox-wifi-guestdhcp
```

`--dhcp-range START-END` is validated inside the CIDR, ordered, excludes the
bridge host address and network/broadcast addresses. The default range is
derived from the CIDR (for `10.10.10.0/24`: `.100-.200`; `/25`: `.100-.126`;
`/26`: `.2-.62`; `/30`: `.2-.2`); it shifts away if the host IP falls inside
it. DNS for guest DHCP is the target's first `/etc/resolv.conf` nameserver,
then `host.env` `PWE_WIFI_DNS`/`PWE_WIFI_GATEWAY`, then `1.1.1.1` with a
warning.

In the Proxmox GUI create each VM/CT NIC on bridge `vmbr100` (or `qm set` /
`pct set` `net0,bridge=vmbr100`). Guests use DHCP (when dnsmasq is installed)
or static `10.10.10.x/24`, gateway `10.10.10.1`, DNS as provisioned.

On a stock PVE 9.3-1 target, dnsmasq is not installed. To enable guest DHCP:

```bash
apt-get update && apt-get install -y dnsmasq-base   # or dnsmasq
reboot   # or: systemctl start proxmox-wifi-guestdhcp
```

The dedicated unit runs `/usr/sbin/dnsmasq --keep-in-foreground
--conf-file=/etc/pve-wifi/dnsmasq-guests.conf`; it does not enable or modify
the system `dnsmasq.service`.

## Ethernet fallback and host web interface

- **NAT:** masquerade/reload is uplink-agnostic, so plugging Ethernet (or
  changing the default route) sends guest traffic out Ethernet with the
  Ethernet host address as source, with no service restart. Removing Ethernet
  returns traffic to Wi-Fi automatically. If `--uplink` was pinned, that
  pinning overrides failover.
- **No Wi-Fi bridge:** neither uploaded config nor runtime creates a bridge
  with a Wi-Fi/Ethernet port. T6 removes stock `vmbr0`-over-Wi-Fi on Wi-Fi
  management installs and preserves `eth0`/`vmbr0` over Ethernet for auxiliary
  uplink installs.
- **Host web UI:** `pveproxy` remains reachable on the host's management
  address over Wi-Fi (and over Ethernet management where configured), and from
  guests on `http://10.10.10.1:8006` (host web listens on all interfaces).
  Guest NICs stay on `vmbr100`; do not move them onto a Wi-Fi bridge.
- **Ethernet-only / fallback installs:** no result.env means the installer
  hook leaves networking untouched; stock `vmbr0`-over-Ethernet works as
  usual.

## Verification (on the Mac mini / any PVE host)

```bash
# 1. Provisioning present, no Wi-Fi bridge
cat /etc/pve-wifi/guest.env
ip -br link show vmbr100                 # exists after ifreload/reboot
ip -o link show master vmbr100           # only guest taps (e.g. tap100i0), no wlan0/eth0
ip -d link show vmbr100 | grep -E 'bridge|vlan' # port-less bridge; block lives in /etc/network/interfaces
pvesh get /nodes/$(hostname)/network --output-format json  # vmbr100 listed as bridge
grep -R 'bridge-ports' /etc/network/interfaces /etc/network/interfaces.d/
sysctl net.ipv4.ip_forward               # = 1

# 2. NAT programmed and service ordering
systemctl status proxmox-wifi-guestnat [proxmox-wifi-guestdhcp]
/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh status
nft list table inet pve-wifi-nat         # or: iptables -t nat -S POSTROUTING | grep pwe-wifi
journalctl -b -u proxmox-wifi-guestnat -u proxmox-wifi-guestdhcp

# 3. Guest connectivity (inside a VM/CT attached to vmbr100)
ip route                                 # default via 10.10.10.1
ping -c2 10.10.10.1                      # host bridge address
ping -c2 1.1.1.1                         # through NAT -> Wi-Fi -> ISP
curl -4 http://10.10.10.1:8006/          # host web UI over the bridge
curl -4 ifconfig.me                      # shows HOST's public IP, not guest IP

# 4. Ethernet fallback: plug Ethernet or change default route; guest traffic
#    keeps flowing (nft counters keep incrementing) with no NAT restart.

# 5. Verifier on an installed target root (from the live installer/build env)
#    bash iso/verify-wifi-payload.sh --target-root /target ...
```

Simulated-uplink end-to-end test (WSL Debian 13.5, root):

```bash
cd /mnt/g/Dev/ProxmoxWifiEdition
PWE_REQUIRE_NETNS=1 bash guest-net/tests/test-guest-net-sim.sh
bash guest-net/tests/test-pwe-guest-net.sh
bash iso/tests/test-guestnet-live.sh
bash iso/tests/test-hostnet-hook.sh
bash tests/run-component-tests.sh
```

The simulated test builds isolated host/WAN/guest/Ethernet namespaces, runs
the real `pwe-guest-net-apply.sh --dhcp`, real `pwe-guestnat-apply.sh start`,
real nftables rules and a dedicated dnsmasq, performs a raw DHCP DORA from the
guest, resolves host DNS through the Wi-Fi uplink/NAT, reaches simulated
internet with masqueraded source address, checks host web (8006) reachability
from WAN/guest/Ethernet, switches preferred default route to Ethernet and back
without restarting NAT, and asserts `vmbr100` never enslaves the Wi-Fi/Ethernet
uplink.

## Rollback / uninstall

```bash
# Immediate runtime stop on the live host:
/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh stop
systemctl stop proxmox-wifi-guestnat proxmox-wifi-guestdhcp   # before removing files

# Full target teardown (files + units + runtime payload; idempotent):
bash guest-net/bin/pwe-guest-net-apply.sh --target-root / --remove

# Then reboot (or: systemctl daemon-reload && ifreload -a) and move any guest
# NICs back to vmbr0 / another bridge first (otherwise guests on vmbr100 lose
# connectivity). host-net (T6) files, /etc/pve-wifi/host.env,
# /etc/network/interfaces.d/zz-proxmox-wifi and the interfaces.d source line
# are preserved. Live kernel NAT rules persist until reboot or the stop above.
```

`--remove` strips the managed bridge block from `/etc/network/interfaces`
(preserving everything else and the file mode) and deletes any legacy
`zz-proxmox-wifi-guests`, `90-pve-wifi-guest-nat.conf`,
`guest.env`, `dnsmasq-guests.conf`, both guest systemd units and wants
symlinks, `pwe-guestnat-apply.sh`, `pwe-guestnet-common.sh`, guest runtime
templates and `README-guest-net.md`; it removes shared directories only when
empty. If dnsmasq was installed only for guests, `apt-get remove dnsmasq-base`
is separate. Removing it returns the host to stock PVE networking behavior.

## Known limitations

- IPv4 only (matching T5/T6 scope); no IPv6 NAT66/port-forwarding automation.
- No inbound port forwarding rules are generated; expose guest services with a
  documented `dstnat` chain rule in a separate table/chain or PVE reverse-proxy
  options.
- PVE firewall (`proxmox-firewall`, table `inet pve-firewall`) is untouched
  and disabled by default. If enabled with restrictive forward policy, guest
  traffic routed through `vmbr100` is subject to it; verify with
  `nft list table inet pve-firewall` and allow forwarding/NAT for `vmbr100`
  (or keep the firewall off for this experimental setup).
- dnsmasq is not in the official target package pool; guest DHCP requires
  installing `dnsmasq-base`/`dnsmasq` post-install (the unit is condition-
  skipped until then). Static guest addressing works out-of-box.
- dnsmasq DHCP is IPv4 and bound only to the guest bridge; DNS is disabled on
  that instance (`port=0`) — guests use the DHCP-provided host resolver.
- The guest bridge block is written directly into `/etc/network/interfaces`
  so PVE's network API/GUI lists it; the Wi-Fi `wlan0` stanza remains in
  `interfaces.d/zz-proxmox-wifi` (ifupdown2 uses it; PVE's GUI shows wlan0 as
  an unmanaged runtime interface rather than a PVE-managed stanza).
- In T6's auxiliary `uplink` role (Ethernet management + Wi-Fi), guest DHCP
  advertises the target `resolv.conf` (Ethernet DNS). If Ethernet is removed
  and Wi-Fi becomes the sole uplink, re-run with `--dhcp --dns <Wi-Fi DNS>`
  so guest DNS remains reachable.
- Real QEMU boot/install and Macmini7,1 hardware verification remain T9/T10;
  the simulated-uplink test proves the data plane in WSL namespaces; no
  hardware success is claimed here.
- `--uplink` pinning disables automatic Ethernet fallback by design; leave it
  unset (as the installer does).
