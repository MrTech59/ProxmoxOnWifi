#!/usr/bin/env bash
# pwe-guestnat-apply — runtime activator for guest NAT rules.
#
# Installed to /usr/local/lib/proxmox-wifi/bin/ and driven by
# proxmox-wifi-guestnat.service. Reads /etc/pve-wifi/guest.env written by
# pwe-guest-net-apply and programs kernel NAT/forwarding state. Safe to run
# manually at any time.
#
# Usage: pwe-guestnat-apply.sh {start|stop|reload|status|--help}
#
# start:  ensure ip_forward=1, verify the guest bridge exists, (re)build the
#         nftables table 'pve-wifi-nat' (masquerade + forward filter).
#         Idempotent. Falls back to equivalent iptables MASQUERADE/FORWARD
#         rules when nft(8) is unavailable.
# stop:   remove the nftables table / tagged iptables rules (idempotent).
# reload: stop + start.
# status: show bridge, forwarding state, default route, and NAT rules.
#
# The masquerade rule matches iifname=<bridge> oifname!=<bridge>, so it
# activates automatically for WHICHEVER interface carries the default route
# — Wi-Fi wlan0, Ethernet eth0, or a future uplink. No re-run is needed
# when the uplink changes. If PWE_GUEST_UPLINK is set in guest.env the
# egress is pinned to that interface instead.

set -Eeuo pipefail

SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
PWE_GN_HOME=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
# shellcheck source=../lib/pwe-guestnet-common.sh
source "$PWE_GN_HOME/lib/pwe-guestnet-common.sh" 2>/dev/null || \
    source /usr/local/lib/proxmox-wifi/lib/pwe-guestnet-common.sh

usage() {
    sed -n '2,/^$/p' "$0"
}

ACTION=${1:-status}
case "$ACTION" in
    start|stop|reload|status) ;;
    --help|-h) usage; exit 0 ;;
    *) gn_die "usage: $0 {start|stop|reload|status}"; exit 2 ;;
esac

# Load configuration. When guest.env is absent there is nothing to do —
# this also keeps the unit harmless on hosts where guest-net was removed.
if gn_load_guestenv; then
    :
else
    gn_log "no $(gn_guestenv_path); guest NAT not configured — nothing to do"
    exit 0
fi

BRIDGE=${PWE_GUEST_BRIDGE:-}
CIDR=${PWE_GUEST_CIDR:-}
NFT_TABLE=${PWE_GUEST_NFT_TABLE:-$PWE_GN_NFT_TABLE}
UPLINK=${PWE_GUEST_UPLINK:-}

[[ -n "$BRIDGE" ]] || { gn_die "guest.env missing PWE_GUEST_BRIDGE"; exit 1; }
gn_validate_bridge "$BRIDGE" || { gn_die "invalid bridge '$BRIDGE' in guest.env"; exit 1; }
gn_validate_cidr "$CIDR" || { gn_die "invalid CIDR '$CIDR' in guest.env"; exit 1; }
[[ "$NFT_TABLE" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || { gn_die "invalid nft table name '$NFT_TABLE' in guest.env"; exit 1; }
if [[ -n "$UPLINK" ]]; then
    gn_validate_iface "$UPLINK" || { gn_die "invalid uplink '$UPLINK' in guest.env"; exit 1; }
    [[ "$UPLINK" != "$BRIDGE" ]] || { gn_die "uplink pin equals guest bridge '$BRIDGE'"; exit 1; }
fi

# Detect the current default-route interface (best effort; may be empty).
detect_uplink() {
    "$PWE_GN_IP" -o -4 route show default 2>/dev/null |
        awk '{for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

# --- iptables fallback (only when nft is unavailable) ------------------------
IPT_COMMENT='pwe-wifi-guest-nat'

iptables_nat_add() {
    local -a spec=( -t nat )
    local -a match=( -s "$CIDR" )
    if [[ -n "$UPLINK" ]]; then
        match+=( -o "$UPLINK" )
    fi
    match+=( -m comment --comment "$IPT_COMMENT" -j MASQUERADE )
    if "$PWE_GN_IPTABLES" "${spec[@]}" -C POSTROUTING "${match[@]}" 2>/dev/null; then
        return 0
    fi
    "$PWE_GN_IPTABLES" "${spec[@]}" -A POSTROUTING "${match[@]}" || {
        gn_warn "iptables masquerade rule failed"
        return 1
    }
}

iptables_forward_add() {
    local -a in_spec=( -i "$BRIDGE" -m comment --comment "$IPT_COMMENT" -j ACCEPT )
    local -a out_spec=( -o "$BRIDGE" -m conntrack --ctstate "ESTABLISHED,RELATED"
                        -m comment --comment "$IPT_COMMENT" -j ACCEPT )
    local -a out_state=( -o "$BRIDGE" -m state --state "ESTABLISHED,RELATED"
                         -m comment --comment "$IPT_COMMENT" -j ACCEPT )
    if ! "$PWE_GN_IPTABLES" -C FORWARD "${in_spec[@]}" 2>/dev/null; then
        "$PWE_GN_IPTABLES" -A FORWARD "${in_spec[@]}" || {
            gn_warn "iptables forward accept rule failed"
            return 1
        }
    fi
    if "$PWE_GN_IPTABLES" -C FORWARD "${out_spec[@]}" 2>/dev/null; then
        return 0
    fi
    if "$PWE_GN_IPTABLES" -C FORWARD "${out_state[@]}" 2>/dev/null; then
        return 0
    fi
    "$PWE_GN_IPTABLES" -A FORWARD "${out_spec[@]}" 2>/dev/null || \
        "$PWE_GN_IPTABLES" -A FORWARD "${out_state[@]}" || {
            gn_warn "iptables forward return rule failed"
            return 1
        }
}

iptables_delete_loop() {
    local retries=0
    while "$PWE_GN_IPTABLES" "$@" 2>/dev/null; do
        retries=$((retries + 1))
        ((retries < 64)) || break
    done
}

iptables_start() {
    iptables_nat_add || return 1
    iptables_forward_add || return 1
}

iptables_stop() {
    local -a base_nat=( -t nat -D POSTROUTING -s "$CIDR" )
    iptables_delete_loop "${base_nat[@]}" -m comment --comment "$IPT_COMMENT" -j MASQUERADE
    if [[ -n "$UPLINK" ]]; then
        iptables_delete_loop "${base_nat[@]}" -o "$UPLINK" \
            -m comment --comment "$IPT_COMMENT" -j MASQUERADE
    fi
    # Forward rules are uplink-independent.
    iptables_delete_loop -D FORWARD -i "$BRIDGE" -m comment --comment "$IPT_COMMENT" -j ACCEPT
    iptables_delete_loop -D FORWARD -o "$BRIDGE" -m conntrack --ctstate ESTABLISHED,RELATED \
        -m comment --comment "$IPT_COMMENT" -j ACCEPT
    iptables_delete_loop -D FORWARD -o "$BRIDGE" -m state --state ESTABLISHED,RELATED \
        -m comment --comment "$IPT_COMMENT" -j ACCEPT
}

nft_start() {
    local uplink_match=''
    [[ -n "$UPLINK" ]] && uplink_match="oifname \"$UPLINK\" "
    PWE_TPL_NFT_TABLE=$NFT_TABLE PWE_TPL_BRIDGE=$BRIDGE \
        PWE_TPL_UPLINK_MATCH=$uplink_match \
        gn_render "$PWE_GN_HOME/templates/pve-wifi-guestnat.nft.tpl" | "$PWE_GN_NFT" -f -
}

nft_stop() {
    "$PWE_GN_NFT" delete table inet "$NFT_TABLE" 2>/dev/null || true
}

ensure_forwarding() {
    local cur
    cur=$("$PWE_GN_SYSCTL" -n net.ipv4.ip_forward 2>/dev/null || echo 0)
    if [[ "$cur" != 1 ]]; then
        gn_warn "net.ipv4.ip_forward=$cur; enabling"
        "$PWE_GN_SYSCTL" -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || \
            gn_warn "could not enable ip_forward at runtime (sysctl.d file is installed for next boot)"
        cur=$("$PWE_GN_SYSCTL" -n net.ipv4.ip_forward 2>/dev/null || echo 0)
    fi
    if [[ "$cur" != 1 ]]; then
        gn_die "net.ipv4.ip_forward is not enabled (value: $cur)"
        return 1
    fi
}

case "$ACTION" in
    start)
        ensure_forwarding || exit 1
        if ! "$PWE_GN_IP" link show dev "$BRIDGE" >/dev/null 2>&1; then
            gn_die "bridge '$BRIDGE' does not exist; is the interfaces.d stanza applied? (ifreload -a)"
            exit 1
        fi
        CURRENT_UPLINK=$(detect_uplink)
        EFFECTIVE_UPLINK=${UPLINK:-$CURRENT_UPLINK}
        if [[ -z "$CURRENT_UPLINK" && -z "$UPLINK" ]]; then
            gn_warn "no default route yet — rules stay uplink-agnostic and activate when an uplink appears"
        fi
        if gn_have "$PWE_GN_NFT"; then
            nft_stop  # idempotent rebuild
            nft_start || { gn_die "nft failed to load the guest NAT table inet $NFT_TABLE"; exit 1; }
            gn_log "nftables table inet $NFT_TABLE installed (bridge=$BRIDGE cidr=$CIDR uplink=${EFFECTIVE_UPLINK:-none-detected}${UPLINK:+ pinned=$UPLINK})"
        elif gn_have "$PWE_GN_IPTABLES"; then
            iptables_start || { gn_die "iptables failed to install guest NAT rules"; exit 1; }
            gn_log "iptables NAT rules installed (bridge=$BRIDGE cidr=$CIDR uplink=${EFFECTIVE_UPLINK:-none-detected})"
        else
            gn_die "neither nft nor iptables found; cannot program NAT"
            exit 1
        fi
        ;;
    stop)
        if gn_have "$PWE_GN_NFT"; then
            nft_stop
        fi
        if gn_have "$PWE_GN_IPTABLES"; then
            iptables_stop
        fi
        gn_log "guest NAT rules removed (bridge=$BRIDGE)"
        ;;
    reload)
        "$SELF" stop
        exec "$SELF" start
        ;;
    status)
        echo "guest bridge : ${BRIDGE:-?}  cidr=${CIDR:-?}"
        echo "uplink pin   : ${UPLINK:-<auto: default route>}"
        echo "ip_forward   : $("$PWE_GN_SYSCTL" -n net.ipv4.ip_forward 2>/dev/null || echo '?')"
        echo "default route: $({ "$PWE_GN_IP" -o -4 route show default 2>/dev/null | head -1; } || true)"
        "$PWE_GN_IP" -o -4 addr show dev "$BRIDGE" 2>/dev/null | \
            awk '{print "bridge addr  : " $0}' || true
        if gn_have "$PWE_GN_NFT"; then
            "$PWE_GN_NFT" list table inet "$NFT_TABLE" 2>/dev/null || \
                echo "nft table inet $NFT_TABLE: not present"
        elif gn_have "$PWE_GN_IPTABLES"; then
            "$PWE_GN_IPTABLES" -t nat -S POSTROUTING 2>/dev/null | grep "$IPT_COMMENT" || true
            "$PWE_GN_IPTABLES" -S FORWARD 2>/dev/null | grep "$IPT_COMMENT" || true
        fi
        ;;
esac
