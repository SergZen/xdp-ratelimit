#!/usr/bin/env python3
"""Send a fixed number of UDP datagrams from a chosen source IP.

The socket is explicitly bound to --src so the receiver's XDP program sees
that address in the IPv4 source field. This is run inside the sender network
namespace by scripts/test.sh.
"""

import argparse
import socket
import time


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--src", required=True, help="source IPv4 to bind")
    parser.add_argument("--dst", required=True, help="destination IPv4")
    parser.add_argument("--port", type=int, required=True, help="destination UDP port")
    parser.add_argument("--count", type=int, default=10)
    parser.add_argument("--interval", type=float, default=0.02, help="seconds between packets")
    parser.add_argument("--payload", default="xdp-ratelimit-demo")
    args = parser.parse_args()

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((args.src, 0))

    for _ in range(args.count):
        sock.sendto(args.payload.encode(), (args.dst, args.port))
        if args.interval > 0:
            time.sleep(args.interval)

    print(
        f"SENT src={args.src} dst={args.dst}:{args.port} count={args.count}",
        flush=True,
    )


if __name__ == "__main__":
    main()
