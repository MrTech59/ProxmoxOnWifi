#!/usr/bin/env bash
# Run all component test suites for Proxmox Wi-Fi Edition.
set -Eeuo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

echo "== Shell syntax checks (bash -n) =="
count=0
while IFS= read -r -d '' file; do
    bash -n "$file"
    count=$((count + 1))
done < <(find "$ROOT_DIR" -path "$ROOT_DIR/.git" -prune -o -type f -name '*.sh' -print0 | sort -z)
echo "ok   bash -n passed for $count shell scripts"

TESTS=(
    "bundle/tests/test-build-locally-dispatch.sh"
    "bundle/tests/test-build-wifi-distro-bundle.sh"
    "bundle/tests/test-install-wifi-distro.sh"
    "drivers/broadcom-wl/tests/test-package-distro-deb.sh"
    "distro-net/tests/test-distro-net.sh"
    "iso/tests/test-wifi-payload.sh"
    "iso/tests/test-unconfigured-dhcp.sh"
    "iso/tests/test-build-wifi-iso.sh"
    "iso/tests/test-wifi-installer-inject.sh"
    "iso/tests/test-guestnet-live.sh"
    "iso/tests/test-hostnet-hook.sh"
    "installer/wifi/tests/test-pwe-wifi-stage.sh"
    "host-net/tests/test-pwe-host-net.sh"
    "guest-net/tests/test-pwe-guest-net.sh"
    "guest-net/tests/test-guest-net-sim.sh"
)

for test in "${TESTS[@]}"; do
    echo
    echo "== $test =="
    bash "$ROOT_DIR/$test"
done

echo
echo "== installer/wifi/tests/test-wifi-ui.pl =="
perl "$ROOT_DIR/installer/wifi/tests/test-wifi-ui.pl"

echo
echo "All component test suites passed."
