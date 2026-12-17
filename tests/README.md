# tests — automated component and integration checks

Component tests live next to the component they exercise:

- `iso/tests/test-wifi-payload.sh` — mocked T4 payload hook: install/idempotency/repair/conflict, missing cfg80211/driver fail-closed, package registration, entry-point failures.
- `installer/wifi/tests/test-pwe-wifi-stage.sh` — mocked Wi-Fi detection, scan, WPA2 connect, failure, export.
- `host-net/tests/test-pwe-host-net.sh` — mocked target-root persistence, roles, DHCP/static, DNS hook, firstboot/repair.
- `guest-net/tests/test-pwe-guest-net.sh` — mocked guest bridge, nftables/iptables NAT, dnsmasq DHCP, teardown.

## Run all component suites

```bash
bash tests/run-component-tests.sh
```

The runner first checks every tracked shell script with `bash -n`, then executes each component suite and fails on the first non-zero exit. The suites are fully mocked and do not touch host networking or require Wi-Fi hardware.

QEMU BIOS/UEFI boot checks and physical Mac mini checks are added by the testing milestones. The run-specific PowerShell scripts from the previous working run were discarded from the baseline (see `docs/git-baseline-audit.md`); their history remains in Git.
