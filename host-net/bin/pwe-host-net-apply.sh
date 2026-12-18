#!/usr/bin/env bash
# pwe-host-net-apply — write persistent host wireless configuration (T6).
#
# Runs in the live installer environment from pwe-wifi-payload-apply.sh
# (Proxmox::Install::extract_data() hook) after target packages are configured
# and /etc/network/interfaces + /etc/resolv.conf have been generated, or
# manually against /target or an installed host root:
#
#   pwe-host-net-apply.sh --target-root /target [--state-dir /run/proxmox-wifi]
#
# Inputs:
#   <state-dir>/result.env  successful Wi-Fi connection (status=connected,
#                           interface, ssid, method dhcp|static, ip, prefix,
#                           gateway, dns)
#   <state-dir>/psk         WPA2 passphrase for secured networks (mode 0600;
#                           absent for open networks)
#
# What it writes into the target root:
#   /etc/network/interfaces.d/zz-proxmox-wifi          (0600, Wi-Fi stanza)
#   /etc/network/interfaces                            (only Wi-Fi/bridge stanzas
#                                                       belonging to Wi-Fi are
#                                                       rewritten; everything else
#                                                       is preserved)
#   /etc/systemd/network/10-proxmox-wifi.link          (0644, stable name;
#                                                       Type=wlan so it matches
#                                                       wireless DEVTYPE=wlan;
#                                                       skipped when PVE's own
#                                                       50-pmx-*.link pins the MAC)
#   /usr/local/lib/systemd/network/50-pmx-*.link       (when adopted for the
#                                                       Wi-Fi MAC and its
#                                                       Type=ether never matches
#                                                       wireless netdevs, the
#                                                       Type= line is corrected
#                                                       to Type=wlan; MAC/Name/
#                                                       comments/mode preserved)
#   /etc/pve-wifi/host.env                             (0644, non-secret)
#   /etc/sysctl.d/90-pve-wifi-uplink-route.conf        (0644, uplink role: ignore
#                                                       link-down Ethernet routes so
#                                                       Wi-Fi metric 100 takes over)
#   /etc/resolv.conf (+ /etc/resolv.conf.pve-static)   (Wi-Fi management DNS)
#   /etc/pve-wifi/dns-from-dhcp                        (DHCP DNS opt-in marker)
#   /etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi       (0755, DHCP method)
#   /usr/local/lib/proxmox-wifi/{bin,lib,templates}    (runtime recovery/repair)
#   /usr/local/sbin/proxmox-wifi-{recover,firstboot,repair}
#   /etc/systemd/system/proxmox-wifi-{recover,verify}.service (+ wants links)
#
# Failure behavior: all inputs are validated and rendered before any target
# file is changed; unexpected/conflicting files abort the apply. Re-running is
# idempotent and produces byte-identical owned files (no timestamps).
#
# Usage:
#   pwe-host-net-apply.sh --target-root DIR [--state-dir DIR]
#                         [--role mngmt|uplink] [--canon-name NAME]
#                         [--dhcp-dns] [--help]

set -Eeuo pipefail
umask 022

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh"

TARGET_ROOT=${PWE_HN_TARGET_ROOT:-/target}
STATE_DIR=${PWE_HN_STATE_DIR:-/run/proxmox-wifi}
CANON_NAME=''
DHCP_DNS=0
ROLE_OVERRIDE=''

usage() {
    sed -n '2,/^$/p' "$0"
    cat <<'EOF'
Options:
  --target-root DIR   Target filesystem root (default: /target; use / on an installed host).
  --state-dir DIR     Installer Wi-Fi state dir (default: /run/proxmox-wifi).
  --role ROLE         Force the Wi-Fi role (mngmt|uplink) when the interface is not yet
                      referenced in /etc/network/interfaces (e.g. a host installed over
                      Ethernet before the wl driver existed). Detected roles still win.
  --canon-name NAME   Force canonical interface name when no PVE pin exists (default: auto wlanN).
  --dhcp-dns          Let the Wi-Fi DHCP lease manage /etc/resolv.conf for an uplink role too.
  --help              Show this help.
EOF
}

while (($#)); do
    case "$1" in
        --target-root) TARGET_ROOT=$2; shift 2 ;;
        --state-dir) STATE_DIR=$2; shift 2 ;;
        --role) ROLE_OVERRIDE=$2; shift 2 ;;
        --canon-name) CANON_NAME=$2; shift 2 ;;
        --dhcp-dns) DHCP_DNS=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) hn_die "unknown option '$1'"; usage; exit 2 ;;
    esac
done
case "$ROLE_OVERRIDE" in
    '') ;;
    mngmt|uplink) ;;
    *) hn_die "invalid --role '$ROLE_OVERRIDE' (expected mngmt or uplink)"; exit 2 ;;
esac

export PWE_HN_TARGET_ROOT="$TARGET_ROOT"
export PWE_HN_STATE_DIR="$STATE_DIR"
export PWE_HN_LIB="$PWE_HN_HOME"

[[ -d "$TARGET_ROOT" ]] || {
    hn_die "target root '$TARGET_ROOT' does not exist"
    exit 1
}
IFACES_FILE="$TARGET_ROOT/etc/network/interfaces"
[[ -f "$IFACES_FILE" ]] || {
    hn_die "$IFACES_FILE not found; run after the installer generates it"
    exit 1
}
[[ -f "$PWE_HN_HOME/lib/pwe-hostnet-interfaces.pl" ]] || {
    hn_die "interface rewrite helper missing under $PWE_HN_HOME/lib"
    exit 1
}

# --- 1. Load and validate the selected Wi-Fi connection ---------------------
hn_load_result || exit 1

# shellcheck disable=SC2154 # fields loaded by hn_load_result from result.env
IFACE_KERNEL=$interface
# shellcheck disable=SC2154
SSID=$ssid
# shellcheck disable=SC2154
METHOD=$method
# shellcheck disable=SC2154
IPADDR=${ip:-}
# shellcheck disable=SC2154
PREFIX=${prefix:-}
# shellcheck disable=SC2154
GATEWAY=${gateway:-}
# shellcheck disable=SC2154
DNS=${dns:-}

# Open-network detection: the Wi-Fi stage writes a PSK file only for secured
# networks (WPA2-PSK). After disconnect/failed connect neither file exists.
PSK=''
OPEN=0
if [[ -r "$STATE_DIR/psk" ]]; then
    IFS= read -r PSK <"$STATE_DIR/psk" || true
else
    OPEN=1
fi

hn_validate_iface "$IFACE_KERNEL" || { hn_die "invalid interface '$IFACE_KERNEL'"; exit 2; }
hn_validate_ssid "$SSID" || { hn_die "invalid SSID"; exit 2; }
if [[ "$OPEN" == 0 ]]; then
    hn_validate_psk "$PSK" || { hn_die "stored PSK failed validation"; exit 2; }
fi
if [[ "$METHOD" == static ]]; then
    hn_validate_cidr "${IPADDR}/${PREFIX:-24}" || { hn_die "invalid static CIDR in result"; exit 2; }
    [[ -z "$GATEWAY" ]] || hn_validate_ipv4 "$GATEWAY" || { hn_die "invalid gateway"; exit 2; }
else
    [[ -z "$GATEWAY" ]] || hn_validate_ipv4 "$GATEWAY" || { hn_die "invalid gateway"; exit 2; }
    [[ -z "$IPADDR" ]] || hn_validate_ipv4 "$IPADDR" || { hn_die "invalid DHCP result address"; exit 2; }
fi
if ! DNS_NORM=$(hn_normalize_dns_csv "$DNS"); then
    hn_die "invalid DNS list in result"
    exit 2
fi

# --- 2. Preflight: target package and destination sanity --------------------
if [[ -f "$TARGET_ROOT/var/lib/dpkg/status" ]]; then
    if ! grep -A20 '^Package: wpasupplicant$' "$TARGET_ROOT/var/lib/dpkg/status" |
        grep -q '^Status: install ok installed'; then
        hn_die "wpasupplicant is not installed on the target; its ifupdown hook is required for wpa-* options"
        exit 1
    fi
fi

DROPIN_DIR="$TARGET_ROOT/etc/network/interfaces.d"
DROPIN="$DROPIN_DIR/zz-proxmox-wifi"
if [[ -e "$DROPIN" || -L "$DROPIN" ]]; then
    [[ -f "$DROPIN" && ! -L "$DROPIN" ]] || { hn_die "conflicting non-regular file at $DROPIN"; exit 1; }
    grep -q '^# Proxmox Wi-Fi Edition persistent wireless configuration' "$DROPIN" \
        || { hn_die "existing $DROPIN is not a Proxmox Wi-Fi Edition drop-in; refusing to overwrite"; exit 1; }
fi

OUR_LINK="$TARGET_ROOT/etc/systemd/network/10-proxmox-wifi.link"
if [[ -e "$OUR_LINK" || -L "$OUR_LINK" ]]; then
    [[ -f "$OUR_LINK" && ! -L "$OUR_LINK" ]] || { hn_die "conflicting non-regular file at $OUR_LINK"; exit 1; }
    grep -q '^# Proxmox Wi-Fi Edition: stable wireless interface name' "$OUR_LINK" \
        || { hn_die "existing $OUR_LINK was not generated by Proxmox Wi-Fi Edition; refusing to overwrite"; exit 1; }
fi

HOSTENV_TARGET="$TARGET_ROOT$PWE_HN_HOSTENV"
if [[ -e "$HOSTENV_TARGET" || -L "$HOSTENV_TARGET" ]]; then
    [[ -f "$HOSTENV_TARGET" && ! -L "$HOSTENV_TARGET" ]] \
        || { hn_die "conflicting non-regular file at $HOSTENV_TARGET"; exit 1; }
fi

for linkspec in \
    "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants/proxmox-wifi-recover.service" \
    "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants/proxmox-wifi-verify.service" \
    "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-recover" \
    "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-firstboot" \
    "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-repair"; do
    if [[ -d "$linkspec" && ! -L "$linkspec" ]]; then
        hn_die "destination is a directory where a symlink is expected: $linkspec"
        exit 1
    fi
done

# --- 3. Interface identity: kernel name, MAC, stock PVE pin, canonical name --
PRIOR_ROLE=''
PRIOR_MAC=''
PRIOR_IFACE=''
PRIOR_KERNEL=''
if [[ -f "$HOSTENV_TARGET" ]]; then
    prior_vals=$(
        # shellcheck disable=SC1090
        ( set +u; . "$HOSTENV_TARGET" 2>/dev/null || true
          printf '%s\t%s\t%s\t%s\n' "${PWE_WIFI_ROLE:-}" "${PWE_WIFI_MAC:-}" "${PWE_WIFI_IFACE:-}" "${PWE_WIFI_KERNEL_NAME:-}" )
    )
    IFS=$'\t' read -r PRIOR_ROLE PRIOR_MAC PRIOR_IFACE PRIOR_KERNEL <<<"$prior_vals" || true
fi

MAC=''
if MAC=$(hn_result_mac "$IFACE_KERNEL"); then
    :
else
    MAC=''
fi
if [[ -z "$MAC" && -n "$PRIOR_MAC" && "$PRIOR_KERNEL" == "$IFACE_KERNEL" ]]; then
    if [[ "$PRIOR_MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
        MAC=$PRIOR_MAC
    fi
fi
[[ -n "$MAC" ]] || {
    hn_die "cannot determine the wireless MAC address for $IFACE_KERNEL; cannot pin a stable interface name"
    exit 1
}

STOCK_PIN=''
STOCK_PIN_FILE=''
STOCK_PIN_TYPE=''
STOCK_PIN_FIX=0
if STOCK_PIN_FILE=$(hn_stock_pin_file "$TARGET_ROOT" "$MAC"); then
    if [[ ! -f "$STOCK_PIN_FILE" || -L "$STOCK_PIN_FILE" ]]; then
        hn_die "stock PVE pin $STOCK_PIN_FILE is not a regular file; refusing to adopt or modify it"
        exit 1
    fi
    STOCK_PIN=$(hn_link_name "$STOCK_PIN_FILE")
    hn_validate_iface "$STOCK_PIN" || { hn_die "stock PVE pin name '$STOCK_PIN' is invalid"; exit 1; }
    STOCK_PIN_TYPE=$(hn_link_match_type "$STOCK_PIN_FILE")
    case "$STOCK_PIN_TYPE" in
        ''|wlan)
            # Matches wireless netdevs (DEVTYPE=wlan): adopt unchanged.
            ;;
        ether)
            # PVE's installer writes Type=ether for every NIC, including
            # wireless ones; Type=ether never matches DEVTYPE=wlan, so udev
            # would skip the rename. Correct it to Type=wlan below.
            STOCK_PIN_FIX=1
            ;;
        *)
            hn_die "stock PVE pin $STOCK_PIN_FILE has Type=$STOCK_PIN_TYPE which cannot match a wireless device (DEVTYPE=wlan); refusing to adopt it"
            exit 1
            ;;
    esac
    if [[ -n "$CANON_NAME" && "$CANON_NAME" != "$STOCK_PIN" ]]; then
        hn_die "--canon-name '$CANON_NAME' conflicts with the existing PVE pin '$STOCK_PIN' for MAC $MAC"
        exit 1
    fi
    CANON_NAME=$STOCK_PIN
    PINNED_BY=proxmox
else
    STOCK_PIN=''
    if [[ -z "$CANON_NAME" && -f "$OUR_LINK" ]]; then
        LINK_MAC=$(hn_link_mac "$OUR_LINK")
        LINK_NAME=$(hn_link_name "$OUR_LINK")
        if [[ "$LINK_MAC" == "$MAC" && -n "$LINK_NAME" ]]; then
            CANON_NAME=$LINK_NAME
        fi
    fi
    if [[ -n "$CANON_NAME" ]]; then
        hn_validate_iface "$CANON_NAME" || { hn_die "invalid --canon-name '$CANON_NAME'"; exit 2; }
    else
        CANON_NAME=$(hn_choose_canon_name "$TARGET_ROOT" "$IFACE_KERNEL") || exit 1
    fi
    PINNED_BY=proxmox-wifi
fi

# --- 4. Determine role and render the /etc/network/interfaces rewrite -------
TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

HELPER="$PWE_HN_HOME/lib/pwe-hostnet-interfaces.pl"
detect_out=''
if ! detect_out=$(perl "$HELPER" detect "$IFACES_FILE" "$IFACE_KERNEL" "$CANON_NAME" 2>"$TMP/err"); then
    cat "$TMP/err" >&2
    hn_die "cannot inspect $IFACES_FILE"
    exit 1
fi
detect_out=${detect_out//$'\r'/}
detect_out=${detect_out//$'\n'/}

case "$detect_out" in
    mngmt|uplink)
        if [[ -n "$ROLE_OVERRIDE" && "$ROLE_OVERRIDE" != "$detect_out" ]]; then
            hn_die "'$IFACE_KERNEL'/'$CANON_NAME' is configured as role '$detect_out' in $IFACES_FILE; refusing conflicting --role '$ROLE_OVERRIDE'"
            exit 1
        fi
        ROLE=$detect_out
        ;;
    none)
        if [[ -n "$ROLE_OVERRIDE" ]]; then
            ROLE=$ROLE_OVERRIDE
            hn_log "interface '$IFACE_KERNEL' is not referenced in $IFACES_FILE; using forced role '$ROLE'"
        elif [[ -n "$PRIOR_ROLE" && "$PRIOR_MAC" == "$MAC" && "$PRIOR_KERNEL" == "$IFACE_KERNEL" ]] &&
            [[ -z "$PRIOR_IFACE" || "$PRIOR_IFACE" == "$CANON_NAME" ]]; then
            case "$PRIOR_ROLE" in
                mngmt|uplink) ROLE=$PRIOR_ROLE ;;
                *) hn_die "prior host.env has an invalid role '$PRIOR_ROLE'"; exit 1 ;;
            esac
        else
            hn_die "cannot determine Wi-Fi role: '$IFACE_KERNEL'/'$CANON_NAME' is not referenced in $IFACES_FILE and no matching host.env exists (pass --role mngmt|uplink to add Wi-Fi to an Ethernet-installed host)"
            exit 1
        fi
        ;;
    *)
        hn_die "unexpected interface inspection result: $detect_out"
        exit 1
        ;;
esac

if ! perl "$HELPER" rewrite "$IFACES_FILE" "$ROLE" "$IFACE_KERNEL" "$CANON_NAME" \
    >"$TMP/interfaces.new" 2>"$TMP/err"; then
    cat "$TMP/err" >&2
    hn_die "cannot rewrite $IFACES_FILE for role $ROLE"
    exit 1
fi

# --- 5. Credentials and rendered Wi-Fi stanza (fail before any mutation) ----
PSK_HASH=''
if [[ "$OPEN" == 0 ]]; then
    if ! hn_have "$PWE_HN_WPA_PASSPHRASE"; then
        if [[ -x "$TARGET_ROOT/usr/bin/wpa_passphrase" ]]; then
            PWE_HN_WPA_PASSPHRASE="$TARGET_ROOT/usr/bin/wpa_passphrase"
        else
            hn_die "wpa_passphrase is not available; refusing to store the WPA2 passphrase in plaintext"
            exit 1
        fi
    fi
    if ! PSK_HASH=$(hn_psk_hash "$SSID" "$PSK"); then
        hn_die "failed to derive the 64-hex WPA2 PSK from the stored passphrase"
        exit 1
    fi
fi

METRIC=''
if [[ "$ROLE" == uplink && "$METHOD" == static && -n "$GATEWAY" ]]; then
    # Keep the Ethernet management default route preferred; Wi-Fi takes over
    # if Ethernet loses its route.
    METRIC=100
fi

if ! hn_render_dropin "$ROLE" "$CANON_NAME" "$SSID" "$METHOD" "$IPADDR" "$PREFIX" \
    "$GATEWAY" "$DNS_NORM" "$PSK_HASH" "$OPEN" "$METRIC" >"$TMP/dropin"; then
    hn_die "failed to render the Wi-Fi interfaces drop-in"
    exit 1
fi

ENABLE_DHCP_DNS=0
if [[ "$METHOD" == dhcp ]]; then
    if [[ "$ROLE" == mngmt || "$DHCP_DNS" == 1 ]]; then
        ENABLE_DHCP_DNS=1
    fi
elif [[ "$DHCP_DNS" == 1 ]]; then
    hn_warn "--dhcp-dns ignored: configured method is '$METHOD', not dhcp"
fi

# Prepare the corrected stock PVE pin before any target mutation (fail closed).
STOCK_PIN_MODE=''
if [[ "$PINNED_BY" == proxmox && "$STOCK_PIN_FIX" == 1 ]]; then
    STOCK_PIN_MODE=$(stat -c %a "$STOCK_PIN_FILE")
    if ! hn_link_set_match_type "$STOCK_PIN_FILE" wlan >"$TMP/stockpin.link"; then
        hn_die "failed to render corrected stock PVE pin $STOCK_PIN_FILE"
        exit 1
    fi
    if [[ "$(hn_link_match_type "$TMP/stockpin.link")" != wlan ||
        "$(hn_link_mac "$TMP/stockpin.link")" != "$MAC" ||
        "$(hn_link_name "$TMP/stockpin.link")" != "$STOCK_PIN" ]]; then
        hn_die "corrected stock PVE pin $STOCK_PIN_FILE failed sanity checks (expected Type=wlan, MAC=$MAC, Name=$STOCK_PIN)"
        exit 1
    fi
fi

# --- 6. Apply target files --------------------------------------------------
ORIG_MODE=$(stat -c %a "$IFACES_FILE")
hn_write_file "$DROPIN" 600 <"$TMP/dropin"
hn_log "wrote $DROPIN (role=$ROLE, method=$METHOD)"

if ! cmp -s "$TMP/interfaces.new" "$IFACES_FILE"; then
    hn_write_file "$IFACES_FILE" "$ORIG_MODE" <"$TMP/interfaces.new"
    hn_log "rewrote $IFACES_FILE for role=$ROLE (Wi-Fi/bridge stanzas only)"
else
    hn_log "$IFACES_FILE already in the expected $ROLE layout"
fi

if [[ "$PINNED_BY" == proxmox ]]; then
    if [[ "$STOCK_PIN_FIX" == 1 ]]; then
        hn_write_file "$STOCK_PIN_FILE" "$STOCK_PIN_MODE" <"$TMP/stockpin.link"
        hn_log "corrected stock PVE pin $STOCK_PIN_FILE: Type=ether -> Type=wlan (wireless DEVTYPE=wlan)"
    else
        hn_log "using stock PVE pin $STOCK_PIN_FILE ($MAC -> $CANON_NAME, Type=${STOCK_PIN_TYPE:-unset})"
    fi
    if [[ -f "$OUR_LINK" ]]; then
        rm -f "$OUR_LINK"
        hn_log "removed $OUR_LINK in favour of PVE pin -> $CANON_NAME"
    fi
else
    hn_write_file "$OUR_LINK" 644 <<EOF
# Proxmox Wi-Fi Edition: stable wireless interface name.
# Matches by permanent MAC; the wireless interface becomes $CANON_NAME.
[Match]
MACAddress=$MAC
Type=wlan

[Link]
Name=$CANON_NAME
EOF
    hn_log "wrote $OUR_LINK ($MAC -> $CANON_NAME)"
fi

hn_write_hostenv "$TARGET_ROOT" "$ROLE" "$CANON_NAME" "$IFACE_KERNEL" "$MAC" \
    "$SSID" "$METHOD" "$IPADDR" "$PREFIX" "$GATEWAY" "$DNS_NORM" "$OPEN" \
    "$PINNED_BY" "$ENABLE_DHCP_DNS" || exit 1
hn_log "wrote $HOSTENV_TARGET (role=$ROLE, iface=$CANON_NAME)"

# Uplink failover: when Ethernet management loses carrier, its stale default
# route (metric 0) otherwise shadows the Wi-Fi route (metric 100) and sends
# traffic into a link-down bridge. Ignoring link-down routes lets the kernel
# fall back to wlan0 automatically and restores Ethernet preference on plug-in.
SYSCTL_LINKDOWN="$TARGET_ROOT/etc/sysctl.d/90-pve-wifi-uplink-route.conf"
if [[ "$ROLE" == uplink ]]; then
    hn_write_file "$SYSCTL_LINKDOWN" 644 <<'EOF'
# Proxmox Wi-Fi Edition: when the Ethernet management link is down, ignore
# its stale routes so the Wi-Fi uplink (metric 100) carries traffic until
# Ethernet returns; Ethernet is preferred again as soon as its link is up.
net.ipv4.conf.all.ignore_routes_with_linkdown = 1
EOF
    hn_log "wrote $SYSCTL_LINKDOWN (ignore link-down Ethernet routes; Wi-Fi failover)"
    if [[ "$TARGET_ROOT" == "/" ]] && command -v sysctl >/dev/null 2>&1; then
        sysctl -w net.ipv4.conf.all.ignore_routes_with_linkdown=1 >/dev/null 2>&1 \
            || hn_warn "could not apply ignore_routes_with_linkdown now (will apply on boot via $SYSCTL_LINKDOWN)"
    fi
else
    if [[ -e "$SYSCTL_LINKDOWN" ]]; then
        rm -f "$SYSCTL_LINKDOWN"
        hn_log "removed $SYSCTL_LINKDOWN (uplink-only failover setting)"
    fi
fi

# DNS: a Wi-Fi management install owns /etc/resolv.conf from the selected
# Wi-Fi settings (static list or initial DHCP lease; DHCP renewals follow via
# the exit hook). For an auxiliary uplink the Ethernet management DNS stays.
RESOLV_TARGET="$TARGET_ROOT/etc/resolv.conf"
BACKUP_TARGET="$TARGET_ROOT/etc/resolv.conf.pve-static"
if [[ "$ROLE" == mngmt ]]; then
    EFFECTIVE_DNS=$DNS_NORM
    if [[ -z "$EFFECTIVE_DNS" ]]; then
        EXISTING_NS=$(hn_first_nameserver "$RESOLV_TARGET")
        if [[ -n "$EXISTING_NS" ]]; then
            EFFECTIVE_DNS=$EXISTING_NS
        elif [[ -n "$GATEWAY" ]]; then
            EFFECTIVE_DNS=$GATEWAY
        fi
    fi
    if [[ -n "$EFFECTIVE_DNS" ]]; then
        hn_write_resolv_conf "$RESOLV_TARGET" "$EFFECTIVE_DNS" "$BACKUP_TARGET" || exit 1
        hn_log "configured $RESOLV_TARGET from Wi-Fi DNS ($EFFECTIVE_DNS)"
    elif [[ -f "$RESOLV_TARGET" ]]; then
        hn_log "kept existing $RESOLV_TARGET (no Wi-Fi DNS or gateway in result)"
    fi
fi

if [[ "$METHOD" == dhcp ]]; then
    hn_backup_resolv_conf "$RESOLV_TARGET" "$BACKUP_TARGET"
    install -d -m 755 "$TARGET_ROOT/etc/dhcp/dhclient-exit-hooks.d"
    install -m 755 "$PWE_HN_HOME/templates/dhclient-exit-proxmox-wifi.sh" \
        "$TARGET_ROOT/etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi"
    if [[ "$ENABLE_DHCP_DNS" == 1 ]]; then
        hn_write_file "$TARGET_ROOT/etc/pve-wifi/dns-from-dhcp" 644 <<'EOF'
# Enable the dhclient exit hook to manage /etc/resolv.conf from the Wi-Fi lease.
# Remove this file (and restart networking / ifdown+ifup wlan) to opt out.
EOF
        hn_log "enabled DHCP DNS management (marker: /etc/pve-wifi/dns-from-dhcp)"
    else
        rm -f "$TARGET_ROOT/etc/pve-wifi/dns-from-dhcp"
        hn_log "DHCP DNS hook installed (restores Ethernet resolv.conf for uplink role)"
    fi
else
    rm -f "$TARGET_ROOT/etc/dhcp/dhclient-exit-hooks.d/proxmox-wifi" \
        "$TARGET_ROOT/etc/pve-wifi/dns-from-dhcp"
fi

# Runtime recovery/verification/repair payload.
RUNTIME_DIR="$TARGET_ROOT/usr/local/lib/proxmox-wifi"
install -d -m 755 "$RUNTIME_DIR" "$RUNTIME_DIR/bin" "$RUNTIME_DIR/lib" "$RUNTIME_DIR/templates"
for f in pwe-host-net-recover.sh pwe-host-net-firstboot.sh pwe-host-net-repair.sh; do
    install -m 755 "$PWE_HN_HOME/bin/$f" "$RUNTIME_DIR/bin/$f"
done
install -m 644 "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" "$RUNTIME_DIR/lib/pwe-hostnet-common.sh"
install -m 644 "$PWE_HN_HOME/lib/pwe-hostnet-interfaces.pl" "$RUNTIME_DIR/lib/pwe-hostnet-interfaces.pl"
for t in interfaces-wifi.tpl proxmox-wifi-recover.service proxmox-wifi-verify.service dhclient-exit-proxmox-wifi.sh; do
    install -m 644 "$PWE_HN_HOME/templates/$t" "$RUNTIME_DIR/templates/$t"
done
if [[ -f "$PWE_HN_HOME/README.md" ]]; then
    install -m 644 "$PWE_HN_HOME/README.md" "$RUNTIME_DIR/README-host-net.md"
fi
install -d -m 755 "$TARGET_ROOT/usr/local/sbin"
ln -sfn "../lib/proxmox-wifi/bin/pwe-host-net-recover.sh" "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-recover"
ln -sfn "../lib/proxmox-wifi/bin/pwe-host-net-firstboot.sh" "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-firstboot"
ln -sfn "../lib/proxmox-wifi/bin/pwe-host-net-repair.sh" "$TARGET_ROOT/usr/local/sbin/proxmox-wifi-repair"
hn_log "installed runtime payload under $RUNTIME_DIR"

# Systemd units: recover (retry association/DHCP) then verify, both after
# networking.service; guest NAT (T7) orders after proxmox-wifi-verify.service.
SYSTEMD_DIR="$TARGET_ROOT/etc/systemd/system"
install -d -m 755 "$SYSTEMD_DIR" "$SYSTEMD_DIR/multi-user.target.wants"
install -m 644 "$PWE_HN_HOME/templates/proxmox-wifi-recover.service" \
    "$SYSTEMD_DIR/proxmox-wifi-recover.service"
install -m 644 "$PWE_HN_HOME/templates/proxmox-wifi-verify.service" \
    "$SYSTEMD_DIR/proxmox-wifi-verify.service"
ln -sfn "../proxmox-wifi-recover.service" \
    "$SYSTEMD_DIR/multi-user.target.wants/proxmox-wifi-recover.service"
ln -sfn "../proxmox-wifi-verify.service" \
    "$SYSTEMD_DIR/multi-user.target.wants/proxmox-wifi-verify.service"

hn_log "host wireless persistence applied (role=$ROLE, iface=$CANON_NAME, ssid='$SSID', method=$METHOD, dhcp_dns=$ENABLE_DHCP_DNS)"
