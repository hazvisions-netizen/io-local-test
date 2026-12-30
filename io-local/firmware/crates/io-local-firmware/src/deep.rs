//! Trials for folded glasses, switched from the phone (Lens, Maintenance) and off at every
//! start. Folded is where the glasses spend most of a day, and the rest they take there
//! (`rest.rs`) still draws about 6 mA.
//!
//! What stock does, read from 1.0.8.22 (`sm_monitor.c`, `state_machine.c`): folded, it goes
//! from RUNNING to SLEEP (knob, motion, voice and apps disabled); folded longer (its events
//! are "fold 15min" and "fold 12h") to DEEP_SLEEP, where it disables Bluetooth altogether;
//! and whenever nothing holds a wake lock its idle loop stops the processor's clock
//! (`hal_cmu_lpu_sleep`, file offset 0x399f2). Opening them is a hinge interrupt and a
//! change of state in firmware that never stopped running: a resume, not a start.
//!
//! The trials, each its own switch:
//!
//! 1. **Deeper folded rest** (`"dfr"`): while resting folded, the radio's controller may
//!    sleep between its events (stock's own command, as the "radio asleep" trial sends it),
//!    the processor runs at half pace, and the phone is asked to let thirty connection events
//!    in a row be skipped. Nothing is written that the two older trials do not write.
//! 2. **Deep sleep** (`"dsl"`: minutes folded) puts the link away as stock does: the phone is told
//!    the link is ending and advertising stops, so the radio has nothing to wake for. The
//!    processor's clock is never stopped (a trial of that was taken out on 29 December 2026).
//!
//! Nothing acts before [`READY_AFTER_MS`], nor until the boot switcher has been told to start
//! io-local again, nor on a charger, nor during an update. A word in the memory that survives a
//! restart says a trial is acting; a start that finds it there says so in the log and to the
//! phone, and the trials stay off (as at every start) until the phone switches one on again.

use core::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};

use embassy_sync::blocking_mutex::raw::CriticalSectionRawMutex;
use embassy_sync::signal::Signal;
use io_local_hal::log_println;
use io_local_pac::{read32, write32};

use crate::{power_log, rest};

/// Nothing is tried before this long after the start.
pub const READY_AFTER_MS: u32 = 90_000;
/// The gauges' smoothed current still holds what went before: readings this early in a rest
/// are left out of its average.
const SKIP_READINGS_MS: u32 = 120_000;
/// How long after a trial stopped acting its mark is kept (opening is part of the trial).
const MARK_KEPT_MS: u32 = 30_000;

/// The mark that survives a restart: `TRYING | stage` while a trial acts.
const MARK: u32 = io_local_pac::mem::BOOT_RECORD_ADDR + 0x1810;
const MARK_TRYING: u32 = 0x4450_5400; // "DPT" + stage

static DEEPER: AtomicBool = AtomicBool::new(false);
/// Minutes folded before deep sleep; 0 is off.
static DEEP_MIN: AtomicU32 = AtomicU32::new(0);
/// The last start found a trial's mark: it was cut short.
static CUT: AtomicBool = AtomicBool::new(false);
/// A trial rests the glasses deeper now (stage 1 and up).
static ACTING: AtomicBool = AtomicBool::new(false);
/// The link is to be put away (stage 2), and it is away.
static AWAY_WANTED: AtomicBool = AtomicBool::new(false);
static AWAY: AtomicBool = AtomicBool::new(false);
/// The last folded rest, kept so that every minute's line repeats it: the line said at the
/// opening is gone from the log within a minute.
static LAST_REST_S: AtomicU32 = AtomicU32::new(0);
static LAST_REST_TENTH_MA: core::sync::atomic::AtomicI32 = core::sync::atomic::AtomicI32::new(0);
static LAST_REST_READINGS: AtomicU32 = AtomicU32::new(0);

/// Say the last folded rest again, if there was one since the start.
pub fn say_last_rest() {
    let rested_s = LAST_REST_S.load(Relaxed);
    if rested_s == 0 {
        return;
    }
    let readings = LAST_REST_READINGS.load(Relaxed);
    if readings == 0 {
        log_println!("[PWR] the last folded rest: {} s, too short for a reading of the batteries", rested_s);
    } else {
        log_println!(
            "[PWR] the last folded rest: {} s, batteries averaged {} mA together over {} readings",
            rested_s,
            power_log::Tenths(LAST_REST_TENTH_MA.load(Relaxed)),
            readings
        );
    }
}
/// Wakes the Bluetooth task when what is wanted of the link changes.
static LINK_NUDGE: Signal<CriticalSectionRawMutex, ()> = Signal::new();

/// The phone names the trials (each only if it was named).
pub fn phone(deeper: Option<bool>, deep_min: Option<u32>) {
    if let Some(on) = deeper
        && DEEPER.swap(on, Relaxed) != on
    {
        CUT.store(false, Relaxed);
        log_println!("[PWR] folded trial: the phone {} the deeper folded rest", if on { "allows" } else { "forbids" });
    }
    if let Some(min) = deep_min {
        let min = min.min(24 * 60);
        if DEEP_MIN.swap(min, Relaxed) != min {
            CUT.store(false, Relaxed);
            if min == 0 {
                log_println!("[PWR] folded trial: the phone forbids deep sleep");
            } else {
                log_println!("[PWR] folded trial: the phone allows deep sleep after {} min folded, depth 1 (link put away)", min);
            }
        }
    }
}

/// For the phone, beside `pace::flags`: 32 deeper rest allowed, 64 deep sleep allowed, 128 a
/// trial acts now, 256 the last start cut a trial short. (512 to 4096 were trials taken out since.)
pub fn flags() -> u32 {
    (DEEPER.load(Relaxed) as u32) << 5
        | ((DEEP_MIN.load(Relaxed) != 0) as u32) << 6
        | (ACTING.load(Relaxed) as u32) << 7
        | (CUT.load(Relaxed) as u32) << 8
}

/// Whether a trial rests the glasses deeper now: the radio's controller may then sleep, the
/// processor goes at half pace, and the phone is asked to let more events be skipped.
#[inline]
pub fn radio_may_sleep() -> bool {
    ACTING.load(Relaxed)
}

#[inline]
pub fn slow_wanted() -> bool {
    ACTING.load(Relaxed)
}

#[inline]
pub fn long_rest() -> bool {
    ACTING.load(Relaxed)
}

/// Whether the link is to be put away now (the Bluetooth task does it).
#[inline]
pub fn link_off_wanted() -> bool {
    AWAY_WANTED.load(Relaxed)
}

/// Whether the Bluetooth task has said the link is away.
#[inline]
pub fn link_is_off() -> bool {
    AWAY.load(Relaxed)
}

/// The Bluetooth task: how the link stands.
pub fn link_stands(away: bool) {
    AWAY.store(away, Relaxed);
}

/// The Bluetooth task is to look at how things stand.
pub fn nudge_link() {
    LINK_NUDGE.signal(());
}

/// Returns when what is wanted of the link has changed.
pub async fn link_nudged() {
    LINK_NUDGE.wait().await;
}

fn stage_word(stage: u8) -> &'static str {
    match stage {
        0 => "none",
        1 => "deeper rest (radio may sleep, half pace, more events skipped)",
        _ => "deep sleep, link put away",
    }
}

/// What the sensors task keeps between its rounds.
pub struct Watch {
    stage: u8,
    /// Highest stage this rest reached.
    reached: u8,
    resting: bool,
    /// The batteries' current in this rest: readings added up, how many, and the last seen.
    sum_tenth_ma: i32,
    readings: u32,
    last_reading: u32,
    /// When the mark may go, once no trial acts.
    unmark_at_ms: Option<u32>,
}

impl Watch {
    /// At the start: a mark left by the run before says a trial was cut short.
    pub fn new() -> Self {
        // SAFETY: one word of the RAM that survives a restart, between the boot records and
        // the log, that nothing else uses (the audio store and the backup use the words below).
        let mark = unsafe { read32(MARK) };
        if mark & !0xFF == MARK_TRYING {
            unsafe { write32(MARK, 0) };
            CUT.store(true, Relaxed);
            log_println!(
                "[PWR] folded trial: the glasses restarted while a trial was acting ({}); the trials are off until the phone switches one on again",
                stage_word(mark as u8)
            );
        }
        Self {
            stage: 0,
            reached: 0,
            resting: false,
            sum_tenth_ma: 0,
            readings: 0,
            last_reading: power_log::battery_reading().0,
            unmark_at_ms: None,
        }
    }

    /// Each round of the sensors task, after `rest::step`: `power` a charger is connected,
    /// `update` an update is being received.
    pub fn step(&mut self, now_ms: u32, power: bool, update: bool) {
        let folded_ms = rest::folded_for_ms(now_ms);
        self.rest_log(now_ms, folded_ms, power);
        let wanted = DEEPER.load(Relaxed) || DEEP_MIN.load(Relaxed) != 0;
        let ok = wanted
            && !power
            && !update
            && now_ms >= READY_AFTER_MS
            // A restart must find the boot switcher told to start io-local again.
            && io_local_boot::boot_latch_armed() != Some(false);
        let deep_ms = DEEP_MIN.load(Relaxed).saturating_mul(60_000);
        let stage = match folded_ms {
            Some(ms) if ok && deep_ms != 0 && ms >= deep_ms => 2,
            Some(_) if ok && DEEPER.load(Relaxed) => 1,
            _ => 0,
        };
        if stage != self.stage {
            if stage > self.stage {
                // The mark first, then the change.
                // SAFETY: as in `new`.
                unsafe { write32(MARK, MARK_TRYING | stage as u32) };
                self.unmark_at_ms = None;
            } else if stage == 0 {
                self.unmark_at_ms = Some(now_ms.wrapping_add(MARK_KEPT_MS));
            }
            log_println!("[PWR] folded trial: {} at {} s (was: {})", stage_word(stage), now_ms / 1000, stage_word(self.stage));
            self.stage = stage;
            self.reached = self.reached.max(stage);
            ACTING.store(stage >= 1, Relaxed);
            AWAY_WANTED.store(stage >= 2, Relaxed);
            LINK_NUDGE.signal(());
        }
        if let Some(at) = self.unmark_at_ms
            && now_ms.wrapping_sub(at) as i32 >= 0
        {
            self.unmark_at_ms = None;
            // SAFETY: as in `new`.
            unsafe { write32(MARK, 0) };
        }
    }

    /// One line for each folded rest, trial or not, so that rests can be set side by side.
    fn rest_log(&mut self, now_ms: u32, folded_ms: Option<u32>, power: bool) {
        match folded_ms {
            Some(ms) => {
                if !self.resting {
                    self.resting = true;
                    self.reached = 0;
                    (self.sum_tenth_ma, self.readings) = (0, 0);
                }
                let (reading, tenth_ma) = power_log::battery_reading();
                if reading != self.last_reading {
                    self.last_reading = reading;
                    if ms >= SKIP_READINGS_MS && !power {
                        self.sum_tenth_ma += tenth_ma;
                        self.readings += 1;
                    }
                }
            }
            None if self.resting => {
                self.resting = false;
                let rested_s = now_ms.wrapping_sub(rest::last_rest_began_ms()) / 1000;
                LAST_REST_S.store(rested_s.max(1), Relaxed);
                LAST_REST_READINGS.store(self.readings as u32, Relaxed);
                if self.readings != 0 {
                    LAST_REST_TENTH_MA.store(self.sum_tenth_ma / self.readings as i32, Relaxed);
                }
                if self.readings == 0 {
                    log_println!(
                        "[PWR] folded rest of {} s: too short for a reading of the batteries; deepest trial stage: {}",
                        rested_s,
                        stage_word(self.reached)
                    );
                } else {
                    log_println!(
                        "[PWR] folded rest of {} s: batteries averaged {} mA together over {} readings a minute apart (below zero is out of the battery; the first two minutes left out); deepest trial stage: {}",
                        rested_s,
                        power_log::Tenths(self.sum_tenth_ma / self.readings as i32),
                        self.readings,
                        stage_word(self.reached)
                    );
                }
            }
            None => {}
        }
    }
}
