//! The trial of the extra memory (PSRAM, 64 MiB in the map), a step at a time, each asked for
//! by hand from Lens's Maintenance (diagnostics kind 38). What may be touched, when a step is
//! refused and what its result means are in `io_local_hal::psram_trial`; this is the glasses' side:
//! the real registers and memory, the conditions, and the log (`[XMEM]` lines).
//!
//! Nothing runs at the start, by itself or twice. Nothing uses the memory yet.
//!
//! On 27 December 2026 an earlier trial hung the glasses, and only the crown held for ten seconds
//! brought them back. The likely reason: the memory's clock comes from PLL1, which io-local
//! switches off whenever neither the display nor the GPU draws, and a read of the memory then never
//! ends. So its clock is held first (step 2), and looked at right before every touch.

use core::cell::Cell;
use core::sync::atomic::Ordering::Relaxed;

use critical_section::Mutex;
use embassy_sync::blocking_mutex::raw::CriticalSectionRawMutex;
use embassy_sync::signal::Signal;
use embassy_time::{Duration, Timer};
use io_local_bt::black_box::What;
use io_local_hal::psram_trial::{
    self, Bad, CMU, Conditions, FIRST_TOUCH, Found, FullTest, Memory, Outcome, PLL1_ON, Step, Trial, Values, Why, Wrong,
};
use io_local_hal::{log_println, silicon, time};

const _: () = assert!(psram_trial::QUIET_MS >= crate::mic_capture::CHANGE_AFTER_MS);

/// How long the display is given to draw the banner, and then to come to rest.
const DRAWS_WITHIN_MS: u64 = 6_000;
const RESTS_WITHIN_MS: u64 = 30_000;
/// After the step's name has left for the phone and the storage chip, before the memory.
const BEFORE_TOUCH_MS: u64 = 1_000;
/// One piece of step 4, and the pause after it for everything else.
const PIECE_US: u64 = 2_000;
const PAUSE_MS: u64 = 4;

static TRIAL: Mutex<Cell<Trial>> = Mutex::new(Cell::new(Trial::new()));
static FOUND: Mutex<Cell<Found>> =
    Mutex::new(Cell::new(Found { pct: 0, kib: 0, wrote: 0, read: 0, bad: None }));
static ASKED: Signal<CriticalSectionRawMutex, Step> = Signal::new();

fn with<R>(change: impl FnOnce(&mut Trial) -> R) -> R {
    critical_section::with(|cs| {
        let cell = TRIAL.borrow(cs);
        let mut trial = cell.get();
        let result = change(&mut trial);
        cell.set(trial);
        result
    })
}

fn found(change: impl FnOnce(&mut Found)) {
    critical_section::with(|cs| {
        let cell = FOUND.borrow(cs);
        let mut found = cell.get();
        change(&mut found);
        cell.set(found);
    });
}

fn conditions() -> Conditions {
    Conditions {
        since_start_ms: time::now_ms().min(io_local_boot::guard::trial_elapsed_ms()),
        // The word in the flash chip itself, not that it was written.
        latch: io_local_boot::boot_latch_armed(),
        updating: crate::FAST_OTA_ACTIVE.load(Relaxed),
        folded: !crate::events::TEMPLE_OPEN_ATOMIC.load(Relaxed) || crate::rest::resting(),
        battery_pct: crate::events::snapshot_diag().min_battery_pct(),
        warm: crate::battery_care::warm(),
    }
}

/// A message from the phone, and the answer to it.
pub fn answer(step: Option<u32>, release: bool, json: &mut heapless::String<192>) {
    let mut refused = None;
    if release {
        match with(Trial::let_go) {
            Ok(true) => {
                silicon::release_memory_clock();
                log_println!("[XMEM] the clock is let go; CMU E4={:08X}", pll());
            }
            Ok(false) => {}
            Err(why) => refused = Some(why),
        }
    } else if let Some(number) = step {
        match Step::from_number(number).ok_or(Why::Order).and_then(|step| with(|trial| trial.ask(step, &conditions())).map(|()| step)) {
            Ok(step) => {
                found(|found| if step == Step::All { *found = Found::default() } else { found.bad = None });
                ASKED.signal(step);
            }
            Err(why) => {
                log_println!("[XMEM] step {} refused: {}", number, why.word());
                refused = Some(why);
            }
        }
    }
    let (trial, found) = critical_section::with(|cs| (TRIAL.borrow(cs).get(), FOUND.borrow(cs).get()));
    let _ = trial.answer(&found, refused, json);
}

/// With the once-a-minute power line, while the clock is held: what that line's figure is of.
pub fn say_again() {
    if with(|trial| trial.held()) {
        log_println!("[XMEM] the clock has been held for this [PWR] line; CMU E4={:08X}", pll());
    }
}

/// PLL1's word. Its block is read all the time, and always answers.
fn pll() -> u32 {
    // SAFETY: a read without effect.
    unsafe { io_local_pac::read32(CMU + 0xE4) }
}

struct Real;

impl Memory for Real {
    fn read(&mut self, addr: u32) -> u32 {
        // SAFETY: inside the memory's uncached range, which the MPU maps (region 11), with its
        // clock held (`ready`). Nothing of io-local's is there.
        unsafe { io_local_pac::read32(addr) }
    }
    fn write(&mut self, addr: u32, value: u32) {
        // SAFETY: as above.
        unsafe { io_local_pac::write32(addr, value) }
    }
    fn settle(&mut self) {
        cortex_m::asm::dsb();
    }
}

struct Word(Option<u32>);

impl core::fmt::Display for Word {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self.0 {
            Some(word) => write!(f, "{word:08X}"),
            None => f.write_str("fault"),
        }
    }
}

/// Read and log step 1's registers. Nothing awaits in here: what was true before is true after.
fn look(when: &str) -> Values {
    let values = Values::read(io_local_boot::probe_read32);
    let [choice, gate_a, on, reset, gate_b] = values.aon.map(Word);
    let [power_a, power_b] = values.power.map(Word);
    log_println!(
        "[XMEM] {}: CMU E4={} 180={}; AON 4C={} 150={} 184={} 188={} 1A8={}; PSC D0={} 17C={}",
        when, Word(values.pll), Word(values.resets), choice, gate_a, on, reset, gate_b, power_a, power_b
    );
    match values.control {
        Some(control) => {
            let [a, b, c, d, e] = control.map(Word);
            log_println!("[XMEM] {}: controller 00={} 24={} A4={} E8={} 404={}", when, a, b, c, d, e);
        }
        None => log_println!("[XMEM] {}: controller not read, its clock is not seen on", when),
    }
    values
}

fn may_go_on(step: Step) -> Result<(), Why> {
    with(|trial| trial.go_on(step, &conditions()))
}

/// Step 1. A banner makes the display draw; when it stands still PLL1 goes off by itself.
async fn read() -> Result<(), Outcome> {
    crate::battery_care::tell("Extra memory", "Reading its values");
    let drawing = wait_for(DRAWS_WITHIN_MS, 2, || silicon::pll1_in_use().0).await.map(|()| look("drawing"))?;
    let resting = wait_for(RESTS_WITHIN_MS, 20, || !silicon::pll1_in_use().1).await.map(|()| look("idle"))?;
    psram_trial::judge(&drawing, &resting).map_err(Outcome::Failed)
}

/// Until `seen`, looking every few milliseconds. What was seen still holds when this returns.
async fn wait_for(most_ms: u64, every_ms: u64, seen: impl Fn() -> bool) -> Result<(), Outcome> {
    let since = time::now_ms();
    loop {
        may_go_on(Step::Read).map_err(Outcome::Stopped)?;
        if seen() {
            return Ok(());
        }
        if time::now_ms() - since > most_ms {
            return Err(Outcome::Stopped(Why::NotSeen));
        }
        Timer::after(Duration::from_millis(every_ms)).await;
    }
}

/// Step 2.
fn hold() -> Result<(), Outcome> {
    may_go_on(Step::Hold).map_err(Outcome::Stopped)?;
    let before = pll();
    silicon::hold_memory_clock();
    with(Trial::hold);
    let after = pll();
    log_println!("[XMEM] holding the clock: CMU E4 was {:08X}, is {:08X}", before, after);
    if after & PLL1_ON != PLL1_ON {
        with(Trial::undo_hold);
        silicon::release_memory_clock();
        return Err(Outcome::Failed(Why::PllOff));
    }
    Ok(())
}

/// Right before the first touch of a step: everything looked at once more, the controller too.
/// Nothing awaits between this and the touch.
fn ready(step: Step) -> Result<(), Outcome> {
    may_go_on(step).map_err(Outcome::Stopped)?;
    let values = look("before the touch");
    values.set_up().map_err(Outcome::Failed)?;
    if values.pll_on() { Ok(()) } else { Err(Outcome::Failed(Why::PllOff)) }
}

fn say_bad(step: u32, bad: Bad) -> Outcome {
    log_println!("[XMEM] step {}: the word at {:08X} read {:08X}, not {:08X}", step, bad.addr, bad.read, bad.want);
    found(|found| found.bad = Some(bad.addr));
    Outcome::Failed(Why::Word)
}

/// Step 3.
fn six_words() -> Result<(), Outcome> {
    ready(Step::SixWords)?;
    let start = time::now_us();
    let first = Real.read(FIRST_TOUCH);
    log_println!("[XMEM] step 3: the first word answered: {:08X}, in {} us", first, time::now_us() - start);
    let held = psram_trial::six_words(&mut Real).map_err(|bad| say_bad(3, bad))?;
    log_println!("[XMEM] step 3: six words written twice, read back and put back; they held {:08X?}", held);
    Ok(())
}

/// Step 4.
async fn all() -> Result<(), Outcome> {
    ready(Step::All)?;
    let mut test = FullTest::begin(&mut Real).map_err(|bad| say_bad(4, bad))?;
    let size = test.size();
    found(|found| found.kib = size >> 10);
    log_println!(
        "[XMEM] step 4: {} KiB answer{}; testing all of it",
        size >> 10,
        if size == psram_trial::ROOM { "" } else { ", and the addresses above them are the same words again" }
    );
    let since = time::now_ms();
    // Time spent writing and reading alone, for the speeds.
    let mut busy_us = [0u64; 2];
    let mut said = 0;
    loop {
        may_go_on(Step::All).map_err(Outcome::Stopped)?;
        if pll() & PLL1_ON != PLL1_ON {
            return Err(Outcome::Failed(Why::PllOff));
        }
        let kind = test.pass() as usize & 1;
        let start = time::now_us();
        let more = loop {
            // A piece may end a pass, and then the next piece is of the other kind.
            match test.step(&mut Real, 256) {
                Ok(more) if !more || test.pass() as usize & 1 != kind || time::now_us() - start >= PIECE_US => break more,
                Ok(_) => {}
                Err(Wrong::Word(bad)) => return Err(say_bad(4, bad)),
                Err(Wrong::Shared { bad, apart }) => {
                    log_println!("[XMEM] step 4: two addresses {} KiB apart are the same word", apart >> 10);
                    return Err(say_bad(4, bad));
                }
            }
        };
        busy_us[kind] += time::now_us() - start;
        let done = test.done_pct();
        found(|found| found.pct = done);
        if done / 10 != said {
            said = done / 10;
            log_println!("[XMEM] step 4: {}%", done);
        }
        if !more {
            break;
        }
        Timer::after(Duration::from_millis(PAUSE_MS)).await;
    }
    // Each kind went over the whole twice.
    let rate = |us: u64| (2 * u64::from(size >> 10) * 1_000_000 / us.max(1)) as u32;
    let (wrote, read) = (rate(busy_us[0]), rate(busy_us[1]));
    found(|found| (found.wrote, found.read) = (wrote, read));
    log_println!(
        "[XMEM] step 4: {} MiB, every word its own address and then turned over, read back whole; {} KiB/s written, {} KiB/s read; {} s",
        size >> 20, wrote, read, (time::now_ms() - since) / 1_000
    );
    Ok(())
}

async fn make(step: Step) -> Result<(), Outcome> {
    match step {
        Step::Read => read().await,
        Step::Hold => hold(),
        Step::SixWords | Step::All => {
            // Should it hang: the next start says at which step, even after the crown was held.
            let more = (step as u8) << 4;
            crate::black_box::note_at_once(What::Memory, more | 1);
            Timer::after(Duration::from_millis(BEFORE_TOUCH_MS)).await;
            let result = if step == Step::All { all().await } else { six_words() };
            crate::black_box::note_at_once(What::Memory, more | result.map_or_else(|outcome| outcome.number(), |()| 2));
            result
        }
    }
}

/// Asleep until a step is asked for; makes that one, once.
#[embassy_executor::task]
pub async fn task() {
    loop {
        let step = ASKED.wait().await;
        log_println!("[XMEM] step {} begun, as the phone asked", step as u32);
        let outcome = make(step).await.err().unwrap_or(Outcome::Passed);
        with(|trial| trial.finish(step, outcome));
        match outcome.why() {
            None => log_println!("[XMEM] step {} PASSED", step as u32),
            Some(why) if outcome.number() == 3 => log_println!("[XMEM] step {} FAILED: {}", step as u32, why.word()),
            Some(why) => log_println!("[XMEM] step {} STOPPED: {}", step as u32, why.word()),
        }
    }
}
