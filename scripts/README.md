# scripts — target hardware audit utilities

| Script | Purpose |
|---|---|
| `detect-macmini-hardware.sh` | Read-only hardware audit to run on the Mac mini (live environment or installed Linux). Reports OS, PCI/USB devices, network/wireless interfaces, driver modules, rfkill and relevant kernel messages. Does not install packages, load modules, change networking or print Wi-Fi credentials. |
| `install-cockpit.sh` | Quick Cockpit web console install for Debian/Ubuntu from official APT packages: enables `cockpit.socket`, opens 9090/tcp when ufw/firewalld is active, prints the HTTPS URL. Installs core Cockpit without recommends; adds `cockpit-networkmanager` only when NetworkManager is active or `--with-networkmanager` is passed. `--dry-run` prints commands without changing the host. |

## Usage

```bash
bash scripts/detect-macmini-hardware.sh
bash scripts/detect-macmini-hardware.sh --output hardware-report.txt
bash scripts/detect-macmini-hardware.sh --help
```

```bash
sudo bash scripts/install-cockpit.sh
sudo bash scripts/install-cockpit.sh --with-networkmanager
sudo bash scripts/install-cockpit.sh --no-firewall
bash scripts/install-cockpit.sh --dry-run
```

Reports can contain MAC/IP addresses and kernel log details; review them before publishing. Build-environment bootstrap and checks live in `build/`, not here.
