#!/usr/bin/env python3
"""Receive UDP datagrams and print how many actually reached userspace.

This is the independent "did the packet pass XDP?" check. If XDP drops a
datagram, the receiver's socket never sees it.
"""

import argparse
import signal
import socket
import sys
import time


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", required=True, help="local IP address")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--duration", type=float, default=20.0)
    parser.add_argument("--rcvbuf", type=int, default=4 * 1024 * 1024)
    parser.add_argument("--family", choices=["4", "6"], default="4")
    args = parser.parse_args()

    if args.family == "6":
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    else:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, args.rcvbuf)
    if args.family == "6":
        sock.bind((args.bind, args.port, 0, 0))
    else:
        sock.bind((args.bind, args.port))
    sock.settimeout(0.2)
    print(f"SINK listening bind={args.bind} port={args.port}", flush=True)

    stop = False

    def on_signal(_signum: int, _frame: object) -> None:
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    count = 0
    sources: dict[str, int] = {}
    deadline = time.monotonic() + args.duration

    while not stop and time.monotonic() < deadline:
        try:
            _data, addr = sock.recvfrom(65535)
        except socket.timeout:
            continue
        except OSError as exc:
            print(f"SINK error={exc}", file=sys.stderr, flush=True)
            break
        count += 1
        sources[addr[0]] = sources.get(addr[0], 0) + 1

    print(f"SINK received={count} sources={sources}", flush=True)


if __name__ == "__main__":
    main()
