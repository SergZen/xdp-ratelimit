#![no_std]
#![no_main]

use aya_ebpf::{
    bindings::xdp_action,
    helpers::bpf_ktime_get_ns,
    macros::{map, xdp},
    maps::{Array, HashMap},
    programs::XdpContext,
};
use network_types::{
    eth::{EthHdr, EtherType},
    ip::{Ipv4Hdr, Ipv6Hdr},
};
use xdp_ratelimit_common::{
    IpState, MAX_TRACKED_IPS, STATS_COUNT, STATS_DROPPED, STATS_IPV4, STATS_IPV6, STATS_OTHER,
    STATS_MAP_INSERT_FAILURES, STATS_PARSE_ERRORS, STATS_PASSED, STATS_TOTAL, WINDOW_NS,
};

#[map]
static RATE_LIMIT: Array<u32> = Array::with_max_entries(1, 0);

#[map]
static IP_STATE_V4: HashMap<u32, IpState> = HashMap::with_max_entries(MAX_TRACKED_IPS, 0);

#[map]
static IP_STATE_V6: HashMap<u128, IpState> = HashMap::with_max_entries(MAX_TRACKED_IPS, 0);

#[map]
static STATS: Array<u64> = Array::with_max_entries(STATS_COUNT, 0);

#[inline(always)]
unsafe fn inc_stat(index: u32) {
    if let Some(ptr) = STATS.get_ptr_mut(index) {
        unsafe {
            *ptr += 1;
        }
    }
}

#[inline(always)]
fn ptr_at<T>(ctx: &XdpContext, offset: usize) -> Result<*const T, ()> {
    let start = ctx.data();
    let end = ctx.data_end();
    let size = core::mem::size_of::<T>();

    let end_of_object = start
        .checked_add(offset)
        .and_then(|p| p.checked_add(size))
        .ok_or(())?;

    if end_of_object > end {
        return Err(());
    }

    Ok((start + offset) as *const T)
}

#[inline(always)]
fn enforce_limit<K: Copy>(state_map: &HashMap<K, IpState>, src: K, now: u64, limit: u64) -> u32 {
    if let Some(state_ptr) = state_map.get_ptr_mut(&src) {
        let state = unsafe { &mut *state_ptr };
        if now.wrapping_sub(state.window_start_ns) >= WINDOW_NS {
            state.window_start_ns = now;
            state.allowed = 0;
            state.dropped = 0;
        }
        if state.allowed < limit {
            state.allowed += 1;
            unsafe { inc_stat(STATS_PASSED) };
            xdp_action::XDP_PASS
        } else {
            state.dropped += 1;
            unsafe { inc_stat(STATS_DROPPED) };
            xdp_action::XDP_DROP
        }
    } else {
        let new_state = IpState::first(now);
        match state_map.insert(&src, &new_state, 0) {
            Ok(()) => {
                unsafe { inc_stat(STATS_PASSED) };
                xdp_action::XDP_PASS
            }
            Err(_) => {
                unsafe {
                    inc_stat(STATS_MAP_INSERT_FAILURES);
                    inc_stat(STATS_PASSED);
                }
                xdp_action::XDP_PASS
            }
        }
    }
}

#[xdp]
pub fn xdp_rate_limit(ctx: XdpContext) -> u32 {
    match try_xdp_rate_limit(&ctx) {
        Ok(action) => action,
        Err(()) => {
            unsafe {
                inc_stat(STATS_PARSE_ERRORS);
                inc_stat(STATS_PASSED);
            }
            xdp_action::XDP_PASS
        }
    }
}

fn try_xdp_rate_limit(ctx: &XdpContext) -> Result<u32, ()> {
    unsafe {
        inc_stat(STATS_TOTAL);
    }

    let eth_hdr: *const EthHdr = ptr_at(ctx, 0)?;
    let ether_type = unsafe { (*eth_hdr).ether_type() };

    let now = unsafe { bpf_ktime_get_ns() };
    let limit = match RATE_LIMIT.get(0) {
        Some(value) => *value as u64,
        None => 0,
    };

    match ether_type {
        Ok(EtherType::Ipv4) => {
            let ipv4_hdr: *const Ipv4Hdr = ptr_at(ctx, EthHdr::LEN)?;
            let ihl = unsafe { (*ipv4_hdr).ihl() as usize };
            if ihl < Ipv4Hdr::LEN {
                unsafe {
                    inc_stat(STATS_PARSE_ERRORS);
                    inc_stat(STATS_PASSED);
                }
                return Ok(xdp_action::XDP_PASS);
            }
            let _ = ptr_at::<u8>(ctx, EthHdr::LEN + ihl - 1)?;

            unsafe {
                inc_stat(STATS_IPV4);
            }

            let src = u32::from(unsafe { (*ipv4_hdr).src_addr() });

            if limit == 0 {
                unsafe { inc_stat(STATS_PASSED) };
                return Ok(xdp_action::XDP_PASS);
            }
            Ok(enforce_limit(&IP_STATE_V4, src, now, limit))
        }
        Ok(EtherType::Ipv6) => {
            let ipv6_hdr: *const Ipv6Hdr = ptr_at(ctx, EthHdr::LEN)?;
            let _ = ptr_at::<u8>(ctx, EthHdr::LEN + Ipv6Hdr::LEN - 1)?;

            unsafe {
                inc_stat(STATS_IPV6);
            }

            let src = u128::from(unsafe { (*ipv6_hdr).src_addr() });

            if limit == 0 {
                unsafe { inc_stat(STATS_PASSED) };
                return Ok(xdp_action::XDP_PASS);
            }
            Ok(enforce_limit(&IP_STATE_V6, src, now, limit))
        }
        _ => {
            unsafe {
                inc_stat(STATS_OTHER);
                inc_stat(STATS_PASSED);
            }
            Ok(xdp_action::XDP_PASS)
        }
    }
}

#[cfg(not(test))]
#[panic_handler]
fn panic(_info: &core::panic::PanicInfo) -> ! {
    loop {}
}

#[unsafe(link_section = "license")]
#[unsafe(no_mangle)]
static LICENSE: [u8; 13] = *b"Dual MIT/GPL\0";
