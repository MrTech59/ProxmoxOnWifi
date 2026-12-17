# Proxmox Wi-Fi Edition guest DHCP (dedicated dnsmasq instance).
# Rendered by pwe-guest-net-apply and consumed ONLY by
# proxmox-wifi-guestdhcp.service via --conf-file. It is deliberately not
# installed under /etc/dnsmasq.d/, so PVE/SDN or distro dnsmasq configuration
# is never affected.
# Requires dnsmasq-base/dnsmasq (binary /usr/sbin/dnsmasq). When the binary is
# absent the systemd unit is condition-skipped and static guest addressing
# (or installing dnsmasq later) remains available.
# DNS is disabled (port=0); guests receive __DNS__ as resolver via DHCP.
interface=__BRIDGE__
bind-interfaces
except-interface=lo
port=0
no-resolv
no-hosts
dhcp-authoritative
dhcp-range=__DHCP_START__,__DHCP_END__,__DHCP_LEASE__
dhcp-option=option:dns-server,__DNS__
log-dhcp
