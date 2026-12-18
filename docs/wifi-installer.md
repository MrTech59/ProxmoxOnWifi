# Wi-Fi Installer Stage — Integrated GUI Configuration (T5 / Milestone 4)

**Date:** 2026-12-18 (T5 rework: F1/F2)
**Scope:** Proxmox VE 9.3-1 (`proxmox-ve_9.3-1.iso`, SHA-256 `cc4fc97b…50bd36`), kernel `7.0.14-30-pve`, graphical installer (`/usr/bin/proxinstall`) and `pve-installer.squashfs` live overlay
**Consumes:** T4 live payload (`docs/wifi-payload-integration.md`, commit `8f199b3`) which provides `wl.ko`, `cfg80211`, regulatory DB and the live `wpa_supplicant`/`wpa_cli`/`wpa_passphrase`/`iw`/`rfkill` tools
**Verified environment:** WSL2 Debian 13.5 (trixie), Perl 5.40, GNU patch, shellcheck
**Status:** The Wi-Fi stage is wired into the Perl/GTK `proxinstall` workflow, injected by `iso/inject-wifi-installer.sh` (called from `iso/inject-wifi-live.sh`), and exercised by mocked backend + GUI/backend integration tests against the real Perl module and real shell backend. T5 rework: live-invoked scripts avoid bash process substitution (the live initrd has no `/dev/fd`), and DHCP uses a generated `dhclient.conf` timeout compatible with ISC `dhclient` 4.4.3-P1 instead of the invalid `-timeout` flag. A full interactive X/GTK run in QEMU belongs to T9; physical Mac mini BCM4360 testing belongs to T10. Target-network persistence is T6.

## 1. What T5 adds (and what it leaves alone)

| Layer | Added / modified | Notes |
|---|---|---|
| Live stage CLI | `installer/wifi/bin/pwe-wifi-stage.sh` + `lib/pwe-wifi-{common,backend,persist,ui}.sh` injected to `/usr/share/proxmox-wifi/` | Uses the T4 live tools (`iw`, `wpa_supplicant`, `wpa_cli`, `wpa_passphrase`, `rfkill`, `dhclient`). No NetworkManager or iwd exists in the live environment and none is added. |
| GTK frontend module | `installer/wifi/proxmox/Proxmox/Install/WiFi.pm` → `/usr/share/perl5/Proxmox/Install/WiFi.pm` | Adapter detection, scan display, SSID selection, WPA2 passphrase dialog, connect/verify, error reporting, retry, hidden SSID, static IPv4 dialog, Ethernet fallback, Config/RunEnv handoff. |
| Installer help page | `installer/wifi/templates/wifi.htm` → `/var/lib/proxmox-installer/html/wifi.htm` | Same HTML/CSS style as `ipconf.htm`; loaded by `Proxmox::UI::display_html('wifi.htm')`. |
| Installer core | `installer/wifi/proxmox/patches/proxinstall-wifi.patch` applied to `/usr/bin/proxinstall` | Adds `use Proxmox::Install::WiFi;`, a **conditional** `wifi` step before `ipconf` (only inserted when `/sys/class/net/*/{wireless,phy80211}` exists), `create_wifi_view()`, and routes the password step through the step table instead of hard-coding `create_ipconf_view()`. |
| Injection | `iso/inject-wifi-installer.sh`, called automatically at the end of `iso/inject-wifi-live.sh` | Fail-closed, idempotent copies + patch + verification; requires the T4 live tools and `wl.ko`. |
| Target network persistence | **Not in T5** | T6 owns the installed-system hook. T5 hands off the selected connection through `Config` and `/run/proxmox-wifi/{result.env,psk}`. |
| `Config.pm` schema | **Unchanged** | No new keys; the compiled TUI/auto-installer frontends keep working for standard installs. |
| `Proxmox::Install::extract_data()` / `Install.pm` T4 hook | **Unchanged** | T4's payload hook still runs after package configuration. |
| Boot chain, signed shim/GRUB, kernel, live initrd, target package pool | **Unchanged** | `pve-base.squashfs`, `/boot/*`, `/proxmox/packages` are untouched by T5. |

TUI (`proxmox-tui-installer`) and auto-installer (`proxmox-auto-installer`) are compiled Rust binaries that do not call `proxinstall` or `WiFi.pm`. They receive no Wi-Fi UI in T5; their wired/auto paths are unchanged and the added `Config` fields are not required by them.

## 2. Live runtime and backend contract

The stage runs inside the merged live overlay (`pve-installer.squashfs` over `pve-base.squashfs`) after `unconfigured.sh` started udev, mounted `/run`, and launched `proxinstall`. T4's module metadata/blacklist and `wl.ko` provide the wireless interface (nominally `wlan0`); T4's tools provide scanning, WPA2 authentication and regulatory data.

Commands (`pwe-wifi-stage.sh`):

| Command | Behavior |
|---|---|
| `detect [--format table\|tsv]` | Lists detected wireless interfaces from `/sys/class/net` (`wireless`/`phy80211`) plus `iw dev`, with driver, MAC and operstate. TSV columns: `name`, `driver`, `mac`, `state`. |
| `scan [--iface IF] [--method auto\|iw\|iwlist\|wpa] [--format table\|tsv]` | Brings the interface up, unblocks rfkill, scans with `iw dev IF scan` (fallback `iwlist` if present, then `wpa_supplicant` + `wpa_cli`). TSV columns: `ssid`, `security` (`WPA2`/`WPA`/`WEP`/`Open`), `signal`, `freq`, `bssid`. Empty scan succeeds with zero lines; failure reports rfkill state when the radio is soft-blocked. |
| `connect --iface IF --ssid SSID (--psk-stdin \| --psk-file FILE \| --open) [--method dhcp\|static] [--cidr CIDR --gateway IP --dns LIST] [--timeout SEC] [--verify-mode lan\|full] [--verify-host HOST]` | Validates inputs, clears any stale result/PSK, starts `wpa_supplicant` with a mode-0600 config (`key_mgmt=WPA-PSK`, `proto=RSN`, `pairwise/group=CCMP`, `scan_ssid=1`), waits for `wpa_state=COMPLETED`, configures DHCP or static IPv4, verifies the gateway (and optional DNS/full hostname), then writes `result.env` and `psk` (WPA2 only). Exit codes: `2` validation, `10` interface, `11` scan/association, `12` authentication/association, `13` DHCP/address, `14` connectivity, `20` missing tools. |
| `status [--format kv\|tsv]` | Reports the last successful result (`status`, `interface`, `ssid`, `method`, `ip`, `prefix`, `gateway`, `dns`, `verify`); fails if no successful result exists. |
| `disconnect [--iface IF]` | Stops the supplicant, releases DHCP, flushes IPv4 and removes `result.env` and `psk`, so an Ethernet fallback or failed retry cannot persist stale Wi-Fi state. |
| `export-config --target-root DIR` / `--print` | Renders the persistent ifupdown2 drop-in `etc/network/interfaces.d/zz-proxmox-wifi` (mode 0600) from the result, hashing the PSK with `wpa_passphrase`. Tested helper for T6; not invoked by T5's GUI flow. |
| `run [--scan-method M] [--verify-mode MODE] [--max-retries N] [--ethernet]` | Whiptail/plain-console interactive adapter used for console usage and mocked tests of retry/Ethernet fallback; the graphical installer uses `WiFi.pm` instead. |

Runtime state under `/run/proxmox-wifi` (directory mode `0700`, files mode `0600`):

- `result.env` — shell-quoted, **non-secret** connection result (`status=connected`, interface, SSID, method, IP/prefix, gateway, DNS, verify, timestamp).
- `psk` — WPA2 passphrase (absent for open networks and after failure/disconnect).
- `wpa_supplicant-IFACE.conf` / `.pid` / `.log` — runtime supplicant state.
- `scan.tsv` — latest scan result.
- `dhclient-IFACE.pid` / `.leases` — DHCP state and DNS source.
- `dhclient-IFACE.conf` — generated mode-0600 ISC dhclient configuration (`timeout N;`) passed with `-cf`.

### Live environment constraints (T5 rework F1/F2)

- **No `/dev/fd` in the live installer:** the initrd mounts devtmpfs over `/dev`, hiding the base `/dev/fd -> /proc/self/fd` symlink. Bash process substitution fails there (`/dev/fd/63: No such file or directory`), which broke `detect` in the T9 QEMU run. `wifi_detect_interfaces()` captures `iw dev` output first and feeds it with a here-string; no live-invoked T5 script uses process substitution. `test-pwe-wifi-stage.sh` guards the scripts statically and runs `detect` in a mount namespace whose `/dev` tmpfs has no `/dev/fd`.
- **ISC dhclient timeout:** isc-dhcp-client 4.4.3-P1 (the package in the live ISO) rejects `-timeout` with `Unknown command: -timeout`. `wifi_configure_dhcp()` writes `timeout N;` to `dhclient-IFACE.conf`, runs `dhclient -1 -v -cf CONF -pf PID -lf LEASES IFACE` under `timeout --kill-after=5 $((N+5))`, releases the tracked lease, removes the stale lease file and flushes IPv4 on the interface first so retries/reconnects perform a fresh DHCPDISCOVER rather than renewing an old lease until the hard cap.

### Credential handling

- The GTK module never passes the passphrase on a command line or through `run_command`'s stdin/log helper (which logs stdin contents). It writes the PSK to a mode-0600 `File::Temp` file, invokes `pwe-wifi-stage.sh connect --psk-file PATH`, and unlinks the file immediately after the call. A component test asserts the passphrase never appears in any recorded process argument.
- `Proxmox::Sys::Command::run_command` logs only the `--psk-file` path. Backend errors and `result.env` never include the passphrase.
- `wpa_supplicant-IFACE.conf` and `/run/proxmox-wifi/psk` are mode 0600 in a mode-0700 directory on tmpfs.
- `export-config` writes a mode-0600 `interfaces.d` drop-in with the `wpa_passphrase`-hashed PSK (never plaintext when `wpa_passphrase` is available; it is present in the T4 live payload).

## 3. Graphical installer workflow

### Step insertion

`proxinstall-wifi.patch` inserts the `wifi` step immediately before `ipconf` **only** when sysfs shows a wireless interface at `proxinstall` startup:

```perl
if (grep { -d $_ || -e $_ } glob('/sys/class/net/*/wireless'), glob('/sys/class/net/*/phy80211')) {
    my ($ipconf_idx) = grep { $steps[$_]->{step} eq 'ipconf' } 0 .. $#steps;
    splice(@steps, $ipconf_idx, 0, { step => 'wifi', html => 'wifi.htm', function => \&create_wifi_view });
}
```

On Ethernet-only machines (including QEMU without a wireless device), `@steps` is byte-for-byte the stock flow (`intro → hdsel → country → password → ipconf → ack → extract`); Previous/Next navigation and every stock page are unchanged. The password view now calls `$steps[$step_number]->{function}->()` after incrementing instead of hard-coding `create_ipconf_view()`, which resolves to `create_wifi_view` when present and to `create_ipconf_view` when not. `create_wifi_view()` calls `cleanup_view()`, `Proxmox::UI::display_html('wifi.htm')`, packs the box returned by `WiFi::create_view($gtk_state)`, and sets Next to advance after `WiFi::validate()`.

### Page behavior (`WiFi.pm`)

1. **Detection**: `pwe-wifi-stage.sh detect --format tsv`. Zero interfaces → status “No wireless interfaces detected. Choose Use Ethernet to continue.”, Connect/Rescan/Hidden/Static disabled, Ethernet enabled. One interface → shown as a label; multiple → interface combo.
2. **Scan**: run after `create_wifi_view()` packs the box (via `Glib::Timeout->add(0, ...)`) so “Scanning …” is visible. Results populate the SSID combo with security, signal and frequency; the first network is selected and Connect is enabled. Empty scan → “No wireless networks found on IF …”, Connect disabled. Scan failure → red “Scan failed: …” (includes rfkill hint when soft-blocked) and no stale list.
3. **Connect**: user selects an SSID and presses **Connect**. Open networks require confirmation. WEP and WPA(TKIP) are refused with a clear message (WPA2-PSK is the supported encrypted mode). WPA2 networks open a masked passphrase dialog (cancel returns to the page). Hidden networks use the **Hidden Network…** dialog (SSID + WPA2 passphrase). Static IPv4 can be preconfigured via **Static IP…** (empty fields = DHCP). The backend is invoked with `--timeout 30`, the chosen method and the PSK via `--psk-file`.
4. **Success**: `WiFi.pm` reads `pwe-wifi-stage.sh status --format tsv` and applies the handoff (below); status turns green “Connected to 'SSID' on IF. Press Next to continue, or Connect to change networks.” Next passes `validate()`.
5. **Failure**: backend error lines (`[proxmox-wifi] error: …`, e.g. `authentication/association failed … check the WPA2 passphrase … last wpa_state=SCANNING`) are shown both in the red status label and in an error dialog. `result.env`/`psk` are absent and `validate()` blocks Next. The selected SSID remains selected, so pressing **Connect** again retries the same network without reselecting it; Rescan/Hidden/Static/Ethernet remain available.
6. **Ethernet fallback**: **Use Ethernet** disconnects the live Wi-Fi connection (supplicant, DHCP, IPv4 flush), clears saved result/PSK, restores the baseline `mngmt_nic`/`cidr`/`gateway`/`dns` and RunEnv interface state captured before the Wi-Fi stage, and marks the stage valid so the stock `ipconf` page runs as on a wired install.
7. **Re-entering the page** (Previous from `ipconf`): detection/scanning runs again, and an existing successful `result.env` for the selected interface is marked connected in green so Next remains usable; Change networks by connecting again.
8. **Multiple adapters**: selecting another interface in the combo changes `--iface`; a live connection on a different interface is disconnected before the new attempt.

### Handoff to the stock network page and installer

On success `WiFi.pm::apply_connection()` writes only stock `Proxmox::Install::Config` keys (no schema changes):

- `mngmt_nic` = connected wireless interface
- `cidr` = `<ip>/<prefix>` from the backend result
- `gateway` = gateway from DHCP/static (unset if none)
- `dns` = first DNS server from the lease/static list; falls back to the gateway when none was provided

It also updates the in-memory `Proxmox::Install::RunEnv` interface entry (`state = UP`, `addresses = [{ family => inet, address, prefix }]`) so the stock `create_ipconf_view()` displays the associated interface and prefills the management interface, IP/CIDR, gateway and DNS from `Config`. If the boot-time RunEnv cache did not contain the interface, a synthetic entry is added **without** `pinned_id` (the pin map cannot know it), and removed on Ethernet fallback. The stock `ipconf` page remains the place where hostname/domain and final values are reviewed/edited before `ack`/`extract`.

`extract_data()` therefore receives the wireless interface as `mngmt_nic` with the live address/gateway/DNS. Target network layout (unbridged Wi-Fi uplink, interface naming/pinning reconciliation, DNS persistence, automatic boot reconnect, guest NAT) is T6/T7's responsibility; T5 does not write `/etc/network/interfaces*` or `/root` target files.

## 4. Installed files in `pve-installer.squashfs`

`iso/inject-wifi-installer.sh <installer-root>` (also called by `iso/inject-wifi-live.sh`) adds:

```text
usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh              (0755)
usr/share/proxmox-wifi/lib/pwe-wifi-common.sh             (0644)
usr/share/proxmox-wifi/lib/pwe-wifi-backend.sh            (0644)
usr/share/proxmox-wifi/lib/pwe-wifi-persist.sh            (0644)
usr/share/proxmox-wifi/lib/pwe-wifi-ui.sh                 (0644)
usr/share/proxmox-wifi/templates/interfaces-wifi.tpl      (0644)
var/lib/proxmox-installer/html/wifi.htm                   (0644)
usr/share/perl5/Proxmox/Install/WiFi.pm                   (0644)
usr/bin/proxinstall                                       (minimal patch)
```

Prerequisites checked before any write: `usr/bin/proxinstall`, `/var/lib/proxmox-installer/html`, `Proxmox/Install.pm`, T4 tools (`usr/sbin/wpa_supplicant`, `wpa_cli`, `iw`, `rfkill`, `usr/bin/wpa_passphrase`) and `usr/lib/modules/*/updates/dkms/wl.ko`. Preflight verifies absent/identical destinations and a clean `patch --dry-run`; conflicting files or a partially patched/modified `proxinstall` abort without changes. Re-running with identical files is a no-op; verification checks content hashes, modes, `bash -n` and the exact `proxinstall` marker counts/step routing.

`installer/wifi/proxmox/patches/html-Makefile-wifi.patch` adds `wifi.htm` to the installer HTML `Makefile` for source builds; the live ISO tree installs the page directly under `html/`.

## 5. Exact commands (WSL Debian 13.5)

```bash
cd /mnt/g/Dev/ProxmoxWifiEdition
ISO=/mnt/g/pwe-t2/proxmox-ve_9.3-1.iso
WORK=/var/tmp/pwe-t5                       # ignored scratch, outside the repo
ISO_TREE=/var/tmp/pwe-t4/iso-tree          # from T4 build, contains the two libnl pool debs

# 1. Verify/extract the official installer (see docs/wifi-payload-integration.md §6)
echo "cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36  $ISO" | sha256sum -c -
mkdir -p "$WORK"
xorriso -osirrox on -indev "$ISO" \
    -extract /pve-installer.squashfs "$WORK/pve-installer.squashfs"
unsquashfs -no-progress -d "$WORK/installer-sqfs" "$WORK/pve-installer.squashfs"

# 2. T4 payload + T5 installer stage injection (T8 consumes this same command)
bash iso/build-wifi-payload.sh --iso-tree "$ISO_TREE"    # or reuse verified /var/tmp/pwe-wifi-payload/payload
bash iso/inject-wifi-live.sh "$WORK/installer-sqfs" /var/tmp/pwe-wifi-payload/payload
#   -> runs inject-wl-installer.sh, copies T4 live files, patches Install.pm,
#      runs inject-wifi-installer.sh (stage files + proxinstall patch),
#      then verify-wifi-payload.sh --installer-root

# 3. Standalone stage injection on an already T4-injected tree (idempotent)
bash iso/inject-wifi-installer.sh "$WORK/installer-sqfs"

# 4. Syntax-check the patched Perl files using the installer's Perl modules
#    (Gtk3/Glib/WebKit2 XS are not loadable headless; minimal stub packages
#    satisfy compile-time `use` while real Proxmox modules come from the tree)
STUB=/tmp/pwe-perl-stub
mkdir -p "$STUB/Gtk3"
printf 'package Gtk3;\n1;\npackage Gtk3::Gdk;\nuse constant { KEY_ISO_Left_Tab=>0xffe9, KEY_Shift_L=>0xffe1, KEY_Tab=>0xff09, KEY_Left=>0xff51, KEY_Right=>0xff53, KEY_BackSpace=>0xff08, KEY_Delete=>0xffff, KEY_KP_0=>0xffb0, KEY_KP_9=>0xffb9 };\n1;\n' > "$STUB/Gtk3.pm"
printf 'package Glib;\n1;\npackage Glib::Timeout;\n1;\n' > "$STUB/Glib.pm"
printf 'package Gtk3::WebKit2;\n1;\n' > "$STUB/Gtk3/WebKit2.pm"
PERL5LIB="$STUB:$WORK/installer-sqfs/usr/share/perl5:$WORK/installer-sqfs/usr/lib/x86_64-linux-gnu/perl5/5.40" \
    perl -c "$WORK/installer-sqfs/usr/bin/proxinstall"
PERL5LIB="$STUB:$WORK/installer-sqfs/usr/share/perl5:$WORK/installer-sqfs/usr/lib/x86_64-linux-gnu/perl5/5.40" \
    perl -c "$WORK/installer-sqfs/usr/share/perl5/Proxmox/Install/WiFi.pm"
PERL5LIB="$STUB:$WORK/installer-sqfs/usr/share/perl5:$WORK/installer-sqfs/usr/lib/x86_64-linux-gnu/perl5/5.40" \
    perl -c "$WORK/installer-sqfs/usr/share/perl5/Proxmox/Install.pm"

# 5. Component and GUI/backend integration tests (mocked tools, no hardware)
bash tests/run-component-tests.sh
bash installer/wifi/tests/test-pwe-wifi-stage.sh   # backend, /dev/fd-absent detect, real-dhclient config check, interactive flow
perl installer/wifi/tests/test-wifi-ui.pl          # WiFi.pm + real stage backend, stubbed GTK
bash iso/tests/test-wifi-installer-inject.sh       # injection script fixture/idempotency/fail-closed
shellcheck -S warning -x iso/inject-wifi-installer.sh iso/inject-wifi-live.sh \
    installer/wifi/bin/pwe-wifi-stage.sh installer/wifi/lib/*.sh
```

T8's build entry point (`build/build-wifi-iso.sh`, `docs/iso-build.md`) runs the combined `iso/inject-wifi-live.sh` on the extracted `pve-installer.squashfs` tree before repacking (`mksquashfs` zstd-19/1 MiB/xattrs); T5 itself does not repack the ISO or modify the initrd.

Manual debug inside a running live installer (`proxdebug` shell or tty3):

```bash
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh detect
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh scan --iface wlan0 --format table
rfkill list; rfkill unblock wifi
printf 'passphrase\n' | /usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh connect \
    --iface wlan0 --ssid 'MyNetwork' --psk-stdin --method dhcp
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh status --format tsv
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh disconnect --iface wlan0
```

## 6. Verification evidence (WSL2 Debian 13.5)

| Check | Result |
|---|---|
| `iso/tests/test-wifi-installer-inject.sh` | 28 passed / 0 failed: file injection, modes/hashes, patch markers, stock steps preserved, idempotent second run, missing-root/non-installer/missing-tool/missing-wl/conflicting-file/partial-patch/unsupported-installer failures |
| `installer/wifi/tests/test-pwe-wifi-stage.sh` | 82 passed / 0 failed / 0 skipped (real `dhclient` installed in WSL): detection/no-adapter, scan/empty scan/scan failure+rfkill message, DHCP/static WPA2 connect, wrong password (exit 12, stale state cleared), retry succeeds, DHCP failure (13), gateway verification failure (14), open network, disconnect cleanup, validation exit codes, DHCP/static/open persistence export (mode 600, hashed PSK, no plaintext), interactive `run` no-adapter/Ethernet/max-retries/retry flow. Rework coverage: static no-process-substitution guard; `detect` succeeds in a mount namespace with `/dev/fd` absent; strict dhclient mock rejects `-timeout` and requires `-cf` with `timeout N;`; generated `dhclient-wlan0.conf` has `timeout 2;` and mode 600; real ISC dhclient 4.4.3-P1 accepts the generated config and flags |
| `installer/wifi/tests/test-wifi-ui.pl` | 11 scenarios, 123 checks, 0 failed: real `WiFi.pm` + real `pwe-wifi-stage.sh` with mocked `iw`/`wpa_*`/`dhclient`/`ip`/`ping`/`rfkill` and stubbed Gtk3/Proxmox modules. Covers detection, scan labels/status, WPA2 DHCP success + Config/RunEnv handoff (including generated `dhclient-wlan0.conf` with `timeout 30;` and mode 600), wrong password dialog diagnostics + retry without reselect, empty scan, no adapter, rfkill scan failure, Ethernet fallback restoring baseline Config/RunEnv and clearing state, static IP dialog + backend args, hidden SSID, open network with confirmation, short-passphrase validation, multiple adapters with synthetic RunEnv entry/rollback, PSK never in argv and temp file removed |
| Real ISC dhclient DHCP exchange (`wifi_configure_dhcp`, WSL netns + dnsmasq) | isc-dhclient 4.4.3-P1 with generated `timeout 5;` config: lease `10.99.0.54/24`, gateway `10.99.0.1`, DNS `10.99.0.1`, rc 0; config mode 600; with no DHCP server and `--timeout 2`, returns exit 13 in 9 s (bounded by config timeout + hard cap) instead of stalling 60 s |
| Real official `proxmox-ve_9.3-1.iso` extraction (`pve-installer.squashfs`) | `unsquashfs` tree injected via `iso/inject-wifi-live.sh` (T4 payload + T5 stage): exit 0, T4 verifier 57 passed / 0 failed; `inject-wifi-installer.sh` markers present and idempotent; patched `proxinstall`, `WiFi.pm`, `Install.pm` pass `perl -c` with live-tree Proxmox modules + Gtk3/Glib/WebKit2 compile stubs |
| Static checks | `bash -n` all shell scripts in the component runner; `shellcheck -S warning -x` clean on the T5 ISO/stage scripts; `git diff --check` clean |
| Full component test runner (T5 rework, after T6 rework F1/F3/F4 and T7 rework F1) | `PWE_REQUIRE_NETNS=1 bash tests/run-component-tests.sh`: bash -n 40 scripts; `test-wifi-payload.sh` 32/0, `test-build-wifi-iso.sh` 21/0, `test-wifi-installer-inject.sh` 28/0, `test-guestnet-live.sh` 35/0, `test-hostnet-hook.sh` 81/0, `test-pwe-wifi-stage.sh` 82/0, `host-net` 241/0, `guest-net` 227/0, `guest-net sim` 28/0, `test-wifi-ui.pl` 11 scenarios/123 checks 0 failed |

### Verified gaps / limitations

- **Real GTK display run not exercised in T5:** `WiFi.pm` runs against fake Gtk3 widgets in tests and compiles against real shape of the stock installer modules; actual widget rendering/event loop in the live X session is verified by T9 (QEMU BIOS/UEFI) and T10 (Mac mini). No screenshots or hardware success are claimed here. The T5 rework is included in the T8 rework ISO (`docs/iso-build.md`); T9 QEMU re-run remains pending, and the `/dev/fd` test and real-dhclient checks above are host-side.
- **Target persistence:** T5 stores the selection (`/run/proxmox-wifi`) and populates stock `Config`; writing target network configuration, unbridged Wi-Fi uplink, DNS/reconnect/fallback and interface-name pinning reconciliation is T6. Stock `generate_ifupdown2_config()` still works on the Ethernet path; on the Wi-Fi path it will emit the stock `vmbr0` over `mngmt_nic` until T6 replaces/handles the Wi-Fi management layout. Do not deploy a Wi-Fi-only ISO before T6/T8.
- **Frontend scope:** GUI only. TUI and auto-installer binaries have no Wi-Fi stage; wired/auto installs remain functional. Auto-install over Wi-Fi is not supported in T5.
- **Addressing scope:** IPv4 DHCP or static; static IPv6 and WPA3/802.1X are not implemented. `Config` carries one DNS server (first from the list). Hidden SSIDs assume WPA2-PSK (open hidden networks use the CLI `--open`).
- **Live interface naming:** `wl` may expose `wlan0` or a predictable name depending on udev/stock pinning; tests use `wlan0`. T6 must reconcile `result.env` interface names with PVE pinning (`.link`) and T10 must confirm on Macmini7,1.
- **Secure Boot:** T4's unsigned `wl.ko` is rejected under UEFI Secure Boot lockdown; disable Secure Boot or MOK-sign for T10 (see `docs/wifi-driver.md`).
- **Linux Mint host:** still unreachable from this session; all commands above were verified in WSL2 Debian 13.5. Run the same commands on Mint before release.

## 7. User flow and recovery summary

- **Normal Wi-Fi install:** boot ISO → standard steps through root password → Wireless Network Configuration → press Connect on network → enter WPA2 passphrase → wait for association/DHCP/connectivity check → status turns green → Next → stock ipconf shows the wireless interface with its live IP/gateway/DNS prefilled → review hostname/domain → Next → summary/Install.
- **Wrong password / association failure:** red status + error dialog names the authentication failure and suggests checking the passphrase/SSID/signal; result/PSK cleared; press Connect again to retry (or Rescan for another network, Hidden Network…, Static IP…, or Use Ethernet).
- **DHCP timeout / no lease:** association succeeded but no IPv4 answer arrives within the chosen timeout; the red error says `DHCP did not provide an IPv4 address on IF within Ns`, old lease/address are discarded, and pressing Connect again retries cleanly with a fresh DHCPDISCOVER (or configure Static IP… / Use Ethernet).
- **No networks / radio blocked:** empty scan disables Connect; scan failure shows rfkill hint; `rfkill unblock wifi` from the debug shell or rescan; Ethernet remains available.
- **No wireless adapter:** Wi-Fi step is not inserted at all on Ethernet-only installs; if an adapter disappears at runtime, the page shows the no-adapter status with only Use Ethernet active.
- **Switching to Ethernet after a Wi-Fi connection:** Use Ethernet disconnects live Wi-Fi, clears saved credentials/result and restores pre-Wi-Fi Config/RunEnv values so the standard wired `ipconf`/install path is unaffected.
- **Manual recovery:** `pwe-wifi-stage.sh disconnect --iface wlan0` clears state; `status` fails after a failed/disconnected attempt; logs are in `/run/proxmox-wifi/wpa_supplicant-IFACE.conf.log` and `/tmp/install.log` (passphrase is not logged).
