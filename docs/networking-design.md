# Networking Design — Wi-Fi as Proxmox Host Uplink

**Date:** 2026-11-26

## 1. The core limitation

A Wi-Fi client interface (`wlx*`) is an 802.11 **station** link, not an Ethernet segment. Three consequences drive every design decision:

1. **No transparent bridging.** A Linux bridge requires all ports to forward arbitrary Ethernet frames between stations. In infrastructure mode the AP controls the L2 domain; the station only receives frames addressed to it (plus multicast it subscribed to). Linux supports 4-address/WDS mode (`iw dev … set 4addr on`) which *can* carry a bridged segment, but: (a) the AP must also support 4addr/WDS — most consumer routers do not; (b) `wl` (broadcom-sta) does not support 4addr mode at all — it is a station-only driver.
   > **Conclusion: `wlx*` cannot be a `bridge_ports` member. Do not put it in `vmbr0`.**

2. **Higher latency/jitter, variable throughput, power-save behavior.** Fine for management traffic; mediocre for VM workloads.

3. **Roaming/reassociation events** drop all flows; DHCP lease may need renewal handling.

## 2. Recommended architecture: host uplink + routed/NAT guests

```
                    ┌──────────────┐
   Wi-Fi AP ───────►│ wlx<mac>     │  wl + wpa_supplicant/iwd
                    │ (DHCP/static)│
                    └──────┬───────┘
                           │ host IP (e.g. 192.168.1.10/24)
                    ┌──────┴───────┐
                    │   PVE host   │
                    │  vmbr0 (NAT) │  or routed segment
                    └──┬───────┬───┘
              ┌────────┘       └────────┐
         VM/LXC A                 VM/LXC B
```

### Option A — NAT (simplest, recommended for Wi-Fi-only hosts)

- Create `vmbr1` (or reuse `vmbr0` if Ethernet absent) as the guest bridge **without** the wlan device as a port.
- Give the bridge a private subnet (e.g. `10.0.0.1/24`), enable IPv4 forwarding, masquerade outbound via the wlan interface:
  ```
  # /etc/network/interfaces (ifupdown2)
  auto vmbr1
  iface vmbr1 inet static
      address 10.0.0.1/24
      bridge-ports none
      bridge-stp off
      bridge-fd 0
      post-up   iptables -t nat -A POSTROUTING -o wlx<mac> -j MASQUERADE
      post-down iptables -t nat -D POSTROUTING -o wlx<mac> -j MASQUERADE
  ```
  Prefer nftables (`ip nat`) on modern setups; PVE 9 defaults support both.
- Guests get DHCP from `dnsmasq` on the host or static IPs; gateway = `10.0.0.1`.
- Works identically for QEMU (virtio-net on vmbr1) and LXC.

### Option B — Routed (no NAT, cleaner if upstream router can route)

- Assign the guest bridge a second subnet of the LAN (e.g. `192.168.1.0/24` on `vmbr1`, host wlan at `192.168.1.10`).
- Guests use the LAN gateway directly; host routes between `wlx` and `vmbr1` (no NAT needed since same L2? — no: different broadcast domains, so host must route; set `net.ipv4.ip_forward=1`, no masquerade required if upstream routes the subnet back — typically needs a static route on the home router).
- More moving parts on consumer gear; NAT is usually easier.

### Option C — Routed via SDN

- PVE SDN (EVPN/VXLAN fabrics) can route guest traffic; adds complexity unjustified for a single Wi-Fi node. Note only.

## 3. Host management network config

- `wpa-ssid`/`wpa-psk` + `inet dhcp` stanza for `wlx<mac>` (see installer-integration-design.md).
- If the AP band-steers or the driver roams between 2.4/5 GHz, expect brief outages; disable band steering or pin BSSID (`bssid` option in wpa_supplicant config / iwd known-networks) if stability matters.
- `metric` tuning: keep Ethernet preferred when both exist (`iface … inet dhcp` + metrics, or `ifupdown2` `metric` option).

## 4. What guests should NOT do

- No bridging onto `wlx*` (impossible with `wl`).
- No reliance on multicast/broadcast-heavy protocols through NAT without helper rules (mDNS, some game traffic, UPnP) — document as limitation.
- Avoid Wi-Fi-only for cluster/HA corosync links — latency/jitter unsuitable.

## 5. Ethernet coexistence

- `bcma`/`tg3` for the BCM57766 works in-tree; detect script and installer treat it as a normal NIC.
- Design the ifupdown2 config so Ethernet remains `auto` + DHCP and Wi-Fi is `allow-hotplug` — losing Wi-Fi never strands a wired install, and vice versa.

## 6. Summary table

| Need | Wi-Fi-capable? | Mechanism |
|---|---|---|
| Host mgmt/uplink | Yes | `wl` + supplicant, DHCP/static |
| VM/LXC internet | Yes | NAT or routed on separate bridge |
| VM/LXC on same L2 as LAN | No | would require 4addr/WDS — unsupported by `wl` |
| Cluster/HA traffic | Discouraged | jitter/roaming |
| Installer-time network | Only with ISO mod | see installer-integration-design.md |
