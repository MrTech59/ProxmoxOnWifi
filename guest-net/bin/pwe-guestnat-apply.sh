#!/usr/bin/env bash
# pwe-guestnat-apply — runtime activator for guest NAT rules.
#
# Installed to /usr/local/lib/proxmox-wifi/bin/ and driven by
# proxmox-wifi-guestnat.service (After=network-online.target). Reads
# /etc/pve-wifi/guest.env written by pwe-guest-net-apply and programs the
# kernel NAT/forwarding state. Safe to run manually at any time.
#
# Usage: pwe-guestnat-apply.sh {start|stop|reload|status}
#
# start:  ensure ip_forward=1, detect the uplink, (re)build the nftables
#         table 'pve-wifi-nat' (masquerade + forward filter). Idempotent.
#         Falls back to iptables MASQUERADE when nft(8) is unavailable.
# stop:   remove the nftables table / iptables rules.
# reload: stop + start.
# status: show bridge, forwarding state, default route, and NAT table.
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
    source /usr/local/lib/pve-wifi/lib/pwe-guestnet-common.sh

ACTION=${1:-status}
case "$ACTION" in
    start|stop|reload|status) ;;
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

# Detect the current default-route interface (best effort; may be empty).
detect_uplink() {
    "$PWE_GN_IP" -o -4 route show default 2>/dev/null |
        awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# iptables fallback rule spec (used only when nft is unavailable).
IPT_COMMENT='pwe-wifi-guest-nat'

iptables_start() {
    local uplink=$1
    # NAT: masquerade guest subnet out the uplink (or any egress).
    if [[ -n "$uplink" ]]; then
        "$PWE_GN_IPTABLES" -t nat -C POSTROUTING -s "$CIDR" -o "$uplink" \
            -m comment --comment "$IPT_COMMENT" -j MASQUERADE 2>/dev/null || \
        "$PWE_GN_IPTABLES" -t nat -A POSTROUTING -s "$CIDR" -o "$uplink" \
            -m comment --comment "$IPT_COMMENT" -j MASQUERADE || \
        gn_warn "iptables masquerade rule failed"
    else
        "$PWE_GN_IPTABLES" -t nat -C POSTROUTING -s "$CIDR" \
            -m comment --comment "$IPT_COMMENT" -j MASQUERADE 2>/dev/null || \
        "$PWE_GN_IPTABLES" -t nat -A POSTROUTING -s "$CIDR" \
            -m comment --comment "$IPT_COMMENT" -j MASQUERADE || \
        gn_warn "iptables masquerade rule failed"
    fi
    # Forwarding: allow new outbound + established return.
    "$PWE_GN_IPTABLES" -C FORWARD -i "$BRIDGE" -j ACCEPT 2>/dev/null || \
        "$PWE_GN_IPTABLES" -A FORWARD -i "$BRIDGE" -m comment \
            --comment "$IPT_COMMENT" -j ACCEPT || gn_warn "iptables forward rule failed"
    "$PWE_GN_IPTABLES" -C FORWARD -o "$BRIDGE" -m conntrack \
        --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
        "$PWE_GN_IPTABLES" -A FORWARD -o "$BRIDGE" -m conntrack \
            --ctstate ESTABLISHED,RELATED -m comment \
            --comment "$IPT_COMMENT" -j ACCEPT || \
        "$PWE_GN_IPTABLES" -A FORWARD -o "$BRIDGE" -m state \
            --state ESTABLISHED,RELATED -m comment \
            --comment "$IPT_COMMENT" -j ACCEPT || gn_warn "iptables return rule failed"
}

iptables_stop() {
    local cur candidate
    cur=$(detect_uplink)
    # Try every egress variant the start path may have used, plus the
    # no-interface variant (added when no uplink was detected at start).
    for candidate in "$UPLINK" "$cur"; do
        if [[ -n "$candidate" ]]; then
            "$PWE_GN_IPTABLES" -t nat -D POSTROUTING -s "$CIDR" -o "$candidate" \
                -m comment --comment "$IPT_COMMENT" -j MASQUERADE 2>/dev/null || true
        fi
    done
    "$PWE_GN_IPTABLES" -t nat -D POSTROUTING -s "$CIDR" \
        -m comment --comment "$IPT_COMMENT" -j MASQUERADE 2>/dev/null || true
    "$PWE_GN_IPTABLES" -D FORWARD -i "$BRIDGE" -m comment \
        --comment "$IPT_COMMENT" -j ACCEPT 2>/dev/null || true
    "$PWE_GN_IPTABLES" -D FORWARD -o "$BRIDGE" -m conntrack \
        --ctstate ESTABLISHED,RELATED -m comment \
        --comment "$IPT_COMMENT" -j ACCEPT 2>/dev/null || true
    "$PWE_GN_IPTABLES" -D FORWARD -o "$BRIDGE" -m state \
        --state ESTABLISHED,RELATED -m comment \
        --comment "$IPT_COMMENT" -j ACCEPT 2>/dev/null || true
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
    fi
}

case "$ACTION" in
    start)
        ensure_forwarding
        CURRENT_UPLINK=$(detect_uplink)
        EFFECTIVE_UPLINK=${UPLINK:-$CURRENT_UPLINK}
        if [[ -z "$CURRENT_UPLINK" && -z "$UPLINK" ]]; then
            gn_warn "no default route yet — rules will activate when an uplink appears"
        fi
        if ! "$PWE_GN_IP" link show dev "$BRIDGE" >/dev/null 2>&1; then
            gn_die "bridge '$BRIDGE' does not exist; is the interfaces.d stanza applied? (ifreload -a)"
            exit 1
        fi
        if gn_have "$PWE_GN_NFT"; then
            nft_stop  # idempotent rebuild
            nft_start
            gn_log "nftables table inet $NFT_TABLE installed (bridge=$BRIDGE cidr=$CIDR uplink=${EFFECTIVE_UPLINK:-none-detected}${UPLINK:+ pinned=$UPLINK})"
        elif gn_have "$PWE_GN_IPTABLES"; then
            iptables_start "${UPLINK:-$CURRENT_UPLINK}"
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
        "$0" stop
        exec "$0" start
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
        fi
        ;;
esac
