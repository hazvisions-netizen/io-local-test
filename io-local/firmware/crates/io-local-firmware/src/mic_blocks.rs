//! The microphone's sound collected in blocks by the DMA unit, in place of the timer that wakes
//! eight thousand times a second (`io_local_hal::mic_blocks`: why, how, and what is written).
//!
//! A switch from Lens (link kind 60), kept in memory only: it is off at every start of the
//! glasses, so a reset it may have caused cannot meet it again. With it off nothing here runs and
//! the microphone opens and reads as it always has. With it on, the microphone is opened again and
//! the unit is tried; if it does not deliver, all it changed is put back, the timer reads in the
//! same opening, and the switch goes off by itself. So it does if the unit stops while it reads.
//! With the pickup open too (`wearer`) the timer reads, and the switch waits.

use core::sync::atomic::{AtomicBool, AtomicU8, Ordering::Relaxed};

use embassy_time::{Duration, Timer};
use io_local_boot::probe_read32 as word;
use io_local_hal::log_println;
use io_local_hal::mic::{self, Bus};
use io_local_hal::mic_blocks::{self, Attempt, Before, Reader, Side, Step, Turn};
use io_local_hal::mic_dma::{self, Tried};
use io_local_hal::mic_stream::FRAME;
use io_local_hal::probe::{self, Word};
use io_local_hal::time::now_us;

use crate::mic_capture::{Changes, Registers};
use crate::mic_clip;

static WANT: AtomicBool = AtomicBool::new(false);
static READING: AtomicBool = AtomicBool::new(false);
/// Why it is not used although it was switched on: a place in `WHY`.
static WHY_AT: AtomicU8 = AtomicU8::new(0);
const WHY: [&str; 11] = [
    "",
    Step::Side.word(),
    Step::Unit.word(),
    Step::Lines.word(),
    Step::Armed.word(),
    Step::Started.word(),
    Step::Arrives.word(),
    Step::Sound.word(),
    "stopped",
    "reset",
    "restart",
];
const STOPPED: u8 = 8;
const RESET: u8 = 9;
const NOT_THIS_START: u8 = 10;

/// The attempts of the last opening, for the lines said every minute: the log only holds a minute.
static mut ATTEMPTS: [Option<Attempt>; 2] = [None; 2];
static mut READER: Reader = Reader::new(0, false);
/// Something was changed in this start and has not all been put back: the note holds how it was.
static OWED: AtomicBool = AtomicBool::new(false);
/// The reset before this start came while the unit was tried, or in its first minute.
static RESET_BY_IT: AtomicBool = AtomicBool::new(false);

#[inline]
pub fn wanted() -> bool {
    WANT.load(Relaxed)
}

/// Whether the unit reads the microphone now.
#[inline]
pub fn reading() -> bool {
    READING.load(Relaxed)
}

fn give_up(why: u8) {
    WANT.store(false, Relaxed);
    WHY_AT.store(why, Relaxed);
}

/// The phone switches it, or only asks. The answer goes into `json`.
pub fn answer(on: Option<bool>, json: &mut heapless::String<192>) {
    match mic_blocks::turn(on, RESET_BY_IT.load(Relaxed)) {
        Turn::No => {}
        Turn::To(on) => {
            WHY_AT.store(0, Relaxed);
            WANT.store(on, Relaxed);
            log_println!("[MIC] dma: the phone switches collecting in blocks {}", if on { "on, until the next start" } else { "off" });
        }
        Turn::Refused => {
            give_up(NOT_THIS_START);
            log_println!("[MIC] dma: collecting in blocks is not switched on in this start: the reset before it was put down to that");
        }
    }
    let why = if wanted() && crate::wearer::open() { "two" } else { WHY[WHY_AT.load(Relaxed) as usize % WHY.len()] };
    mic_blocks::answer(json, wanted(), reading(), why);
}

/// The start found that a reset came while the unit was reading, or being tried. In its first
/// minute (`early`) it is put down to that, and the switch stays off for this whole start.
pub fn cut_short(early: bool) {
    // It may have been switched on in the half minute before this was looked at.
    if early {
        RESET_BY_IT.store(true, Relaxed);
        WANT.store(false, Relaxed);
    }
    WHY_AT.store(RESET, Relaxed);
    log_println!("[MIC] dma: a reset came while the sound was collected in blocks: that is off, as at every start, and what it changed is put back");
}

/// Both channels are being opened: not for the unit.
pub fn not_for_two() {
    log_println!("[MIC] dma: in blocks: not with the pickup open beside the microphone: the timer reads both");
}

/// The registers, with the journal the microphone's opening keeps.
struct Live<'a>(&'a mut Changes);

impl Bus for Live<'_> {
    fn read(&mut self, addr: u32) -> Option<u32> {
        Registers.read(addr)
    }
    fn write(&mut self, addr: u32, value: u32) {
        Registers.write(addr, value);
    }
    fn wait_us(&mut self, us: u32) {
        Registers.wait_us(us);
    }
    fn modify(&mut self, addr: u32, clear: u32, set: u32) -> Option<(u32, u32)> {
        Registers.modify(addr, clear, set)
    }
}

impl Side for Live<'_> {
    fn now_us(&mut self) -> u32 {
        now_us() as u32
    }
    async fn rest_ms(&mut self, ms: u32) {
        Timer::after(Duration::from_millis(ms as u64)).await;
    }
    fn keep(&mut self, before: &Before) {
        // A crash from here to the end of the first minute is this trial's, and the next start
        // is io-local's, with the switch off.
        io_local_boot::blame_trial(true);
        // The note first, then the journal that says there is one.
        OWED.store(true, Relaxed);
        probe::blocks_before_write(before);
        self.0.journal.blocks = true;
        self.0.keep();
        cortex_m::asm::dsb();
    }
    fn owed(&mut self) -> Option<Before> {
        if owed() { probe::blocks_before_read() } else { None }
    }
    fn kept(&mut self, back: bool) {
        said_back(back);
        self.0.journal.blocks = !back;
        self.0.keep();
        io_local_boot::blame_trial(false);
    }
    fn say(&mut self, attempt: &Attempt) {
        log_println!("[MIC] dma: in blocks: {}", attempt);
        // SAFETY: only the microphone's task reads or writes this, and there are two attempts.
        unsafe { (&raw mut ATTEMPTS).cast::<Option<Attempt>>().add((attempt.number as usize - 1) % 2).write(Some(*attempt)) };
    }
}

/// The codec is set up and not started: start it with the unit reading. `false`, with everything
/// as it was, if the unit does not deliver: the timer's start follows.
pub(crate) async fn start(rec: &mut mic_clip::Recording, changes: &mut Changes) -> bool {
    let Some(threshold) = word(mic::CODEC + 0x708).filter(|_| !mic_clip::busy()) else {
        // Off, or the listening task would open the microphone again and again for it.
        give_up(Step::Unit as u8 + 1);
        return false;
    };
    // The older try of the same unit is not made after this one until a cold start: it does not
    // know of the words this one writes.
    probe::dma_tried_write(Tried::Parked);
    // SAFETY: only the microphone's task reads or writes this.
    unsafe { (&raw mut ATTEMPTS).write([None; 2]) };
    let (step, reader) = mic_blocks::start(&mut Live(changes), threshold).await;
    if step != Step::Reads {
        give_up(step as u8 + 1);
        log_println!("[MIC] dma: in blocks: {}: the timer reads, and the switch is off", step.words());
        return false;
    }
    changes.threshold.get_or_insert(threshold);
    // SAFETY: as above.
    unsafe { (&raw mut READER).write(reader) };
    READING.store(true, Relaxed);
    mic_clip::begin_stream_blocks(rec);
    true
}

/// A frame from the unit's ring, if a whole one is waiting.
pub fn take(frame: &mut [i16; FRAME]) -> bool {
    // SAFETY: only the microphone's task reads or writes this.
    let look = unsafe { &mut *(&raw mut READER) }.take(&mut Registers, now_us() as u32, frame);
    mic_clip::count(&look);
    look.whole
}

/// The microphone has been open for a minute: a crash from here on is not put down to this.
pub fn steady() {
    io_local_boot::blame_trial(false);
}

/// The microphone is being closed. The unit is stopped by `put_back`, which `undo` calls.
pub fn ended() {
    READING.store(false, Relaxed);
}

/// The unit has not moved for a second. `true` if it was the one reading: the switch is then off,
/// and the microphone may be opened again at once, for the timer.
pub fn stopped() -> bool {
    if !reading() {
        return false;
    }
    say_now();
    give_up(STOPPED);
    log_println!("[MIC] dma: in blocks: the unit stopped: the switch is off, and the timer reads from the next opening, now");
    true
}

/// Whether this start still has something to put back, after an opening that could not.
pub fn owed() -> bool {
    OWED.load(Relaxed)
}

fn said_back(done: bool) {
    OWED.fetch_and(!done, Relaxed);
    log_println!("[MIC] dma: in blocks: the unit and its lines {}", if done { "are as they were found" } else { "could NOT all be put back" });
}

/// Put back what the note says: the channel, the unit, the lines. The note is this start's or, for
/// `recover`, the one before a reset.
pub fn put_back() -> bool {
    io_local_boot::blame_trial(true);
    let done = probe::blocks_before_read().is_some_and(|before| mic_blocks::put_back(&mut Registers, &before, owed()));
    io_local_boot::blame_trial(false);
    said_back(done);
    done
}

fn say_now() {
    let channel = mic_dma::UNIT + 0x100;
    let r = [channel + 4, channel + 0x10, mic_dma::UNIT + 0x18, mic::CODEC + 0x70C, mic::CODEC + 0x714].map(word);
    log_println!(
        "[MIC] dma: in blocks: the unit is at {} channel {} error {}; the FIFO's flags {} level {}",
        Word(r[0]), Word(r[1]), Word(r[2]), Word(r[3]), Word(r[4])
    );
}

/// For the minute's lines. `false`, and nothing said, if it has not been tried since the start.
pub fn say() -> bool {
    // SAFETY: only the microphone's task reads or writes this.
    let attempts = unsafe { (&raw const ATTEMPTS).read() };
    if attempts.iter().all(Option::is_none) {
        return false;
    }
    if reading() {
        say_now();
    } else {
        log_println!("[MIC] dma: in blocks: not in use{}", if wanted() { " with the pickup open" } else { ", the switch is off" });
    }
    for attempt in attempts.iter().flatten() {
        log_println!("[MIC] dma: in blocks: {}", attempt);
    }
    true
}
