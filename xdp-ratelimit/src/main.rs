use std::{
    ffi::CString,
    net::{Ipv4Addr, Ipv6Addr},
    time::{Duration, Instant},
};

use anyhow::{Context as _, bail};
use aya::{
    Ebpf,
    maps::{Array, HashMap, MapData},
    programs::{Xdp, XdpMode},
};
use clap::{Parser, ValueEnum};
use xdp_ratelimit_common::{
    IpState, STATS_DROPPED, STATS_IPV4, STATS_IPV6, STATS_MAP_INSERT_FAILURES, STATS_OTHER,
    STATS_PARSE_ERRORS, STATS_PASSED, STATS_TOTAL,
};

#[derive(Debug, Parser)]
#[command(
    name = "xdp-ratelimit",
    about = "Attach a per-source-IP XDP rate limiter and print its counters"
)]
struct Opt {
    /// Interface to attach the XDP program to (ingress).
    #[arg(short, long, default_value = "veth2")]
    iface: String,

    /// Allowed packets per source IP address per 60-second window.
    #[arg(long, default_value_t = 10)]
    rate_limit: u32,

    /// Print global counters every N seconds.
    #[arg(long, default_value_t = 2)]
    stats_interval: u64,

    /// Exit automatically after N seconds (0 = run until Ctrl-C).
    #[arg(long, default_value_t = 0)]
    duration: u64,

    /// XDP attach mode. `skb` (generic XDP) is the safe choice for veth/WSL.
    #[arg(long, value_enum, default_value_t = AttachMode::Skb)]
    mode: AttachMode,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum AttachMode {
    /// Generic/SKB XDP (`XDP_FLAGS_SKB_MODE`).
    Skb,
    /// Native driver XDP (`XDP_FLAGS_DRV_MODE`).
    Driver,
    /// Let the kernel choose (`XDP_FLAGS_*` unset).
    Auto,
}

impl AttachMode {
    fn to_aya(self) -> XdpMode {
        match self {
            Self::Skb => XdpMode::Skb,
            Self::Driver => XdpMode::Driver,
            Self::Auto => XdpMode::Default,
        }
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let opt = Opt::parse();
    if opt.rate_limit == 0 {
        bail!("--rate-limit must be at least 1 packet per minute");
    }

    bump_memlock_rlimit();

    let iface_c = CString::new(opt.iface.as_str())
        .with_context(|| format!("interface name contains a NUL byte: {:?}", opt.iface))?;

    let mut ebpf = Ebpf::load(aya::include_bytes_aligned!(concat!(
        env!("OUT_DIR"),
        "/xdp-ratelimit"
    )))
    .context("failed to load the eBPF object")?;

    // Publish the userspace CLI value into the eBPF config map *before*
    // attaching, so the very first packet already sees the intended limit.
    {
        let mut rate_limit: Array<&mut MapData, u32> = ebpf
            .map_mut("RATE_LIMIT")
            .context("RATE_LIMIT map not found")?
            .try_into()
            .context("RATE_LIMIT map has an unexpected type")?;
        rate_limit
            .set(0, &opt.rate_limit, 0)
            .context("failed to write RATE_LIMIT[0]")?;
    }

    {
        let program: &mut Xdp = ebpf
            .program_mut("xdp_rate_limit")
            .context("xdp_rate_limit program not found")?
            .try_into()
            .context("xdp_rate_limit is not an XDP program")?;
        program.load().context("failed to load XDP program")?;
        program
            .attach(iface_c.as_c_str(), opt.mode.to_aya())
            .with_context(|| {
                format!(
                    "failed to attach to {} in {:?} mode (try --mode skb)",
                    opt.iface, opt.mode
                )
            })?;
    }

    println!(
        "RATE_LIMIT active={} window_seconds=60 iface={} mode={:?}",
        opt.rate_limit, opt.iface, opt.mode
    );
    println!(
        "attached xdp_rate_limit to {} ({} packets/minute per source IP)",
        opt.iface, opt.rate_limit
    );

    print_stats(&ebpf)?;
    print_ips(&ebpf)?;

    let mut ticker = tokio::time::interval(Duration::from_secs(opt.stats_interval.max(1)));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // The first tick is immediate; consume it because we just printed stats.
    ticker.tick().await;

    let ctrl_c = tokio::signal::ctrl_c();
    tokio::pin!(ctrl_c);

    let deadline = async {
        if opt.duration > 0 {
            tokio::time::sleep(Duration::from_secs(opt.duration)).await;
        } else {
            std::future::pending::<()>().await;
        }
    };
    tokio::pin!(deadline);

    loop {
        tokio::select! {
            _ = &mut ctrl_c => {
                println!("SIGNAL ctrl_c");
                break;
            }
            _ = &mut deadline => {
                println!("DURATION elapsed={}s", opt.duration);
                break;
            }
            _ = ticker.tick() => {
                print_stats(&ebpf)?;
                print_ips(&ebpf)?;
            }
        }
    }

    println!("FINAL");
    print_stats(&ebpf)?;
    print_ips(&ebpf)?;

    Ok(())
}

fn bump_memlock_rlimit() {
    let rlim = libc::rlimit {
        rlim_cur: libc::RLIM_INFINITY,
        rlim_max: libc::RLIM_INFINITY,
    };
    let ret = unsafe { libc::setrlimit(libc::RLIMIT_MEMLOCK, &rlim) };
    if ret != 0 {
        eprintln!("warning: could not raise RLIMIT_MEMLOCK; continuing anyway");
    }
}

fn stat(stats: &Array<&MapData, u64>, index: u32) -> u64 {
    stats.get(&index, 0).unwrap_or(0)
}

fn print_stats(ebpf: &Ebpf) -> anyhow::Result<()> {
    let stats: Array<&MapData, u64> = ebpf
        .map("STATS")
        .context("STATS map not found")?
        .try_into()
        .context("STATS map has an unexpected type")?;

    println!(
        "STATS total={} passed={} dropped={} parse_errors={} other={} ipv4={} ipv6={} map_insert_failures={}",
        stat(&stats, STATS_TOTAL),
        stat(&stats, STATS_PASSED),
        stat(&stats, STATS_DROPPED),
        stat(&stats, STATS_PARSE_ERRORS),
        stat(&stats, STATS_OTHER),
        stat(&stats, STATS_IPV4),
        stat(&stats, STATS_IPV6),
        stat(&stats, STATS_MAP_INSERT_FAILURES),
    );
    Ok(())
}

fn print_ips(ebpf: &Ebpf) -> anyhow::Result<()> {
    let now = monotonic_ns();

    // IPv4
    let map4: HashMap<&MapData, u32, IpState> = ebpf
        .map("IP_STATE_V4")
        .context("IP_STATE_V4 map not found")?
        .try_into()
        .context("IP_STATE_V4 map has an unexpected type")?;
    let mut rows4 = Vec::new();
    for item in map4.iter() {
        let (key, state) = item.context("failed to iterate IP_STATE_V4")?;
        let age_ms = now.saturating_sub(state.window_start_ns) / 1_000_000;
        rows4.push((Ipv4Addr::from(key), state, age_ms));
    }
    rows4.sort_by_key(|(ip, _, _)| *ip);
    if rows4.is_empty() {
        println!("IP4_STATE empty");
    } else {
        for (ip, state, age_ms) in rows4 {
            println!(
                "IP4 {} allowed={} dropped={} window_age_ms={}",
                ip, state.allowed, state.dropped, age_ms
            );
        }
    }

    // IPv6
    let map6: HashMap<&MapData, u128, IpState> = ebpf
        .map("IP_STATE_V6")
        .context("IP_STATE_V6 map not found")?
        .try_into()
        .context("IP_STATE_V6 map has an unexpected type")?;
    let mut rows6 = Vec::new();
    for item in map6.iter() {
        let (key, state) = item.context("failed to iterate IP_STATE_V6")?;
        let age_ms = now.saturating_sub(state.window_start_ns) / 1_000_000;
        rows6.push((Ipv6Addr::from(key), state, age_ms));
    }
    rows6.sort_by_key(|(ip, _, _)| *ip);
    if rows6.is_empty() {
        println!("IP6_STATE empty");
    } else {
        for (ip, state, age_ms) in rows6 {
            println!(
                "IP6 {} allowed={} dropped={} window_age_ms={}",
                ip, state.allowed, state.dropped, age_ms
            );
        }
    }
    Ok(())
}

fn monotonic_ns() -> u64 {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: clock_gettime writes into a valid timespec pointer.
    let rc = unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
    if rc != 0 {
        // Fall back to a rough elapsed-time value; only used for display.
        return Instant::now().elapsed().as_nanos() as u64;
    }
    (ts.tv_sec as u64) * 1_000_000_000 + ts.tv_nsec as u64
}
