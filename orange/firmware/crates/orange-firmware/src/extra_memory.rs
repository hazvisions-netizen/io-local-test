//! A trial of the extra memory (PSRAM, 64 MiB in stock's map), switched on from the phone
//! (Lens, Maintenance) and off at every start of the glasses. Nothing is moved into the memory:
//! the trial only finds out whether it can be brought up as stock brings it up, how much of it
//! answers, and how fast it is. The steps are stock's own (`orange_hal::psram`).
//!
//! In order: what is there is read and logged, with nothing written. If stock's start has
//! been through before Orange (which is what the glasses show: the controller holds stock's
//! finished words and the delay line is stopped, as stock leaves it), a few words of the
//! memory are written and read back and put back as they were; only if that fails is the
//! delay line locked again and the delays searched for, with the memory's own words alone. If
//! nothing was set up, stock's set-up is made as far as the shared clock words allow. Then
//! the size is found and all of it is tested, every word put back as it was.
//!
//! The first access is made only well after Orange has asked to be started again, and a note
//! of the step being made is kept in the RAM that survives a restart: a trial that was cut
//! short by a restart is not made again, and the next start of Orange says at which step.
//!
//! The words in the clock blocks the whole chip shares are written only if
//! `psram::WRITE_SHARED_CLOCK_WORDS` says so. It says no: the trial then goes past the look
//! only if the memory's clock is found on and slow, and says so if it is not.

use core::cell::Cell;
use core::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};

use critical_section::Mutex;
use embassy_time::{Duration, Timer};
use orange_hal::psram::{self, Bad, Bus, Look, Next, Plan, Refused, Search, Sweep, Tuned};
use orange_hal::{ispi, log_println, time};

/// Nothing is written until the boot latch has been re-armed (as the microphone test waits).
/// Whether the memory may be touched in the state the glasses show (clock on and fast).
///
/// Why it probably hung (analysis, 27 Dec 2026; not proven on the glasses). The memory's clock
/// word (AON 4C) selects the 200 MHz PLL, and stock asks for that PLL with CMU E4 = 2, then
/// 0x20 (stock main image, file offset 0x1B040, called from 0xAFF0). Orange is started at
/// BOOT2's hand-over and runs from the doubled oscillator (`orange_hal::clock`); nothing in
/// Orange asks for a PLL. If the PLL is off, the controller's registers still answer (they are
/// on the bus clock) but an access to the memory itself never ends: the processor waits in
/// that one load with no interrupt taken, so neither the executor nor the watchdog's interrupt
/// runs. Before this is switched on again: read CMU E4 (stock reads it at 0x1B094; bit 1 the
/// PLL powered, bit 5 its output on) and touch nothing unless both are set.
const TOUCH_AS_FOUND: bool = false;
const QUIET_AFTER_BOOT_MS: u64 = 75_000;
const _: () = assert!(QUIET_AFTER_BOOT_MS >= crate::mic_capture::CHANGE_AFTER_MS);

/// The note that survives a warm restart: one word of retained RAM that nothing else uses
/// (the audio store's are at +0x1800, the backup's at +0x180C).
const NOTE: u32 = orange_pac::mem::BOOT_RECORD_ADDR + 0x1840;
/// "XMT" and the step being made; "XMC" and the step a trial was cut short at.
const TRYING: u32 = 0x584D_5400;
const CUT: u32 = 0x584D_4300;

/// The steps, as the note and the log name them.
const LOOK: u32 = 1;
const FIRST_WORDS: u32 = 2;
const SIZE: u32 = 3;
const ALL: u32 = 4;
const SEARCH: u32 = 5;
const SET_UP: u32 = 6;

fn step_name(step: u32) -> &'static str {
    match step {
        LOOK => "reading the registers",
        FIRST_WORDS => "the first read and write of the memory",
        SIZE => "finding its size",
        ALL => "testing all of it",
        SEARCH => "locking the delay line and searching for the delays",
        SET_UP => "stock's set-up",
        _ => "an unknown step",
    }
}

/// Note the step about to be made, before it is made.
fn step(step: u32) {
    // SAFETY: one word of retained RAM kept for this.
    unsafe { orange_pac::write32(NOTE, TRYING | step) };
    log_println!("[XMEM] step {}: {}", step, step_name(step));
}

/// For the phone and the log. 0 off, 1 switched on and not finished, 2 looked and went no
/// further, 3 it works, 4 a word did not read back, 5 a trial was cut short by a restart and
/// is not made again, 6 it was brought up before Orange started and is in use.
static STATE: AtomicU32 = AtomicU32::new(0);
/// The step a trial was cut short at by a restart, from the note.
static CUT_AT: AtomicU32 = AtomicU32::new(0);
static WANTED: AtomicBool = AtomicBool::new(false);
static NAMED: AtomicBool = AtomicBool::new(false);
static OUTCOME: Mutex<Cell<Outcome>> = Mutex::new(Cell::new(Outcome::None));
static LOOKED: Mutex<Cell<Option<Look>>> = Mutex::new(Cell::new(None));

#[derive(Clone, Copy)]
enum Outcome {
    None,
    Refused(Refused),
    /// Bytes that answer, how it came to work (0 as found, 1 after a new search, 2 after
    /// stock's set-up), the delays in use, and KiB a second written and read.
    Works(u32, u8, [u8; 3], u32, u32),
    Failed(u32, Bad),
    InUse(u32),
}

/// The phone says whether the trial is wanted.
pub fn allow(on: bool) {
    NAMED.store(true, Relaxed);
    if WANTED.swap(on, Relaxed) != on {
        log_println!("[XMEM] the phone switched the extra memory trial {}", if on { "on" } else { "off" });
    }
}

/// For the phone, once it has named the switch: the state, and the megabytes found above it.
pub fn told() -> Option<u32> {
    if !NAMED.load(Relaxed) {
        return None;
    }
    let mib = match critical_section::with(|cs| OUTCOME.borrow(cs).get()) {
        Outcome::Works(bytes, ..) => bytes >> 20,
        _ => 0,
    };
    Some(STATE.load(Relaxed) | mib << 8)
}

struct Real;

impl Bus for Real {
    fn read(&mut self, addr: u32) -> u32 {
        // SAFETY: a register of the memory's controller or PHY, or a clock word stock reads.
        unsafe { orange_pac::read32(addr) }
    }
    fn write(&mut self, addr: u32, value: u32) {
        // SAFETY: as above; `psram::run` refuses the shared clock words unless allowed.
        unsafe { orange_pac::write32(addr, value) }
    }
    fn analog_read(&mut self, reg: u8) -> Option<u16> {
        ispi::try_read_reg(ispi::SLAVE_ANA, reg as u16)
    }
    fn analog_write(&mut self, reg: u8, value: u16) -> bool {
        ispi::try_write_reg(ispi::SLAVE_ANA, reg as u16, value)
    }
    fn wait_us(&mut self, us: u32) {
        time::delay_us(us);
    }
    fn mem_read(&mut self, addr: u32) -> u32 {
        // SAFETY: inside the memory's uncached range, which the MPU maps (region 11).
        unsafe { orange_pac::read32(addr) }
    }
    fn mem_write(&mut self, addr: u32, value: u32) {
        // SAFETY: as above; nothing of Orange's is in this memory when the trial writes.
        unsafe { orange_pac::write32(addr, value) }
    }
    fn settle(&mut self) {
        cortex_m::asm::dsb();
    }
}

fn say_look(look: &Look) {
    struct Word(Option<u16>);
    impl core::fmt::Display for Word {
        fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
            match self.0 {
                Some(word) => write!(f, "{:04X}", word),
                None => f.write_str("none"),
            }
        }
    }
    let (c, p, k, a, l) = (look.control, look.phy, look.clock, look.analog, look.last);
    log_println!(
        "[XMEM] found: controller 00={:08X} 20={:08X} 24={:08X} A4={:08X} E8={:08X} status={:08X} B0={:08X} 288={:08X} 290={:08X} 298={:08X} 2A0={:08X}; PHY 44={:08X} 50={:08X}; clock words AON 4C={:08X} 150={:08X} 1A8={:08X} 184={:08X} 188={:08X} CMU 180={:08X}",
        c[0], c[1], c[2], c[3], c[4], c[5], l[0], l[1], l[2], l[3], l[4], p[0], p[1], k[0], k[1], k[2], k[3], k[4], k[5]
    );
    log_println!(
        "[XMEM] found: analog 51={} 52={} 05={} 06={} 15={} 16={}; clock {}, {}; {}",
        Word(a[0]), Word(a[1]), Word(a[2]), Word(a[3]), Word(a[4]), Word(a[5]),
        if look.clock_on() { "on" } else { "off" },
        match look.speed() {
            psram::Speed::Slow => "24 MHz",
            psram::Speed::Fast => "200 MHz",
            psram::Speed::Other => "another speed",
        },
        if look.brought_up() {
            "brought up, the line locked"
        } else if look.finished() {
            "stock's start has been through and stopped the line"
        } else {
            "not brought up"
        }
    );
}

fn say_outcome(outcome: Outcome) {
    match outcome {
        Outcome::None => log_println!("[XMEM] trial on: not finished yet"),
        Outcome::Refused(why) => log_println!(
            "[XMEM] NOT brought up: {:?}{}",
            why,
            match why {
                Refused::ClockOff | Refused::ClockNotSlow(_) | Refused::GatesNotSet(..) | Refused::SharedWord(_) =>
                    " (it needs the shared clock words, which are not written: psram::WRITE_SHARED_CLOCK_WORDS)",
                _ => "",
            }
        ),
        Outcome::Works(bytes, how, delays, wrote, read) => log_println!(
            "[XMEM] works {}: {} MiB answer and read back whole, every word put back; {} KiB/s written, {} KiB/s read (uncached); delays {:?}",
            ["as found, nothing but the memory written", "after a new search for the delays", "after stock's set-up"][how as usize % 3],
            bytes >> 20, wrote, read, delays
        ),
        Outcome::Failed(bytes, bad) => log_println!(
            "[XMEM] FAILED: of {} MiB that answer, the word at {:08X} read {:08X}, not {:08X}",
            bytes >> 20, bad.addr, bad.read, bad.want
        ),
        Outcome::InUse(read) => log_println!(
            "[XMEM] already brought up when Orange started and in use: left alone; {} KiB/s read (uncached)",
            read
        ),
    }
}

/// With the once-a-minute power line while the trial is on: the log in RAM holds a minute.
pub fn say_again() {
    if !WANTED.load(Relaxed) {
        return;
    }
    if STATE.load(Relaxed) == 5 {
        say_cut(CUT_AT.load(Relaxed));
        return;
    }
    if let Some(look) = critical_section::with(|cs| LOOKED.borrow(cs).get()) {
        say_look(&look);
    }
    say_outcome(critical_section::with(|cs| OUTCOME.borrow(cs).get()));
}

fn say_cut(at: u32) {
    log_println!(
        "[XMEM] the last trial was cut short by a restart at step {} ({}): not made again until the glasses lose power",
        at, step_name(at)
    );
}

fn end(state: u32, outcome: Outcome) {
    critical_section::with(|cs| OUTCOME.borrow(cs).set(outcome));
    STATE.store(state, Relaxed);
    say_outcome(outcome);
}

/// Between pieces of work (some milliseconds each): let everything else run.
async fn breathe() {
    Timer::after(Duration::from_millis(10)).await;
}

/// KiB a second written and read over the first 64 KiB, every word written with what it held.
fn rates(bus: &mut Real) -> (u32, u32) {
    let words = 0..0x4000u32;
    let start = time::now_us();
    for word in words.clone() {
        let _ = bus.mem_read(psram::BASE + word * 4);
    }
    let read_us = (time::now_us() - start).max(1);
    let start = time::now_us();
    for word in words {
        let held = bus.mem_read(psram::BASE + word * 4);
        bus.mem_write(psram::BASE + word * 4, held);
    }
    let write_us = (time::now_us() - start).saturating_sub(read_us).max(1);
    ((64 * 1_000_000 / write_us) as u32, (64 * 1_000_000 / read_us) as u32)
}

/// The memory answers: its size, its speed, and all of it tested and left as it was.
async fn check(bus: &mut Real, how: u8) -> (u32, Outcome) {
    step(SIZE);
    let bytes = psram::size_kept(bus);
    log_println!("[XMEM] {} KiB answer", bytes >> 10);
    step(ALL);
    let (wrote, read) = rates(bus);
    let mut sweep = Sweep::new(psram::BASE, bytes);
    let mut said = 0;
    loop {
        match sweep.step(bus, 256) {
            Ok(true) => {}
            Ok(false) => break,
            Err(bad) => return (4, Outcome::Failed(bytes, bad)),
        }
        let done = sweep.done_permille() / 250;
        if done != said {
            said = done;
            log_println!("[XMEM] testing {} MiB: {}%", bytes >> 20, done * 25);
        }
        breathe().await;
    }
    let delays = psram::look(bus).delays().unwrap_or_default();
    (3, Outcome::Works(bytes, how, delays, wrote, read))
}

/// Stock's search for the delays at the speed the clock runs at.
async fn search(bus: &mut Real, hz: u32) -> Result<Tuned, Refused> {
    let mut search = Search::begin(bus, hz)?;
    while search.row(bus)? {
        breathe().await;
    }
    search.finish(bus)
}

async fn trial() {
    let mut bus = Real;
    // From here a restart means the trial did it: it is not made again.
    step(LOOK);
    let outcome = attempt(&mut bus).await;
    // SAFETY: one word of retained RAM kept for this.
    unsafe { orange_pac::write32(NOTE, 0) };
    end(outcome.0, outcome.1);
}

async fn attempt(bus: &mut Real) -> (u32, Outcome) {
    let look = psram::look(bus);
    critical_section::with(|cs| LOOKED.borrow(cs).set(Some(look)));
    say_look(&look);
    let shared = psram::WRITE_SHARED_CLOCK_WORDS;
    match psram::next(&look, shared) {
        Next::InUse => {
            // Orange's fonts are in it: read only.
            let before = time::now_us();
            for word in 0..0x4000 {
                let _ = bus.mem_read(psram::BASE + word * 4);
            }
            let us = (time::now_us() - before).max(1);
            (6, Outcome::InUse((64 * 1_000_000 / us) as u32))
        }
        Next::Refuse(why) => (2, Outcome::Refused(why)),
        // On 27 Dec 2026 the glasses went dead about when this first touch was due, and only a
        // held button brought them back: no touch of the memory until that is understood.
        Next::AsFound(_) if !TOUCH_AS_FOUND => (2, Outcome::Refused(psram::Refused::ClockNotSlow(look.clock[0]))),
        Next::AsFound(hz) => {
            step(FIRST_WORDS);
            let bad = match psram::probe(bus, &psram::PROBE_AT) {
                Ok(()) => {
                    log_println!("[XMEM] the first words read back, as found");
                    return check(bus, 0).await;
                }
                Err(bad) => bad,
            };
            log_println!(
                "[XMEM] as found the word at {:08X} read {:08X}, not {:08X}: the delay line is locked again at {} MHz",
                bad.addr, bad.read, bad.want, hz / 1_000_000
            );
            step(SEARCH);
            let kept = match psram::delays_kept(bus) {
                Ok(kept) => kept,
                Err(why) => return (2, Outcome::Refused(why)),
            };
            match search(bus, hz).await {
                Ok(tuned) => log_println!("[XMEM] delay line {} taps, patch {:?} in steps of {}", tuned.count, tuned.patch, tuned.step),
                Err(why) => {
                    psram::put_delays(bus, &kept);
                    return (2, Outcome::Refused(why));
                }
            }
            step(FIRST_WORDS);
            match psram::probe(bus, &psram::PROBE_AT) {
                Ok(()) => check(bus, 1).await,
                Err(bad) => {
                    psram::put_delays(bus, &kept);
                    (4, Outcome::Failed(0, bad))
                }
            }
        }
        Next::SetUp(plan) => {
            step(SET_UP);
            log_println!(
                "[XMEM] bringing it up: {}",
                match plan {
                    Plan::Stock => "as stock, with the shared clock words, to run at 200 MHz",
                    Plan::SlowAsFound => "at 24 MHz as its clock was found, no shared clock word written",
                }
            );
            let made = async {
                psram::set_up(bus, plan, shared)?;
                breathe().await;
                let tuned = search(bus, plan.run_hz()).await?;
                psram::run(bus, psram::LAST, shared)?;
                Ok::<Tuned, Refused>(tuned)
            };
            if let Err(why) = made.await {
                return (2, Outcome::Refused(why));
            }
            step(FIRST_WORDS);
            match psram::probe(bus, &psram::PROBE_AT) {
                Ok(()) => check(bus, 2).await,
                Err(bad) => (4, Outcome::Failed(0, bad)),
            }
        }
    }
}

/// The trial's own task: it waits to be switched on, makes the trial once, and then only
/// keeps the answer.
#[embassy_executor::task]
pub async fn task() {
    // SAFETY: one word of retained RAM kept for this.
    let cut = unsafe { orange_pac::read32(NOTE) };
    if cut & !0xFF == TRYING || cut & !0xFF == CUT {
        unsafe { orange_pac::write32(NOTE, CUT | (cut & 0xFF)) };
        CUT_AT.store(cut & 0xFF, Relaxed);
        STATE.store(5, Relaxed);
        say_cut(cut & 0xFF);
        return;
    }
    loop {
        Timer::after(Duration::from_secs(2)).await;
        STATE.store(WANTED.load(Relaxed) as u32, Relaxed);
        if !WANTED.load(Relaxed) {
            continue;
        }
        if orange_boot::guard::trial_elapsed_ms() < QUIET_AFTER_BOOT_MS || crate::FAST_OTA_ACTIVE.load(Relaxed) {
            continue;
        }
        trial().await;
        return;
    }
}
