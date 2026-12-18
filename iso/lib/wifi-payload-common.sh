#!/usr/bin/env bash
# Shared helpers for the T4 Wi-Fi payload scripts (build, live injection,
# target package pool injection and payload verification).
#
# All expected versions, kernel identifiers, file lists, hashes and module
# rules are read from drivers/wifi-driver-manifest.json (T3). Nothing in this
# file modifies the repository or an ISO; callers own their inputs/outputs.

PWE_ISO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
PWE_REPO_ROOT=$(cd -- "$PWE_ISO_DIR/.." && pwd)
export PWE_ISO_DIR PWE_REPO_ROOT
export PWE_DEFAULT_MANIFEST="$PWE_REPO_ROOT/drivers/wifi-driver-manifest.json"
export PWE_HOOK_REL="usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh"
export PWE_ENV_REL="usr/share/proxmox-wifi/share/pwe-wifi-payload.env"
export PWE_INSTALL_PM_REL="usr/share/perl5/Proxmox/Install.pm"
export PWE_INSTALL_PM_PATCH="$PWE_ISO_DIR/patches/install-pm-wifi-payload-hook.patch"
export PWE_UNCONFIGURED_REL="usr/sbin/unconfigured.sh"
export PWE_UNCONFIGURED_STOCK_SHA="51ad3394923ef5567ccc0a021f3b3c363e123339ca648a8a131154a6723d5019"
export PWE_LIVE_DHCP_MARKER="# PWE-WIFI-LIVE-DHCP-V1"
export PWE_LIVE_DHCP_PATCH="$PWE_ISO_DIR/patches/unconfigured-live-dhcp.patch"
export PWE_RUNTIME_HOOK_SRC="$PWE_ISO_DIR/payload/pwe-wifi-payload-apply.sh"

pwe_die() {
    echo "${PWE_PROG:-wifi-payload}: $*" >&2
    exit 1
}

pwe_log() {
    echo "${PWE_PROG:-wifi-payload}: $*"
}

pwe_need() {
    command -v "$1" >/dev/null 2>&1 || [ -x "$1" ] || pwe_die "required tool not found: $1"
}

# Only fetch pinned artifacts directly from official Debian/Proxmox hosts.
pwe_require_official_source() { # <url> <label>
    local url=$1 label=${2:-download}
    case "$url" in
        https://deb.debian.org/*|https://security.debian.org/*|https://download.proxmox.com/*) ;;
        *) pwe_die "refusing non-official source URL for $label: $url (official hosts: deb.debian.org, security.debian.org, download.proxmox.com)" ;;
    esac
}

manifest_init() {
    MANIFEST=${MANIFEST:-$PWE_DEFAULT_MANIFEST}
    [ -f "$MANIFEST" ] || pwe_die "driver manifest not found: $MANIFEST"
    pwe_need jq
    local schema
    schema=$(jq -er '.schema' "$MANIFEST") || pwe_die "invalid manifest JSON: $MANIFEST"
    [ "$schema" = "pwe-wifi-driver-manifest/v1" ] \
        || pwe_die "unsupported manifest schema '$schema' (expected pwe-wifi-driver-manifest/v1)"
    jq -e '
        (.proxmox.kernel.release | type == "string") and
        (.packages.target_pool_add | type == "array" and length > 0) and
        (.autoload_and_blacklist_rules.blacklist_modules | type == "array" and length > 0) and
        (.firmware.regulatory_database.installer_live_layout.copy_files | type == "array" and length > 0)
    ' "$MANIFEST" >/dev/null || pwe_die "manifest is missing required T4 integration fields: $MANIFEST"
}

manifest_get() {
    jq -er "$1" "$MANIFEST" || pwe_die "manifest field missing or invalid: $1"
}

sha256_file() {
    sha256sum "$1" | awk '{print $1}'
}

verify_file_pinned() { # <file> <sha256> <size> <label>
    local file=$1 want_sha=$2 want_size=$3 label=$4 actual_sha actual_size
    [ -f "$file" ] || pwe_die "missing $label: $file"
    actual_sha=$(sha256_file "$file")
    [ "$actual_sha" = "$want_sha" ] \
        || pwe_die "$label SHA-256 mismatch: $file (got $actual_sha, expected $want_sha)"
    actual_size=$(stat -c %s "$file")
    [ "$actual_size" = "$want_size" ] \
        || pwe_die "$label size mismatch: $file (got $actual_size, expected $want_size)"
}

# Resolve a path inside a root filesystem without escaping that root.
# Interprets absolute symlink targets relative to <root>. Prints the resolved
# host path (<root>/...). Works for non-existent paths too (lexical tail).
resolve_in_root() { # <root> <absolute-path>
    local root=${1%/} path=$2 target dir i=0
    [ -n "$root" ] || root=/
    path=$(realpath -m -s "/${path#/}") || pwe_die "cannot normalize path: $path"
    while [ -L "$root$path" ]; do
        i=$((i + 1))
        [ "$i" -le 40 ] || pwe_die "symlink loop resolving $2 under $root"
        target=$(readlink "$root$path") || pwe_die "cannot readlink $root$path"
        if [[ "$target" == /* ]]; then
            path=$(realpath -m -s "$target")
        else
            dir=$(dirname "$path")
            path=$(realpath -m -s "$dir/$target")
        fi
    done
    printf '%s%s\n' "$root" "$path"
}

# Canonical blacklist file content, shared by live injection, target hook and
# verification. Keep identical to drivers/broadcom-wl/package-deb.sh.
print_blacklist_content() {
    printf '%s\n' \
        '# Broadcom wl (broadcom-sta) conflicts with in-kernel Broadcom drivers.' \
        '# BCM4360 (Macmini7,1) is driven by wl, not bcma/b43/brcmfmac.'
    jq -r '.autoload_and_blacklist_rules.blacklist_modules[] | "blacklist \(.)"' "$MANIFEST"
}

print_modules_load_content() {
    printf '%s\n' "$(manifest_get '.autoload_and_blacklist_rules.installed_target.modules_load_content')"
}

# Print "relative-path<TAB>size<TAB>sha256" for the wireless-regdb files from
# the manifest's package_files descriptions. Only files under /usr/lib/firmware
# are parsed; a malformed entry fails closed.
regdb_file_pins() {
    local re='^(/usr/lib/firmware/regulatory\.db[^[:space:]]*) \(([0-9]+) bytes, sha256 ([0-9a-f]{64})\)$'
    jq -r '.firmware.regulatory_database.package_files[]' "$MANIFEST" | while IFS= read -r line; do
        if [[ "$line" =~ $re ]]; then
            printf '%s\t%s\t%s\n' "${BASH_REMATCH[1]#/}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        else
            pwe_die "unexpected firmware.regulatory_database.package_files entry: $line"
        fi
    done
}
