//! What the glasses spend: how much of the time the processor sleeps, and what the batteries
//! say they give. One line a minute, so that a day on one setting can be set beside a day on
//! another. Nothing here changes how the glasses run: the sleep is the same `wfe` the
//! executor's own loop does, timed, and the batteries are only read.

use core::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, Ordering::Relaxed};

use orange_hal::log_println;
use orange_sensors::power::BatteryDrain;

/// Time spent asleep, in ticks of the 6 MHz counter (it comes round every 715 s; only
/// differences over a minute are used), and how many times the processor went to sleep.
static ASLEEP_TICKS: AtomicU32 = AtomicU32::new(0);
static SLEEPS: AtomicU32 = AtomicU32::new(0);
/// Both batteries' smoothed current together, tenths of a milliamp, as last read; and whether
/// it has been read at all.
static BATTERY_TENTH_MA: AtomicI32 = AtomicI32::new(0);
static BATTERY_READ: AtomicBool = AtomicBool::new(false);
/// How many times it has been read.
static BATTERY_READS: AtomicU32 = AtomicU32::new(0);

/// Sleep until something happens: an interrupt, or a task woken from one. What the executor
/// does between events, with the time it took added up. (The time includes the interrupt that
/// ended the sleep, which runs before this returns.)
#[inline]
pub fn sleep_until_event() {
    let before = orange_hal::time::fast_ticks_low();
    // power: a trial (deep.rs), only while the glasses are in deep sleep folded: the same
    // wait, asked of the chip as its deep one. The time the counter stood still counts as sleep.
    let stopped_ms = if crate::deep::clock_may_stop() {
        crate::deep::idle()
    } else {
        // SAFETY: `wfe` only waits; a wake-up that came first is remembered by the processor
        // and ends the wait at once.
        unsafe { core::arch::asm!("wfe", options(nomem, nostack, preserves_flags)) };
        0
    };
    ASLEEP_TICKS.fetch_add(
        orange_hal::time::fast_ticks_low().wrapping_sub(before).wrapping_add(stopped_ms.wrapping_mul(6_000)),
        Relaxed,
    );
    SLEEPS.fetch_add(1, Relaxed);
}

/// Where the sleep counts stand, to be given back to [`say`] a minute later.
pub fn mark() -> (u32, u32) {
    (ASLEEP_TICKS.load(Relaxed), SLEEPS.load(Relaxed))
}

/// Both batteries' current together in tenths of a milliamp (below zero: the glasses run on
/// them), once it has been read.
pub fn battery_tenth_ma() -> Option<i32> {
    BATTERY_READ.load(Relaxed).then(|| BATTERY_TENTH_MA.load(Relaxed))
}

/// The same with how many times it has been read, so that each reading can be told apart.
pub fn battery_reading() -> (u32, i32) {
    (BATTERY_READS.load(Relaxed), BATTERY_TENTH_MA.load(Relaxed))
}

/// Tenths, written as "12.3" or "-0.4".
pub struct Tenths(pub i32);

impl core::fmt::Display for Tenths {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        let size = self.0.unsigned_abs();
        write!(f, "{}{}.{}", if self.0 < 0 { "-" } else { "" }, size / 10, size % 10)
    }
}

/// The line: how the last `ms` went since `since` (from [`mark`]), and what the batteries say.
pub fn say(ms: u64, since: (u32, u32), left: Option<BatteryDrain>, right: Option<BatteryDrain>, power: bool) {
    crate::deep::say_last_rest();
    let (ticks, sleeps) = mark();
    let asleep_ms = ticks.wrapping_sub(since.0) as u64 / 6_000;
    let share = (asleep_ms * 1000 / ms.max(1)).min(1000) as i32;
    let one = |battery: Option<BatteryDrain>| battery.unwrap_or_default();
    let both = one(left).tenth_ma + one(right).tenth_ma;
    if left.is_some() || right.is_some() {
        BATTERY_TENTH_MA.store(both, Relaxed);
        BATTERY_READ.store(true, Relaxed);
        BATTERY_READS.fetch_add(1, Relaxed);
    }
    log_println!(
        "[PWR] last {} s: the processor slept {}% of the time in {} sleeps; batteries {} mA together (left {} right {}, smoothed by the gauges, below zero is out of the battery), {} + {} mAh left{}{}; power {}; boost converter (chip 75) register 02 at the start: {}; panels' last temperature: {}",
        ms / 1000,
        Tenths(share),
        sleeps.wrapping_sub(since.1),
        Tenths(both),
        Tenths(one(left).tenth_ma),
        Tenths(one(right).tenth_ma),
        Tenths(one(left).tenth_mah as i32),
        Tenths(one(right).tenth_mah as i32),
        if left.is_none() { "; the left battery did not answer" } else { "" },
        if right.is_none() { "; the right battery did not answer" } else { "" },
        if power { "connected" } else { "not connected" },
        orange_sensors::power::boost_floor_seen(),
        crate::display_care::PanelsSaid
    );
}
