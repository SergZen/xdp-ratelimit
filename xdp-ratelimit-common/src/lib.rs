//! Types shared by the eBPF program and the userspace loader.
//!
//! Keep this crate `no_std`-friendly: the eBPF side includes it directly.

#![no_std]

/// Length of the rate-limit window. This is a fixed window, not a token bucket.
///
/// The clock is `bpf_ktime_get_ns()`, i.e. CLOCK_MONOTONIC in nanoseconds. It is
/// unaffected by wall-clock changes but resets when the machine boots.
pub const WINDOW_NS: u64 = 60 * 1_000_000_000;

/// Maximum number of source IP addresses tracked at once.
///
/// When this map is full the XDP program fails open: it lets the packet pass and
/// increments `STATS_MAP_INSERT_FAILURES`. A larger value costs more kernel memory
/// (roughly `max_entries * (key + value + overhead)`).
pub const MAX_TRACKED_IPS: u32 = 4096;

/// Per-source-IP state stored in the `IP_STATE` hash map.
///
/// `allowed` and `dropped` are counters for the *current* window. They are reset
/// when `window_start_ns` is older than [`WINDOW_NS`]. The userspace loader prints
/// these values so a test can prove that one IP was limited while another was not.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct IpState {
    /// Monotonic timestamp (ns) at which the current window started.
    pub window_start_ns: u64,
    /// Packets allowed in the current window.
    pub allowed: u64,
    /// Packets dropped in the current window.
    pub dropped: u64,
}

impl IpState {
    /// Create the first state for an IP: one packet has just been allowed.
    #[inline]
    pub const fn first(window_start_ns: u64) -> Self {
        Self {
            window_start_ns,
            allowed: 1,
            dropped: 0,
        }
    }
}

#[cfg(feature = "user")]
unsafe impl aya::Pod for IpState {}

// Indexes into the `STATS` array map. The userspace loader uses the same
// constants, so the meaning of each slot cannot drift between the two sides.
pub const STATS_TOTAL: u32 = 0;
pub const STATS_PASSED: u32 = 1;
pub const STATS_DROPPED: u32 = 2;
pub const STATS_PARSE_ERRORS: u32 = 3;
pub const STATS_OTHER: u32 = 4;
pub const STATS_MAP_INSERT_FAILURES: u32 = 5;
pub const STATS_IPV4: u32 = 6;
pub const STATS_IPV6: u32 = 7;
pub const STATS_COUNT: u32 = 8;
