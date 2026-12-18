#!/usr/bin/env bash
# proxmox-wifi-recover — bounded boot-time retry for the persistent Wi-Fi link.
#
# Installed as /usr/local/sbin/proxmox-wifi-recover and run by
# proxmox-wifi-recover.service after networking.service (ifupdown2) and
# before proxmox-wifi-verify.service.
#
# If the Wi-Fi interface is associated (wpa_cli wpa_state=COMPLETED, or sysfs
# carrier/operstate when wpa_cli is unavailable), has an IPv4 address and,
# for the management role, a default route, this is a no-op. Otherwise it:
#   * if IPv4 is already configured but association has not completed yet
#     (ifupdown2 starts wpa_supplicant asynchronously), waits up to
#     PWE_HN_RECOVER_GRACE seconds (default 15) for association before
#     touching the link
#   * tries rfkill unblock + modprobe wl when the interface is missing
#   * runs ifdown --force <iface> + ifup <iface> up to
#     PWE_HN_RECOVER_ATTEMPTS times (default 2), waiting up to
#     PWE_HN_RECOVER_WAIT seconds (default 20) after each attempt for
#     association + IPv4 + route
#   * writes /run/proxmox-wifi/recover-status.env (mode 0600) and logs to the
#     journal
#
# Exit status: 0 = already connected or recovered, 1 = still down (the unit
# lists 1 in SuccessExitStatus so a failed Wi-Fi link never fails boot or
# blocks Ethernet management networking), 2 = invalid host.env.
# It never touches /etc/network/interfaces or Ethernet stanzas.

set -u

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_HN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-hostnet-common.sh
source "$PWE_HN_HOME/lib/pwe-hostnet-common.sh" 2>/dev/null || {
    source /usr/local/lib/proxmox-wifi/lib/pwe-hostnet-common.sh
}

HOSTENV=${PWE_HN_HOSTENV_FILE:-$PWE_HN_HOSTENV}
STATUS_FILE=${PWE_HN_RECOVER_STATUS_FILE:-/run/proxmox-wifi/recover-status.env}
ATTEMPTS=${PWE_HN_RECOVER_ATTEMPTS:-2}
WAIT=${PWE_HN_RECOVER_WAIT:-20}
GRACE=${PWE_HN_RECOVER_GRACE:-15}
DELAY=${PWE_HN_RECOVER_DELAY:-5}
IFACE_WAIT=${PWE_HN_RECOVER_IFACE_WAIT:-10}
IFUP_TIMEOUT=${PWE_HN_IFUP_TIMEOUT:-45}

mkdir -p "$(dirname "$STATUS_FILE")" 2>/dev/null || true
chmod 700 "$(dirname "$STATUS_FILE")" 2>/dev/null || true

write_status() { # <status> <attempts> <detail>
    local st=$1 at=$2 detail=$3
    {
        printf 'status=%q\n' "$st"
        printf 'attempts=%q\n' "$at"
        printf 'timestamp=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
        printf 'detail=%q\n' "$detail"
    } >"$STATUS_FILE" 2>/dev/null || true
    chmod 600 "$STATUS_FILE" 2>/dev/null || true
}

log_msg() {
    hn_log "$*"
    hn_journal daemon.info "recover: $*"
}

log_warn() {
    hn_warn "$*"
    hn_journal daemon.warning "recover: $*"
}

if [[ ! -r "$HOSTENV" ]]; then
    # Ethernet-only install (no Wi-Fi persistence) or unit started manually.
    exit 0
fi

# shellcheck disable=SC1090
. "$HOSTENV"

IFACE=${PWE_WIFI_IFACE:-}
ROLE=${PWE_WIFI_ROLE:-}
if [[ -z "$IFACE" ]] || ! hn_validate_iface "$IFACE"; then
    write_status failed 0 "host.env contains an invalid or missing PWE_WIFI_IFACE"
    log_warn "invalid host.env: missing/invalid PWE_WIFI_IFACE"
    exit 2
fi
case "$ROLE" in
    mngmt|uplink) ;;
    *)
        write_status failed 0 "host.env contains an invalid PWE_WIFI_ROLE '$ROLE'"
        log_warn "invalid host.env: missing/invalid PWE_WIFI_ROLE"
        exit 2
        ;;
esac

iface_has_ipv4() {
    [[ -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]] || return 1
    local addr
    addr=$(hn_iface_ipv4 "$IFACE")
    [[ -n "$addr" ]]
}

iface_ready() {
    iface_has_ipv4 || return 1
    hn_wifi_associated "$IFACE" || return 1
    if [[ "$ROLE" == mngmt ]]; then
        hn_has_default_route "$IFACE" || return 1
    fi
    return 0
}

if iface_ready; then
    write_status ok 0 "already connected: $IFACE is associated with IPv4 addressing"
    log_msg "wireless interface $IFACE ($ROLE role) is associated and has IPv4 connectivity; no retry needed"
    exit 0
fi

# Static addressing (and DHCP on some paths) is applied before wpa_supplicant
# finishes the 802.11 handshake. Do not tear the interface down mid-association:
# wait bounded for the in-progress association first.
if ((GRACE > 0)) && iface_has_ipv4 && ! hn_wifi_associated "$IFACE"; then
    log_msg "wireless interface $IFACE has IPv4 addressing but is not associated yet; waiting up to ${GRACE}s for association"
    waited=0
    while ((waited < GRACE)); do
        if iface_ready; then
            break
        fi
        "$PWE_HN_SLEEP" 1
        ((waited++))
    done
    if iface_ready; then
        write_status ok 0 "associated after ${waited}s grace wait: $IFACE has IPv4 addressing"
        log_msg "wireless interface $IFACE ($ROLE role) associated after ${waited}s; no retry needed"
        exit 0
    fi
fi

# Bring the interface back if the module/radio did not come up.
if [[ ! -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]]; then
    log_msg "interface $IFACE is missing; trying rfkill unblock wifi and modprobe wl"
    if hn_have "$PWE_HN_RFKILL"; then
        "$PWE_HN_RFKILL" unblock wifi >/dev/null 2>&1 || true
    fi
    if hn_have "$PWE_HN_MODPROBE"; then
        "$PWE_HN_MODPROBE" wl >/dev/null 2>&1 || true
    fi
    waited=0
    while ((waited < IFACE_WAIT)); do
        [[ -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]] && break
        "$PWE_HN_SLEEP" 1
        ((waited++))
    done
fi

if [[ ! -d "$PWE_HN_SYS_CLASS_NET/$IFACE" ]]; then
    write_status failed 0 "interface $IFACE is missing (is wl loaded for the running kernel?)"
    log_warn "interface $IFACE did not appear after rfkill unblock/modprobe wl; check 'modinfo wl' and kernel version; connect Ethernet and run proxmox-wifi-repair status"
    exit 1
fi

attempt=0
last_rc=0
while ((attempt < ATTEMPTS)); do
    attempt=$((attempt + 1))
    log_msg "recovery attempt $attempt/$ATTEMPTS for $IFACE"
    if hn_have "$PWE_HN_IFDOWN"; then
        "$PWE_HN_IFDOWN" --force "$IFACE" >/dev/null 2>&1 || true
    fi
    last_rc=0
    if ((IFUP_TIMEOUT > 0)) && hn_have "$PWE_HN_TIMEOUT"; then
        "$PWE_HN_TIMEOUT" "$IFUP_TIMEOUT" "$PWE_HN_IFUP" "$IFACE" || last_rc=$?
    else
        "$PWE_HN_IFUP" "$IFACE" || last_rc=$?
    fi
    waited=0
    while ((waited <= WAIT)); do
        if iface_ready; then
            write_status recovered "$attempt" "ifup succeeded on attempt $attempt (ifup rc=$last_rc)"
            log_msg "wireless interface $IFACE recovered on attempt $attempt"
            exit 0
        fi
        "$PWE_HN_SLEEP" 1
        ((waited++))
    done
    log_warn "recovery attempt $attempt failed for $IFACE (ifup rc=$last_rc): not associated or no usable IPv4 addressing (role=$ROLE)"
    if ((attempt < ATTEMPTS)); then
        "$PWE_HN_SLEEP" "$DELAY"
    fi
done

write_status failed "$ATTEMPTS" "no associated IPv4 connectivity on $IFACE after $ATTEMPTS attempts (ifup rc=$last_rc)"
log_warn "wireless interface $IFACE still down after $ATTEMPTS attempts; manual recovery: 'proxmox-wifi-repair status', 'proxmox-wifi-repair reconnect' or 'proxmox-wifi-repair ethernet'"
exit 1
