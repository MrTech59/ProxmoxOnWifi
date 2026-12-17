# Proxmox Wi-Fi Edition guest NAT (nftables) — applied at boot by
# proxmox-wifi-guestnat.service via pwe-guestnat-apply.sh.
# Design notes:
#   * iifname __BRIDGE__  -> packets originating from guest taps on the bridge
#   * oifname != __BRIDGE__ -> leave via whichever uplink holds the default
#     route (Wi-Fi wlan0, Ethernet eth0, ...). No per-uplink rules needed,
#     so Ethernet fallback keeps working automatically.
#   * If PWE_GUEST_UPLINK pins an uplink, an extra 'oifname "$UPLINK"'
#     match is added to the masquerade rule (see pwe-guestnat-apply.sh).
#   * The forward chain is default-accept; the explicit rules exist for
#     clarity and counters. Guest->guest traffic stays on the bridge and
#     never traverses these hooks. The table name is distinct from PVE's
#     'pve-firewall' table and never edits Proxmox firewall rules.

table inet __NFT_TABLE__ {
	chain forward {
		type filter hook forward priority filter; policy accept;

		# Guest-initiated traffic leaving the host.
		iifname "__BRIDGE__" oifname != "__BRIDGE__" counter accept

		# Return traffic for established flows back to guests.
		oifname "__BRIDGE__" iifname != "__BRIDGE__" ct state established,related counter accept
	}

	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;

		# Masquerade guest traffic out the uplink. The source address is
		# rewritten to the uplink's address, so the ISP/AP only ever sees
		# the host — required because the Wi-Fi link is a routed client
		# connection, not a bridge.
		iifname "__BRIDGE__" oifname != "__BRIDGE__" __UPLINK_MATCH__masquerade
	}
}
