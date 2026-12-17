#!/usr/bin/env python3
"""Network-namespace probes for the T7 simulated-uplink guest-net test.

Commands:
  dhcp IFACE [MAC]      Raw AF_PACKET DHCP DORA; prints key=value lease fields
  dns SERVER NAME       Sends an A query to SERVER:53; prints the first A record

Uses only the Python standard library and raw sockets (requires root, inside
the target network namespace).
"""
import random
import select
import socket
import struct
import sys
import time


def mac_bytes(mac: str) -> bytes:
    return bytes(int(part, 16) for part in mac.split(":"))


def checksum(data: bytes) -> int:
    if len(data) % 2:
        data += b"\x00"
    total = 0
    for i in range(0, len(data), 2):
        total += (data[i] << 8) + data[i + 1]
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return (~total) & 0xFFFF


def dhcp_packet(mac: bytes, xid: int, msg_type: int, requested_ip=None, server_ip=None) -> bytes:
    bootp = struct.pack(
        "!BBBBIHH4s4s4s4s16s64s128s",
        1,          # op: BOOTREQUEST
        1,          # htype: Ethernet
        6,          # hlen
        0,          # hops
        xid,
        0,          # secs
        0x8000,     # flags: broadcast
        b"\x00" * 4,  # ciaddr
        b"\x00" * 4,  # yiaddr
        b"\x00" * 4,  # siaddr
        b"\x00" * 4,  # giaddr
        mac + b"\x00" * 10,
        b"\x00" * 64,
        b"\x00" * 128,
    )
    options = bytearray()
    options += bytes([53, 1, msg_type])
    options += bytes([61, 7, 1]) + mac
    if requested_ip is not None:
        options += bytes([50, 4]) + socket.inet_aton(requested_ip)
    if server_ip is not None:
        options += bytes([54, 4]) + socket.inet_aton(server_ip)
    # Parameter request list: subnet, router, DNS, lease, server id, renewal.
    options += bytes([55, 7, 1, 3, 6, 51, 54, 58])
    options += bytes([255])
    payload = bootp + bytes([99, 130, 83, 99]) + bytes(options)
    if len(payload) < 300:
        payload += b"\x00" * (300 - len(payload))

    udp = struct.pack("!HHHH", 68, 67, 8 + len(payload), 0)
    total_len = 20 + len(udp) + len(payload)
    ip_no_csum = struct.pack(
        "!BBHHHBBH4s4s",
        0x45, 0, total_len, random.randint(0, 0xFFFF), 0, 64, 17, 0,
        socket.inet_aton("0.0.0.0"), socket.inet_aton("255.255.255.255"),
    )
    ip = ip_no_csum[:10] + struct.pack("!H", checksum(ip_no_csum)) + ip_no_csum[12:]
    eth = b"\xff" * 6 + mac + struct.pack("!H", 0x0800)
    return eth + ip + udp + payload


def parse_dhcp(frame: bytes, xid: int):
    if len(frame) < 14 + 20 + 8 + 236:
        return None
    if frame[12:14] != b"\x08\x00":
        return None
    ip = frame[14:]
    ihl = (ip[0] & 0x0F) * 4
    if ihl < 20 or ip[9] != 17:
        return None
    udp = ip[ihl:]
    sport, dport, ulen, _ = struct.unpack("!HHHH", udp[:8])
    if dport != 68:
        return None
    payload = udp[8:8 + max(0, ulen - 8)]
    if len(payload) < 240:
        return None
    op, _htype, _hlen, _hops, rxid, _secs, _flags = struct.unpack("!BBBBIHH", payload[:12])
    if op != 2 or rxid != xid:
        return None
    if payload[236:240] != bytes([99, 130, 83, 99]):
        return None
    yiaddr = socket.inet_ntoa(payload[16:20])
    opts = {}
    i = 240
    while i < len(payload):
        code = payload[i]
        if code == 0:
            i += 1
            continue
        if code == 255:
            break
        if i + 1 >= len(payload):
            break
        length = payload[i + 1]
        value = payload[i + 2:i + 2 + length]
        i += 2 + length
        if code == 53 and value:
            opts["msg_type"] = value[0]
        elif code == 1 and len(value) == 4:
            mask = struct.unpack("!I", value)[0]
            opts["prefix"] = bin(mask).count("1")
        elif code == 3 and len(value) >= 4:
            opts["gateway"] = socket.inet_ntoa(value[:4])
        elif code == 6:
            opts["dns"] = [socket.inet_ntoa(value[j:j + 4]) for j in range(0, len(value) - 3, 4)]
        elif code == 54 and len(value) == 4:
            opts["server"] = socket.inet_ntoa(value)
        elif code == 51 and len(value) == 4:
            opts["lease"] = struct.unpack("!I", value)[0]
    return {"ip": yiaddr, "opts": opts}


def recv_dhcp(sock, xid: int, want_type: int, timeout: float = 4.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        remaining = deadline - time.time()
        ready, _, _ = select.select([sock], [], [], max(0.0, remaining))
        if not ready:
            break
        try:
            frame = sock.recv(2048)
        except OSError:
            continue
        parsed = parse_dhcp(frame, xid)
        if parsed and parsed["opts"].get("msg_type") == want_type:
            return parsed
    return None


def cmd_dhcp(iface: str, mac: str) -> int:
    mac_b = mac_bytes(mac)
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0003))
    sock.bind((iface, 0))
    sock.setblocking(False)
    try:
        for _attempt in range(3):
            xid = random.randint(1, 0x7FFFFFFF)
            discover = dhcp_packet(mac_b, xid, 1)
            sock.send(discover)
            offer = recv_dhcp(sock, xid, 2)
            if not offer:
                continue
            offered_ip = offer["ip"]
            server = offer["opts"].get("server", "0.0.0.0")
            request = dhcp_packet(mac_b, xid, 3, requested_ip=offered_ip, server_ip=server)
            sock.send(request)
            ack = recv_dhcp(sock, xid, 5)
            if not ack:
                continue
            opts = ack["opts"]
            print(f"ip={ack['ip']}")
            print(f"prefix={opts.get('prefix', 24)}")
            print(f"gateway={opts.get('gateway', '')}")
            print(f"dns={','.join(opts.get('dns', []))}")
            print(f"server={opts.get('server', server)}")
            print(f"lease={opts.get('lease', 0)}")
            return 0
        print("DHCP failed: no OFFER/ACK received", file=sys.stderr)
        return 1
    finally:
        sock.close()


def cmd_dns(server: str, name: str) -> int:
    query_id = random.randint(1, 0xFFFF)
    qname = b"".join(bytes([len(label)]) + label.encode("ascii") for label in name.rstrip(".").split(".")) + b"\x00"
    query = struct.pack("!HHHHHH", query_id, 0x0100, 1, 0, 0, 0) + qname + struct.pack("!HH", 1, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(3.0)
    try:
        sock.sendto(query, (server, 53))
        data, _addr = sock.recvfrom(2048)
    except OSError as exc:
        print(f"DNS query failed: {exc}", file=sys.stderr)
        return 1
    finally:
        sock.close()
    if len(data) < 12:
        print("DNS response too short", file=sys.stderr)
        return 1
    rid, flags, qdcount, ancount, _ns, _ar = struct.unpack("!HHHHHH", data[:12])
    if rid != query_id or (flags & 0x000F) != 0:
        print(f"DNS response error (id/rcode): flags=0x{flags:04x}", file=sys.stderr)
        return 1
    off = 12
    for _ in range(qdcount):
        while off < len(data) and data[off] != 0:
            if data[off] & 0xC0 == 0xC0:
                off += 2
                break
            off += 1 + data[off]
        else:
            off += 1
        off += 4
    answers = []
    for _ in range(ancount):
        if off >= len(data):
            break
        if data[off] & 0xC0 == 0xC0:
            off += 2
        else:
            while off < len(data) and data[off] != 0:
                off += 1 + data[off]
            off += 1
        if off + 10 > len(data):
            break
        rtype, rclass, _ttl, rdlen = struct.unpack("!HHIH", data[off:off + 10])
        off += 10
        rdata = data[off:off + rdlen]
        off += rdlen
        if rtype == 1 and rclass == 1 and rdlen == 4:
            answers.append(socket.inet_ntoa(rdata))
    if not answers:
        print("DNS response has no A record", file=sys.stderr)
        return 1
    print(answers[0])
    return 0


def main() -> int:
    if len(sys.argv) >= 2 and sys.argv[1] == "dhcp":
        if len(sys.argv) < 3:
            print("usage: netns_probe.py dhcp IFACE [MAC]", file=sys.stderr)
            return 2
        iface = sys.argv[2]
        mac = sys.argv[3] if len(sys.argv) > 3 else "02:00:00:00:00:02"
        return cmd_dhcp(iface, mac)
    if len(sys.argv) == 4 and sys.argv[1] == "dns":
        return cmd_dns(sys.argv[2], sys.argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
