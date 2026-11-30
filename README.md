# xdp-ratelimit

A toy XDP program written in Rust with [`aya`](https://github.com/aya-rs/aya) that
implements a **per-source-IP rate limiter** for both **IPv4 and IPv6**: each
source IP is allowed at most `N` packets per 60-second window, and packets
beyond that limit are dropped with `XDP_DROP`.

It ships with a reproducible WSL2 test that creates two network namespaces
connected by a virtual cable (`scripts/vcable` + `veth1`/`veth2`), attaches the
program to the receiver's interface, sends IPv4 and IPv6 bursts from two source
addresses each (one that exceeds the limit, one that stays under it), and
verifies both the eBPF map counters and the number of packets that actually
reached UDP sockets. A second script (`scripts/test_window_reset.sh`) proves
that the 60-second window resets and traffic is accepted again.

## What the XDP program does

File: `xdp-ratelimit-ebpf/src/main.rs`, entry point `xdp_rate_limit`.

For every packet arriving on the attached interface:

1. **Total counter** (`STATS[total]`) is incremented.
2. The Ethernet header is parsed with the typed `network_types::eth::EthHdr` view.
   * `EtherType::Ipv4` - parse `Ipv4Hdr`, read the source address, enforce the
     limit against `IP_STATE_V4`.
   * `EtherType::Ipv6` - parse `Ipv6Hdr`, read the source address, enforce the
     limit against `IP_STATE_V6`.
   * Anything else (ARP, VLAN, unknown) is passed through and counted as
     `other`.
3. For IPv4/IPv6 the IPv4/IPv6 header is parsed with `network_types` helpers
   (`ihl()`, `src_addr()`) instead of reading bytes by hand. Truncated or
   invalid headers are counted as `parse_errors` and passed (fail open).
4. The configured limit is read from `RATE_LIMIT[0]` (set by the userspace
   loader from `--rate-limit`). A value of `0` means "unlimited" (fail open).
5. The matching per-family map is consulted:
   * **No entry yet** - insert one with `window_start_ns = now`, `allowed = 1`,
     return `XDP_PASS`.
   * **Entry exists, window older than 60 s** - reset `window_start_ns`,
     `allowed` and `dropped` to zero, then treat as a new window.
   * **`allowed < limit`** - increment `allowed`, return `XDP_PASS`.
   * **`allowed >= limit`** - increment `dropped` and `STATS[dropped]`, return
     `XDP_DROP`.
6. If the relevant map is full (or the kernel rejects the insert), the packet is
   **passed** and `map_insert_failures` is incremented (fail open).

The window is a **fixed 60-second window per source IP**, anchored to the
timestamp of the first packet of that window. Time comes from
`bpf_ktime_get_ns()` (CLOCK_MONOTONIC in nanoseconds). This is a deliberate
approximation: a burst that straddles a window boundary can see up to roughly
`2 * limit` packets in a short interval. A token bucket or sliding window would
be more precise but more complex; see the caveats section.

### Maps

| Name | Type | Purpose |
| --- | --- | --- |
| `RATE_LIMIT` | `Array<u32>` (1 entry) | Config written by the userspace loader |
| `IP_STATE_V4` | `HashMap<u32, IpState>` (4096 entries) | Per-source-IPv4 fixed-window state |
| `IP_STATE_V6` | `HashMap<u128, IpState>` (4096 entries) | Per-source-IPv6 fixed-window state |
| `STATS` | `Array<u64>` (8 entries) | Global observability counters |

`IpState` is `{ window_start_ns, allowed, dropped }`, 24 bytes, `#[repr(C)]`.

## Topology

```
[xdp-sender netns]                                                [xdp-receiver netns]
  veth1 10.200.0.2/24, 10.200.0.3/24     <--- vcable --->     veth2 10.200.0.1/24
  veth1 fd00:dead:beef::2/64, ::3/64                              veth2 fd00:dead:beef::1/64
```

* `veth1` lives in `xdp-sender`, `veth2` lives in `xdp-receiver`.
* The XDP program is attached to `veth2` (receiver ingress) in generic/SKB mode.
* `10.200.0.2` / `fd00:dead:beef::2` are the "noisy" sources (25 packets,
  limit 10).
* `10.200.0.3` / `fd00:dead:beef::3` are the "well-behaved" sources (5
  packets, limit 10).

## Prerequisites

* Linux, tested on WSL2:
  `Linux HP 6.6.114.1-microsoft-standard-WSL2 ... x86_64`
* Rust stable + nightly with `rust-src`:
  `rustup toolchain install stable nightly --component rust-src`
* `bpf-linker`: `cargo install bpf-linker`
* `clang` (system package)
* `iproute2`, `python3`, `bpftool`
* Root privileges. On a normal Linux box use `sudo`. On this WSL2 image
  passwordless `sudo` is not available, so the scripts fall back to
  `wsl.exe -u root` automatically when `WSL_DISTRO_NAME` is set.

## Build

```sh
cargo build --release
```

Build the whole workspace from the root. The eBPF crate is `#![no_std]` and is
compiled by the userspace build script with `-Z build-std=core` and
`panic="abort"` for `bpfel-unknown-none`. Do **not** run
`cargo build -p xdp-ratelimit-ebpf` directly with the stable toolchain: it would
either fail with "unwinding panics are not supported without std" or, if `std`
gets pulled in, fail with a duplicate `panic_impl` lang item against the
`#[panic_handler]` in `xdp-ratelimit-ebpf/src/main.rs`.

## Run (one command)

```sh
./scripts/test.sh
```

Optional flags:

* `--rate-limit N` (default `10`) - packets per minute per source IP
* `--limited-count N` (default `25`) - burst size from the noisy IP
* `--ok-count N` (default `5`) - packets from the well-behaved IP
* `--keep` - leave the namespaces and XDP attachment in place after the run
* `--skip-build` - do not rebuild (useful when re-running as root)

The script builds, creates the topology, attaches the program, runs the IPv4 and
IPv6 traffic stages, prints the eBPF counters, verifies them, and cleans up. A
successful run ends with `VERIFY RESULT PASS` and `DEMO RESULT PASS`.

A second script demonstrates the 60-second window reset:

```sh
./scripts/test_window_reset.sh
```

It fills the limit, waits 61 seconds, sends one more packet and verifies that
the per-IP state shows a fresh window (`allowed=1`, `dropped=0`) and that the
receiver saw 11 packets in total.

Manual setup/teardown without the test:

```sh
./scripts/setup.sh
./scripts/cleanup.sh
```

## Observability

The loader (`xdp-ratelimit/src/main.rs`) prints machine-readable lines:

```
RATE_LIMIT active=10 window_seconds=60 iface=veth2 mode=Skb
STATS total=60 passed=30 dropped=30 parse_errors=0 other=0 ipv4=30 ipv6=30 map_insert_failures=0
IP4 10.200.0.2 allowed=10 dropped=15 window_age_ms=2716
IP4 10.200.0.3 allowed=5 dropped=0 window_age_ms=2115
IP6 fd00:dead:beef::2 allowed=10 dropped=15 window_age_ms=2716
IP6 fd00:dead:beef::3 allowed=5 dropped=0 window_age_ms=2115
```

* `STATS` - global counters (total, passed, dropped, parse errors, other
  EtherTypes, IPv4, IPv6, map insert failures).
* `IP4` / `IP6` - per-source-IP state from `IP_STATE_V4` / `IP_STATE_V6`.
* The receiver's UDP socket counts (`SINK received=...`) are the independent
  proof that a dropped packet never reached userspace.

`scripts/verify.py` asserts all of the above automatically.

## Actual run output

See `run-output/actual-run.log` (and the per-stage logs
`run-output/loader-*.log`, `run-output/sink4-*.log`, `run-output/sink6-*.log`,
`run-output/setup-*.log`). Abridged result:

```
STATS total=60 passed=30 dropped=30 parse_errors=0 other=0 ipv4=30 ipv6=30 map_insert_failures=0
IP4 10.200.0.2 allowed=10 dropped=15 window_age_ms=...
IP4 10.200.0.3 allowed=5 dropped=0 window_age_ms=...
IP6 fd00:dead:beef::2 allowed=10 dropped=15 window_age_ms=...
IP6 fd00:dead:beef::3 allowed=5 dropped=0 window_age_ms=...
SINK received=15 sources={'10.200.0.2': 10, '10.200.0.3': 5}
SINK received=15 sources={'fd00:dead:beef::2': 10, 'fd00:dead:beef::3': 5}
VERIFY RESULT PASS
DEMO RESULT PASS
```

## WSL2 / `vcable` notes and quirks

* **No standard `vcable` binary exists** in this environment (pip/npm/cargo
  searches were empty). `scripts/vcable` is a tiny local helper that creates a
  `veth` pair and moves one end into each of two network namespaces - i.e. a
  virtual cable. `scripts/setup.sh` calls it to connect `xdp-sender` and
  `xdp-receiver`. If you have a different `vcable` tool, the topology it
  produces (two namespaces, `veth1`/`veth2`) is the same.
* **Generic XDP only.** `veth` under WSL2 does not reliably support native
  (driver) XDP, so the loader defaults to `--mode skb` (`XDP_FLAGS_SKB_MODE`).
  `--mode driver` is exposed but expected to fail on veth.
* **No physical NIC is used.** Everything runs in network namespaces.
* **Root without sudo.** This WSL2 image requires a password for `sudo`, so the
  scripts fall back to `wsl.exe -u root` when `WSL_DISTRO_NAME` is present.
  On a normal Linux host they use `sudo -n`.
* **Packet parsing uses `network_types`.** `EthHdr`, `Ipv4Hdr` and `Ipv6Hdr`
  typed views replace manual byte indexing, which keeps the verifier happy and
  makes the code readable.
* **Router Solicitations are suppressed** on the sender side
  (`router_solicitations=0`) so they are not counted as IPv6 traffic. Static
  neighbors make them unnecessary and keep the demo deterministic.
* **Generic XDP counters are approximate under SMP.** `IP_STATE_V4` /
  `IP_STATE_V6` updates are not atomic across CPUs (read-modify-write on map
  values). In this single-flow test the counts are exact; under parallel senders
  they may drift. Per-CPU maps + an aggregation step would fix it.
* **Fixed window, not a token bucket.** A burst that straddles a window
  boundary can see up to about `2 * limit` packets in a short interval. The
  window is anchored to the first packet of the window, not to wall-clock
  minute boundaries. `scripts/test_window_reset.sh` proves the reset after 60 s.
* **No VLAN rate limiting.** VLAN-tagged frames are counted as `other` (the
  outer EtherType is `0x8100`).
* **Fragments are counted individually.** Each IPv4/IPv6 fragment carries a
  header with the source address, so a fragmented packet consumes one unit of
  budget per fragment.
* **Map-full fail open.** When a per-family map (4096 entries) is full, packets
  are passed and `map_insert_failures` is incremented.
* **Unknowns we did not fully resolve:**
  * We have not tested native/driver XDP on this WSL2 image; `--mode driver`
    is left as an opt-in experiment.
  * We have not measured the exact CPU cost of generic XDP under load; the
    demo sends ~60 packets, which is trivial.

## Repository layout

```
Cargo.toml                         workspace
xdp-ratelimit/                     userspace loader/controller
xdp-ratelimit-ebpf/                eBPF program
xdp-ratelimit-common/              shared types and constants
scripts/vcable                     virtual-cable helper
scripts/setup.sh                   topology + addresses (idempotent)
scripts/cleanup.sh                 teardown
scripts/test.sh                    one-command demo (IPv4 + IPv6)
scripts/test_window_reset.sh       proves the 60 s window resets
scripts/send_udp.py                IPv4 traffic generator
scripts/send_udp6.py               IPv6 traffic generator
scripts/udp_sink.py                independent receiver counter (v4/v6)
scripts/verify.py                  assertion checker
run-output/*.log          saved output from a real execution
```

## License

MIT OR Apache-2.0 (userspace and shared code). The eBPF program is dual-licensed
MIT OR GPL-2.0, as required by the kernel.
