# scripts — target hardware audit utilities

| Script | Purpose |
|---|---|
| `detect-macmini-hardware.sh` | Read-only hardware audit to run on the Mac mini (live environment or installed Linux). Reports OS, PCI/USB devices, network/wireless interfaces, driver modules, rfkill and relevant kernel messages. Does not install packages, load modules, change networking or print Wi-Fi credentials. |
| `install-cockpit.sh` | Quick Cockpit web console install for Debian/Ubuntu from official APT packages: enables `cockpit.socket`, opens 9090/tcp when ufw/firewalld is active, prints the HTTPS URL. Installs core Cockpit without recommends; adds `cockpit-networkmanager` only when NetworkManager is active or `--with-networkmanager` is passed. `--dry-run` prints commands without changing the host. |
| `install-ssh.sh` | Install OpenSSH server on Debian/Ubuntu via APT (`openssh-server`, `openssh-client`; APT resolves all dependencies). Enables `ssh.service` (or existing `ssh.socket`), opens 22/tcp in active ufw/firewalld, validates `sshd -t` and port 22, prints effective auth settings and connect URL. Writes `/var/log/pwe-ssh-install-<UTC>-<pid>.log` and `/var/log/pwe-ssh-install-result.txt` when root (temp dir for non-root dry runs). Optional `--allow-root-password` drop-in, `--no-firewall`, `--dry-run`, `--log-dir`. |
| `build-ssh-offline-bundle.sh` | Build an offline OpenSSH installer zip for Debian 13 (`dist/pwe-ssh-offline-debian-13-amd64.zip` + `.sha256`): downloads the 26-package Debian 13 stable closure via `apt-get download`, adds 4 SHA256-pinned trixie-backports OpenSSH packages from the official deb.debian.org pool, stages `install.sh`, `debs/`, manifest, README, and `SHA256SUMS`. |
| `ssh-offline-install.sh` | Template copied into the offline SSH bundle as `install.sh`. Verifies `SHA256SUMS`, selects the bundled OpenSSH variant matching any installed `openssh-client` (stable or trixie-backports), installs bundled `.deb`s offline with `dpkg` (one package at a time, skipping matching installed packages and other OpenSSH variants), enables `ssh.service`/`ssh.socket`, opens firewall if active, validates `sshd -t`; writes logs to `<bundle>/logs/install-<UTC>-<pid>.log` and `logs/install-result.txt` (fallback and root last-run copy `/var/log/pwe-ssh-offline-install.log`, synced before exit); supports `--allow-root-password`, `--no-firewall`, `--dry-run`, `--log-dir`. |
| `set-debian-fastest-mirror.sh` | Benchmarks official Debian mirrors from `https://www.debian.org/mirror/list` (per-country aliases + `deb.debian.org` by default; `--all` for every listed mirror) and rewrites Debian archive URIs in `/etc/apt/sources.list` and `/etc/apt/sources.list.d/*.sources\|*.list`. Leaves `security.debian.org/debian-security` unchanged, backs up sources under `/var/backups/pwe-apt-sources-<timestamp>/`, and verifies with `apt-get update` (rolls back on failure). Supports `--dry-run`, `--timeout`, `--jobs`, `--no-update`. |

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

```bash
sudo bash scripts/install-ssh.sh
sudo bash scripts/install-ssh.sh --allow-root-password
sudo bash scripts/install-ssh.sh --no-firewall
bash scripts/install-ssh.sh --dry-run
# logs: /var/log/pwe-ssh-install-<UTC>-<pid>.log + pwe-ssh-install-result.txt
```

```bash
bash scripts/build-ssh-offline-bundle.sh
# output: dist/pwe-ssh-offline-debian-13-amd64.zip (+ .sha256)
```

```bash
sudo bash scripts/set-debian-fastest-mirror.sh
sudo bash scripts/set-debian-fastest-mirror.sh --all
bash scripts/set-debian-fastest-mirror.sh --dry-run
```

Reports can contain MAC/IP addresses and kernel log details; review them before publishing. Build-environment bootstrap and checks live in `build/`, not here.
