# guest-net — routed/NAT networking for guests over the Wi-Fi uplink (T7)

Gives VMs and LXCs internet access on a Proxmox VE host whose only (or
preferred) uplink is an 802.11 **client-mode** link — e.g. the Broadcom
`wl` interface `wlan0` on the Mac mini.

## Why routing/NAT and not bridging

A Wi-Fi interface in station (client) mode **cannot bridge**: access
points only accept frames whose source MAC is the associated station's
MAC. Bridging `wlan0` into `vmbr0` produces a link that associates but
passes no guest traffic (and many APs reject it outright via
"client isolation"/4-address requirements). The correct design — used by
the official Proxmox docs for exactly this scenario — is:

```
guest VM/CT --tap--> vmbr100 (Linux bridge, NO ports)
                        |
                   host routes + ip_forward
                        |
                   nftables masquerade
                        |
        wlan0 (Wi-Fi client)  or  eth0 (Ethernet fallback)
                        |
                      ISP/AP --> Internet
```

Guests get private RFC1918 addresses; the host rewrites the source to
its uplink address. The AP/ISP only ever sees the host — which also
sidesteps per-client isolation and the single-IP-per-station limit of
most home routers.

## Components

| Path | Installed to | Purpose |
|---|---|---|
| `bin/pwe-guest-net-apply.sh` | `/usr/share/proxmox-wifi/bin/` (installer env) | Provisions everything into `--target-root` |
| `bin/pwe-guestnat-apply.sh` | `/usr/local/lib/proxmox-wifi/bin/` | Runtime NAT activator (`start/stop/reload/status`) |
| `lib/pwe-guestnet-common.sh` | `/usr/local/lib/proxmox-wifi/lib/` | Validation, CIDR math, guest.env writer, renderer |
| `templates/interfaces-guests.tpl` | (rendered at provision) | Bridge stanza for `interfaces.d` |
| `templates/sysctl-guest-nat.conf` | `/etc/sysctl.d/90-pve-wifi-guest-nat.conf` | `net.ipv4.ip_forward=1` |
| `templates/pve-wifi-guestnat.nft.tpl` | `/usr/local/lib/proxmox-wifi/templates/` | nftables ruleset (rendered per-boot) |
| `templates/proxmox-wifi-guestnat.service` | `/etc/systemd/system/` | oneshot unit, `After=network-online.target` |
| `templates/dnsmasq-pve-wifi-guests.conf.tpl` | `/etc/dnsmasq.d/` (with `--dhcp`) | Optional guest DHCP |

## What gets written into the target

1. **`/etc/network/interfaces.d/zz-proxmox-wifi-guests`** (644):
   `auto vmbr100` + `iface vmbr100 inet static` with
   `address 10.10.10.1/24`, `bridge-ports none`, `bridge-stp off`,
   `bridge-fd 0`. Picked up by the `source /etc/network/interfaces.d/*`
   line in `/etc/network/interfaces` (the script appends that line
   defensively if missing). `bridge-ports none` is the key: the bridge
   is a pure routing hop, not a L2 segment.

2. **`/etc/sysctl.d/90-pve-wifi-guest-nat.conf`**: `net.ipv4.ip_forward=1`.
   (PVE enables forwarding for its own bridges anyway; this makes the
   requirement explicit and survives reinstalls.)

3. **`/etc/pve-wifi/guest.env`** (644, non-secret): bridge name, CIDR,
   host IP, DHCP flag/range, DNS, optional uplink pin, nft table name.
   Read by `pwe-guestnat-apply.sh` at every boot.

4. **`/etc/systemd/system/proxmox-wifi-guestnat.service`** (+ wants
   symlink): oneshot, `Type=oneshot RemainAfterExit=yes`,
   `After=network-online.target proxmox-wifi-verify.service`,
   `Wants=network-online.target`. Runs `pwe-guestnat-apply.sh start`.
   Ordering after `network-online.target` is what guarantees the host
   uplink (Wi-Fi `wlan0` or Ethernet `eth0`) is up before NAT rules are
   programmed — this is the coordination point with T6's
   `proxmox-wifi-verify.service`.

5. **Runtime NAT rules** (not files — kernel state, rebuilt each boot):
   nftables table `inet pve-wifi-nat` with a `forward` filter chain and
   a `postrouting` masquerade chain (see below). If `nft(8)` is missing
   the script falls back to equivalent `iptables` MASQUERADE/FORWARD
   rules tagged with comment `pwe-wifi-guest-nat`.

6. **Optional `/etc/dnsmasq.d/pve-wifi-guests.conf`** (only with `--dhcp`):
   dnsmasq bound to `vmbr100`, `port=0` (DHCP only, no DNS server),
   range e.g. `10.10.10.100-10.10.10.200,12h`, DNS option pointing at
   the first nameserver found in the target's `/etc/resolv.conf`.

## nftables ruleset (what actually gets programmed)

Rendered from `pve-wifi-guestnat.nft.tpl` at service start:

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

- `iifname "vmbr100"` selects packets that entered the host from a guest
  tap device on the bridge.
- `oifname != "vmbr100"` means "whatever the routing decision chose" —
  normally the default-route interface (`wlan0` or `eth0`). Because the
  match is on *any* non-bridge egress, **Ethernet fallback works
  automatically**: plug in Ethernet, it becomes the default route, guest
  traffic masquerades out `eth0` with zero reconfiguration. Wi-Fi↔Ethernet
  failover needs no service restart.
- If `PWE_GUEST_UPLINK=<iface>` is set in `guest.env` (provisioned via
  `--uplink`), the masquerade rule is additionally pinned with
  `oifname "<iface>"`. Leave unset unless you need to prevent NAT out a
  specific interface.
- `masquerade` (not `snat`) is used so the source address always tracks
  the current uplink address — correct for DHCP uplinks.
- Guest↔guest traffic on the same bridge is switched in-kernel and
  never hits these hooks. Routed guest↔LAN traffic to the host's own
  subnet also works (it is forwarded, and hits `forward` accept).

## Packet flow (guest → Internet over Wi-Fi)

1. Guest VM `net0` (bridge `vmbr100`, e.g. `10.10.10.50/24`, gw `10.10.10.1`)
   emits a packet; tap device delivers it to `vmbr100`.
2. Host routing lookup: destination is off-link → default route via the
   Wi-Fi uplink (`wlan0`, e.g. `192.168.1.20/24`, gw `192.168.1.1`).
3. `net.ipv4.ip_forward=1` permits forwarding; `forward` chain accepts
   (`iifname vmbr100 oifname != vmbr100`).
4. `postrouting` masquerade rewrites `src 10.10.10.50 → 192.168.1.20`.
5. Packet leaves `wlan0` as ordinary host traffic; the AP/ISP sees only
   the Mac's MAC/IP — indistinguishable from host traffic.
6. Return traffic: conntrack de-NATs destination back to `10.10.10.50`,
   `forward` chain accepts via `ct state established,related`, packet
   delivered back onto `vmbr100` to the guest tap.

DNS: guests use whatever `--dns`/resolv.conf nameserver was provisioned
(default: host's first nameserver, reachable via NAT).

## Provisioning

On the **installed host** (most common — also works from the installer
environment with `--target-root /target`):

```bash
# defaults: vmbr100, 10.10.10.0/24, DHCP off
pwe-guest-net-apply.sh --target-root /            # from repo checkout
# or after the ISO pipeline injects it: /usr/share/proxmox-wifi/bin/pwe-guest-net-apply.sh --target-root /

# with guest DHCP (requires dnsmasq on target):
pwe-guest-net-apply.sh --target-root / --dhcp

# custom subnet / pinned uplink:
pwe-guest-net-apply.sh --target-root / --cidr 10.77.0.0/24 --uplink wlan0

# teardown:
pwe-guest-net-apply.sh --target-root / --remove
```

Then `systemctl daemon-reload && ifreload -a && systemctl restart proxmox-wifi-guestnat`
or simply reboot. In the Proxmox GUI set each guest NIC's **Bridge** to
`vmbr100` (VM: `net0`; CT: `net0`). Guests then use DHCP (if enabled) or
static `10.10.10.x/24`, gateway/DNS `10.10.10.1` / provisioned DNS.

The apply script is idempotent — re-running regenerates files without
duplication. It never touches `/etc/network/interfaces` stanzas other
than ensuring the `source interfaces.d/*` line exists, and never
modifies the Wi-Fi or Ethernet host stanzas (T6 owns those).

## Test procedure (on the Mac mini / any PVE host)

```bash
# 1. Provisioning present
cat /etc/pve-wifi/guest.env
ip -br link show vmbr100            # should exist after ifreload/reboot
sysctl net.ipv4.ip_forward          # = 1

# 2. NAT programmed
systemctl status proxmox-wifi-guestnat
nft list table inet pve-wifi-nat    # or: pwe-guestnat-apply.sh status

# 3. Guest connectivity (from inside a VM/CT on vmbr100)
ip route            # default via 10.10.10.1
ping -c2 10.10.10.1 # host bridge address
ping -c2 1.1.1.1    # through NAT -> Wi-Fi -> ISP
curl -4 ifconfig.me # should show the HOST's public IP, not a guest IP

# 4. Uplink failover: unplug/disable eth0 (or forget Wi-Fi) -> default
#    route moves; guest traffic keeps working with no service restart.

# 5. Counters confirm path: nft list table inet pve-wifi-nat shows
#    'counter' packets incrementing on the forward/postrouting rules.
```

## Rollback

```bash
# Live rules off (immediate):
pwe-guestnat-apply.sh stop            # or: systemctl stop proxmox-wifi-guestnat

# Full provisioning teardown (files + unit):
pwe-guest-net-apply.sh --target-root / --remove
# then: systemctl daemon-reload; ifreload -a
# (bridge disappears; guests on vmbr100 lose connectivity — move them
#  back to vmbr0 in the GUI first if you want zero downtime)

# dnsmasq only: rm /etc/dnsmasq.d/pve-wifi-guests.conf && systemctl restart dnsmasq
# sysctl only:   rm /etc/sysctl.d/90-pve-wifi-guest-nat.conf && sysctl -w net.ipv4.ip_forward=<prior>
```

Nothing in this component modifies Proxmox packages, the firewall
daemon (`pve-firewall` uses its own `inet pve-firewall` table — untouched),
or host wireless config. Removing it returns the host to stock PVE
networking behavior.

## Interaction with host-net (T6)

- **Ordering**: `proxmox-wifi-guestnat.service` is `After=
  network-online.target proxmox-wifi-verify.service` and
  `Wants=network-online.target`. It does NOT `Requires=` the Wi-Fi
  verify unit, so Ethernet-only installs still get guest NAT.
- **No hard dependency on Wi-Fi**: the masquerade rule is uplink-agnostic
  (`oifname != vmbr100`). Wi-Fi being down does not break the unit; NAT
  simply has no route until an uplink appears.
- **`/etc/pve-wifi/` shared dir**: `host.env` (T6, non-secret Wi-Fi metadata)
  and `guest.env` (T7) coexist; neither contains secrets.
- **Installer**: T7 integration should run `pwe-guest-net-apply.sh --target-root
  /target` after the T6 host-net apply (`host-net/patches` was removed; the
  target hook is `iso/payload/pwe-wifi-payload-apply.sh`), or as a separate
  post-extract step. It reads only `/etc/network/interfaces` +
  `/etc/resolv.conf` from the target — it does not need `result.env`.

## Known limitations

- IPv4 only (matching T5/T6 scope). IPv6 guests would need a separate
  `ip6tables`/`nf_tables ip6` NAT66 or routed-IPv6 design.
- No inbound port-forwarding automation: to expose a guest service to
  the LAN/Internet, add a `dstnat` chain rule or use PVE's reverse-proxy
  options — documented here as future work.
- dnsmasq is not part of PVE; `--dhcp` writes config but warns if the
  package is absent (`apt-get install dnsmasq` post-install).
- The iptables fallback is best-effort (PVE 9 ships nftables); prefer
  nft. The fallback exists for nonstandard targets.
- If the host's own LAN uses `10.10.10.0/24` (or another overlapping
  RFC1918 range), pick a different `--cidr` — the apply script warns on
  common collisions.
- `bridge-fd 0`/`bridge-stp off` match PVE's own generated bridges;
  forwarding delay is irrelevant for a port-less routed bridge.
