#!/usr/bin/env python3
"""Parse the loader/sink logs and assert the rate limiter behaved as expected."""

import argparse
import re
import sys
from pathlib import Path


def parse_kv(line: str) -> dict[str, str]:
    return dict(re.findall(r"(\w+)=([^\s]+)", line))


def last_matching(lines: list[str], prefix: str) -> str | None:
    for line in reversed(lines):
        if line.startswith(prefix):
            return line
    return None


def parse_ip_line(lines: list[str], ip: str, ip_prefix: str) -> dict[str, int] | None:
    prefix = f"{ip_prefix} {ip} "
    line = last_matching(lines, prefix)
    if line is None:
        return None
    raw = parse_kv(line)
    return {k: int(v) for k, v in raw.items() if k in {"allowed", "dropped", "window_age_ms"}}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--loader-log", required=True)
    parser.add_argument("--sink-log", default=None)
    parser.add_argument("--ip-prefix", default="IP", help="IP line prefix, e.g. IP4 or IP6")
    parser.add_argument("--limit", type=int, required=True)
    parser.add_argument("--limited-ip", required=True)
    parser.add_argument("--ok-ip", default=None)
    parser.add_argument("--limited-count", type=int, required=True)
    parser.add_argument("--ok-count", type=int, default=0)
    parser.add_argument("--skip-global", action="store_true")
    parser.add_argument("--global-only", action="store_true")
    parser.add_argument("--expected-ipv4", type=int, default=None)
    parser.add_argument("--expected-ipv6", type=int, default=None)
    parser.add_argument("--expected-total", type=int, default=None)
    parser.add_argument("--expected-passed", type=int, default=None)
    parser.add_argument("--expected-dropped", type=int, default=None)
    args = parser.parse_args()

    loader_lines = Path(args.loader_log).read_text(errors="replace").splitlines()

    stats_line = last_matching(loader_lines, "STATS ")
    stats = {k: int(v) for k, v in parse_kv(stats_line).items()} if stats_line else {}

    limited = parse_ip_line(loader_lines, args.limited_ip, args.ip_prefix)
    ok = parse_ip_line(loader_lines, args.ok_ip, args.ip_prefix) if args.ok_ip else None

    if args.global_only:
        checks: list[tuple[str, bool, str]] = []
        if args.expected_total is not None:
            checks.append(("global total == expected", stats.get("total") == args.expected_total, f"{stats.get('total')} == {args.expected_total}"))
        if args.expected_passed is not None:
            checks.append(("global passed == expected", stats.get("passed") == args.expected_passed, f"{stats.get('passed')} == {args.expected_passed}"))
        if args.expected_dropped is not None:
            checks.append(("global dropped == expected", stats.get("dropped") == args.expected_dropped, f"{stats.get('dropped')} == {args.expected_dropped}"))
        if args.expected_ipv4 is not None:
            checks.append(("global ipv4 == expected", stats.get("ipv4") == args.expected_ipv4, f"{stats.get('ipv4')} == {args.expected_ipv4}"))
        if args.expected_ipv6 is not None:
            checks.append(("global ipv6 == expected", stats.get("ipv6") == args.expected_ipv6, f"{stats.get('ipv6')} == {args.expected_ipv6}"))
        if stats.get("total") is not None and stats.get("passed") is not None and stats.get("dropped") is not None:
            checks.append(("global total == passed + dropped", stats.get("total") == stats.get("passed", 0) + stats.get("dropped", 0), f"{stats.get('total')} == {stats.get('passed')} + {stats.get('dropped')}"))
        print("VERIFY")
        for name, passed, detail in checks:
            print(f"  {'PASS' if passed else 'FAIL'} {name}: {detail}")
        if all(p for _, p, _ in checks):
            print("VERIFY RESULT PASS")
            return 0
        print("VERIFY RESULT FAIL", file=sys.stderr)
        return 1

    if limited is None:
        print(f"VERIFY FAIL: missing IP state for {args.limited_ip}", file=sys.stderr)
        return 1

    expected_dropped = args.limited_count - args.limit
    expected_received = args.limit + args.ok_count

    checks = [
        ("limited IP allowed == limit", limited["allowed"] == args.limit, f"{limited['allowed']} == {args.limit}"),
        ("limited IP dropped == burst - limit", limited["dropped"] == expected_dropped, f"{limited['dropped']} == {expected_dropped}"),
    ]
    if ok is not None:
        checks.append(("other IP allowed == its packet count", ok["allowed"] == args.ok_count, f"{ok['allowed']} == {args.ok_count}"))
        checks.append(("other IP dropped == 0", ok["dropped"] == 0, f"{ok['dropped']} == 0"))

    sink_received = None
    if args.sink_log:
        sink_lines = Path(args.sink_log).read_text(errors="replace").splitlines()
        sink_line = last_matching(sink_lines, "SINK received=")
        if sink_line is None:
            print("VERIFY FAIL: no SINK received line in sink log", file=sys.stderr)
            return 1
        sink = parse_kv(sink_line)
        sink_received = int(sink["received"])
        checks.append(("receiver socket saw exactly allowed packets", sink_received == expected_received, f"{sink_received} == {expected_received}"))

    if not args.skip_global:
        if stats:
            checks.append(("global dropped includes this family burst", stats.get("dropped", -1) >= expected_dropped, f"{stats.get('dropped')} >= {expected_dropped}"))
            checks.append(("global total == passed + dropped", stats.get("total") == stats.get("passed", 0) + stats.get("dropped", 0), f"{stats.get('total')} == {stats.get('passed')} + {stats.get('dropped')}"))

    print("VERIFY")
    for name, passed, detail in checks:
        print(f"  {'PASS' if passed else 'FAIL'} {name}: {detail}")

    print(
        "VERIFY SUMMARY "
        f"limited_ip={args.limited_ip} allowed={limited['allowed']} dropped={limited['dropped']} "
        + (f"ok_ip={args.ok_ip} allowed={ok['allowed']} dropped={ok['dropped']} " if ok else "")
        + f"sink_received={sink_received}"
    )

    if all(passed for _, passed, _ in checks):
        print("VERIFY RESULT PASS")
        return 0

    print("VERIFY RESULT FAIL", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
