#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034
# Tests for the bundle/build-locally.sh workflow front door (Phase 1):
# interactive target prompt, --target/PWE_TARGET resolution, non-interactive
# default, argument forwarding, and the Phase 1 normal-distro stub.
#
# Uses synthetic mode-proxmox.sh / mode-distro.sh stubs; no downloads, no WSL
# or hardware required. Interactive prompt tests need util-linux `script`
# (PTY); the rest run everywhere.

set -u
cd "$(dirname "$0")/.." || exit 1
BUNDLE_DIR=$(pwd)
FRONT="$BUNDLE_DIR/build-locally.sh"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bash -n "$FRONT" 2>/dev/null && ok "bash -n bundle/build-locally.sh" || bad "bash -n bundle/build-locally.sh"
bash -n "$BUNDLE_DIR/lib/mode-proxmox.sh" 2>/dev/null && ok "bash -n bundle/lib/mode-proxmox.sh" || bad "bash -n bundle/lib/mode-proxmox.sh"
bash -n "$BUNDLE_DIR/lib/mode-distro.sh" 2>/dev/null && ok "bash -n bundle/lib/mode-distro.sh" || bad "bash -n bundle/lib/mode-distro.sh"

# Synthetic repository layout with dispatch stubs.
FIX="$TMP/fixture"
mkdir -p "$FIX/bundle/lib"
cp "$FRONT" "$FIX/bundle/build-locally.sh"
cat >"$FIX/bundle/lib/mode-proxmox.sh" <<'EOF'
#!/usr/bin/env bash
printf 'MODE=proxmox\n'
printf 'ARG:%s\n' "$@"
exit 0
EOF
cat >"$FIX/bundle/lib/mode-distro.sh" <<'EOF'
#!/usr/bin/env bash
printf 'MODE=distro\n'
printf 'ARG:%s\n' "$@"
exit 0
EOF
chmod 755 "$FIX/bundle/build-locally.sh" "$FIX/bundle/lib/mode-proxmox.sh" "$FIX/bundle/lib/mode-distro.sh"

# --- explicit --target / --target= / PWE_TARGET dispatch -----------------
out=$(bash "$FIX/bundle/build-locally.sh" --target proxmox --work /tmp/pwe-w --out /tmp/pwe-o extra </dev/null 2>"$TMP/err")
rc=$?
check "explicit --target proxmox dispatches to Proxmox mode" '[[ "$rc" -eq 0 && "$out" == *MODE=proxmox* && "$out" != *MODE=distro* ]]'
check "--target is consumed and not forwarded" '[[ "$out" != *"ARG:--target"* && "$out" == *"ARG:--work"* && "$out" == *"ARG:/tmp/pwe-w"* && "$out" == *"ARG:--out"* && "$out" == *"ARG:/tmp/pwe-o"* && "$out" == *"ARG:extra"* ]]'
check "explicit --target produces no non-TTY default notice" '[[ ! -s "$TMP/err" ]]'

out=$(bash "$FIX/bundle/build-locally.sh" --target=distro </dev/null 2>"$TMP/err")
rc=$?
check "--target=distro dispatches to normal-distro mode" '[[ "$rc" -eq 0 && "$out" == *MODE=distro* && "$out" != *MODE=proxmox* ]]'

out=$(PWE_TARGET=distro bash "$FIX/bundle/build-locally.sh" </dev/null 2>"$TMP/err")
rc=$?
check "PWE_TARGET=distro dispatches to normal-distro mode" '[[ "$rc" -eq 0 && "$out" == *MODE=distro* && "$out" != *MODE=proxmox* ]]'

out=$(PWE_TARGET=distro bash "$FIX/bundle/build-locally.sh" --target proxmox </dev/null 2>"$TMP/err")
rc=$?
check "CLI --target overrides PWE_TARGET" '[[ "$rc" -eq 0 && "$out" == *MODE=proxmox* && "$out" != *MODE=distro* ]]'

# --- invalid / missing target values -------------------------------------
out=$(bash "$FIX/bundle/build-locally.sh" --target </dev/null 2>&1)
rc=$?
check "missing --target value fails before dispatch" '[[ "$rc" -ne 0 && "$out" == *"--target needs a value"* && "$out" != *MODE=* ]]'

out=$(bash "$FIX/bundle/build-locally.sh" --target bogus </dev/null 2>&1)
rc=$?
check "invalid --target fails before dispatch" '[[ "$rc" -ne 0 && "$out" == *"invalid target"* && "$out" == *bogus* && "$out" != *MODE=* ]]'

out=$(PWE_TARGET=bogus bash "$FIX/bundle/build-locally.sh" </dev/null 2>&1)
rc=$?
check "invalid PWE_TARGET fails before dispatch" '[[ "$rc" -ne 0 && "$out" == *"invalid target"* && "$out" == *bogus* && "$out" != *MODE=* ]]'

# --- non-TTY default + help -----------------------------------------------
out=$(bash "$FIX/bundle/build-locally.sh" </dev/null 2>"$TMP/err")
rc=$?
err=$(cat "$TMP/err")
check "non-TTY without target defaults to proxmox" '[[ "$rc" -eq 0 && "$out" == *MODE=proxmox* && "$err" == *"defaulting to proxmox"* ]]'

out=$(bash "$FIX/bundle/build-locally.sh" --help </dev/null 2>&1)
rc=$?
check "front --help prints usage without dispatch" '[[ "$rc" -eq 0 && "$out" == *"--target MODE"* && "$out" == *"PWE_TARGET"* && "$out" != *MODE=* ]]'

# --- interactive prompt through a PTY --------------------------------------
if command -v script >/dev/null 2>&1; then
    run_pty() { # <input> [args...]
        local input=$1
        shift
        printf '%b' "$input" | script -qec "bash '$FIX/bundle/build-locally.sh' $*" /dev/null 2>&1 | tr -d '\r'
    }

    out=$(run_pty '2\n')
    check "prompt option 2 selects normal-distro mode" '[[ "$out" == *"What are you building for?"* && "$out" == *"Normal Linux distro bundle"* && "$out" == *MODE=distro* && "$out" != *MODE=proxmox* ]]'

    out=$(run_pty '\n')
    check "prompt Enter selects Proxmox default" '[[ "$out" == *"What are you building for?"* && "$out" == *MODE=proxmox* && "$out" != *MODE=distro* ]]'

    out=$(run_pty '1\n')
    check "prompt option 1 selects Proxmox mode" '[[ "$out" == *"What are you building for?"* && "$out" == *MODE=proxmox* && "$out" != *MODE=distro* ]]'

    out=$(run_pty 'bogus\n2\n')
    check "prompt rejects invalid input then accepts option 2" '[[ "$out" == *"Invalid selection"* && "$out" == *MODE=distro* && "$out" != *MODE=proxmox* ]]'
else
    printf 'SKIP - interactive prompt PTY tests (util-linux script not available)\n'
fi

# --- real repository front door and mode scripts ----------------------------
out=$(bash "$FRONT" --target distro --bogus-option </dev/null 2>&1)
rc=$?
check "real distro dispatch reaches mode-distro argument validation" '[[ "$rc" -ne 0 && "$out" == *"unknown option"* ]]'
check "mode-distro argument failure creates no work directory" '[[ ! -e /var/tmp/pwe-distro-build ]]'
out=$(bash "$BUNDLE_DIR/lib/mode-distro.sh" --help </dev/null 2>&1)
rc=$?
check "mode-distro standalone --help works" '[[ "$rc" -eq 0 && "$out" == *"Normal Linux distro"* && "$out" == *"--headers DIR"* ]]'

out=$(bash "$FRONT" --target proxmox --work </dev/null 2>&1)
rc=$?
check "real Proxmox dispatch reaches mode-proxmox argument validation" '[[ "$rc" -ne 0 && "$out" == *"--work needs a directory"* ]]'

out=$(bash "$BUNDLE_DIR/lib/mode-proxmox.sh" --help </dev/null 2>&1)
rc=$?
check "mode-proxmox standalone --help works" '[[ "$rc" -eq 0 && "$out" == *"download.proxmox.com"* && "$out" == *"--work DIR"* ]]'

printf '\npassed: %d  failed: %d\n' "$PASS" "$FAIL"
((FAIL == 0))
