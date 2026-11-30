#!/usr/bin/env python3
"""Send UDP datagrams over IPv6 from a chosen source address."""

import argparse
import socket
import time


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--src", required=True, help="source IPv6 to bind")
    parser.add_argument("--dst", required=True, help="destination IPv6")
    parser.add_argument("--port", type=int, required=True, help="destination UDP port")
    parser.add_argument("--count", type=int, default=10)
    parser.add_argument("--interval", type=float, default=0.02, help="seconds between packets")
    parser.add_argument("--payload", default="xdp-ratelimit-demo6")
    args = parser.parse_args()

    sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    sock.bind((args.src, 0, 0, 0))

    for _ in range(args.count):
        sock.sendto(args.payload.encode(), (args.dst, args.port, 0, 0))
        if args.interval > 0:
            time.sleep(args.interval)

    print(
        f"SENT6 src={args.src} dst={args.dst}:{args.port} count={args.count}",
        flush=True,
    )


if __name__ == "__main__":
    main()
