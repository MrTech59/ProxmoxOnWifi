#!/usr/bin/env bash
# Switch Debian's apt archive mirror to the fastest official mirror for this host.
#
# Benchmarks official Debian mirrors from https://www.debian.org/mirror/list by
# downloading dists/<codename>/InRelease, then rewrites the Debian archive URIs
# in /etc/apt/sources.list and /etc/apt/sources.list.d/*.{sources,list}.
# security.debian.org/debian-security is left unchanged. Backups are written
# under /var/backups/pwe-apt-sources-<timestamp>/ and apt-get update verifies
# the new mirror; on failure the previous sources are restored.
#
# Usage:
#   sudo bash scripts/set-debian-fastest-mirror.sh
#   sudo bash scripts/set-debian-fastest-mirror.sh --all
#   bash scripts/set-debian-fastest-mirror.sh --dry-run
set -Eeuo pipefail

LIST_URL='https://www.debian.org/mirror/list'
TIMEOUT=3
JOBS=8
ALL=0
DRY_RUN=0
RUN_UPDATE=1

log() { printf '[fastest-mirror] %s\n' "$*"; }
die() { printf '[fastest-mirror] error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Switch Debian's APT archive mirror to the fastest official mirror.

Benchmarks official Debian mirrors from https://www.debian.org/mirror/list
(per-country ftp.<cc>.debian.org aliases plus deb.debian.org by default) by
downloading dists/<codename>/InRelease. Rewrites Debian archive URIs in
/etc/apt/sources.list and /etc/apt/sources.list.d/*.sources|*.list;
security.debian.org/debian-security is left unchanged.

Usage:
  sudo bash scripts/set-debian-fastest-mirror.sh
  sudo bash scripts/set-debian-fastest-mirror.sh --all
  bash scripts/set-debian-fastest-mirror.sh --dry-run

Options:
  --all              benchmark all official mirrors from the Debian mirror list
                     (slower; default uses per-country aliases + deb.debian.org)
  --timeout SECONDS  per-mirror benchmark timeout (default: 3)
  --jobs N           parallel benchmark jobs (default: 8)
  --no-update        skip apt-get update verification after editing sources
  --dry-run          benchmark and show proposed source changes; edit nothing
  -h, --help         show this help

Requires curl or /usr/lib/apt/apt-helper (always present with APT). Sources are
backed up under /var/backups/pwe-apt-sources-<UTC timestamp>/.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all) ALL=1 ;;
        --timeout) [[ $# -ge 2 ]] || die "--timeout needs seconds"; TIMEOUT=$2; shift ;;
        --jobs) [[ $# -ge 2 ]] || die "--jobs needs a number"; JOBS=$2; shift ;;
        --no-update) RUN_UPDATE=0 ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (use --help)" ;;
    esac
    shift
done

[[ "$TIMEOUT" =~ ^[0-9]+$ && "$TIMEOUT" -ge 1 ]] || die "--timeout must be a positive integer"
[[ "$JOBS" =~ ^[0-9]+$ && "$JOBS" -ge 1 ]] || die "--jobs must be a positive integer"

[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == debian ]] || die "Debian only (found ${PRETTY_NAME:-${ID:-unknown}})"
SUITE=${VERSION_CODENAME:-}
[[ -n "$SUITE" ]] || die "VERSION_CODENAME is missing from /etc/os-release"

if [[ "$DRY_RUN" == 0 && "$EUID" -ne 0 ]]; then
    die "run as root: sudo bash $0"
fi

CURL=$(command -v curl 2>/dev/null || true)
APT_HELPER=/usr/lib/apt/apt-helper
if [[ -z "$CURL" && ! -x "$APT_HELPER" ]]; then
    die "need curl or $APT_HELPER to benchmark mirrors"
fi

TMPDIR=$(mktemp -d) || die "cannot create temporary directory"
cleanup() { rm -rf "$TMPDIR"; }
trap cleanup EXIT

fetch_url() { # <url> <dest> <timeout-seconds>
    local url=$1 dest=$2 to=$3
    if [[ -n "$CURL" ]]; then
        curl -fsSL --proto '=http,https' --proto-redir '=http,https' \
            --connect-timeout "$to" --max-time "$to" -o "$dest" "$url" 2>/dev/null
    else
        timeout "$to" "$APT_HELPER" download-file "$url" "$dest" >/dev/null 2>&1
    fi
}

log "fetching official Debian mirror list"
fetch_url "$LIST_URL" "$TMPDIR/mirrors.html" 30 ||
    die "could not fetch $LIST_URL"

if [[ "$ALL" == 1 ]]; then
    grep -oE 'https?://[A-Za-z0-9.-]+/debian/?' "$TMPDIR/mirrors.html" |
        sed 's#/$##' >>"$TMPDIR/candidates" || true
else
    grep -oE 'https?://ftp\.[a-z]{2}\.debian\.org/debian/?' "$TMPDIR/mirrors.html" |
        sed 's#/$##' >>"$TMPDIR/candidates" || true
    printf '%s\n' 'https://deb.debian.org/debian' >>"$TMPDIR/candidates"
fi
LC_ALL=C sort -u "$TMPDIR/candidates" -o "$TMPDIR/candidates"
total=$(wc -l <"$TMPDIR/candidates")
[[ "$total" -gt 0 ]] || die "no mirror candidates parsed from $LIST_URL"

log "benchmarking $total mirror(s) for suite '$SUITE' (timeout ${TIMEOUT}s, jobs $JOBS)"

bench_one() { # <base-url> <output-file>
    local url=$1 out=$2 body="$TMPDIR/body.$$.$BASHPID"
    local t0 t1 ns size bps
    rm -f "$body"
    t0=$(date +%s%N)
    if ! fetch_url "$url/dists/$SUITE/InRelease" "$body" "$TIMEOUT"; then
        rm -f "$body"
        return 0
    fi
    t1=$(date +%s%N)
    size=$(stat -c %s "$body" 2>/dev/null || echo 0)
    rm -f "$body"
    [[ "$size" -gt 0 ]] || return 0
    ns=$((t1 - t0))
    [[ "$ns" -gt 0 ]] || ns=1
    bps=$((size * 1000000000 / ns))
    printf '%s %s\n' "$bps" "$url" >"$out"
}

mkdir -p "$TMPDIR/results"
idx=0
while IFS= read -r url; do
    [[ -n "$url" ]] || continue
    idx=$((idx + 1))
    while [[ "$(jobs -rp | wc -l)" -ge "$JOBS" ]]; do
        wait -n 2>/dev/null || true
    done
    ( bench_one "$url" "$TMPDIR/results/$idx" ) &
done <"$TMPDIR/candidates"
wait 2>/dev/null || true

if ! compgen -G "$TMPDIR/results/*" >/dev/null; then
    die "all mirror benchmarks failed (timeout ${TIMEOUT}s); check network/DNS and retry"
fi

sort -rn "$TMPDIR/results"/* 2>/dev/null | head -n 5 >"$TMPDIR/top" || true
[[ -s "$TMPDIR/top" ]] || die "all mirror benchmarks failed"
best_url=$(awk 'NR==1 { print $2 }' "$TMPDIR/top")
best_bps=$(awk 'NR==1 { print $1 }' "$TMPDIR/top")
[[ -n "$best_url" ]] || die "could not choose a mirror"

log "top mirrors:"
while read -r bps url; do
    printf '  %6d KB/s  %s\n' "$((bps / 1024))" "$url"
done <"$TMPDIR/top"
log "selected mirror: $best_url ($((best_bps / 1024)) KB/s)"

transform_sources_file() { # <file> <dest>
    local file=$1 dest=$2
    case "$file" in
        *.sources)
            awk -v new="$best_url" '
                $1 == "URIs:" {
                    out = "URIs:"
                    for (i = 2; i <= NF; i++) {
                        tok = $i
                        if (tok ~ /^https?:\/\/[^\/]+\/debian\/?$/) tok = new
                        out = out " " tok
                    }
                    print out
                    next
                }
                { print }
            ' "$file" >"$dest"
            ;;
        *)
            sed -E \
                "s#^([[:space:]]*(deb|deb-src)([[:space:]]+\[[^]]*\])?[[:space:]]+)(https?://[^/[:space:]]+/debian/?)([[:space:]]|\$)#\1${best_url}\5#" \
                "$file" >"$dest"
            ;;
    esac
}

mapfile -t source_files < <(
    {
        [[ -f /etc/apt/sources.list ]] && printf '%s\n' /etc/apt/sources.list
        find /etc/apt/sources.list.d -maxdepth 1 -type f \
            \( -name '*.sources' -o -name '*.list' \) 2>/dev/null || true
    } | LC_ALL=C sort -u
)

changed=()
idx=0
for file in "${source_files[@]}"; do
    idx=$((idx + 1))
    candidate="$TMPDIR/changed.$idx"
    transform_sources_file "$file" "$candidate"
    if ! cmp -s "$file" "$candidate"; then
        changed+=("$file")
        cp -f "$candidate" "$TMPDIR/new.$idx"
        if [[ "$DRY_RUN" == 1 ]]; then
            log "would update $file:"
            diff -u "$file" "$candidate" || true
        fi
    fi
done

if [[ "${#changed[@]}" -eq 0 ]]; then
    log "sources already use the selected mirror; nothing to edit"
    exit 0
fi

if [[ "$DRY_RUN" == 1 ]]; then
    log "dry run complete; no sources changed"
    exit 0
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
backup="/var/backups/pwe-apt-sources-$stamp"
mkdir -p "$backup" || die "cannot create backup directory $backup"
for file in "${changed[@]}"; do
    rel=${file#/}
    mkdir -p "$backup/$(dirname "$rel")"
    cp -p "$file" "$backup/$rel"
done
log "backup: $backup"

# Apply transformed files in the same order used to generate candidates.
idx=0
for file in "${source_files[@]}"; do
    idx=$((idx + 1))
    if [[ -f "$TMPDIR/new.$idx" ]]; then
        cat "$TMPDIR/new.$idx" >"$file"
        log "updated $file"
    fi
done

if [[ "$RUN_UPDATE" == 1 ]]; then
    log "verifying with apt-get update"
    if ! apt-get update; then
        log "apt-get update failed; restoring previous sources"
        for file in "${changed[@]}"; do
            rel=${file#/}
            cp -p "$backup/$rel" "$file" || true
        done
        die "apt-get update failed with $best_url; restored previous sources"
    fi
fi

log "done: Debian archive mirror is now $best_url (security sources unchanged)"
