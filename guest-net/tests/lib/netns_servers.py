#!/usr/bin/env python3
"""Tiny test servers for the T7 simulated-uplink guest-net test.

Commands:
  http BIND PORT BODY   HTTP server returning "<BODY> client=<peer-ip>"
  dns BIND ANSWER_IP    UDP DNS responder answering every A query with ANSWER_IP

Uses only the Python standard library. Run under `ip netns exec <ns>`.
"""
import http.server
import socket
import struct
import sys


def cmd_http(bind: str, port: int, body: str) -> int:
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            payload = f"{body} client={self.client_address[0]}\n".encode("ascii")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, _fmt, *_args):
            pass

    server = http.server.ThreadingHTTPServer((bind, port), Handler)
    server.serve_forever()
    return 0


def cmd_dns(bind: str, answer_ip: str) -> int:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((bind, 53))
    answer = socket.inet_aton(answer_ip)
    while True:
        data, addr = sock.recvfrom(2048)
        if len(data) < 12:
            continue
        txid = data[:2]
        # Find the end of the single question section.
        off = 12
        while off < len(data) and data[off] != 0:
            off += 1 + data[off]
        off += 1
        if off + 4 > len(data):
            continue
        question = data[12:off + 4]
        header = txid + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0)
        answer_rr = b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 60, 4) + answer
        sock.sendto(header + question + answer_rr, addr)


def main() -> int:
    if len(sys.argv) == 5 and sys.argv[1] == "http":
        return cmd_http(sys.argv[2], int(sys.argv[3]), sys.argv[4])
    if len(sys.argv) == 4 and sys.argv[1] == "dns":
        return cmd_dns(sys.argv[2], sys.argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
