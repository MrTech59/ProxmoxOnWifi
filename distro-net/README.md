# distro-net — normal Linux distro host Wi-Fi adapters

`bin/pwe-distro-net-apply.sh` provisions host Wi-Fi persistence for normal
Debian/Ubuntu hosts (Phase 3 Tier 1). It writes only host Wi-Fi configuration;
it does not create Proxmox `vmbr0`/`vmbr100` bridges, guest NAT, PDM setup, or
Proxmox-specific paths.

## Backends

| Backend | Config file written | Activation | Removal |
|---|---|---|---|
| `networkmanager` | `etc/NetworkManager/system-connections/pwe-wifi.nmconnection` (0600) | `nmcli connection reload` + `nmcli connection up id pwe-wifi` | removes profile, reloads NM |
| `netplan` | `etc/netplan/90-pwe-wifi.yaml` (0600) | `netplan apply` | removes file, `netplan apply` |
| `ifupdown` | `etc/network/interfaces.d/pwe-wifi` (0600) + ensures `source /etc/network/interfaces.d/*` in `etc/network/interfaces` | `ifdown IFACE || true` + `ifup IFACE` | removes drop-in, `ifdown IFACE` |

`--backend auto` (default) chooses:
- Ubuntu + `netplan` → `netplan`
- running NetworkManager (`systemctl is-active NetworkManager` or `nmcli general status`) → `networkmanager`
- `netplan` available → `netplan`
- `ifup` + `/etc/network/interfaces` → `ifupdown`
- fallback to installed `nmcli` or `ifup`; otherwise fails closed.

Secrets: secured Wi-Fi stores the passphrase only in the mode-0600 backend
config (for ifupdown it is hashed with `wpa_passphrase`); `/etc/pwe-wifi/host.env`
is mode 0644 and holds non-secret metadata only.

## Files written (under `--root`, default `/`)

- backend profile (above)
- `/etc/pwe-wifi/host.env` — `PWE_DISTRO_NET_BACKEND`, `PWE_DISTRO_NET_CONNECTION`,
  `PWE_DISTRO_WIFI_IFACE`, `PWE_DISTRO_WIFI_SSID`, `PWE_DISTRO_WIFI_METHOD`
- `/usr/local/sbin/pwe-wifi-recover` — backend reconnect script
- `/usr/local/sbin/pwe-wifi-verify` — writes `/run/pwe-wifi/host-status.env`
  (`status`, `interface`, `operstate`, `ipv4`), exits non-zero without IPv4
- `/etc/systemd/system/pwe-wifi-recover.service`
- `/etc/systemd/system/pwe-wifi-verify.service`
- wants symlinks under `/etc/systemd/system/multi-user.target.wants/`

When applying to `/` without `--no-activate`, the backend is activated and the
services are enabled (`systemctl daemon-reload`/`enable` when systemd is
present). `--root DIR` with `--no-activate` is used by installer staging tests.

## Usage

```bash
# apply
sudo bash bin/pwe-distro-net-apply.sh --iface wlan0 --ssid "HomeWiFi" \
    --psk-file /root/wifi.psk --backend auto --method dhcp

# static example
sudo bash bin/pwe-distro-net-apply.sh --iface wlan0 --ssid "HomeWiFi" \
    --psk-file /root/wifi.psk --method static \
    --cidr 192.168.1.50/24 --gateway 192.168.1.1 --dns 192.168.1.1

# open network (insecure)
sudo bash bin/pwe-distro-net-apply.sh --iface wlan0 --ssid "OpenNet" --open

# remove persistent config + runtime units (backend auto-detected from host.env)
sudo bash bin/pwe-distro-net-apply.sh --remove --backend auto
```

## Tests

`bash distro-net/tests/test-distro-net.sh` — 33 checks across backend rendering,
escaping, modes, secrets/metadata, detection, activation/removal mocks,
validation fail-closed cases, and recovery/verify units. Registered in
`tests/run-component-tests.sh`.
