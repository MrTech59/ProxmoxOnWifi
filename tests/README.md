# tests — automated component and integration checks

Component tests live next to the component they exercise:

- `iso/tests/test-wifi-payload.sh` — mocked T4 payload hook: install/idempotency/repair/conflict, missing cfg80211/driver fail-closed, package registration, entry-point failures.
- `iso/tests/test-wifi-installer-inject.sh` — T5 stage injection into a synthetic installer tree: file/mode/hash checks, proxinstall patch markers, idempotency, missing-tool/missing-wl/conflict/partial-patch fail-closed cases.
- `iso/tests/test-hostnet-hook.sh` — T6 `inject-hostnet-live.sh` live injection (modes, idempotency, conflict/stale-payload fail-closed) plus `pwe-wifi-payload-apply.sh` target-hook integration with a synthetic payload/target: selected Wi-Fi renders persistent config/units; no Wi-Fi result leaves `/etc/network/interfaces` and `/etc/resolv.conf` untouched (Ethernet fallback); missing host-net hook fails closed.
- `installer/wifi/tests/test-pwe-wifi-stage.sh` — mocked Wi-Fi backend: detection/no-adapter, scan/empty scan/rfkill failure, DHCP/static/open connect, wrong password/retry, DHCP/connectivity failures, disconnect cleanup, validation codes, DHCP/static/open persistence export, interactive console retry/Ethernet fallback.
- `installer/wifi/tests/test-wifi-ui.pl` — GUI/backend integration for `Proxmox::Install::WiFi`: real `WiFi.pm` + real `pwe-wifi-stage.sh` with mocked `iw`/`wpa_*`/`dhclient`/`ip`/`ping`/`rfkill` and stubbed Gtk3/Proxmox modules; covers scan display, successful WPA2 connect + Config/RunEnv handoff, wrong-password retry, empty scan, no adapter, rfkill scan failure, Ethernet fallback/rollback, static IP, hidden/open networks, short passphrase validation, multiple adapters, and passphrase-not-in-argv checks (11 scenarios, 120 checks).
- `host-net/tests/test-pwe-host-net.sh` — mocked T6 target-root persistence against realistic PVE `generate_ifupdown2_config()` fixtures: Wi-Fi management (`vmbr0` over Wi-Fi) vs Ethernet management + uplink, DHCP/static/open, static DNS + backup, DHCP DNS hook and route demotion, mode-0600 hashed PSK/no plaintext, stock PVE pin adoption, idempotency, fail-closed validation, boot recover/verify/repair and Ethernet fallback.
- `guest-net/tests/test-pwe-guest-net.sh` — mocked guest bridge, nftables/iptables NAT, dnsmasq DHCP, teardown.

## Run all component suites

```bash
bash tests/run-component-tests.sh
```

The runner first checks every tracked shell script with `bash -n`, then executes each component suite and fails on the first non-zero exit; it finally runs `installer/wifi/tests/test-wifi-ui.pl` with Perl. The suites are fully mocked and do not touch host networking or require Wi-Fi hardware or a display server.

QEMU BIOS/UEFI boot checks and physical Mac mini checks are added by the testing milestones. The run-specific PowerShell scripts from the previous working run were discarded from the baseline (see `docs/git-baseline-audit.md`); their history remains in Git.
