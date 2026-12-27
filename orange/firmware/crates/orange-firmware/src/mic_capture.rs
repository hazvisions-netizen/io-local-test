//! The microphone: opened, read and put back. For a test, when the phone asks for one (one
//! clip of four seconds, kept in memory for the phone to fetch), and for listening
//! (`mic_live`), for as long as it is wanted. Nothing here runs unless asked, except putting
//! back what a reset had cut short.
//!
//! Opens the codec's power, clock and reset, switches on the codec's crystal clock bit in the
//! analog chip, sets the codec up for one digital microphone at 16 kHz the way stock does,
//! switches its supply on in the PMU, routes its two pads, reads (`mic_clip`), and puts
//! everything back. This is the order that gave speech on the glasses; it is kept exactly.
//!
//! The pin stock's start-up drives for the microphones' regulator (0x4D) is not touched: speech
//! was recognised from a clip taken with it as it is found. A journal from an older build that
//! says the pin was changed is still put back.
//!
//! The steps are in `orange_hal::mic`; this file is the order they are made in, the real
//! registers they are made on, and the log. Whatever happens, the way out is through `undo`.

use embassy_time::{Duration, Timer};
use orange_boot::probe_read32 as word;
use orange_hal::log_println;
use orange_hal::mic::{self, Bus, Journal, Op, PinBefore, SpiStep, Stopped, ops};
use orange_hal::mic_dma::{self, Tried, Verdict};
use orange_hal::probe::{self, Reg, Word};
use orange_hal::time::{delay_us, now_us};

use core::sync::atomic::{AtomicBool, Ordering::Relaxed};

use crate::mic_clip::{self, Recording};

/// Nothing that changes the chip is done before this long after the start: by then Orange has
/// asked to be started again, so a hang ends in Orange and not in stock.
pub const CHANGE_AFTER_MS: u64 = 75_000;
/// About how long a test takes, for the phone: stopping the stream if it runs, opening, the
/// clip, closing and working out the numbers.
const TEST_MS: u32 = 6_500;

/// The task has done what it does at the start (and put back what a cut-short test left).
static READY: AtomicBool = AtomicBool::new(false);
/// A test was cut short by a reset; none is run again until the note about it is gone.
static BLOCKED: AtomicBool = AtomicBool::new(false);
static ASKED: AtomicBool = AtomicBool::new(false);
static RUNNING: AtomicBool = AtomicBool::new(false);
/// The pair the phone named with its request (0xFF none, 0xFE one there is not), and the pair
/// of the test that was accepted last.
static PAIR_NAMED: core::sync::atomic::AtomicU8 = core::sync::atomic::AtomicU8::new(0xFF);
static PAIR: core::sync::atomic::AtomicU8 = core::sync::atomic::AtomicU8::new(0xFF);

/// The request that comes next names this pair (or none). Called before [`ask`].
pub fn name_pair(pair: Option<u32>) {
    PAIR_NAMED.store(
        match pair {
            None => 0xFF,
            Some(pair) if (pair as usize) < mic::PAIRS.len() => pair as u8,
            Some(_) => 0xFE,
        },
        Relaxed,
    );
}

/// Whether the test accepted last is of a pair: its clip is twice as long.
pub fn pair_asked() -> bool {
    pair_now().is_some()
}

fn pair_now() -> Option<mic::Pair> {
    mic::PAIRS.get(PAIR.load(Relaxed) as usize).copied()
}

/// The task is ready for requests; `blocked` if a test was cut short by a reset.
pub fn ready(blocked: bool) {
    BLOCKED.store(blocked, Relaxed);
    READY.store(true, Relaxed);
}

/// Why a test cannot be started now, if it cannot: the word the phone is told.
pub fn refusal(update_running: bool) -> Option<&'static str> {
    if update_running {
        Some("update")
    } else if ASKED.load(Relaxed) || RUNNING.load(Relaxed) || (mic_clip::busy() && !mic_clip::streaming()) {
        Some("busy")
    } else if BLOCKED.load(Relaxed) {
        Some("blocked")
    } else if !READY.load(Relaxed)
        || orange_boot::guard::trial_elapsed_ms() < CHANGE_AFTER_MS
        || orange_boot::boot_latch_armed() == Some(false)
    {
        Some("early")
    } else {
        None
    }
}

/// The phone asks for a test. The answer for it goes into `json`.
pub fn ask(update_running: bool, json: &mut heapless::String<192>) {
    use core::fmt::Write;
    let named = PAIR_NAMED.swap(0xFF, Relaxed);
    match refusal(update_running).or((named == 0xFE).then_some("pair")) {
        Some(why) => {
            let _ = write!(json, "{{\"ok\":0,\"err\":\"{}\"}}", why);
            log_println!("[MIC] test asked for, refused: {}", why);
        }
        None => {
            PAIR.store(named, Relaxed);
            ASKED.store(true, Relaxed);
            let _ = write!(json, "{{\"ok\":1,\"ms\":{}}}", TEST_MS);
        }
    }
}

/// Whether a test has been asked for and is waiting to start.
pub fn asked() -> bool {
    ASKED.load(Relaxed)
}

/// Whether a test was cut short by a reset, so that nothing is opened again for now.
pub fn blocked() -> bool {
    BLOCKED.load(Relaxed)
}

/// Whether the start's own work is done, enough time has gone by and Orange has asked to be
/// started again: the three things every change waits for.
pub fn may_change() -> bool {
    READY.load(Relaxed)
        && orange_boot::guard::trial_elapsed_ms() >= CHANGE_AFTER_MS
        && orange_boot::boot_latch_armed() != Some(false)
}

/// Whether a test has been asked for and not yet started. Taking the answer starts it.
pub fn take_request() -> bool {
    if ASKED.load(Relaxed) {
        RUNNING.store(true, Relaxed);
        ASKED.store(false, Relaxed);
        true
    } else {
        false
    }
}

const CODEC_WORDS: [u32; 8] = [0x000, 0x080, 0x0C4, 0x0C8, 0x700, 0x780, 0x7B0, 0x7C0];

/// The real registers. Every read is the guarded one, so a word that is not there is an answer
/// and not a crash; a change to a word is made with interrupts held off, as stock makes them.
pub(crate) struct Registers;

impl Bus for Registers {
    fn read(&mut self, addr: u32) -> Option<u32> {
        word(addr)
    }
    fn write(&mut self, addr: u32, value: u32) {
        // SAFETY: `mic::run` reads every word before it writes it, and the gate's words are the
        // ones `mic_probe_task` has already written on these glasses.
        unsafe { core::ptr::write_volatile(addr as *mut u32, value) };
        cortex_m::asm::dsb();
    }
    fn wait_us(&mut self, us: u32) {
        delay_us(us);
    }
    fn modify(&mut self, addr: u32, clear: u32, set: u32) -> Option<(u32, u32)> {
        critical_section::with(|_| {
            let old = word(addr)?;
            let new = (old & !clear) | set;
            self.write(addr, new);
            Some((old, new))
        })
    }
}

/// The whole capture, as it is told in the log and told again.
#[derive(Clone, Copy)]
pub struct Report {
    pub ran: bool,
    pub pmu_ids: [Option<u16>; 2],
    pub pmu_kind: Option<u8>,
    /// Words written while setting up, or where it stopped: which list, and the step.
    pub setup: Result<u32, (&'static str, Stopped)>,
    /// Why it went no further, if it did not get to listening.
    pub stop: Option<&'static str>,
    /// The codec words read back once started.
    pub codec: [Option<u32>; 8],
    /// The supply registers and the analog chip's clock register, read back once started.
    pub spi: [Option<u16>; 3],
    /// The recording.
    pub rec: Recording,
    /// Things not put back, if any. Zero is the only good value.
    pub not_undone: u32,
    /// Power word, the shared clock word, the reset word, the clock status, the codec's first
    /// word, after everything was put back.
    pub end: [Option<u32>; 5],
}

impl Report {
    pub const fn new() -> Self {
        Self {
            ran: false,
            pmu_ids: [None; 2],
            pmu_kind: None,
            setup: Ok(0),
            stop: None,
            codec: [None; 8],
            spi: [None; 3],
            rec: Recording::new(),
            not_undone: 0,
            end: [None; 5],
        }
    }
}

/// Say the result. The same words the first time and every time after; nothing is read.
pub fn say(report: &Report) {
    if !report.ran {
        return;
    }
    log_println!(
        "[MIC] cap pmu id={}/{} type={}",
        Reg(report.pmu_ids[0]),
        Reg(report.pmu_ids[1]),
        report.pmu_kind.unwrap_or(0)
    );
    match (report.setup, report.stop) {
        (Err((list, stopped)), _) => log_println!(
            "[MIC] cap cfg stopped in {} at step {}, word {:08X} did not answer",
            list, stopped.step, stopped.addr
        ),
        (Ok(_), Some(why)) => log_println!("[MIC] cap stopped: {}", why),
        (Ok(words), None) => log_println!("[MIC] cap cfg ok, {} words", words),
    }
    let c = &report.codec;
    log_println!(
        "[MIC] cap regs 000={} 080={} 0C4={} 0C8={} 700={} 780={} 7B0={} 7C0={}",
        Word(c[0]), Word(c[1]), Word(c[2]), Word(c[3]), Word(c[4]), Word(c[5]), Word(c[6]), Word(c[7])
    );
    log_println!(
        "[MIC] cap pmu 3B={} 39={} s1.06={}",
        Reg(report.spi[0]),
        Reg(report.spi[1]),
        Reg(report.spi[2])
    );
    mic_clip::say(&report.rec);
    let e = &report.end;
    log_println!(
        "[MIC] cap end psc6C={} aon58={} aonCC={} cmu17C={} codec000={}, {} not put back",
        Word(e[0]), Word(e[1]), Word(e[2]), Word(e[3]), Word(e[4]), report.not_undone
    );
}

/// What this run has changed, kept where the next start can find it.
struct Changes {
    journal: Journal,
    /// The codec has had words written and must be stopped and closed.
    codec_touched: bool,
    /// A second channel was set up (the pairs test), so the stop takes both off.
    second: Option<mic::Pair>,
    /// The FIFO's threshold word (0x708) as it read before the pairs test's probe wrote it.
    threshold: Option<u32>,
}

/// Run a list of codec steps, with a second channel's steps in their places if there is one.
fn steps_for(name: &'static str, list: &[Op], second: Option<mic::Pair>) -> Result<u32, (&'static str, Stopped)> {
    let Some(pair) = second else {
        return steps(name, list);
    };
    let mut both = [Op::Us(0); mic::PAIR_STEPS];
    let count = mic::with_second(list, pair.select, &mut both);
    // A list that did not fit is not run in part: the one-channel list is, and the clip shows it.
    steps(name, if count == 0 { list } else { &both[..count] })
}

fn pads2_now(clock_pad: u8) -> u16 {
    let (clock, data) = (probe::pad_pulls(clock_pad), probe::pad_pulls(clock_pad + 1));
    mic::pads_pack(probe::pad_function(clock_pad), probe::pad_function(clock_pad + 1), [clock.0, clock.1, data.0, data.1])
}

fn pads2_back(clock_pad: u8, packed: u16) {
    let (clock_fn, data_fn, pulls) = mic::pads_unpack(packed);
    probe::pad_set(clock_pad, clock_fn, (pulls[0], pulls[1]));
    probe::pad_set(clock_pad + 1, data_fn, (pulls[2], pulls[3]));
    log_println!(
        "[MIC] cap pads back {:02X}={:X} {:02X}={:X}",
        clock_pad,
        probe::pad_function(clock_pad),
        clock_pad + 1,
        probe::pad_function(clock_pad + 1)
    );
}

impl Changes {
    fn keep(&self) {
        probe::journal_write(&self.journal);
    }

    /// One register change on the internal SPI: read it, note what it was where a reset cannot
    /// lose it, then write. A register that does not answer is not written.
    fn spi_on(&mut self, step: SpiStep) -> bool {
        let Some(old) = probe::spi_reg(step.slave, step.reg).0 else {
            log_println!("[MIC] cap spi s{}.{:02X} did not answer: not written", step.slave, step.reg);
            return false;
        };
        if !self.journal.note_spi(step, old) {
            return false;
        }
        self.keep();
        match probe::spi_change(step) {
            Some((was, now)) => {
                log_println!("[MIC] cap spi s{}.{:02X} {:04X}->{:04X}", step.slave, step.reg, was, now);
                true
            }
            None => {
                log_println!("[MIC] cap spi s{}.{:02X} did not answer: not written", step.slave, step.reg);
                false
            }
        }
    }
}

/// Put back one register change, trying a few times. `false` if it could not be.
async fn spi_off(step: SpiStep, before: u16) -> bool {
    for _ in 0..3 {
        if let Some((was, now)) = probe::spi_put_back(step, before) {
            log_println!("[MIC] cap spi s{}.{:02X} {:04X}->{:04X} (back)", step.slave, step.reg, was, now);
            return true;
        }
        Timer::after(Duration::from_millis(5)).await;
    }
    log_println!("[MIC] cap spi s{}.{:02X} NOT put back (wanted {:04X})", step.slave, step.reg, before);
    false
}

fn pads_now() -> u16 {
    let (clock, data) = (probe::pad_pulls(mic::PDM_CLOCK_PAD), probe::pad_pulls(mic::PDM_DATA_PAD));
    mic::pads_pack(
        probe::pad_function(mic::PDM_CLOCK_PAD),
        probe::pad_function(mic::PDM_DATA_PAD),
        [clock.0, clock.1, data.0, data.1],
    )
}

fn pads_back(packed: u16) {
    let (clock_fn, data_fn, pulls) = mic::pads_unpack(packed);
    probe::pad_set(mic::PDM_CLOCK_PAD, clock_fn, (pulls[0], pulls[1]));
    probe::pad_set(mic::PDM_DATA_PAD, data_fn, (pulls[2], pulls[3]));
    log_println!(
        "[MIC] cap pads back 42={:X} 43={:X}",
        probe::pad_function(mic::PDM_CLOCK_PAD),
        probe::pad_function(mic::PDM_DATA_PAD)
    );
}

/// Run a list of codec steps; say where it stopped if it did.
fn steps(name: &'static str, list: &[Op]) -> Result<u32, (&'static str, Stopped)> {
    mic::run(&mut Registers, list).map_err(|stopped| (name, stopped))
}

/// What the microphone is opened for.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Use {
    /// One clip into the staging buffer, for the test.
    Clip,
    /// Sound for as long as it is wanted, into `mic_clip`'s ring of samples.
    Stream,
}

/// Set up and start, with the reader running. Returns whether sound is being read; whatever
/// `changes` says has been changed either way, and `undo` follows.
async fn setup(r: &mut Report, changes: &mut Changes, what: Use, buffer: (*mut u8, usize), update_running: bool) -> bool {
    // Stock's order: the clock bit in the analog chip, the gate (open already), the codec, the
    // supply, the start.
    if !changes.spi_on(mic::CRYSTAL_CLOCK_ON) {
        r.stop = Some("the analog chip's clock register did not answer");
        return false;
    }

    changes.codec_touched = true;
    // The pairs test only: a second channel beside the first. Listening never has one.
    let second = if what == Use::Clip { pair_now() } else { None };
    changes.second = second;
    mic_clip::set_pair(second.map(|_| PAIR.load(Relaxed)));
    let mut written = 0u32;
    for (name, list) in [("open", ops::OPEN), ("setup", ops::SETUP)] {
        match steps_for(name, list, second) {
            Ok(n) => written += n,
            Err(stopped) => {
                r.setup = Err(stopped);
                return false;
            }
        }
    }

    // The microphone supply in the PMU, then the millisecond stock gives it (two here).
    for step in mic::VMIC_ON {
        if !changes.spi_on(step) {
            r.stop = Some("the PMU did not answer: supply not switched on");
            return false;
        }
    }
    Timer::after(Duration::from_millis(2)).await;

    match steps("start", ops::START_A) {
        Ok(n) => written += n,
        Err(stopped) => {
            r.setup = Err(stopped);
            return false;
        }
    }

    // The two pads: clock out, data in, no pulls, as stock sets them for this microphone.
    let before = pads_now();
    changes.journal.pads = Some(before);
    changes.keep();
    probe::pad_set(mic::PDM_CLOCK_PAD, mic::PDM_PAD_FUNCTION, (false, false));
    probe::pad_set(mic::PDM_DATA_PAD, mic::PDM_PAD_FUNCTION, (false, false));
    let (was_clock, was_data, _) = mic::pads_unpack(before);
    log_println!(
        "[MIC] cap pads 42 {:X}->{:X}, 43 {:X}->{:X}",
        was_clock,
        probe::pad_function(mic::PDM_CLOCK_PAD),
        was_data,
        probe::pad_function(mic::PDM_DATA_PAD)
    );
    // The second pickup's line, if it is not the first one's: the same function, no pulls,
    // noted first where a reset cannot lose it.
    if let Some(pair) = second.filter(|pair| pair.clock_pad != 0) {
        let before = pads2_now(pair.clock_pad);
        changes.journal.pads2 = Some((pair.clock_pad, before));
        changes.keep();
        probe::pad_set(pair.clock_pad, mic::PDM_PAD_FUNCTION, (false, false));
        probe::pad_set(pair.clock_pad + 1, mic::PDM_PAD_FUNCTION, (false, false));
        let (was_clock, was_data, _) = mic::pads_unpack(before);
        log_println!(
            "[MIC] cap pads {:02X} {:X}->{:X}, {:02X} {:X}->{:X}",
            pair.clock_pad,
            was_clock,
            probe::pad_function(pair.clock_pad),
            pair.clock_pad + 1,
            was_data,
            probe::pad_function(pair.clock_pad + 1)
        );
    }

    // The reader is started before the stream, so that the FIFO is never left to fill.
    let reading = match what {
        Use::Clip => mic_clip::begin(&mut r.rec, buffer.0, buffer.1, update_running),
        Use::Stream => {
            if dma_try(r, changes).await {
                r.setup = Ok(written);
                log_println!("[MIC] cap cfg ok, {} words, then the start with DMA", written);
                return true;
            }
            mic_clip::begin_stream(&mut r.rec)
        }
    };
    match steps_for("start", ops::START_B, second) {
        Ok(n) => written += n,
        Err(stopped) => {
            r.setup = Err(stopped);
            mic_clip::end(&mut r.rec);
            return false;
        }
    }
    r.setup = Ok(written);
    log_println!("[MIC] cap cfg ok, {} words", written);
    if second.is_some() {
        // Stock's running state for two channels: 088=00000260 0C8=2AA800xx 7C0=00330000 7C4=00000010.
        log_println!(
            "[MIC] pair regs 088={} 0C4={} 0C8={} 700={} 780={} 7B0={} 7C0={} 7C4={}",
            Word(word(mic::CODEC + 0x088)),
            Word(word(mic::CODEC + 0x0C4)),
            Word(word(mic::CODEC + 0x0C8)),
            Word(word(mic::CODEC + 0x700)),
            Word(word(mic::CODEC + 0x780)),
            Word(word(mic::CODEC + 0x7B0)),
            Word(word(mic::CODEC + 0x7C0)),
            Word(word(mic::CODEC + 0x7C4))
        );
    }
    if second.is_some() && reading {
        pair_probe(changes).await;
    }
    reading
}

/// The cheaper reader: the DMA unit tried in place of the timer, once per cold start
/// (`orange_hal::mic_dma`). Each stage arms its channel before the codec is started, starts the
/// codec in stock's order with its DMA request on, and looks four times in a fifth of a second.
/// One that delivers is kept (`true`: the listening task reads the unit's ring, and `undo` and
/// `mic_clip::end` put everything back at the close). One that does not has the codec's start
/// and the unit put back before the next; after the last the timer reads as it always has, and
/// nothing is tried again until a cold start. A stage that delivered is used again at each
/// opening, by the same test.
async fn dma_try(r: &mut Report, changes: &mut Changes) -> bool {
    let tried = probe::dma_tried_read();
    let Some(threshold) = word(mic::CODEC + 0x708).filter(|_| tried != Tried::Parked && !mic_clip::busy()) else {
        return false;
    };
    let stages = match tried {
        Tried::Good(stage) => stage as usize..stage as usize + 1,
        _ => 0..mic_dma::STAGES.len(),
    };
    if tried != Tried::Never {
        // A reset may have left a channel of ours running.
        for channel in 0..2 {
            if mic_dma::ours(&mut Registers, channel) {
                mic_dma::stop(&mut Registers, channel);
                log_println!("[MIC] dma: channel {} was still running from before the reset: stopped", channel);
            }
        }
    }
    if tried == Tried::Trying {
        probe::dma_tried_write(Tried::Parked);
        log_println!("[MIC] dma: the last start was cut short during the try: the cheaper reader is parked until the next cold start");
        return false;
    }
    probe::dma_tried_write(Tried::Trying);
    // The unit's interrupt bits as stock has them, unless its line is enabled on this processor.
    let interrupts = !probe::nvic_state(mic_dma::UNIT_IRQ).0;
    for at in stages {
        let stage = mic_dma::STAGES[at];
        let mut run = mic_dma::Run::new(stage);
        let found = mic_dma::open(&mut Registers);
        if found.is_none() {
            run.verdict = Verdict::Silent;
        } else if run.arm(&mut Registers, interrupts) {
            if steps("start", ops::START_B_DMA).is_ok() {
                for look in 0..4 {
                    Timer::after(Duration::from_millis(50)).await;
                    run.look(&mut Registers, look, now_us() as u32);
                }
                run.judge(&mut Registers);
            } else {
                run.verdict = Verdict::Silent;
            }
        }
        log_println!("[MIC] dma: stage {} of 3, unit+30 found {}: {}", at + 1, Word(found.map(|found| found.unit)), run);
        mic_clip::dma_note(at, run);
        let Some(found) = found else {
            continue;
        };
        if run.verdict == Verdict::Delivers {
            probe::dma_tried_write(Tried::Good(at as u8));
            changes.threshold.get_or_insert(threshold);
            mic_clip::begin_stream_dma(&mut r.rec, stage.channel, found);
            return true;
        }
        // Back to where the codec was before its start, so that the next stage, or the timer,
        // starts it whole: stock's stop of the stream (`STOP_A`'s first four steps), the
        // threshold, the FIFO emptied, the master off; then the channel stopped and given back
        // and the unit as it was found.
        let back = [
            Op::M(0x700, 0x0000_01FF, 0),
            Op::M(0x700, 0x0010_0000, 0),
            Op::M(0x780, 0x0000_0001, 0),
            Op::M(0x7B0, 0x01FE_0001, 0),
            Op::M(0x708, 0x0000_000F, threshold & 0xF),
            Op::M(0x704, 0, 0x0000_00FF),
            Op::Us(2),
            Op::M(0x704, 0x0000_00FF, 0),
            Op::M(0x080, 0x0000_0001, 0),
        ];
        let _ = steps("stop", &back);
        mic_dma::stop(&mut Registers, stage.channel);
        mic_dma::close(&mut Registers, &found);
    }
    probe::dma_tried_write(Tried::Parked);
    log_println!("[MIC] dma: no stage delivered: the cheaper reader is PARKED until the next cold start; the timer reads");
    false
}

/// The pairs test, with the stream running and the reader only looking: find how channel 1's
/// samples are taken, and tell the reader. The first run on the glasses showed each channel
/// has a FIFO of its own and that word 0x71C gives channel 0 alone (`mic::pair_counts`).
/// Stock takes several channels through that one word, but only ever by DMA, with the FIFO's
/// request bit on (fo 0x300950..0x30096c); it has no code that reads the FIFO itself. So:
/// 1. reads only: twelve words from 0x71C, then four from each word after it up to 0x738 and
///    from 0x718, each time looking whether channel 1's count fell. The first that takes from
///    channel 1 is used.
/// 2. if none does, stock's two writes for DMA, without the DMA unit: the threshold
///    `M(0x708, 0xF, 4)` (fo 0x300960) and the request bit `M(0x700, 0, 0x100000)`
///    (fo 0x30096c), then twelve words from 0x71C again. If that takes from channel 1 the bit
///    stays on for the clip (the stop clears it, as always); if not it is cleared again.
///    The threshold is put back in `undo` either way.
/// 3. the FIFOs are emptied as stock's start empties them, so both begin together.
/// Every look and read-back is logged.
async fn pair_probe(changes: &mut Changes) {
    const LEVEL: u32 = mic::CODEC + 0x714;
    // The best of three tries, a millisecond apart so both FIFOs are full again: something
    // else running between the reads and the look only hides a fall, it cannot make one.
    async fn pull(addr: u32, words: u32) -> bool {
        let mut seen = (None, None, None);
        let mut took = false;
        for _ in 0..3 {
            Timer::after(Duration::from_millis(1)).await;
            let before = word(LEVEL);
            let mut last = None;
            for _ in 0..words {
                last = word(addr);
            }
            let after = word(LEVEL);
            seen = (before, last, after);
            if let (Some(before), Some(after)) = (before, after)
                && mic::pair_took(before, after)
            {
                took = true;
                break;
            }
        }
        log_println!(
            "[MIC] pair probe {:03X} x{}: last {} level {}>{} flags {}: channel 1 {}",
            addr & 0xFFF,
            words,
            Word(seen.1),
            Word(seen.0),
            Word(seen.2),
            Word(word(mic::CODEC + 0x70C)),
            if took { "taken from" } else { "untouched" }
        );
        took
    }
    Timer::after(Duration::from_millis(2)).await;
    log_println!(
        "[MIC] pair probe: level {} flags {} 708={} (a hex digit a channel, the left lowest; 8 is full)",
        Word(word(LEVEL)),
        Word(word(mic::CODEC + 0x70C)),
        Word(word(mic::CODEC + 0x708))
    );
    let mut how = mic_clip::PAIR_LEFT_ONLY;
    let mut second = mic::FIFO;
    if pull(mic::FIFO, 12).await {
        how = mic_clip::PAIR_IN_TURN;
    } else {
        for offset in [0x720u32, 0x724, 0x728, 0x72C, 0x730, 0x734, 0x738, 0x718] {
            if pull(mic::CODEC + offset, 4).await {
                (how, second) = (mic_clip::PAIR_TWO_WORDS, mic::CODEC + offset);
                break;
            }
        }
    }
    if how == mic_clip::PAIR_LEFT_ONLY {
        changes.threshold = word(mic::CODEC + 0x708);
        let on = steps("pair request", &[Op::M(0x708, 0xF, 4), Op::M(0x700, 0, 0x0010_0000)]).is_ok();
        log_println!(
            "[MIC] pair probe: request bit on: 708={} 700={}",
            Word(word(mic::CODEC + 0x708)),
            Word(word(mic::CODEC + 0x700))
        );
        if on && pull(mic::FIFO, 12).await {
            how = mic_clip::PAIR_IN_TURN;
        } else {
            let _ = steps("pair request", &[Op::M(0x700, 0x0010_0000, 0)]);
            log_println!("[MIC] pair probe: request bit off again: 700={}", Word(word(mic::CODEC + 0x700)));
        }
    }
    let _ = steps("pair flush", &[Op::M(0x704, 0, 0xFF), Op::Us(2), Op::M(0x704, 0xFF, 0)]);
    log_println!(
        "[MIC] pair probe: channel 1 {}; recording",
        match how {
            mic_clip::PAIR_TWO_WORDS => "has its own word",
            mic_clip::PAIR_IN_TURN => "comes in turn from 71C",
            _ => "was not reached without DMA: the left one alone is kept",
        }
    );
    mic_clip::pair_reader(how, second);
}

static SUPPLY_HELPED: core::sync::atomic::AtomicU8 = core::sync::atomic::AtomicU8::new(0);

/// How the supply pin came to read high at the last opening (for the minute's line).
pub fn supply_helped() -> mic::Helped {
    mic::Helped::from_u8(SUPPLY_HELPED.load(core::sync::atomic::Ordering::Relaxed))
}

/// A deaf minute: the pin is helped once more, as at the opening, and the result kept and said.
pub fn supply_help_again() {
    let helped = mic::supply_help();
    SUPPLY_HELPED.store(helped as u8, core::sync::atomic::Ordering::Relaxed);
    log_println!("[MIC] supply pin 4D helped again after a deaf minute: {}", helped.words());
}

/// The supply pin as it stands (and as it was, when given): pad function, pulls, direction,
/// output latch, level, and the bank's latch, direction and level words. Reads only. A latch
/// that is 1 beside a level that is 0 is a pin driven high that something holds down or that
/// has no supply of its own; a latch still 0 is a write that did not take.
fn say_supply_pin(when: &str, was: Option<(mic::PinBefore, bool)>) {
    let now = probe::pin_before(mic::MIC_LDO_PIN);
    let bank = probe::pin_bank_words(mic::MIC_LDO_PIN);
    let screen = if orange_hal::silicon::display_clocks_active() { "on" } else { "off" };
    match was {
        Some((was, level)) => log_println!(
            "[MIC] supply pin 4D {}: was fn={:X} up={} down={} dir={} latch={} level={}; now fn={:X} up={} down={} dir={} latch={} level={}; bank out={:08X} dir={:08X} levels={:08X}; display clocks {}",
            when,
            was.function, was.pull_up as u8, was.pull_down as u8, was.output as u8, was.high as u8, level as u8,
            now.function, now.pull_up as u8, now.pull_down as u8, now.output as u8, now.high as u8,
            probe::pin_level(mic::MIC_LDO_PIN) as u8,
            bank[0], bank[1], bank[2], screen
        ),
        None => log_println!(
            "[MIC] supply pin 4D {}: fn={:X} up={} down={} dir={} latch={} level={}; bank out={:08X} dir={:08X} levels={:08X}; display clocks {}",
            when,
            now.function, now.pull_up as u8, now.pull_down as u8, now.output as u8, now.high as u8,
            probe::pin_level(mic::MIC_LDO_PIN) as u8,
            bank[0], bank[1], bank[2], screen
        ),
    }
}

/// Put back everything `changes` holds, in stock's order of stopping: the stream, the pads,
/// the rest of the stop, the regulator's pin, the supply, the codec's own close, its power,
/// and last the analog chip's clock bit. Returns how many things could not be put back.
async fn undo(changes: &mut Changes) -> u32 {
    mic::supply_hold(false);
    let mut failed = 0u32;
    let second = changes.second.take();
    let stop = |name: &'static str, list: &[Op]| -> u32 {
        match steps_for(name, list, second) {
            Ok(_) => 0,
            Err((_, stopped)) => {
                log_println!("[MIC] cap undo: {} stopped at step {}, word {:08X}", name, stopped.step, stopped.addr);
                1
            }
        }
    };
    if let Some(threshold) = changes.threshold.take() {
        // The pairs test's probe wrote the FIFO's threshold: back to what it read.
        failed += stop("stop", &[Op::M(0x708, 0xF, threshold & 0xF)]);
        log_println!("[MIC] cap: 708 back: {}", Word(word(mic::CODEC + 0x708)));
    }
    if changes.codec_touched {
        failed += stop("stop", ops::STOP_A);
    }
    if let Some(before) = changes.journal.pads.take() {
        pads_back(before);
    }
    if let Some((clock_pad, before)) = changes.journal.pads2.take() {
        pads2_back(clock_pad, before);
    }
    if changes.codec_touched {
        failed += stop("stop", ops::STOP_B);
    }
    if let Some(packed) = changes.journal.supply_pin.take() {
        let before = PinBefore::unpack(packed);
        probe::pin_put_back(mic::MIC_LDO_PIN, before);
        log_println!(
            "[MIC] cap ldo pin 4D back: fn={:X} level={}",
            probe::pad_function(mic::MIC_LDO_PIN),
            probe::pin_level(mic::MIC_LDO_PIN) as u8
        );
    }
    // The supply: the PMU's registers, latest first.
    for at in (0..changes.journal.spi.len()).rev() {
        if let Some((step, before)) = changes.journal.spi[at]
            && step.slave == 0
        {
            if spi_off(step, before).await {
                changes.journal.spi[at] = None;
            } else {
                failed += 1;
            }
        }
    }
    Timer::after(Duration::from_millis(2)).await;
    if changes.codec_touched {
        failed += stop("close", ops::CLOSE);
        changes.codec_touched = false;
    }
    if changes.journal.gate {
        if mic::gate_close(&mut Registers).is_err() {
            log_println!("[MIC] cap undo: the codec's power word did not answer; power left as it is");
            failed += 1;
        } else {
            changes.journal.gate = false;
        }
    }
    for at in (0..changes.journal.spi.len()).rev() {
        if let Some((step, before)) = changes.journal.spi[at] {
            if spi_off(step, before).await {
                changes.journal.spi[at] = None;
            } else {
                failed += 1;
            }
        }
    }
    changes.keep();
    failed
}

/// The microphone, open and being read. Whatever becomes of it, it goes back through `close`.
pub struct Open {
    changes: Changes,
}

/// Open the microphone and start reading it. `None`, with everything put back and the reason
/// in `report` and the log, if it could not be.
///
/// The opening is the one that has worked on the glasses, write for write: the codec's own power
/// domain, then its clock and its reset, in the order stock's codec open makes them. Every bit
/// written belongs to the codec alone; the crystal is the only clock it needs. A note that
/// survives a reset is written before the first change, so that what a reset cuts short is put
/// back on the next start.
pub async fn open(report: &mut Report, what: Use, buffer: (*mut u8, usize), update_running: bool) -> Option<Open> {
    const PSC_CODEC: u32 = 0x4008_506C;
    const PSC_SYNC: u32 = 0x4008_5000;
    const AON_58: u32 = 0x4008_0058;
    let pause = || Timer::after(Duration::from_millis(200));

    // Reads only, guarded: every word the opening writes, and the codec's own.
    let cmu = [word(AON_58), word(0x4008_00CC), word(0x4000_0000)];
    let power = word(PSC_CODEC);
    let codec = [0x000u32, 0x080, 0x0C4, 0x700, 0x780].map(|offset| word(mic::CODEC + offset));
    let faults = probe::faults(&cmu) + probe::faults(&[power]) + probe::faults(&codec);
    log_println!(
        "[MIC] open: before aon58={} aonCC={} cmu00={} psc6C={} codec000={}, {} reads faulted",
        Word(cmu[0]), Word(cmu[1]), Word(cmu[2]), Word(power), Word(codec[0]), faults
    );
    let (0, Some(power)) = (faults, power) else {
        log_println!("[MIC] open: nothing changed, a word did not answer");
        report.stop = Some("not tried: a word the opening needs did not answer");
        return None;
    };
    // The microphones' supply pin, which the display would otherwise take low when it sleeps:
    // made what stock makes it, and said before and after, with the bank's own words.
    let pin_was = (probe::pin_before(mic::MIC_LDO_PIN), probe::pin_level(mic::MIC_LDO_PIN));
    mic::supply_hold(true);
    let helped = mic::supply_help();
    SUPPLY_HELPED.store(helped as u8, core::sync::atomic::Ordering::Relaxed);
    say_supply_pin("at open", Some(pin_was));
    log_println!("[MIC] supply pin 4D at open: {}", helped.words());

    // From here things are changed: say so where a reset cannot lose it, before the first write.
    probe::marker_write(probe::MARKER_CAPTURING);
    let mut changes = Changes { journal: Journal { gate: true, ..Journal::default() }, codec_touched: false, second: None, threshold: None };
    changes.keep();
    log_println!("[MIC] waking the codec side: power, clock, then reset");
    // SAFETY (all the writes below): each word was read above without a fault, and these are the
    // values and the order of stock's own codec open, on bits that are the codec's alone.
    let put = |addr: u32, value: u32| unsafe { core::ptr::write_volatile(addr as *mut u32, value) };
    let settle = || {
        let _ = word(PSC_SYNC);
        cortex_m::asm::dsb();
    };
    if power & 0x008 != 0 {
        put(PSC_CODEC, 0xCAFE_03F7);
        settle();
        Timer::after(Duration::from_millis(2)).await;
    }
    if power & 0x100 != 0 {
        put(PSC_CODEC, 0xCAFE_02F7);
        settle();
        Timer::after(Duration::from_millis(2)).await;
    }
    if power & 0x004 != 0 {
        put(PSC_CODEC, 0xCAFE_02F3);
    }
    if power & 0x002 != 0 {
        put(PSC_CODEC, 0xCAFE_02F1);
    }
    if power & 0x001 != 0 {
        put(PSC_CODEC, 0xCAFE_02F0);
    }
    settle();
    log_println!("[MIC] power asked for, psc6C={}", Word(word(PSC_CODEC)));
    pause().await;
    say_supply_pin("200 ms later", None);

    // One word shared with other clocks: changed a bit at a time with interrupts held off, as stock does.
    let change = |clear: u32, set: u32| {
        critical_section::with(|_| {
            let now = unsafe { core::ptr::read_volatile(AON_58 as *const u32) };
            put(AON_58, (now & !clear) | set);
        })
    };
    change(0x0020_0000, 0);
    put(0x4000_0178, 0x400);
    put(0x4000_018C, 0x400);
    change(0, 0x0020_0000);
    change(0, 0x0003_F000);
    change(0x0000_2000, 0);
    put(0x4008_00A0, 0xE);
    put(0x4000_0178, 0x400);
    let _ = word(0x4000_0000);
    cortex_m::asm::dsb();
    put(0x4008_00CC, 0x2);
    put(0x4000_018C, 0x400);
    let _ = word(0x4000_0000);
    cortex_m::asm::dsb();
    pause().await;

    // Open if aonCC now ends in AF, cmu17C has bit 10, and the codec words stop all being the same.
    let after_gate = [word(PSC_CODEC), word(AON_58), word(0x4008_00CC), word(0x4000_017C), word(0x4008_00A0)];
    let after_codec = [0x000u32, 0x080, 0x0C4, 0x700, 0x780].map(|offset| word(mic::CODEC + offset));
    log_println!(
        "[MIC] after psc6C={} aon58={} aonCC={} cmu17C={} aonA0={}",
        Word(after_gate[0]), Word(after_gate[1]), Word(after_gate[2]), Word(after_gate[3]), Word(after_gate[4])
    );
    log_println!(
        "[MIC] after codec 000={} 080={} 0C4={} 700={} 780={}",
        Word(after_codec[0]), Word(after_codec[1]), Word(after_codec[2]), Word(after_codec[3]), Word(after_codec[4])
    );

    report.ran = true;
    report.pmu_ids = [probe::spi_reg(0, 0x00).0, probe::spi_reg(0, 0x01).0];
    report.pmu_kind = match report.pmu_ids {
        [Some(id0), Some(id1)] => mic::pmu_kind(id0, id1),
        _ => None,
    };
    let reading = if !mic::alive(after_gate[2], &after_codec) {
        report.stop = Some("not tried: the codec did not answer after the gate");
        false
    } else if report.pmu_kind != Some(6) {
        // The supply steps were read out of stock for this kind of PMU only.
        report.stop = Some("not tried: not the PMU these steps were read out for");
        false
    } else {
        setup(report, &mut changes, what, buffer, update_running).await
    };
    let open = Open { changes };
    if reading {
        Some(open)
    } else {
        close(report, open, what).await;
        None
    }
}

/// Stop reading, put everything back, and say what happened.
pub async fn close(report: &mut Report, mut open: Open, what: Use) {
    mic_clip::end(&mut report.rec);
    // Read back what a silent result would need explained.
    report.codec = CODEC_WORDS.map(|offset| word(mic::CODEC + offset));
    report.spi = [probe::spi_reg(0, 0x3B).0, probe::spi_reg(0, 0x39).0, probe::spi_reg(1, 0x06).0];
    report.not_undone += undo(&mut open.changes).await;
    if what == Use::Clip {
        mic_clip::finish(&mut report.rec).await;
    }

    Timer::after(Duration::from_millis(5)).await;
    report.end = [
        word(0x4008_506C),
        word(0x4008_0058),
        word(0x4008_00CC),
        word(0x4000_017C),
        word(mic::CODEC),
    ];
    probe::marker_write(probe::MARKER_FINISHED);
    say(report);
}

/// One whole test, from the request to everything put back.
pub async fn test(report: &mut Report, buffer: (*mut u8, usize), update_running: bool) {
    *report = Report::new();
    mic_clip::forget();
    if let Some(open) = open(report, Use::Clip, buffer, update_running).await {
        mic_clip::record(&mut report.rec, 0).await;
        close(report, open, Use::Clip).await;
    }
    RUNNING.store(false, Relaxed);
}

/// Whether a capture cut short by a reset left something changed that has not been put back,
/// and this start may still try to.
pub fn recovery_due() -> bool {
    matches!(probe::journal_read(), Some(journal) if !journal.is_empty() && journal.tries < mic::PUT_BACK_TRIES)
}

/// A capture on an earlier start was cut short by a reset. Put back what its journal says it
/// had changed: the PMU and analog registers to the bits they had, the pads, the regulator's
/// pin, and the codec's power. Only undoes; reads each register before writing it. Tried on at
/// most two starts, so that if putting back is itself what hangs, it stops.
pub async fn recover() {
    let Some(mut journal) = probe::journal_read() else {
        log_println!("[MIC] cap recover: no journal, nothing put back");
        return;
    };
    if journal.is_empty() {
        log_println!("[MIC] cap recover: nothing had been changed");
        return;
    }
    journal.tries = journal.tries.saturating_add(1);
    probe::journal_write(&journal);
    log_println!("[MIC] cap recover: putting back what the capture cut short had changed (try {})", journal.tries);
    // The codec's words went with the reset or go with its power; only the outside is put back.
    let mut changes = Changes { journal, codec_touched: false, second: None, threshold: None };
    let failed = undo(&mut changes).await;
    log_println!(
        "[MIC] cap recover: done, {} not put back; psc6C={} aonCC={}",
        failed,
        Word(word(0x4008_506C)),
        Word(word(0x4008_00CC))
    );
}
