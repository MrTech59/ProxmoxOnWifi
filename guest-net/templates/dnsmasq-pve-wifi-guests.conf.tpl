# Proxmox Wi-Fi Edition guest DHCP (optional, installed with --dhcp).
# dnsmasq DHCP-only instance bound to the guest bridge. Requires the
# dnsmasq package:  apt-get install dnsmasq
# DNS is disabled (port=0); guests get __DNS__ as resolver via DHCP option.
# If the host uplink's DNS changes, update PWE_GUEST_DNS and re-run
# pwe-guest-net-apply, or edit this file and 'systemctl restart dnsmasq'.

interface=__BRIDGE__
bind-interfaces
except-interface=lo
port=0
no-resolv
dhcp-authoritative
dhcp-range=__DHCP_RANGE__,__LEASE__
dhcp-option=option:dns-server,__DNS__
log-dhcp
