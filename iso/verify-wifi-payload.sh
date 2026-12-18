#!/usr/bin/env bash
# Verify the T4 Wi-Fi payload in every environment, printing ok/FAIL lines and
# exiting non-zero on any failure.
#
# Environments (select one or more):
#   --payload DIR        Staged payload tree from iso/build-wifi-payload.sh
#   --installer-root DIR Extracted pve-installer.squashfs tree after
#                        iso/inject-wifi-live.sh
#   --live-root DIR      Merged live installer root (pve-base + injected
#                        pve-installer overlay) used after switch_root
#   --target-root DIR    Installed target root after extract_data()/hook
#   --initrd-root DIR    Extracted /boot/initrd.img root (policy check)
#   --iso-tree DIR       Extracted Proxmox ISO tree with the target package pool
#                        updated by iso/inject-wifi-target-pool.sh
#
# Checks cover: wl.ko SHA-256/size/vermagic/dependencies/modalias/license/no
# external firmware, cfg80211 dependency and kernel config compatibility,
# modprobe.d blacklist + modules-load autoload rules, regulatory.db signatures
# and hashes, required tools/shared libraries (ELF NEEDED resolution),
# depmod/modprobe metadata, target package registration and the Install.pm
# hook. Nothing is modified.
#
# Usage:
#   bash iso/verify-wifi-payload.sh --manifest FILE [--payload DIR]
#        [--installer-root DIR] [--live-root DIR] [--target-root DIR]
#        [--initrd-root DIR] [--iso-tree DIR]
#        [--allow-missing-packages]

set -Eeuo pipefail

export PWE_PROG=verify-wifi-payload.sh
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/wifi-payload-common.sh
source "$SCRIPT_DIR/lib/wifi-payload-common.sh"

usage() {
    sed -n '2,/^$/p' "$0"
}

MANIFEST=${MANIFEST:-$PWE_DEFAULT_MANIFEST}
PAYLOAD=''
INSTALLER_ROOT=''
LIVE_ROOT=''
TARGET_ROOT=''
INITRD_ROOT=''
ISO_TREE=''
REQUIRE_PACKAGES=1

while (($#)); do
    case "$1" in
        --manifest) MANIFEST=$2; shift 2 ;;
        --payload) PAYLOAD=$2; shift 2 ;;
        --installer-root) INSTALLER_ROOT=$2; shift 2 ;;
        --live-root) LIVE_ROOT=$2; shift 2 ;;
        --target-root) TARGET_ROOT=$2; shift 2 ;;
        --initrd-root) INITRD_ROOT=$2; shift 2 ;;
        --iso-tree) ISO_TREE=$2; shift 2 ;;
        --allow-missing-packages) REQUIRE_PACKAGES=0; shift ;;
        --require-packages) REQUIRE_PACKAGES=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) pwe_die "unknown option '$1' (use --help)" ;;
    esac
done

export MANIFEST
manifest_init
pwe_need jq sha256sum find cmp
MODINFO_BIN=$(command -v modinfo || true)
NM_BIN=$(command -v nm || true)
MODPROBE_BIN=$(command -v modprobe || true)
READELF_BIN=$(command -v readelf || true)
OPENSSL_BIN=$(command -v openssl || true)

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   [%s] %s\n' "$1" "$2"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL [%s] %s\n' "$1" "$2"; }
note() { printf 'note [%s] %s\n' "$1" "$2"; }
check_true() { # <env> <description> <command...>
    local env=$1 desc=$2
    shift 2
    if "$@"; then ok "$env" "$desc"; else bad "$env" "$desc"; fi
}

[ -n "$PAYLOAD$INSTALLER_ROOT$LIVE_ROOT$TARGET_ROOT$INITRD_ROOT$ISO_TREE" ] \
    || pwe_die "nothing selected to verify (use --payload/--installer-root/--live-root/--target-root/--initrd-root/--iso-tree)"

KVER=$(manifest_get '.proxmox.kernel.release')
WL_SHA=$(manifest_get '.driver.build.verified_result.wl_ko_sha256')
WL_SIZE=$(manifest_get '.driver.build.verified_result.wl_ko_size')
MANIFEST_SHA=$(sha256_file "$MANIFEST")
TRUSTED_KEYS=()
mapfile -t TRUSTED_KEYS < <(jq -r '.firmware.regulatory_database.signature.trusted_keys_compiled_in_cfg80211_ko[]' "$MANIFEST")
EXPECTED_REGDB_SIGNER=$(manifest_get '.firmware.regulatory_database.signature.debian_variant_signer')
EXPECTED_REGDB_SIGNER=${EXPECTED_REGDB_SIGNER#CN=}
BLACKLIST_MODULES=()
mapfile -t BLACKLIST_MODULES < <(jq -r '.autoload_and_blacklist_rules.blacklist_modules[]' "$MANIFEST")
MODULES_LOAD_LINE=$(manifest_get '.autoload_and_blacklist_rules.installed_target.modules_load_content')

declare -A REGDB_PINS=() # rel -> "size sha"
while IFS=$'\t' read -r rel size sha; do
    REGDB_PINS[$rel]="$size $sha"
done < <(regdb_file_pins)

# Manifest-derived live/target file lists.
BINARIES=()
while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    BINARIES+=("${abs#/}")
done < <(jq -r '.userspace.installer_live_required_files.binaries[] | sub(" \\([^)]*\\)$"; "")' "$MANIFEST")
LIB_REG=()
LIB_LINKS=()
LIB_LINK_TARGETS=()
while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    if [[ "$spec" == *" -> "* ]]; then
        path=${spec%% -> *}
        LIB_LINKS+=("${path#/}")
        LIB_LINK_TARGETS+=("${spec#* -> }")
    else
        LIB_REG+=("${spec#/}")
    fi
done < <(jq -r '.userspace.installer_live_required_files.shared_libraries_not_already_in_live_overlay[] | sub(" \\([^)]*\\)$"; "")' "$MANIFEST")

OPTIONAL_FILES=()
while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    OPTIONAL_FILES+=("${abs#/}")
done < <(jq -r '.userspace.installer_live_required_files.optional_libnl_config[]' "$MANIFEST")

REGDB_COPY=()
while IFS= read -r abs; do
    [ -n "$abs" ] || continue
    REGDB_COPY+=("${abs#/}")
done < <(jq -r '.firmware.regulatory_database.installer_live_layout.copy_files[]' "$MANIFEST")

REGDB_SYMLINKS=()
REGDB_SYMLINK_TARGETS=()
REGDB_RUNTIME_LINKS=()
REGDB_RUNTIME_LINK_TARGETS=()
while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    [[ "$spec" == *" -> "* ]] || pwe_die "malformed regulatory symlink in manifest: $spec"
    path=${spec%% -> *}
    target=${spec#* -> }
    rel=${path#/}
    REGDB_SYMLINKS+=("$rel")
    REGDB_SYMLINK_TARGETS+=("$target")
    runtime=${rel#usr/lib/firmware/}
    REGDB_RUNTIME_LINKS+=("lib/firmware/$runtime")
    REGDB_RUNTIME_LINK_TARGETS+=("$target")
done < <(jq -r '.firmware.regulatory_database.installer_live_layout.symlinks[]' "$MANIFEST")

PKG_TSV_TMP=$(mktemp)
CFG_DIR=$(mktemp -d)
EXPECTED_BLACKLIST="$CFG_DIR/blacklist.conf"
EXPECTED_MODULES_LOAD="$CFG_DIR/modules-load.conf"
cleanup() { rm -rf "$CFG_DIR" "$PKG_TSV_TMP"; }
trap cleanup EXIT
print_blacklist_content >"$EXPECTED_BLACKLIST"
printf '%s\n' "$MODULES_LOAD_LINE" >"$EXPECTED_MODULES_LOAD"
jq -r '.packages.target_pool_add[] | [(.name), (.version), (.architecture), (.filename), (.url // "-"), (.sha256), (.size | tostring)] | @tsv' "$MANIFEST" >"$PKG_TSV_TMP"

# Optional payload env (generated pins for tools/libs, target packages).
PAYLOAD_ENV_LOADED=0
if [ -n "$PAYLOAD" ]; then
    PAYLOAD=$(realpath -m "$PAYLOAD")
    if [ -f "$PAYLOAD/live-files/$PWE_ENV_REL" ]; then
        # shellcheck disable=SC1090
        source "$PAYLOAD/live-files/$PWE_ENV_REL"
        PAYLOAD_ENV_LOADED=1
    fi
fi


wl_ok_sha() { # <file> <env> <label> [expected-sha] [expected-size]
    local file=$1 env=$2 label=$3 want_sha=${4:-$WL_SHA} want_size=${5:-$WL_SIZE} actual
    if [ ! -f "$file" ] || [ -L "$file" ]; then
        bad "$env" "$label missing or not a regular file: $file"
        return 0
    fi
    actual=$(sha256_file "$file")
    if [ "$actual" = "$want_sha" ]; then
        ok "$env" "$label SHA-256 matches pinned wl.ko"
    else
        bad "$env" "$label SHA-256 mismatch: got $actual, expected $want_sha"
    fi
    actual=$(stat -c %s "$file")
    if [ "$actual" = "$want_size" ]; then
        ok "$env" "$label size matches ($want_size bytes)"
    else
        bad "$env" "$label size mismatch: got $actual, expected $want_size"
    fi
    return 0
}

check_wl_module() { # <env> <wl.ko path> <label>
    local env=$1 file=$2 label=$3 mi
    [ -f "$file" ] && [ ! -L "$file" ] || { bad "$env" "$label missing or not a regular file: $file"; return 0; }
    wl_ok_sha "$file" "$env" "$label"
    if [ -z "$MODINFO_BIN" ] || [ ! -x "$MODINFO_BIN" ]; then
        bad "$env" "modinfo not available for $label"
        return 0
    fi
    if ! mi=$("$MODINFO_BIN" "$file" 2>/dev/null); then
        bad "$env" "modinfo failed for $label"
        return 0
    fi
    printf '%s\n' "$mi" | grep -Eq "^vermagic:[[:space:]]+${KVER}([[:space:]]|$)" \
        && ok "$env" "$label vermagic matches kernel $KVER" \
        || bad "$env" "$label vermagic does not match $KVER"
    printf '%s\n' "$mi" | grep -q '^depends:.*cfg80211' \
        && ok "$env" "$label declares cfg80211 dependency" \
        || bad "$env" "$label does not declare cfg80211 dependency"
    printf '%s\n' "$mi" | grep -q '^alias:.*pci:v\*d\*sv\*sd\*bc02sc80i\*' \
        && ok "$env" "$label carries Broadcom PCI modalias" \
        || bad "$env" "$label lacks Broadcom PCI modalias"
    printf '%s\n' "$mi" | grep -q '^license:.*MIXED/Proprietary' \
        && ok "$env" "$label has expected proprietary license tag" \
        || bad "$env" "$label license tag unexpected"
    if printf '%s\n' "$mi" | grep -q '^firmware:'; then
        bad "$env" "$label declares external firmware files (manifest says embedded)"
    else
        ok "$env" "$label requires no external driver firmware file"
    fi
    if [ -n "$NM_BIN" ] && [ -x "$NM_BIN" ]; then
        if "$NM_BIN" -u "$file" 2>/dev/null | grep -qi request_firmware; then
            bad "$env" "$label unexpectedly references request_firmware"
        else
            ok "$env" "$label has no request_firmware symbol"
        fi
    fi
    return 0
}

check_cfg80211() { # <env> <root> <kver> <module-dir-rel>
    local env=$1 root=$2 kver=$3 moddir=$4 cfg
    cfg="$root/$moddir/kernel/net/wireless/cfg80211.ko"
    if [ -f "$cfg" ]; then
        ok "$env" "cfg80211.ko present for $kver"
    else
        bad "$env" "cfg80211.ko missing for $kver: $cfg"
    fi
}

check_kernel_config() { # <env> <root>
    local env=$1 root=$2 cfg="$2/boot/config-$KVER" key val line actual failures=0 count=0
    if [ ! -f "$cfg" ]; then
        note "$env" "kernel config file not present at $cfg (skipping config key check)"
        return 0
    fi
    while IFS=$'\t' read -r key val; do
        count=$((count + 1))
        if [ "$val" = "unset" ]; then
            grep -qxF "# $key is not set" "$cfg" || { bad "$env" "kernel config mismatch: $key is not unset"; failures=$((failures + 1)); }
        else
            line=$(grep -m1 -E "^${key}=" "$cfg" || true)
            if [ -z "$line" ]; then
                bad "$env" "kernel config key missing: $key"
                failures=$((failures + 1))
            else
                actual=${line#*=}
                actual=${actual#\"}
                actual=${actual%\"}
                [ "$actual" = "$val" ] || { bad "$env" "kernel config mismatch: $key=$actual (expected $val)"; failures=$((failures + 1)); }
            fi
        fi
    done < <(jq -r '.proxmox.kernel.config | to_entries[] | select(.key | startswith("CONFIG_")) | [.key, (.value | tostring)] | @tsv' "$MANIFEST")
    if [ "$failures" -eq 0 ]; then
        ok "$env" "kernel config matches manifest ($count keys)"
    fi
    return 0
}

check_blacklist_file() { # <env> <path> <label>
    local env=$1 path=$2 label=$3 mod
    if [ ! -f "$path" ] || [ -L "$path" ]; then
        bad "$env" "$label missing: $path"
        return 0
    fi
    cmp -s "$EXPECTED_BLACKLIST" "$path" \
        && ok "$env" "$label matches pinned blacklist rules" \
        || bad "$env" "$label content differs from manifest blacklist rules"
    for mod in "${BLACKLIST_MODULES[@]}"; do
        grep -qxF "blacklist $mod" "$path" || bad "$env" "$label lacks 'blacklist $mod'"
    done
    grep -qxF 'blacklist tg3' "$path" && bad "$env" "$label unexpectedly blacklists tg3 Ethernet"
    grep -qxF 'blacklist wl' "$path" && bad "$env" "$label unexpectedly blacklists wl"
    return 0
}

check_modules_load_file() { # <env> <path> <label>
    local env=$1 path=$2 label=$3
    if [ ! -f "$path" ] || [ -L "$path" ]; then
        bad "$env" "$label missing: $path"
        return 0
    fi
    cmp -s "$EXPECTED_MODULES_LOAD" "$path" \
        && ok "$env" "$label autoloads wl exactly" \
        || bad "$env" "$label content differs from manifest modules-load rule"
    return 0
}

check_modprobe_metadata() { # <env> <root> <moddir-rel>
    local env=$1 root=$2 out moddir
    moddir="$root/$3"
    grep -q '^updates/dkms/wl\.ko:.*kernel/net/wireless/cfg80211\.ko' "$moddir/modules.dep" \
        && ok "$env" "modules.dep resolves updates/dkms/wl.ko -> cfg80211.ko" \
        || bad "$env" "modules.dep lacks wl.ko -> cfg80211.ko mapping"
    grep -q '^alias pci:v\*d\*sv\*sd\*bc02sc80i\* wl$' "$moddir/modules.alias" \
        && ok "$env" "modules.alias maps Broadcom PCI modalias -> wl" \
        || bad "$env" "modules.alias lacks Broadcom PCI modalias -> wl mapping"
    if [ -n "$MODPROBE_BIN" ] && [ -x "$MODPROBE_BIN" ]; then
        if out=$("$MODPROBE_BIN" -d "$root" -S "$KVER" --show-depends wl 2>&1); then
            if printf '%s\n' "$out" | grep -q 'cfg80211\.ko' && printf '%s\n' "$out" | grep -q 'updates/dkms/wl\.ko'; then
                ok "$env" "modprobe --show-depends wl resolves cfg80211.ko then wl.ko"
            else
                bad "$env" "modprobe --show-depends wl output lacks expected module paths: $out"
            fi
        else
            bad "$env" "modprobe --show-depends wl failed against root: $out"
        fi
    fi
}

check_regdb_files() { # <env> <root> <label-prefix>
    local env=$1 root=$2 pfx=$3 rel pins want_size want_sha path actual resolved
    for rel in "${REGDB_COPY[@]}"; do
        pins="${REGDB_PINS[$rel]:-}"
        [ -n "$pins" ] || { bad "$env" "manifest lacks pin for $rel"; continue; }
        read -r want_size want_sha <<<"$pins"
        # Package files can live under /usr/lib/firmware (usrmerge); accept via /lib/firmware resolution too.
        path="$root/$rel"
        if [ ! -f "$path" ]; then
            path=$(resolve_in_root "$root" "/lib/firmware/${rel#usr/lib/firmware/}")
        fi
        if [ ! -f "$path" ]; then
            bad "$env" "$pfx regulatory file missing: $rel"
            continue
        fi
        actual=$(sha256_file "$path")
        if [ "$actual" = "$want_sha" ] && [ "$(stat -c %s "$path")" = "$want_size" ]; then
            ok "$env" "$pfx regulatory file matches pinned SHA-256/size: $rel"
        else
            bad "$env" "$pfx regulatory file mismatch: $rel (sha256 $actual, size $(stat -c %s "$path"); expected $want_sha, $want_size)"
        fi
    done
}

check_regdb_signature() { # <env> <db-path> <p7s-path>
    local env=$1 db=$2 p7s=$3 signer out
    if [ -z "$OPENSSL_BIN" ] || [ ! -x "$OPENSSL_BIN" ]; then
        bad "$env" "openssl not available to verify regulatory.db signature"
        return 0
    fi
    if "$OPENSSL_BIN" cms -verify -binary -inform DER -in "$p7s" -content "$db" -noverify >/dev/null 2>&1; then
        ok "$env" "regulatory.db CMS signature verifies cryptographically"
    else
        bad "$env" "regulatory.db CMS signature verification failed"
    fi
    out=$("$OPENSSL_BIN" cms -cmsout -print -inform DER -in "$p7s" 2>/dev/null || true)
    signer=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*subject:[[:space:]]*CN=\(.*\)$/\1/p' | head -1)
    if [ "$signer" = "$EXPECTED_REGDB_SIGNER" ]; then
        ok "$env" "regulatory.db signed by expected Debian signer CN=$signer"
    else
        bad "$env" "regulatory.db signer CN='$signer' (expected '$EXPECTED_REGDB_SIGNER')"
    fi
    local k found=0
    for k in "${TRUSTED_KEYS[@]}"; do
        [ "$k" = "$signer" ] && found=1
    done
    [ "$found" = 1 ] \
        && ok "$env" "regulatory signer is in cfg80211 built-in trusted keys list" \
        || bad "$env" "regulatory signer '$signer' is not in manifest trusted keys"
}

check_regdb_runtime() { # <env> <root> <label>
    local env=$1 root=$2 label=$3 i rel target target_rel want_sha resolved actual
    local -a unique_links=()
    for ((i = 0; i < ${#REGDB_RUNTIME_LINKS[@]}; i++)); do
        rel=${REGDB_RUNTIME_LINKS[$i]}
        target=${REGDB_RUNTIME_LINK_TARGETS[$i]}
        target_rel="usr/lib/firmware/$target"
        want_sha=""
        if [ "$PAYLOAD_ENV_LOADED" = 1 ]; then
            want_sha=${PWE_FILE_SHA256[$target_rel]:-}
        fi
        if [ -z "$want_sha" ]; then
            read -r _ want_sha <<<"${REGDB_PINS[$target_rel]:-}"
        fi
        if [ -z "$want_sha" ]; then
            bad "$env" "no pinned hash for regulatory target $target_rel"
            continue
        fi
        resolved=$(resolve_in_root "$root" "/$rel")
        if [ ! -f "$resolved" ]; then
            bad "$env" "$label runtime firmware missing: /$rel"
            continue
        fi
        if [ "$(basename "$resolved")" != "$target" ]; then
            bad "$env" "$label /$rel resolves to $(basename "$resolved") (expected $target)"
            continue
        fi
        actual=$(sha256_file "$resolved")
        if [ "$actual" = "$want_sha" ]; then
            ok "$env" "$label runtime firmware /$rel -> $target resolves with pinned hash"
        else
            bad "$env" "$label runtime firmware hash mismatch at /$rel: $actual (expected $want_sha)"
        fi
        unique_links+=("$resolved")
    done
    if [ "${#unique_links[@]}" -ge 2 ] && [ -f "${unique_links[0]}" ] && [ -f "${unique_links[1]}" ]; then
        check_regdb_signature "$env" "${unique_links[0]}" "${unique_links[1]}"
    fi
    return 0
}

find_lib_in_root() { # <root> <libname>
    local root=$1 lib=$2 dir cand
    for dir in /lib/x86_64-linux-gnu /usr/lib/x86_64-linux-gnu /lib /usr/lib /lib64 /usr/lib64; do
        cand=$(resolve_in_root "$root" "$dir/$lib")
        if [ -f "$cand" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

check_binary() { # <env> <root> <relative-binary> <label>
    local env=$1 root=$2 rel=$3 label=$4 resolved magic interp lib out
    local -a missing_libs=()
    resolved=$(resolve_in_root "$root" "/$rel")
    if [ ! -f "$resolved" ]; then
        bad "$env" "$label missing: /$rel"
        return 0
    fi
    if [ ! -x "$resolved" ]; then
        bad "$env" "$label is not executable: /$rel"
    else
        ok "$env" "$label present and executable: /$rel"
    fi
    magic=$(head -c 4 "$resolved" | od -An -tx1 | tr -d ' \n')
    if [ "$magic" = "7f454c46" ]; then
        if [ -z "$READELF_BIN" ] || [ ! -x "$READELF_BIN" ]; then
            bad "$env" "readelf not available to inspect $label"
            return 0
        fi
        interp=$("$READELF_BIN" -l "$resolved" 2>/dev/null | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p' | head -1)
        if [ -n "$interp" ]; then
            if [ -f "$(resolve_in_root "$root" "$interp")" ]; then
                ok "$env" "$label ELF interpreter resolves: $interp"
            else
                bad "$env" "$label ELF interpreter missing: $interp"
            fi
        fi
        out=$("$READELF_BIN" -d "$resolved" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
        for lib in $out; do
            find_lib_in_root "$root" "$lib" >/dev/null || missing_libs+=("$lib")
        done
        if [ "${#missing_libs[@]}" -eq 0 ]; then
            ok "$env" "$label shared library dependencies resolve in root"
        else
            bad "$env" "$label missing shared libraries in root: ${missing_libs[*]}"
        fi
    else
        if [ "$(head -c 2 "$resolved")" = '#!' ]; then
            ok "$env" "$label is an executable script with shebang"
        else
            bad "$env" "$label is neither ELF nor a shebang script"
        fi
    fi
}

check_shared_libs() { # <env> <root> <label>
    local env=$1 root=$2 label=$3 i rel target resolved actual p
    for rel in "${LIB_REG[@]}"; do
        p=$(resolve_in_root "$root" "/$rel")
        if [ -f "$p" ]; then
            if [ "$PAYLOAD_ENV_LOADED" = 1 ]; then
                local want=${PWE_FILE_SHA256[$rel]:-}
                actual=$(sha256_file "$p")
                if [ -n "$want" ] && [ "$actual" = "$want" ]; then
                    ok "$env" "$label library present with pinned hash: /$rel"
                else
                    bad "$env" "$label library hash mismatch: /$rel (got $actual, expected ${want:-unset})"
                fi
            else
                ok "$env" "$label library present: /$rel"
            fi
        else
            bad "$env" "$label library missing: /$rel"
        fi
    done
    for ((i = 0; i < ${#LIB_LINKS[@]}; i++)); do
        rel=${LIB_LINKS[$i]}
        target=${LIB_LINK_TARGETS[$i]}
        if [ -L "$root/$rel" ] || [ -L "$(resolve_in_root "$root" "/$rel")" ]; then
            resolved=$(resolve_in_root "$root" "/$rel")
            if [ -f "$resolved" ] && [ "$(basename "$resolved")" = "$target" ]; then
                ok "$env" "$label symlink resolves: /$rel -> $target"
            else
                bad "$env" "$label symlink does not resolve to $target: /$rel"
            fi
        elif [ -f "$root/$rel" ]; then
            ok "$env" "$label symlink path is a regular file (acceptable): /$rel"
        else
            bad "$env" "$label library symlink missing: /$rel"
        fi
    done
}

check_install_hook() { # <env> <root>
    local env=$1 root=$2 hook="$2/$PWE_HOOK_REL" envfile="$2/$PWE_ENV_REL" installpm="$2/$PWE_INSTALL_PM_REL"
    local marker="my \$wifi_payload_hook = '/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh';"
    if [ -x "$hook" ]; then
        ok "$env" "target apply hook present and executable: /$PWE_HOOK_REL"
    else
        bad "$env" "target apply hook missing or not executable: $hook"
    fi
    if [ -f "$envfile" ]; then
        if bash -n "$envfile" 2>/dev/null; then
            ok "$env" "generated payload env present and syntactically valid"
        else
            bad "$env" "generated payload env has syntax errors: $envfile"
        fi
        local vals
        vals=$(bash -c 'set -e; source "$1"; printf "%s|%s|%s|%s" "$PWE_PAYLOAD_SCHEMA" "$PWE_KVER" "$PWE_WL_KO_SHA256" "$PWE_MANIFEST_SHA256"' _ "$envfile" 2>/dev/null || true)
        if [ "$vals" = "1|$KVER|$WL_SHA|$MANIFEST_SHA" ]; then
            ok "$env" "payload env matches kernel, wl.ko SHA-256 and manifest SHA-256"
        else
            bad "$env" "payload env pins do not match manifest/kernel (got: $vals)"
        fi
    else
        bad "$env" "generated payload env missing: $envfile"
    fi
    if [ -f "$installpm" ]; then
        local count
        count=$(grep -cF "$marker" "$installpm" || true)
        if [ "$count" = "1" ] && grep -qF "syscmd([\$wifi_payload_hook, '--target-root', \$targetdir]) == 0" "$installpm"; then
            ok "$env" "Install.pm hook invokes the target apply hook after package configuration"
        else
            bad "$env" "Install.pm hook patch/marker missing or duplicated (count=$count)"
        fi
    else
        bad "$env" "Install.pm missing: $installpm"
    fi
    if [ -x "$hook" ] && grep -qF 'host-net/bin/pwe-host-net-apply.sh' "$hook"; then
        ok "$env" "target apply hook delegates selected Wi-Fi persistence to host-net"
    else
        bad "$env" "target apply hook lacks the T6 host-net persistence invocation (stale payload?)"
    fi
    if [ -x "$hook" ] && grep -qF 'guest-net/bin/pwe-guest-net-apply.sh' "$hook"; then
        ok "$env" "target apply hook delegates guest NAT provisioning to guest-net"
    else
        bad "$env" "target apply hook lacks the T7 guest-net invocation (stale payload?)"
    fi
}

check_hostnet_live() { # <env> <root>
    local env=$1 root=$2 base="$2/usr/share/proxmox-wifi/host-net" rel want missing=0
    local -a specs=(
        "0755 bin/pwe-host-net-apply.sh"
        "0755 bin/pwe-host-net-recover.sh"
        "0755 bin/pwe-host-net-firstboot.sh"
        "0755 bin/pwe-host-net-repair.sh"
        "0644 lib/pwe-hostnet-common.sh"
        "0644 lib/pwe-hostnet-interfaces.pl"
        "0644 templates/interfaces-wifi.tpl"
        "0644 templates/proxmox-wifi-recover.service"
        "0644 templates/proxmox-wifi-verify.service"
        "0644 templates/dhclient-exit-proxmox-wifi.sh"
        "0644 README.md"
    )
    for spec in "${specs[@]}"; do
        want=${spec%% *}
        rel=${spec#* }
        if [ -f "$base/$rel" ] && [ ! -L "$base/$rel" ] && [ "$(stat -c %a "$base/$rel")" = "$((10#$want))" ]; then
            :
        else
            bad "$env" "host-net file missing or wrong mode: /usr/share/proxmox-wifi/host-net/$rel (expected $want)"
            missing=$((missing + 1))
        fi
    done
    if [ "$missing" -eq 0 ]; then
        ok "$env" "host-net persistence payload injected (apply/recover/firstboot/repair, lib, templates, README)"
    fi
    if bash -n "$base/lib/pwe-hostnet-common.sh" 2>/dev/null &&
        perl -c "$base/lib/pwe-hostnet-interfaces.pl" >/dev/null 2>&1; then
        ok "$env" "host-net shell and interface-rewrite helper pass syntax checks"
    else
        bad "$env" "host-net helper syntax check failed"
    fi
}

check_guestnet_live() { # <env> <root>
    local env=$1 root=$2 base="$2/usr/share/proxmox-wifi/guest-net" rel want missing=0
    local -a specs=(
        "0755 bin/pwe-guest-net-apply.sh"
        "0755 bin/pwe-guestnat-apply.sh"
        "0644 lib/pwe-guestnet-common.sh"
        "0644 templates/interfaces-guests.tpl"
        "0644 templates/pve-wifi-guestnat.nft.tpl"
        "0644 templates/proxmox-wifi-guestnat.service"
        "0644 templates/proxmox-wifi-guestdhcp.service"
        "0644 templates/dnsmasq-pve-wifi-guests.conf.tpl"
        "0644 templates/sysctl-guest-nat.conf"
        "0644 README.md"
    )
    for spec in "${specs[@]}"; do
        want=${spec%% *}
        rel=${spec#* }
        if [ -f "$base/$rel" ] && [ ! -L "$base/$rel" ] && [ "$(stat -c %a "$base/$rel")" = "$((10#$want))" ]; then
            :
        else
            bad "$env" "guest-net file missing or wrong mode: /usr/share/proxmox-wifi/guest-net/$rel (expected $want)"
            missing=$((missing + 1))
        fi
    done
    if [ "$missing" -eq 0 ]; then
        ok "$env" "guest-net routed/NAT payload injected (apply/runtime, lib, templates, README)"
    fi
    if bash -n "$base/bin/pwe-guest-net-apply.sh" 2>/dev/null &&
        bash -n "$base/bin/pwe-guestnat-apply.sh" 2>/dev/null &&
        bash -n "$base/lib/pwe-guestnet-common.sh" 2>/dev/null; then
        ok "$env" "guest-net shell scripts pass syntax checks"
    else
        bad "$env" "guest-net shell syntax check failed"
    fi
    if [ -f "$base/templates/interfaces-guests.tpl" ] &&
        grep -qF 'bridge-ports none' "$base/templates/interfaces-guests.tpl" &&
        grep -qF 'masquerade' "$base/templates/pve-wifi-guestnat.nft.tpl" &&
        grep -qF 'ConditionPathExists=/usr/sbin/dnsmasq' "$base/templates/proxmox-wifi-guestdhcp.service"; then
        ok "$env" "guest-net templates preserve bridge-ports none, NAT masquerade and condition-skipped dnsmasq unit"
    else
        bad "$env" "guest-net templates lack expected bridge/NAT/DHCP invariants"
    fi
}

check_kernel_tags_in_cfg80211() { # <env> <root>
    local env=$1 root=$2 cfg key
    local -a missing=()
    cfg="$root/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
    [ -f "$cfg" ] || cfg="$root/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
    if [ ! -f "$cfg" ]; then
        bad "$env" "cfg80211.ko missing (cannot verify built-in regulatory keys)"
        return 0
    fi
    for key in "${TRUSTED_KEYS[@]}"; do
        grep -aqF "$key" "$cfg" || missing+=("$key")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        ok "$env" "cfg80211.ko contains built-in regulatory trusted key subjects (${TRUSTED_KEYS[*]})"
    else
        bad "$env" "cfg80211.ko lacks trusted regulatory key strings: ${missing[*]}"
    fi
}

check_env_matches_manifest() { # <env>
    local env=$1 mod rel target i mismatch=0
    [ "$PWE_KVER" = "$KVER" ] || { bad "$env" "env PWE_KVER=$PWE_KVER (manifest $KVER)"; mismatch=1; }
    [ "$PWE_WL_KO_SHA256" = "$WL_SHA" ] || { bad "$env" "env PWE_WL_KO_SHA256 differs from manifest"; mismatch=1; }
    [ "$PWE_MANIFEST_SHA256" = "$MANIFEST_SHA" ] || { bad "$env" "env manifest hash differs (payload stale?)"; mismatch=1; }
    local env_black env_load
    env_black=$(printf '%s\n' "${PWE_BLACKLIST_MODULES[@]}")
    local man_black
    man_black=$(printf '%s\n' "${BLACKLIST_MODULES[@]}")
    [ "$env_black" = "$man_black" ] || { bad "$env" "env blacklist modules differ from manifest"; mismatch=1; }
    env_load=$(printf '%s\n' "${PWE_MODULES_LOAD_LINES[@]}")
    [ "$env_load" = "$MODULES_LOAD_LINE" ] || { bad "$env" "env modules-load lines differ from manifest"; mismatch=1; }
    [ "${#PWE_TARGET_PACKAGE_NAMES[@]}" -eq "$(wc -l <"$PKG_TSV_TMP" | tr -d ' ')" ] \
        || { bad "$env" "env target package count differs from manifest"; mismatch=1; }
    local idx=0 name ver fn
    while IFS=$'\t' read -r name ver _arch fn _url _sha _size; do
        if [ "${PWE_TARGET_PACKAGE_NAMES[$idx]:-}" != "$name" ] || [ "${PWE_TARGET_PACKAGE_VERSIONS[$idx]:-}" != "$ver" ] \
            || [ "${PWE_TARGET_PACKAGE_FILES[$idx]:-}" != "$fn" ]; then
            bad "$env" "env package entry $idx differs from manifest: ${PWE_TARGET_PACKAGE_NAMES[$idx]:-} ${PWE_TARGET_PACKAGE_VERSIONS[$idx]:-}"
            mismatch=1
        fi
        idx=$((idx + 1))
    done <"$PKG_TSV_TMP"
    if [ "$mismatch" = 0 ]; then
        ok "$env" "generated env matches the current T3 manifest"
    fi
    return 0
}

# --- Payload directory checks -----------------------------------------------
check_payload_dir() {
    local dir=$1 env=payload
    [ -f "$dir/.pwe-wifi-payload" ] || { bad "$env" "payload marker missing: $dir/.pwe-wifi-payload"; return; }
    [ "$(cat "$dir/.pwe-wifi-payload")" = "$MANIFEST_SHA" ] \
        && ok "$env" "payload was built from the current manifest" \
        || bad "$env" "payload marker manifest hash differs from current manifest"
    check_wl_module "$env" "$dir/wl.ko" "payload wl.ko"
    local name ver _arch fn _url sha size count=0
    while IFS=$'\t' read -r name ver _arch fn _url sha size; do
        count=$((count + 1))
        if [ -f "$dir/debs/$fn" ] && [ "$(sha256_file "$dir/debs/$fn")" = "$sha" ] \
            && [ "$(stat -c %s "$dir/debs/$fn")" = "$size" ]; then
            ok "$env" "pinned package present: $fn"
        else
            bad "$env" "pinned package missing/mismatch: $dir/debs/$fn"
        fi
        if grep -q "^Package: $name\$" "$dir/Packages.stanzas" && grep -q "^SHA256: $sha\$" "$dir/Packages.stanzas"; then
            ok "$env" "Packages stanza present for $name"
        else
            bad "$env" "Packages.stanzas lacks $name or its SHA256"
        fi
    done <"$PKG_TSV_TMP"
    [ "$count" -eq "$(wc -l <"$PKG_TSV_TMP" | tr -d ' ')" ] || bad "$env" "payload package loop count mismatch"
    [ -x "$dir/live-files/$PWE_HOOK_REL" ] && ok "$env" "live-files includes executable target apply hook" \
        || bad "$env" "live-files lacks executable target apply hook"
    if [ -f "$dir/live-files/$PWE_HOOK_REL" ] && grep -qF 'host-net/bin/pwe-host-net-apply.sh' "$dir/live-files/$PWE_HOOK_REL"; then
        ok "$env" "staged target apply hook invokes T6 host-net persistence"
    else
        bad "$env" "staged target apply hook lacks the T6 host-net invocation (rebuild payload)"
    fi
    if [ -f "$dir/live-files/$PWE_HOOK_REL" ] && grep -qF 'guest-net/bin/pwe-guest-net-apply.sh' "$dir/live-files/$PWE_HOOK_REL"; then
        ok "$env" "staged target apply hook invokes T7 guest-net provisioning"
    else
        bad "$env" "staged target apply hook lacks the T7 guest-net invocation (rebuild payload)"
    fi
    [ -f "$dir/live-files/$PWE_ENV_REL" ] && ok "$env" "live-files includes generated payload env" \
        || bad "$env" "live-files lacks generated payload env"
    if [ "$PAYLOAD_ENV_LOADED" = 1 ]; then
        check_env_matches_manifest "$env"
    fi
    local rel missing_count=0
    for rel in "${BINARIES[@]}" "${LIB_REG[@]}" "${REGDB_COPY[@]}"; do
        if [ -f "$dir/live-files/$rel" ] || [ -L "$dir/live-files/$rel" ]; then
            :
        else
            bad "$env" "live-files missing manifest entry: $rel"
            missing_count=$((missing_count + 1))
        fi
    done
    if [ "$missing_count" -eq 0 ]; then
        ok "$env" "all manifest live binaries/libraries/regdb files staged"
    fi
    if [ -f "$dir/SHA256SUMS" ] && (cd "$dir" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
        ok "$env" "payload SHA256SUMS verifies"
    else
        bad "$env" "payload SHA256SUMS missing or failed verification"
    fi
    [ "$(grep -c . "$dir/packages.tsv" 2>/dev/null || echo 0)" -eq "$(wc -l <"$PKG_TSV_TMP" | tr -d ' ')" ] \
        && ok "$env" "packages.tsv lists all manifest packages" \
        || bad "$env" "packages.tsv count differs from manifest"
    echo
}

# --- Live-boot pre-GUI DHCP fix (T9 F5) -------------------------------------
check_live_unconfigured() { # <env> <root>
    local env=$1 root=$2 f="$2/$PWE_UNCONFIGURED_REL" count
    if [ -f "$f" ] && [ ! -L "$f" ] && [ -x "$f" ]; then
        ok "$env" "unconfigured.sh present and executable: /$PWE_UNCONFIGURED_REL"
    else
        bad "$env" "unconfigured.sh missing or not executable: $f"
        return 0
    fi
    count=$(grep -cF "$PWE_LIVE_DHCP_MARKER" "$f" || true)
    if [ "$count" = "1" ] \
        && grep -qF 'setup_live_wired_links() {' "$f" \
        && grep -qF 'timeout 30 dhclient -v $live_wired_links || echo' "$f" \
        && ! grep -qF '    dhclient -v' "$f"; then
        ok "$env" "pre-GUI DHCP probes wired links only, bounded 30s and non-fatal"
    else
        bad "$env" "live pre-GUI DHCP fix missing/incomplete in /$PWE_UNCONFIGURED_REL (markers=$count)"
    fi
    if bash -n "$f" 2>/dev/null; then
        ok "$env" "unconfigured.sh passes bash -n"
    else
        bad "$env" "unconfigured.sh has syntax errors"
    fi
}

# --- Installer tree checks (extracted pve-installer.squashfs after injection) -
check_installer_root() {
    local root=$1 env=installer
    [ -d "$root" ] || { bad "$env" "installer root not found: $root"; return; }
    local moddir="usr/lib/modules/$KVER"
    check_wl_module "$env" "$root/$moddir/updates/dkms/wl.ko" "installer wl.ko"
    check_cfg80211 "$env" "$root" "$KVER" "$moddir"
    check_blacklist_file "$env" "$root/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf" "installer modprobe blacklist"
    check_modprobe_metadata "$env" "$root" "$moddir"
    check_kernel_config "$env" "$root"
    check_install_hook "$env" "$root"
    check_live_unconfigured "$env" "$root"
    check_hostnet_live "$env" "$root"
    check_guestnet_live "$env" "$root"
    local rel missing_count=0
    for rel in "${BINARIES[@]}" "${REGDB_COPY[@]}"; do
        if [ -f "$root/$rel" ] && { [ -x "$root/$rel" ] || [ "$rel" = "${REGDB_COPY[0]}" ] || [ "$rel" = "${REGDB_COPY[1]:-}" ]; }; then
            :
        else
            bad "$env" "live file missing or not executable: /$rel"
            missing_count=$((missing_count + 1))
        fi
    done
    for rel in "${LIB_REG[@]}" "${LIB_LINKS[@]}"; do
        if [ -e "$root/$rel" ] || [ -L "$root/$rel" ]; then :; else
            bad "$env" "live library missing: /$rel"
            missing_count=$((missing_count + 1))
        fi
    done
    if [ "$missing_count" -eq 0 ]; then
        ok "$env" "all live binaries/libraries/regdb files injected"
    fi
    check_regdb_files "$env" "$root" "installer"
    local i rel target resolved actual want
    for ((i = 0; i < ${#REGDB_SYMLINKS[@]}; i++)); do
        rel=${REGDB_SYMLINKS[$i]}
        target=${REGDB_SYMLINK_TARGETS[$i]}
        if [ -L "$root/$rel" ] && [ "$(readlink "$root/$rel")" = "$target" ]; then
            ok "$env" "installer regulatory symlink $rel -> $target"
        else
            bad "$env" "installer regulatory symlink missing or wrong: /$rel (expected -> $target)"
        fi
    done
    # Live runtime path resolution (merged overlay provides /lib -> usr/lib).
    check_regdb_runtime "$env" "$root" "installer"
    echo
}

# --- Live installer environment checks (merged pve-base + pve-installer) ----
check_live_root() {
    local root=$1 env=live
    [ -d "$root" ] || { bad "$env" "live root not found: $root"; return; }
    local moddir="usr/lib/modules/$KVER"
    check_wl_module "$env" "$root/$moddir/updates/dkms/wl.ko" "live wl.ko"
    check_cfg80211 "$env" "$root" "$KVER" "$moddir"
    check_blacklist_file "$env" "$root/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf" "live modprobe blacklist"
    check_modprobe_metadata "$env" "$root" "$moddir"
    check_kernel_config "$env" "$root"
    check_install_hook "$env" "$root"
    check_live_unconfigured "$env" "$root"
    check_hostnet_live "$env" "$root"
    check_guestnet_live "$env" "$root"
    local bin
    for bin in "${BINARIES[@]}"; do
        check_binary "$env" "$root" "$bin" "live tool"
    done
    check_shared_libs "$env" "$root" "live"
    check_regdb_files "$env" "$root" "live"
    check_regdb_runtime "$env" "$root" "live"
    check_kernel_tags_in_cfg80211 "$env" "$root"
    local i rel target
    for ((i = 0; i < ${#REGDB_SYMLINKS[@]}; i++)); do
        rel=${REGDB_SYMLINKS[$i]}
        target=${REGDB_SYMLINK_TARGETS[$i]}
        if [ -L "$root/$rel" ] && [ "$(readlink "$root/$rel")" = "$target" ]; then
            ok "$env" "live overlay symlink $rel -> $target"
        else
            bad "$env" "live overlay symlink missing/wrong: /$rel (expected -> $target)"
        fi
    done
    echo
}

# --- Target guest networking checks (T7) ------------------------------------
check_no_wifi_bridged() { # <env> <root>
    local env=$1 root=$2 hostenv="$2/etc/pve-wifi/host.env" wifi_iface='' wifi_kernel='' vals
    local badbridge=0 file ports port
    local -a port_list=()
    if [ -f "$hostenv" ]; then
        vals=$(bash -c 'set +u; . "$1" 2>/dev/null || true; printf "%s|%s" "${PWE_WIFI_IFACE:-}" "${PWE_WIFI_KERNEL_NAME:-}"' _ "$hostenv" 2>/dev/null || true)
        IFS='|' read -r wifi_iface wifi_kernel <<<"$vals" || true
    fi
    for file in "$root/etc/network/interfaces" "$root"/etc/network/interfaces.d/*; do
        [ -f "$file" ] || continue
        while IFS= read -r ports; do
            port_list=()
            read -r -a port_list <<<"$ports"
            for port in "${port_list[@]}"; do
                if [[ "$port" == wl* ]] ||
                    { [ -n "$wifi_iface" ] && [ "$port" = "$wifi_iface" ]; } ||
                    { [ -n "$wifi_kernel" ] && [ "$port" = "$wifi_kernel" ]; }; then
                    bad "$env" "bridge over Wi-Fi interface detected in $file (bridge-ports: $ports)"
                    badbridge=1
                fi
            done
        done < <(awk '
            /^[[:space:]]*bridge[-_]ports[[:space:]]+/ {
                sub(/^[[:space:]]*bridge[-_]ports[[:space:]]+/, "")
                print
            }
        ' "$file")
    done
    if [ "$badbridge" -eq 0 ]; then
        ok "$env" "no Wi-Fi interface is used as a bridge port (routed/NAT topology preserved)"
    fi
}

check_target_guestnet() { # <env> <root>
    local env=$1 root=$2
    local hostenv="$root/etc/pve-wifi/host.env"
    local guestenv="$root/etc/pve-wifi/guest.env"
    local dropin="$root/etc/network/interfaces.d/zz-proxmox-wifi-guests"
    if [ ! -f "$guestenv" ] && [ ! -e "$dropin" ] && [ ! -L "$dropin" ]; then
        if [ -f "$hostenv" ]; then
            bad "$env" "Wi-Fi host.env present but guest-net provisioning is missing (/etc/pve-wifi/guest.env, $dropin)"
        else
            note "$env" "no Wi-Fi host.env/guest-net provisioning present (Ethernet-only/fallback install); guest-net checks skipped"
        fi
        return 0
    fi
    if [ ! -f "$guestenv" ]; then
        bad "$env" "guest-net drop-in exists without /etc/pve-wifi/guest.env"
        return 0
    fi
    local vals gbridge='' gcidr='' ghost='' gdhcp='' grange='' gdns='' guplink=''
    vals=$(bash -c 'set -e; . "$1"; printf "%s|%s|%s|%s|%s|%s|%s" "${PWE_GUEST_BRIDGE:-}" "${PWE_GUEST_CIDR:-}" "${PWE_GUEST_HOST_IP:-}" "${PWE_GUEST_DHCP:-}" "${PWE_GUEST_DHCP_RANGE:-}" "${PWE_GUEST_DNS:-}" "${PWE_GUEST_UPLINK:-}"' _ "$guestenv" 2>/dev/null || true)
    IFS='|' read -r gbridge gcidr ghost gdhcp grange gdns guplink <<<"$vals" || true
    if [[ "$gbridge" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] &&
        [[ "$gcidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|30)$ ]] &&
        [[ "$ghost" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] &&
        [[ "$gdhcp" == 0 || "$gdhcp" == 1 ]]; then
        ok "$env" "guest.env metadata valid (bridge=$gbridge cidr=$gcidr host=$ghost dhcp=$gdhcp uplink_pin=${guplink:-auto})"
    else
        bad "$env" "guest.env metadata invalid or unreadable: $guestenv"
        return 0
    fi
    local prefix=${gcidr#*/}

    if [ -f "$dropin" ] && [ ! -L "$dropin" ]; then
        if [ "$(stat -c %a "$dropin")" = 644 ] &&
            grep -qx "auto $gbridge" "$dropin" &&
            grep -qx "iface $gbridge inet static" "$dropin" &&
            grep -qx "	address $ghost/$prefix" "$dropin" &&
            grep -qx "	bridge-ports none" "$dropin"; then
            ok "$env" "guest bridge drop-in is routed (bridge-ports none, $ghost/$prefix, mode 644)"
        else
            bad "$env" "guest bridge drop-in content/mode unexpected: $dropin (expected bridge-ports none and address $ghost/$prefix)"
        fi
    else
        bad "$env" "guest bridge drop-in missing: $dropin"
    fi

    local sysctl="$root/etc/sysctl.d/90-pve-wifi-guest-nat.conf"
    if [ -f "$sysctl" ] && [ "$(stat -c %a "$sysctl")" = 644 ] && grep -qx 'net.ipv4.ip_forward=1' "$sysctl"; then
        ok "$env" "IPv4 forwarding sysctl drop-in present (net.ipv4.ip_forward=1)"
    else
        bad "$env" "IPv4 forwarding sysctl drop-in missing/wrong: $sysctl"
    fi

    local natunit="$root/etc/systemd/system/proxmox-wifi-guestnat.service"
    local dhcpunit="$root/etc/systemd/system/proxmox-wifi-guestdhcp.service"
    local wants="$root/etc/systemd/system/multi-user.target.wants"
    if [ -f "$natunit" ] &&
        grep -q '^After=.*network-online.target' "$natunit" &&
        grep -q '^After=.*proxmox-wifi-verify.service' "$natunit" &&
        grep -qF 'ConditionPathExists=/etc/pve-wifi/guest.env' "$natunit" &&
        grep -qF 'ExecStart=/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh start' "$natunit"; then
        ok "$env" "guest NAT systemd unit ordering/invocation valid"
    else
        bad "$env" "guest NAT systemd unit missing or invalid: $natunit"
    fi
    if [ -L "$wants/proxmox-wifi-guestnat.service" ] &&
        [ "$(readlink "$wants/proxmox-wifi-guestnat.service")" = "../proxmox-wifi-guestnat.service" ]; then
        ok "$env" "guest NAT unit enabled for multi-user.target"
    else
        bad "$env" "guest NAT unit wants symlink missing/wrong"
    fi

    local rel missing_runtime=0
    local -a rspecs=(
        "0755 usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh"
        "0644 usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh"
        "0644 usr/local/lib/proxmox-wifi/templates/pve-wifi-guestnat.nft.tpl"
        "0644 usr/local/lib/proxmox-wifi/templates/interfaces-guests.tpl"
        "0644 usr/local/lib/proxmox-wifi/templates/proxmox-wifi-guestnat.service"
        "0644 usr/local/lib/proxmox-wifi/templates/proxmox-wifi-guestdhcp.service"
        "0644 usr/local/lib/proxmox-wifi/README-guest-net.md"
    )
    for spec in "${rspecs[@]}"; do
        local want=${spec%% *}
        rel=${spec#* }
        if [ -f "$root/$rel" ] && [ ! -L "$root/$rel" ] && [ "$(stat -c %a "$root/$rel")" = "$((10#$want))" ]; then
            :
        else
            bad "$env" "guest-net target runtime file missing/wrong mode: /$rel (expected $want)"
            missing_runtime=$((missing_runtime + 1))
        fi
    done
    if [ "$missing_runtime" -eq 0 ] &&
        bash -n "$root/usr/local/lib/proxmox-wifi/bin/pwe-guestnat-apply.sh" 2>/dev/null &&
        bash -n "$root/usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh" 2>/dev/null; then
        ok "$env" "guest-net runtime payload installed with valid syntax"
    else
        bad "$env" "guest-net runtime payload incomplete or has syntax errors"
    fi

    if [ "$gdhcp" = 1 ]; then
        local dnsmasq="$root/etc/pve-wifi/dnsmasq-guests.conf"
        local dns_ok=1 grange_start=${grange%-*} grange_end=${grange#*-}
        if [ -f "$dnsmasq" ] && [ "$(stat -c %a "$dnsmasq")" = 644 ] &&
            grep -qx "interface=$gbridge" "$dnsmasq" &&
            grep -qx 'bind-interfaces' "$dnsmasq" &&
            grep -qx 'port=0' "$dnsmasq" &&
            grep -q "^dhcp-range=${grange_start},${grange_end}," "$dnsmasq"; then
            if [ -n "$gdns" ]; then
                grep -qx "dhcp-option=option:dns-server,$gdns" "$dnsmasq" || dns_ok=0
            fi
        else
            dns_ok=0
        fi
        if [ "$dns_ok" = 1 ]; then
            ok "$env" "dedicated guest dnsmasq DHCP config valid (range=$grange dns=${gdns:-unset})"
        else
            bad "$env" "guest dnsmasq DHCP config missing/wrong: $dnsmasq"
        fi
        if [ -f "$dhcpunit" ] &&
            grep -qx 'User=dnsmasq' "$dhcpunit" &&
            grep -qx 'RuntimeDirectory=proxmox-wifi-guestdhcp' "$dhcpunit" &&
            grep -q '^AmbientCapabilities=.*CAP_NET_ADMIN' "$dhcpunit" &&
            grep -qF 'ConditionPathExists=/usr/sbin/dnsmasq' "$dhcpunit" &&
            grep -qF 'ConditionPathExists=/etc/pve-wifi/dnsmasq-guests.conf' "$dhcpunit" &&
            grep -qF -- '--conf-file=/etc/pve-wifi/dnsmasq-guests.conf' "$dhcpunit" &&
            grep -qF -- '--dhcp-leasefile=/run/proxmox-wifi-guestdhcp/dnsmasq.leases' "$dhcpunit" &&
            grep -qF -- '--log-facility=-' "$dhcpunit" &&
            [ -L "$wants/proxmox-wifi-guestdhcp.service" ] &&
            [ "$(readlink "$wants/proxmox-wifi-guestdhcp.service")" = "../proxmox-wifi-guestdhcp.service" ]; then
            ok "$env" "dedicated guest DHCP systemd unit installed/enabled (unprivileged user, runtime leasefile, condition-skipped absent dnsmasq)"
        else
            bad "$env" "guest DHCP systemd unit missing/invalid: $dhcpunit"
        fi
    elif [ "$gdhcp" = 0 ]; then
        if [ ! -e "$root/etc/pve-wifi/dnsmasq-guests.conf" ] && [ ! -e "$dhcpunit" ] &&
            [ ! -L "$wants/proxmox-wifi-guestdhcp.service" ]; then
            ok "$env" "guest DHCP not provisioned (static guest addressing)"
        else
            bad "$env" "guest DHCP files present despite PWE_GUEST_DHCP=0"
        fi
    fi

    if grep -Eq '^[[:space:]]*(source|source-directory)[[:space:]]+/etc/network/interfaces\.d' "$root/etc/network/interfaces" 2>/dev/null; then
        ok "$env" "target /etc/network/interfaces sources interfaces.d"
    else
        bad "$env" "target /etc/network/interfaces lacks source /etc/network/interfaces.d directive"
    fi
    if [ -f "$hostenv" ]; then
        local wifidrop="$root/etc/network/interfaces.d/zz-proxmox-wifi"
        if [ -f "$wifidrop" ] && [ ! -L "$wifidrop" ] && [ "$(stat -c %a "$wifidrop")" = 600 ]; then
            ok "$env" "host Wi-Fi drop-in present beside guest bridge (mode 600)"
        else
            bad "$env" "host Wi-Fi drop-in missing/wrong mode on Wi-Fi target: $wifidrop"
        fi
    fi
    check_no_wifi_bridged "$env" "$root"
}

# --- Target root checks (installed system) ----------------------------------
check_target_root() {
    local root=$1 env=target
    [ -d "$root" ] || { bad "$env" "target root not found: $root"; return; }
    local moddir="lib/modules/$KVER"
    check_target_guestnet "$env" "$root"
    check_wl_module "$env" "$root/$moddir/updates/dkms/wl.ko" "target wl.ko"
    check_cfg80211 "$env" "$root" "$KVER" "$moddir"
    check_blacklist_file "$env" "$root/etc/modprobe.d/pve-broadcom-sta-wl.conf" "target modprobe blacklist"
    check_modules_load_file "$env" "$root/etc/modules-load.d/pve-broadcom-sta-wl.conf" "target modules-load"
    check_modprobe_metadata "$env" "$root" "$moddir"
    check_kernel_config "$env" "$root"
    check_regdb_files "$env" "$root" "target"
    check_regdb_runtime "$env" "$root" "target"
    check_kernel_tags_in_cfg80211 "$env" "$root"
    local bin
    for bin in "${BINARIES[@]}"; do
        check_binary "$env" "$root" "$bin" "target tool"
    done
    check_shared_libs "$env" "$root" "target"

    if [ "$REQUIRE_PACKAGES" = 1 ]; then
        local dpkgdir="$root/var/lib/dpkg" name ver info status version
        if [ -f "$dpkgdir/status" ]; then
            ok "$env" "target dpkg status database present"
        else
            bad "$env" "target dpkg status database missing: $dpkgdir/status"
        fi
        local DPKG_QUERY
        DPKG_QUERY=$(command -v dpkg-query || true)
        if [ -n "$DPKG_QUERY" ] && [ -f "$dpkgdir/status" ]; then
            while IFS=$'\t' read -r name ver _arch _fn _url _sha _size; do
                if info=$("$DPKG_QUERY" --admindir="$dpkgdir" -W -f='${Status}|${Version}' "$name" 2>/dev/null); then
                    status=${info%%|*}
                    version=${info#*|}
                    if [ "$status" = "install ok installed" ] && [ "$version" = "$ver" ]; then
                        ok "$env" "package registered: $name $ver"
                    else
                        bad "$env" "package $name state mismatch: status=$status version=$version (expected install ok installed, $ver)"
                    fi
                else
                    bad "$env" "package not registered in target dpkg database: $name"
                fi
            done <"$PKG_TSV_TMP"
        else
            bad "$env" "dpkg-query unavailable; cannot verify target package registration"
        fi
        # wpasupplicant ifupdown hooks required by host-net wpa-* options.
        local hooks_ok=1 h
        for h in /etc/wpa_supplicant/functions.sh /etc/wpa_supplicant/ifupdown.sh /etc/wpa_supplicant/action_wpa.sh; do
            [ -f "$root$h" ] || { bad "$env" "wpasupplicant runtime file missing: $h"; hooks_ok=0; }
        done
        for h in if-pre-up.d if-up.d if-down.d if-post-down.d; do
            local link="$root/etc/network/$h/wpasupplicant" resolved
            resolved=$(resolve_in_root "$root" "/etc/network/$h/wpasupplicant")
            if [ -L "$link" ] && [ -f "$resolved" ] && [ "$(basename "$resolved")" = "ifupdown.sh" ]; then
                :
            else
                bad "$env" "wpasupplicant ifupdown hook missing/wrong: /etc/network/$h/wpasupplicant"
                hooks_ok=0
            fi
        done
        if [ "$hooks_ok" = 1 ]; then
            ok "$env" "wpasupplicant ifupdown hooks present for wpa-* options"
        fi
        if [ -s "$root/usr/share/doc/pve-broadcom-sta-wl/copyright" ] \
            && grep -qi 'Broadcom' "$root/usr/share/doc/pve-broadcom-sta-wl/copyright"; then
            ok "$env" "Broadcom license/copyright text installed under /usr/share/doc/pve-broadcom-sta-wl"
        else
            bad "$env" "pve-broadcom-sta-wl license/copyright text missing"
        fi
    else
        note "$env" "package registration checks skipped (--allow-missing-packages)"
    fi
    echo
}

# --- Initramfs policy check -------------------------------------------------
check_initrd_root() {
    local root=$1 env=initrd
    [ -d "$root" ] || { bad "$env" "initrd root not found: $root"; return; }
    local required
    required=$(manifest_get '.driver.deployment.initramfs.required | tostring')
    [ "$required" = "false" ] \
        && ok "$env" "manifest deployment.initramfs.required=false (wl loads after switch_root)" \
        || bad "$env" "manifest unexpectedly requires initramfs wireless injection (update payload policy)"
    local wl1="$root/lib/modules/$KVER/updates/dkms/wl.ko"
    local wl2="$root/usr/lib/modules/$KVER/updates/dkms/wl.ko"
    local cfg1="$root/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
    local cfg2="$root/usr/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko"
    local reg1="$root/lib/firmware/regulatory.db"
    local reg2="$root/usr/lib/firmware/regulatory.db"
    if [ -e "$wl1" ] || [ -e "$wl2" ]; then
        if { [ -f "$cfg1" ] || [ -f "$cfg2" ]; } && { [ -f "$reg1" ] || [ -f "$reg2" ]; }; then
            ok "$env" "initramfs contains a complete contingency wireless stack (wl + cfg80211 + regulatory.db)"
        else
            bad "$env" "initramfs contains wl.ko without cfg80211/regulatory.db (partial injection is invalid)"
        fi
    else
        ok "$env" "initramfs intentionally unchanged (no wl.ko/cfg80211 pre-switch_root injection)"
    fi
    echo
}

# --- Extracted ISO target package pool --------------------------------------
check_iso_tree() {
    local tree=$1 env=iso-tree
    [ -d "$tree" ] || { bad "$env" "ISO tree not found: $tree"; return; }
    local pkgdir="$tree/proxmox/packages" index="$tree/proxmox/packages/Packages"
    [ -f "$index" ] || { bad "$env" "Packages index missing: $index"; return; }
    local name ver _arch fn _url sha size count=0
    while IFS=$'\t' read -r name ver _arch fn _url sha size; do
        if [ -f "$pkgdir/$fn" ] && [ "$(sha256_file "$pkgdir/$fn")" = "$sha" ] && [ "$(stat -c %s "$pkgdir/$fn")" = "$size" ]; then
            ok "$env" "target pool contains pinned .deb: $fn"
        else
            bad "$env" "target pool .deb missing/mismatch: $fn"
        fi
        if grep -q "^Package: ${name}\$" "$index" && grep -q "^Filename: \./${fn}\$" "$index" && grep -q "^SHA256: ${sha}\$" "$index"; then
            if [ "$(grep -c "^Package: ${name}\$" "$index")" = "1" ]; then
                ok "$env" "Packages index has one consistent stanza for $name"
            else
                bad "$env" "Packages index has duplicate stanzas for $name"
            fi
        else
            bad "$env" "Packages index lacks consistent stanza for $name ($fn)"
        fi
        count=$((count + 1))
    done <"$PKG_TSV_TMP"
    [ "$count" -eq "$(wc -l <"$PKG_TSV_TMP" | tr -d ' ')" ] || bad "$env" "package loop count mismatch"
    local fn conflicts=0
    while IFS= read -r fn; do
        [ -n "$fn" ] || continue
        if compgen -G "$pkgdir/${fn}_*.deb" >/dev/null; then
            bad "$env" "conflicting Debian firmware package added to pool: $fn"
            conflicts=$((conflicts + 1))
        fi
    done < <(jq -r '.firmware.other_firmware.pve_firmware_package.conflicts | split(", ")[] | select(test("^firmware-"))' "$MANIFEST")
    if [ "$conflicts" -eq 0 ]; then
        ok "$env" "no conflicting Debian firmware packages present in pool"
    fi
    echo
}

echo "== Proxmox Wi-Fi T4 payload verification =="
echo "manifest: $MANIFEST ($MANIFEST_SHA)"
echo "kernel: $KVER; wl.ko: $WL_SHA"
echo

if [ -n "$PAYLOAD" ]; then
    [ -d "$PAYLOAD" ] || pwe_die "payload dir not found: $PAYLOAD"
    if [ "$PAYLOAD_ENV_LOADED" = 1 ]; then
        check_payload_dir "$PAYLOAD"
    else
        bad payload "payload env file missing under $PAYLOAD/live-files/$PWE_ENV_REL"
    fi
fi
if [ -n "$INSTALLER_ROOT" ]; then
    INSTALLER_ROOT=$(realpath -m "$INSTALLER_ROOT")
    check_installer_root "$INSTALLER_ROOT"
fi
if [ -n "$LIVE_ROOT" ]; then
    LIVE_ROOT=$(realpath -m "$LIVE_ROOT")
    check_live_root "$LIVE_ROOT"
fi
if [ -n "$TARGET_ROOT" ]; then
    TARGET_ROOT=$(realpath -m "$TARGET_ROOT")
    check_target_root "$TARGET_ROOT"
fi
if [ -n "$INITRD_ROOT" ]; then
    INITRD_ROOT=$(realpath -m "$INITRD_ROOT")
    check_initrd_root "$INITRD_ROOT"
fi
if [ -n "$ISO_TREE" ]; then
    ISO_TREE=$(realpath -m "$ISO_TREE")
    check_iso_tree "$ISO_TREE"
fi

echo "== Summary =="
echo "passed: $PASS"
echo "failed: $FAIL"
if [ "$FAIL" -gt 0 ]; then
    echo "RESULT: FAIL"
    exit 1
fi
echo "RESULT: PASS"
exit 0
