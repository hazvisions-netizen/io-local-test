//! Two clips of a few seconds of one microphone, kept in memory until the phone asks for them.
//!
//! The codec's FIFO holds eight samples: half a millisecond. A task that takes turns with the
//! others cannot empty it that often, so while a clip is being taken the FIFO is emptied from
//! an interrupt: a second, tiny executor that runs above every ordinary task, with one task that
//! wakes eight thousand times a second, takes what is waiting and goes back to sleep. It uses the
//! time driver the firmware already has and an interrupt line nothing else uses (76; the codec's
//! own interrupts stay masked). If that executor does not deliver, the ordinary task reads in
//! short bursts instead, which loses samples between bursts, and the clip says so.
//!
//! The FIFO is emptied from the start of the stream to its end; what is taken goes into the
//! first clip, into the second, or nowhere (between the two, while the regulator's pin settles).
//!
//! The samples go into the update staging buffer, which is idle unless an update is being
//! received. An update that begins takes the buffer back and the clips are gone.

use core::fmt::Write;
use core::sync::atomic::{AtomicBool, AtomicPtr, AtomicU8, AtomicU32, Ordering::Relaxed};

use embassy_executor::InterruptExecutor;
use embassy_time::{Duration, Timer};
use orange_boot::probe_read32 as word;
use orange_bt::MIC_CLIP_CHUNK;
use orange_hal::log_println;
use orange_hal::mic::{self, Level, Take};
use orange_hal::mic_dma::{self, Run, Tried};
use orange_hal::mic_stream;
use orange_hal::probe;
use orange_hal::time::{delay_us, fast_ticks_low, now_us};

use crate::mic_capture::Registers;

/// How long a clip is.
pub const CLIP_MS: u64 = 4_000;
/// How many clips one test takes.
pub const CLIPS: usize = 1;
/// The samples of one clip: four seconds at 16 kHz.
const CLIP_SAMPLES: usize = 64_000;
/// The start of a clip that is left out of its levels: a tenth of a second, where the microphone
/// is still settling.
const SKIP_SAMPLES: usize = 1_600;
/// The pairs test: which pair the clip is of (0xFF: one channel, the ordinary test). With a
/// pair the clip is twice as long and holds the two channels' samples in turn, the left first.
static PAIR: AtomicU8 = AtomicU8::new(0xFF);
/// The pair of the clip that is waiting to be read (listening may have started again since).
static READY_PAIR: AtomicU8 = AtomicU8::new(0xFF);

/// Say which pair the next clip is of. Before `begin`.
pub fn set_pair(pair: Option<u8>) {
    PAIR.store(pair.unwrap_or(0xFF), Relaxed);
}

fn pair() -> Option<u8> {
    Some(PAIR.load(Relaxed)).filter(|pair| (*pair as usize) < mic::PAIRS.len())
}

/// How the pairs test reads channel 1, found by `mic_capture`'s probe once the stream runs.
/// Until then the reader only looks.
pub const PAIR_HOLD: u8 = 0;
/// Channel 1 has a word of its own (`PAIR_SECOND`).
pub const PAIR_TWO_WORDS: u8 = 1;
/// Word 0x71C gives the channels in turn.
pub const PAIR_IN_TURN: u8 = 2;
/// No way was found: the left channel is kept and the other is written as silence.
pub const PAIR_LEFT_ONLY: u8 = 3;
static PAIR_HOW: AtomicU8 = AtomicU8::new(PAIR_HOLD);
static PAIR_SECOND: AtomicU32 = AtomicU32::new(mic::FIFO);
/// Looks that found the left channel's FIFO full, and the other's.
static PAIR_FULL: [AtomicU32; 2] = [AtomicU32::new(0), AtomicU32::new(0)];

/// The probe has its answer: read channel 1 this way from now on.
pub fn pair_reader(how: u8, second: u32) {
    PAIR_SECOND.store(second, Relaxed);
    PAIR_HOW.store(how, Relaxed);
}

/// How many samples the clip holds, both channels counted.
fn clip_samples() -> usize {
    if pair().is_some() { 2 * CLIP_SAMPLES } else { CLIP_SAMPLES }
}
/// How often the FIFO is emptied from the interrupt: two ticks of the 16 kHz clock the time
/// driver's alarm counts (anything from 62 to 125 us rounds up to two). At 16 kHz two samples
/// arrive in that time, and the FIFO holds eight.
const DRAIN_EVERY_US: u64 = 110;
/// The interrupt line the second executor runs on. Nothing in Orange enables it; the part of
/// the chip that would raise it (audio from the DSP core) is never started.
const DRAIN_IRQ: u16 = 76;
/// The word taken to be the FIFO's level (0 to 8 on the glasses), and its sticky flags
/// (bit 0: it overflowed; bit 8: it was read while empty).
const FIFO_LEVEL: u32 = mic::CODEC + 0x714;
const FIFO_FLAGS: u32 = mic::CODEC + 0x70C;
const FIFO_DEPTH: u32 = 8;

const NONE: u8 = 0;
const RECORDING: u8 = 1;
/// Recording has stopped; the numbers are being worked out.
const TAKEN: u8 = 2;
/// The buffer was taken back for an update.
const GONE: u8 = 4;

/// `KEEP` when what is taken from the FIFO goes nowhere.
const NOWHERE: u8 = 0xFF;
/// `KEEP` when it goes into the ring of samples the listening task takes frames from.
const STREAM: u8 = 0xFE;

/// The ring of samples between the interrupt and the listening task: half a second.
const PCM_SAMPLES: usize = 8192;
static mut PCM: [i16; PCM_SAMPLES] = [0; PCM_SAMPLES];
/// Samples ever put in (by the interrupt) and ever taken out (by the task).
static PCM_IN: AtomicU32 = AtomicU32::new(0);
static PCM_OUT: AtomicU32 = AtomicU32::new(0);
/// Samples that found the ring full and were let go.
static PCM_DROPPED: AtomicU32 = AtomicU32::new(0);
/// Looks that found the FIFO full, and about how many samples that cost (from how long the
/// FIFO had been left).
static OVERRUNS: AtomicU32 = AtomicU32::new(0);
static OVERRUN_SAMPLES: AtomicU32 = AtomicU32::new(0);
/// Processor cycles spent in the reader's interrupt, counted by the core's cycle counter.
static READER_CYCLES: AtomicU32 = AtomicU32::new(0);
const DWT_CYCCNT: *const u32 = 0xE000_1004 as *const u32;

static STATE: AtomicU8 = AtomicU8::new(NONE);
/// A test's clip is in the staging buffer, worked out, for the phone to read.
static CLIP_READY: core::sync::atomic::AtomicBool = core::sync::atomic::AtomicBool::new(false);
static BUFFER: AtomicPtr<u8> = AtomicPtr::new(core::ptr::null_mut());
/// Which clip the samples go into now, or `NOWHERE`.
static KEEP: AtomicU8 = AtomicU8::new(NOWHERE);
static WRITTEN: [AtomicU32; CLIPS] = [AtomicU32::new(0)];
static LOOKS: AtomicU32 = AtomicU32::new(0);
static LOOKS_FULL: AtomicU32 = AtomicU32::new(0);
static HIGHEST: AtomicU32 = AtomicU32::new(0);
static FAULTS: AtomicU32 = AtomicU32::new(0);
/// Microseconds (low 32 bits) when recording began; for each clip the first and the last time
/// samples were kept, from then; and how many had been kept by the end of the first time.
static BEGAN_US: AtomicU32 = AtomicU32::new(0);
static FIRST_US: [AtomicU32; CLIPS] = [AtomicU32::new(u32::MAX)];
static LAST_US: [AtomicU32; CLIPS] = [AtomicU32::new(0)];
static FIRST_COUNT: [AtomicU32; CLIPS] = [AtomicU32::new(0)];
/// The longest time between two looks at the FIFO, in microseconds.
static LONGEST_GAP_US: AtomicU32 = AtomicU32::new(0);
static LAST_LOOK_TICKS: AtomicU32 = AtomicU32::new(0);

static TOTAL_BYTES: [AtomicU32; CLIPS] = [AtomicU32::new(0)];
static RATE_MHZ: [AtomicU32; CLIPS] = [AtomicU32::new(0)];
static CRC: [AtomicU32; CLIPS] = [AtomicU32::new(0)];
/// 1: emptied from the interrupt, no gaps expected. 2: read in bursts, with gaps.
static HOW: AtomicU8 = AtomicU8::new(0);

static DRAIN_EXECUTOR: InterruptExecutor = InterruptExecutor::new();
static DRAIN_STARTED: core::sync::atomic::AtomicBool = core::sync::atomic::AtomicBool::new(false);

/// What the phone is told about the regulator's pin during each clip.
const PIN_NAMES: [&str; CLIPS] = ["found"];

#[derive(Clone, Copy)]
struct DrainIrq;

// SAFETY: 76 is an interrupt number this chip has (its vector is in `orange-boot`'s table).
unsafe impl cortex_m::interrupt::InterruptNumber for DrainIrq {
    fn number(self) -> u16 {
        DRAIN_IRQ
    }
}

/// The vector for interrupt 76 (`orange-boot` names it; the linker script gives it a default
/// that this replaces). Only ever pended by the second executor's own wake-ups.
#[unsafe(no_mangle)]
pub extern "C" fn orange_irq_audio_rx() {
    if DRAIN_STARTED.load(Relaxed) {
        // SAFETY: the core's cycle counter, read only (it stands still unless `count_cycles`
        // switched it on); and this is the interrupt the executor was started on.
        unsafe {
            let from = DWT_CYCCNT.read_volatile();
            DRAIN_EXECUTOR.on_interrupt();
            READER_CYCLES.fetch_add(DWT_CYCCNT.read_volatile().wrapping_sub(from), Relaxed);
        }
    }
}

/// Take what is waiting in the FIFO. Runs to the end without being interleaved with another
/// call: from the interrupt, or from the ordinary task once the interrupt is off.
fn drain() {
    if STATE.load(Relaxed) != RECORDING || DMA_ON.load(Relaxed) {
        return;
    }
    // This runs eight thousand times a second: the time is one read of the fast counter's low
    // half (6 MHz), not the whole 64-bit clock and its division.
    let now = fast_ticks_low();
    let since = now.wrapping_sub(LAST_LOOK_TICKS.swap(now, Relaxed)) / 6;
    if LOOKS.fetch_add(1, Relaxed) > 0 && since > LONGEST_GAP_US.load(Relaxed) {
        LONGEST_GAP_US.store(since, Relaxed);
    }
    let Some(level) = word(FIFO_LEVEL) else {
        FAULTS.fetch_add(1, Relaxed);
        return;
    };
    if level >= FIFO_DEPTH {
        LOOKS_FULL.fetch_add(1, Relaxed);
        // It holds half a millisecond; what came after that while it was left is gone.
        OVERRUNS.fetch_add(1, Relaxed);
        OVERRUN_SAMPLES.fetch_add(since.saturating_sub(500).min(1_000_000) * 16 / 1000, Relaxed);
    }
    if level > HIGHEST.load(Relaxed) {
        HIGHEST.store(level, Relaxed);
    }
    if level == 0 {
        return;
    }
    if KEEP.load(Relaxed) == STREAM {
        let taken = PCM_OUT.load(Relaxed);
        let mut put = PCM_IN.load(Relaxed);
        for _ in 0..level.min(2 * FIFO_DEPTH) {
            let Some(sample) = word(mic::FIFO) else {
                FAULTS.fetch_add(1, Relaxed);
                break;
            };
            if put.wrapping_sub(taken) as usize >= PCM_SAMPLES {
                PCM_DROPPED.fetch_add(1, Relaxed);
            } else {
                // SAFETY: only this function writes the ring, and only the part the task has
                // taken or not yet been given.
                unsafe { (&raw mut PCM).cast::<i16>().add(put as usize % PCM_SAMPLES).write(sample as u16 as i16) };
                put = put.wrapping_add(1);
            }
        }
        PCM_IN.store(put, Relaxed);
        return;
    }
    if pair().is_some() {
        drain_pair(level, now);
        return;
    }
    let keep = KEEP.load(Relaxed) as usize;
    let buffer = BUFFER.load(Relaxed);
    let mut written = if keep < CLIPS { WRITTEN[keep].load(Relaxed) } else { 0 };
    let before = written;
    let limit = clip_samples();
    for _ in 0..level.min(2 * FIFO_DEPTH) {
        match word(mic::FIFO) {
            // Kept if a clip is being filled and has room; taken and dropped otherwise, so that
            // the FIFO never backs up.
            Some(sample) => {
                if keep < CLIPS && (written as usize) < limit {
                    // SAFETY: `begin` checked the buffer holds `CLIPS` clips of `CLIP_SAMPLES`
                    // samples, and only this function writes it while the state is RECORDING.
                    unsafe {
                        buffer
                            .add(2 * (keep * CLIP_SAMPLES + written as usize))
                            .cast::<i16>()
                            .write_unaligned(sample as u16 as i16);
                    }
                    written += 1;
                }
            }
            None => {
                FAULTS.fetch_add(1, Relaxed);
                break;
            }
        }
    }
    if keep < CLIPS && written != before {
        WRITTEN[keep].store(written, Relaxed);
        if FIRST_US[keep].load(Relaxed) == u32::MAX {
            FIRST_US[keep].store(now, Relaxed);
            FIRST_COUNT[keep].store(written, Relaxed);
        }
        LAST_US[keep].store(now, Relaxed);
    }
}

/// The pairs test's look: each channel has its own count in the level word, and whole
/// frames are taken, the left sample then the other, so the two stay beside each other.
fn drain_pair(level: u32, now: u32) {
    let (left, other) = mic::pair_counts(level);
    for (n, count) in [left, other].into_iter().enumerate() {
        if count >= FIFO_DEPTH {
            PAIR_FULL[n].fetch_add(1, Relaxed);
        }
    }
    let how = PAIR_HOW.load(Relaxed);
    let frames = match how {
        PAIR_HOLD => return,
        PAIR_LEFT_ONLY => left,
        _ => left.min(other),
    };
    let second = PAIR_SECOND.load(Relaxed);
    let keep = KEEP.load(Relaxed) as usize;
    let buffer = BUFFER.load(Relaxed);
    let mut written = if keep < CLIPS { WRITTEN[keep].load(Relaxed) } else { 0 };
    let before = written;
    for _ in 0..frames {
        let (Some(a), Some(b)) = (word(mic::FIFO), if how == PAIR_LEFT_ONLY { Some(0) } else { word(second) }) else {
            FAULTS.fetch_add(1, Relaxed);
            break;
        };
        if keep < CLIPS && written as usize + 2 <= 2 * CLIP_SAMPLES {
            // SAFETY: as in `drain`: `begin` checked the buffer holds a pair's clip, and only
            // the reader writes it while the state is RECORDING.
            unsafe {
                let at = buffer.add(2 * (keep * CLIP_SAMPLES + written as usize)).cast::<i16>();
                at.write_unaligned(a as u16 as i16);
                at.add(1).write_unaligned(b as u16 as i16);
            }
            written += 2;
        }
    }
    if keep < CLIPS && written != before {
        WRITTEN[keep].store(written, Relaxed);
        if FIRST_US[keep].load(Relaxed) == u32::MAX {
            FIRST_US[keep].store(now, Relaxed);
            FIRST_COUNT[keep].store(written, Relaxed);
        }
        LAST_US[keep].store(now, Relaxed);
    }
}

#[embassy_executor::task]
async fn drain_task() {
    while STATE.load(Relaxed) == RECORDING {
        drain();
        Timer::after(Duration::from_micros(DRAIN_EVERY_US)).await;
    }
}

/// An update is about to use the staging buffer: whatever clips are there, or being taken, are gone.
pub fn give_up_buffer() {
    CLIP_READY.store(false, Relaxed);
    STATE.store(GONE, Relaxed);
}

/// A new test is starting: the clips of the one before are not offered any more.
pub fn forget() {
    CLIP_READY.store(false, Relaxed);
}

/// Whether clips are being recorded or worked out right now.
pub fn busy() -> bool {
    matches!(STATE.load(Relaxed), RECORDING | TAKEN)
}

/// One clip, for the log.
#[derive(Clone, Copy)]
pub struct Clip {
    pub samples: u32,
    pub rate_mhz: u32,
    pub span_us: u32,
    /// Every sample of the clip.
    pub take: Take,
    /// The clip without its first tenth of a second.
    pub settled: Level,
    /// Half-seconds of the clip; the first is without the first tenth of a second.
    pub halves: [Level; 8],
    pub crc: u32,
}

/// What became of a test's recording, for the log.
#[derive(Clone, Copy)]
pub struct Recording {
    pub taken: bool,
    pub why_not: &'static str,
    pub how: u8,
    pub looks: u32,
    pub looks_full: u32,
    pub highest: u32,
    pub longest_gap_us: u32,
    pub faults: u32,
    /// The FIFO's flags word before the start and at the end.
    pub flags: [Option<u32>; 2],
    pub clips: [Clip; CLIPS],
    /// The pairs test: which pair, and what its two channels have to do with each other.
    pub pair: Option<(u8, mic::PairLevels)>,
    /// The pairs test: how channel 1 was read, and the looks that found each channel full.
    pub pair_fifo: (u8, [u32; 2]),
    looks_checked: bool,
}

impl Recording {
    pub const fn new() -> Self {
        const CLIP: Clip = Clip {
            samples: 0,
            rate_mhz: 0,
            span_us: 0,
            take: Take::new(),
            settled: Level::new(),
            halves: [Level::new(); 8],
            crc: 0,
        };
        Self {
            taken: false,
            why_not: "",
            how: 0,
            looks: 0,
            looks_full: 0,
            highest: 0,
            longest_gap_us: 0,
            faults: 0,
            flags: [None; 2],
            clips: [CLIP; CLIPS],
            pair: None,
            pair_fifo: (PAIR_HOLD, [0; 2]),
            looks_checked: false,
        }
    }
}

/// Get ready to record into `buffer`, and start emptying the FIFO into the first clip. Call just
/// before the step that starts the codec's stream, so that the FIFO never fills before the first
/// look. `false`, with nothing started, if nothing can be recorded now. Clips from an earlier
/// test are dropped.
pub fn begin(rec: &mut Recording, buffer: *mut u8, len: usize, update_running: bool) -> bool {
    if update_running {
        rec.why_not = "the staging buffer is in use by an update";
        return false;
    }
    if busy() || buffer.is_null() || len < 2 * CLIPS * clip_samples() {
        rec.why_not = "no buffer, or a recording is still running";
        return false;
    }
    CLIP_READY.store(false, Relaxed);
    STATE.store(NONE, Relaxed);
    BUFFER.store(buffer, Relaxed);
    for at in 0..CLIPS {
        WRITTEN[at].store(0, Relaxed);
        FIRST_US[at].store(u32::MAX, Relaxed);
        LAST_US[at].store(0, Relaxed);
        FIRST_COUNT[at].store(0, Relaxed);
        TOTAL_BYTES[at].store(0, Relaxed);
    }
    for counter in [&LOOKS, &LOOKS_FULL, &HIGHEST, &FAULTS, &LONGEST_GAP_US, &LAST_LOOK_TICKS, &PAIR_FULL[0], &PAIR_FULL[1]] {
        counter.store(0, Relaxed);
    }
    PAIR_HOW.store(PAIR_HOLD, Relaxed);
    start_reader(rec, 0)
}

/// Whether sound is being read for listening.
pub fn streaming() -> bool {
    STATE.load(Relaxed) == RECORDING && KEEP.load(Relaxed) == STREAM
}

/// Start emptying the FIFO into the ring of samples, for listening. Call just before the step
/// that starts the codec's stream. `false`, with nothing started, if it cannot be. A test's clip
/// that is still waiting to be read stays readable.
pub fn begin_stream(rec: &mut Recording) -> bool {
    if busy() {
        rec.why_not = "a recording is still running";
        return false;
    }
    PCM_OUT.store(PCM_IN.load(Relaxed), Relaxed);
    for counter in [&LOOKS, &LOOKS_FULL, &HIGHEST, &FAULTS, &LONGEST_GAP_US, &LAST_LOOK_TICKS] {
        counter.store(0, Relaxed);
    }
    start_reader(rec, STREAM) && rec.how == 1
}

/// One frame of sound for the listening task, if a whole one is waiting. Also `false` once
/// listening has been stopped from elsewhere (an update took over).
pub fn take_frame(frame: &mut [i16; mic_stream::FRAME]) -> bool {
    if DMA_ON.load(Relaxed) {
        return dma_take(frame);
    }
    let taken = PCM_OUT.load(Relaxed);
    if PCM_IN.load(Relaxed).wrapping_sub(taken) < mic_stream::FRAME as u32 {
        return false;
    }
    for (at, sample) in frame.iter_mut().enumerate() {
        // SAFETY: the interrupt has finished writing everything below `PCM_IN` and does not
        // write it again until `PCM_OUT` has passed it.
        *sample = unsafe { (&raw const PCM).cast::<i16>().add(taken.wrapping_add(at as u32) as usize % PCM_SAMPLES).read() };
    }
    PCM_OUT.store(taken.wrapping_add(mic_stream::FRAME as u32), Relaxed);
    true
}

// ---- The microphone read by the DMA unit (`orange_hal::mic_dma`) ----

static DMA_ON: AtomicBool = AtomicBool::new(false);
static DMA_CHANNEL: AtomicU8 = AtomicU8::new(0);
/// Where the unit was in its ring at the last look, when that was, and how many samples
/// behind that the task has not taken yet.
static DMA_SEEN: AtomicU32 = AtomicU32::new(0);
static DMA_LOOK_US: AtomicU32 = AtomicU32::new(0);
static DMA_WAITING: AtomicU32 = AtomicU32::new(0);
static mut DMA_FOUND: Option<mic_dma::Found> = None;
/// The stages of this start's try, for the lines said every minute.
static mut DMA_RUNS: [Option<Run>; 3] = [None; 3];

/// Keep how a stage of the try went.
pub fn dma_note(stage: usize, run: Run) {
    // SAFETY: only the microphone's task reads or writes this, and `stage` is below three.
    unsafe { (&raw mut DMA_RUNS).cast::<Option<Run>>().add(stage % 3).write(Some(run)) };
}

/// What the minute's line calls the reader.
pub fn read_by() -> &'static str {
    if DMA_ON.load(Relaxed) { "DMA" } else { "the timer" }
}

/// The try as it stands and each stage as it went: the log only holds a minute.
pub fn dma_say() {
    log_println!(
        "[MIC] dma: the cheaper reader {}",
        match probe::dma_tried_read() {
            Tried::Never => "has not been tried since the cold start",
            Tried::Trying => "is being tried",
            Tried::Parked => "is PARKED until the next cold start (no stage delivered, or a try was cut short); the timer reads",
            Tried::Good(_) => "delivered",
        }
    );
    // SAFETY: only the microphone's task reads or writes this.
    for (stage, run) in unsafe { (&raw const DMA_RUNS).read() }.iter().enumerate() {
        if let Some(run) = run {
            log_println!("[MIC] dma: stage {} of 3: {}", stage + 1, run);
        }
    }
}

/// A stage of the try delivers: the listening task takes its frames from the unit's ring from
/// here, and the timer is not started. `found` is the unit as it was, for `end`.
pub fn begin_stream_dma(rec: &mut Recording, channel: u8, found: mic_dma::Found) {
    for counter in [&LOOKS, &LOOKS_FULL, &HIGHEST, &FAULTS, &LONGEST_GAP_US, &DMA_WAITING] {
        counter.store(0, Relaxed);
    }
    DMA_SEEN.store(mic_dma::position(&mut Registers, channel).unwrap_or(0), Relaxed);
    DMA_LOOK_US.store(now_us() as u32, Relaxed);
    DMA_CHANNEL.store(channel, Relaxed);
    // SAFETY: only the microphone's task reads or writes this.
    unsafe { (&raw mut DMA_FOUND).write(Some(found)) };
    rec.flags[0] = word(FIFO_FLAGS);
    rec.how = 3;
    BEGAN_US.store(now_us() as u32, Relaxed);
    KEEP.store(STREAM, Relaxed);
    STATE.store(RECORDING, Relaxed);
    DMA_ON.store(true, Relaxed);
}

/// A frame from the unit's ring, if a whole one is waiting. The ring is 240 ms: a task that
/// stayed away longer, or fell that far behind, has lost what was there and starts from now.
fn dma_take(frame: &mut [i16; mic_stream::FRAME]) -> bool {
    if !streaming() {
        return false;
    }
    let Some(at) = mic_dma::position(&mut Registers, DMA_CHANNEL.load(Relaxed)) else {
        FAULTS.fetch_add(1, Relaxed);
        return false;
    };
    let now = now_us() as u32;
    let since = now.wrapping_sub(DMA_LOOK_US.swap(now, Relaxed));
    if since > LONGEST_GAP_US.load(Relaxed) {
        LONGEST_GAP_US.store(since, Relaxed);
    }
    let moved = (at + mic_dma::SAMPLES - DMA_SEEN.swap(at, Relaxed)) % mic_dma::SAMPLES;
    if moved != 0 {
        // What the listening task watches: a unit that stops moving is not waited for.
        LOOKS.fetch_add(1, Relaxed);
    }
    let mut waiting = DMA_WAITING.load(Relaxed) + moved;
    if since > 200_000 || waiting >= mic_dma::SAMPLES {
        PCM_DROPPED.fetch_add(if since > 200_000 { since / 1000 * 16 } else { waiting }, Relaxed);
        waiting = 0;
    }
    let whole = waiting >= mic_stream::FRAME as u32;
    if whole {
        let mut pair = 0u32;
        for (n, sample) in frame.iter_mut().enumerate() {
            let index = (at + mic_dma::SAMPLES - waiting + n as u32) % mic_dma::SAMPLES;
            if n == 0 || index % 2 == 0 {
                pair = word(mic_dma::RING + 2 * (index & !1)).unwrap_or_else(|| {
                    FAULTS.fetch_add(1, Relaxed);
                    0
                });
            }
            *sample = (pair >> (16 * (index % 2))) as u16 as i16;
        }
        waiting -= mic_stream::FRAME as u32;
    }
    DMA_WAITING.store(waiting, Relaxed);
    whole
}

/// What the reader has counted since listening began: looks that found the FIFO full, about
/// how many samples those cost, samples let go because the task fell behind, the longest wait
/// between looks, faults, and the cycles spent in the reader's interrupt.
pub fn stream_counts() -> [u32; 6] {
    [
        OVERRUNS.load(Relaxed),
        OVERRUN_SAMPLES.load(Relaxed),
        PCM_DROPPED.load(Relaxed),
        LONGEST_GAP_US.load(Relaxed),
        FAULTS.load(Relaxed),
        READER_CYCLES.load(Relaxed),
    ]
}

/// How many looks the reader has had at the FIFO.
pub fn looks() -> u32 {
    LOOKS.load(Relaxed)
}

/// Switch the core's cycle counter on (`true`) or back off, for measuring what the reader and
/// the encoder cost. Returns whether this core has one.
pub fn count_cycles(on: bool) -> bool {
    const DEMCR: *mut u32 = 0xE000_EDFC as *mut u32;
    const DWT_CTRL: *mut u32 = 0xE000_1000 as *mut u32;
    // SAFETY: the core's own debug registers: trace and the cycle counter, nothing else.
    unsafe {
        if on {
            DEMCR.write_volatile(DEMCR.read_volatile() | (1 << 24));
            DWT_CTRL.write_volatile(DWT_CTRL.read_volatile() | 1);
            DWT_CTRL.read_volatile() & (1 << 25) == 0
        } else {
            DWT_CTRL.write_volatile(DWT_CTRL.read_volatile() & !1);
            DEMCR.write_volatile(DEMCR.read_volatile() & !(1 << 24));
            true
        }
    }
}

/// The cycle counter now.
pub fn cycles() -> u32 {
    // SAFETY: a read of the core's cycle counter.
    unsafe { DWT_CYCCNT.read_volatile() }
}

/// Start the reader with what it takes going to `keep`.
fn start_reader(rec: &mut Recording, keep: u8) -> bool {
    rec.flags[0] = word(FIFO_FLAGS);
    BEGAN_US.store(now_us() as u32, Relaxed);
    KEEP.store(keep, Relaxed);
    STATE.store(RECORDING, Relaxed);

    if !DRAIN_STARTED.load(Relaxed) {
        // The interrupt must be one nothing has enabled and nothing is raising.
        let (enabled, pending) = orange_hal::probe::nvic_state(DRAIN_IRQ);
        if enabled || pending {
            log_println!("[MIC] clip: interrupt {} is in use (en={} pend={}); reading in bursts", DRAIN_IRQ, enabled, pending);
            rec.how = 2;
            return true;
        }
        // Above every ordinary task, level with the time driver's own interrupt, below the rest.
        // SAFETY: one byte of the interrupt controller: the priority of interrupt 76.
        unsafe { core::ptr::write_volatile((0xE000_E400 + DRAIN_IRQ as u32) as *mut u8, 0x80) };
        // Once per start of the firmware; later tests use the same executor again.
        let _ = DRAIN_EXECUTOR.start(DrainIrq);
        DRAIN_STARTED.store(true, Relaxed);
    } else {
        // SAFETY: the line this executor was started on, masked by `end` after the last test.
        unsafe { cortex_m::peripheral::NVIC::unmask(DrainIrq) };
    }
    // If the last test's reader had not run to its end before the line was masked it is still
    // there, sees RECORDING and carries on; then there is nothing to start. Either way `record`
    // counts its looks and falls back to bursts if there are too few.
    if let Ok(task) = drain_task() {
        DRAIN_EXECUTOR.spawner().spawn(task);
    }
    rec.how = 1;
    true
}

/// Let `ms` go by with the FIFO being emptied: from the interrupt, or in bursts from here.
/// Ends early when `done` says so.
async fn pass(rec: &Recording, ms: u64, done: impl Fn() -> bool) {
    let began = now_us();
    while STATE.load(Relaxed) == RECORDING && now_us().saturating_sub(began) / 1_000 < ms && !done() {
        if rec.how == 1 {
            Timer::after(Duration::from_millis(10)).await;
        } else {
            let from = now_us();
            while now_us().saturating_sub(from) < 4_000 {
                drain();
                delay_us(20);
            }
            Timer::after(Duration::from_millis(1)).await;
        }
    }
}

/// Wait while clip `which` is recorded; what comes after it goes nowhere until the next call.
/// If the interrupt is not delivering, read in bursts from here.
pub async fn record(rec: &mut Recording, which: usize) {
    KEEP.store(which as u8, Relaxed);
    if rec.how == 1 && !rec.looks_checked {
        rec.looks_checked = true;
        let before = LOOKS.load(Relaxed);
        Timer::after(Duration::from_millis(80)).await;
        let looks = LOOKS.load(Relaxed).wrapping_sub(before);
        if looks < 100 {
            cortex_m::peripheral::NVIC::mask(DrainIrq);
            log_println!("[MIC] clip: the interrupt reader gave {} looks in 80 ms; reading in bursts", looks);
            rec.how = 2;
        }
    }
    pass(rec, CLIP_MS + 400, || WRITTEN[which].load(Relaxed) as usize >= clip_samples()).await;
    KEEP.store(NOWHERE, Relaxed);
}

/// Stop recording. Call before the codec's stream is stopped.
pub fn end(rec: &mut Recording) {
    let stream = KEEP.load(Relaxed) == STREAM;
    // After a clip the numbers are worked out next; after listening there is nothing to work out.
    let after = if stream { NONE } else { TAKEN };
    let _ = STATE.compare_exchange(RECORDING, after, Relaxed, Relaxed);
    KEEP.store(NOWHERE, Relaxed);
    if DMA_ON.swap(false, Relaxed) {
        // The channel stopped and given back as stock does, and the unit as it was found.
        mic_dma::stop(&mut Registers, DMA_CHANNEL.load(Relaxed));
        // SAFETY: only the microphone's task reads or writes this.
        if let Some(found) = unsafe { (&raw mut DMA_FOUND).replace(None) } {
            mic_dma::close(&mut Registers, &found);
        }
    }
    // Time for the reader to wake once more, see that it is over and finish, before its line is
    // masked (it runs above this task).
    delay_us(500);
    cortex_m::peripheral::NVIC::mask(DrainIrq);
    rec.flags[1] = word(FIFO_FLAGS);
}

/// Work out the numbers and make the clips readable. Call after everything has been put back.
pub async fn finish(rec: &mut Recording) {
    if STATE.load(Relaxed) != TAKEN {
        if rec.why_not.is_empty() {
            rec.why_not = if STATE.load(Relaxed) == GONE {
                "the staging buffer was taken for an update"
            } else {
                "nothing was recorded"
            };
        }
        return;
    }
    rec.looks = LOOKS.load(Relaxed);
    rec.looks_full = LOOKS_FULL.load(Relaxed);
    rec.highest = HIGHEST.load(Relaxed);
    rec.longest_gap_us = LONGEST_GAP_US.load(Relaxed);
    rec.faults = FAULTS.load(Relaxed);
    HOW.store(rec.how, Relaxed);

    let mut any = false;
    for which in 0..CLIPS {
        let clip = &mut rec.clips[which];
        let samples = WRITTEN[which].load(Relaxed);
        if samples == 0 {
            continue;
        }
        // The reader notes the 6 MHz counter as it reads it: six of its ticks are a microsecond.
        let span_us = LAST_US[which].load(Relaxed).wrapping_sub(FIRST_US[which].load(Relaxed)) / 6;
        // The samples that arrived between the first take and the last, over the time between them.
        let counted = samples.saturating_sub(FIRST_COUNT[which].load(Relaxed));
        clip.samples = samples;
        clip.span_us = span_us;
        clip.rate_mhz = mic::rate_millihertz(counted, span_us);

        // SAFETY: recording has stopped; the buffer holds `samples` samples of this clip that
        // nothing else writes unless an update takes it, in which case the state says so and
        // the clips are dropped below.
        let bytes = unsafe {
            core::slice::from_raw_parts(
                BUFFER.load(Relaxed).add(2 * which * CLIP_SAMPLES) as *const u8,
                2 * samples as usize,
            )
        };
        let per_half = (clip.rate_mhz as u64 / 2_000).max(1) as usize;
        let mut crc = 0u32;
        for (piece_at, piece) in bytes.chunks(4096).enumerate() {
            crc = orange_storage::backup::crc32_more(crc, piece);
            for (at, pair) in piece.chunks_exact(2).enumerate() {
                let index = piece_at * 2048 + at;
                let sample = i16::from_le_bytes([pair[0], pair[1]]);
                clip.take.push(sample as u16 as u32, index * mic::SPANS / (samples as usize).max(1));
                if index >= SKIP_SAMPLES {
                    clip.settled.push(sample);
                    clip.halves[(index / per_half).min(clip.halves.len() - 1)].push(sample);
                }
            }
            Timer::after(Duration::from_micros(200)).await;
        }
        clip.crc = crc;
        // A pair: the two channels set beside each other, without the first tenth of a second.
        if let Some(pair) = pair() {
            let mut sum = mic::PairSum::new();
            let frames = samples as usize / 2;
            for from in (SKIP_SAMPLES..frames).step_by(1000) {
                sum.add(bytes, from, from + 1000);
                Timer::after(Duration::from_micros(200)).await;
            }
            rec.pair = Some((pair, sum.levels()));
            rec.pair_fifo = (PAIR_HOW.load(Relaxed), [PAIR_FULL[0].load(Relaxed), PAIR_FULL[1].load(Relaxed)]);
        }
        READY_PAIR.store(pair().unwrap_or(0xFF), Relaxed);
        RATE_MHZ[which].store(clip.rate_mhz, Relaxed);
        CRC[which].store(crc, Relaxed);
        TOTAL_BYTES[which].store(2 * samples, Relaxed);
        any = true;
    }
    // An update that took the buffer meanwhile changed the state, and then there is no clip.
    if STATE.compare_exchange(TAKEN, NONE, Relaxed, Relaxed).is_ok() && any {
        CLIP_READY.store(true, Relaxed);
        rec.taken = true;
    } else if rec.why_not.is_empty() {
        rec.why_not = if any { "the staging buffer was taken for an update" } else { "no samples came" };
    }
}

/// Say what became of the recording. Nothing is read.
pub fn say(rec: &Recording) {
    if !rec.taken {
        if !rec.why_not.is_empty() {
            log_println!("[MIC] clip not kept: {}", rec.why_not);
        }
        return;
    }
    log_println!(
        "[MIC] clip fifo: {}, {} looks, {} found it full, highest level {}, longest wait {} us, {} faults, flags {}>{}",
        if rec.how == 1 { "taken from the interrupt" } else { "read in bursts (samples lost between them)" },
        rec.looks,
        rec.looks_full,
        rec.highest,
        rec.longest_gap_us,
        rec.faults,
        orange_hal::probe::Word(rec.flags[0]),
        orange_hal::probe::Word(rec.flags[1])
    );
    if let Some((pair, levels)) = rec.pair {
        log_println!(
            "[MIC] pair {} {}: L rms={} R rms={} corr={}.{:03} lag={}, fifo full {}, flags {}>{} (the other lines count both channels as one)",
            pair,
            mic::PAIRS[pair as usize].name,
            levels.rms[0],
            levels.rms[1],
            if levels.alike < 0 { "-0" } else if levels.alike >= 1000 { "1" } else { "0" },
            levels.alike.unsigned_abs() % 1000,
            levels.lag,
            rec.looks_full,
            orange_hal::probe::Word(rec.flags[0]),
            orange_hal::probe::Word(rec.flags[1])
        );
    }
    if rec.pair.is_some() {
        // What really came out of the FIFOs: the silence written for a channel that could not
        // be read is not counted. One channel is 16,000 words a second.
        let (how, full) = rec.pair_fifo;
        let words = rec.clips[0].rate_mhz / if how == PAIR_LEFT_ONLY { 2000 } else { 1000 };
        log_println!(
            "[MIC] pair fifo: {} words a second came out ({}); channel 1 {}; looks that found a channel full: left {}, other {}; level word highest {:02X}",
            words,
            if words >= 24_000 { "doubled: two channels" } else { "not doubled: one channel" },
            match how {
                PAIR_TWO_WORDS => "from its own word",
                PAIR_IN_TURN => "in turn from the first one's word",
                PAIR_LEFT_ONLY => "not reached, written as silence",
                _ => "never looked for",
            },
            full[0],
            full[1],
            rec.highest
        );
    }
    for (which, clip) in rec.clips.iter().enumerate() {
        let pin = PIN_NAMES[which];
        if clip.samples == 0 {
            log_println!("[MIC] clip {} (pin {}): not taken", which, pin);
            continue;
        }
        log_println!(
            "[MIC] clip {} (pin {}) samples={} rate={}.{:03} Hz over {} us, crc={:08X}, kept until read, the next test or a reset",
            which,
            pin,
            clip.samples,
            clip.rate_mhz / 1000,
            clip.rate_mhz % 1000,
            clip.span_us,
            clip.crc
        );
        let whole = clip.take.low.loudness();
        let z = &clip.take.sizes;
        log_println!(
            "[MIC] clip {} whole: min={} max={} dc={} rms={} zc={}; sizes 0={} 1={} <8={} <64={} <512={} <4096={} more={} rail={}",
            which, whole.min, whole.max, whole.dc, whole.rms, whole.crossings, z[0], z[1], z[2], z[3], z[4], z[5], z[6], z[7]
        );
        let settled = clip.settled.loudness();
        log_println!(
            "[MIC] clip {} after the first 100 ms: min={} max={} dc={} rms={} zc={}",
            which, settled.min, settled.max, settled.dc, settled.rms, settled.crossings
        );
        let h = clip.halves.map(|half| half.loudness());
        log_println!(
            "[MIC] clip {} rms by half-second (first without its first 100 ms) {} {} {} {} {} {} {} {}",
            which, h[0].rms, h[1].rms, h[2].rms, h[3].rms, h[4].rms, h[5].rms, h[6].rms, h[7].rms
        );
        log_println!(
            "[MIC] clip {} peak by half-second {} {} {} {} {} {} {} {}",
            which, h[0].peak, h[1].peak, h[2].peak, h[3].peak, h[4].peak, h[5].peak, h[6].peak, h[7].peak
        );
    }
}

/// Answer the phone's read of clip `which` from byte `from`.
pub fn answer(from: u32, which: u32, json: &mut heapless::String<192>, data: &mut [u8; MIC_CLIP_CHUNK]) -> usize {
    let which = which as usize;
    let total = if CLIP_READY.load(Relaxed) && which < CLIPS {
        TOTAL_BYTES[which].load(Relaxed)
    } else if busy() && !streaming() {
        let _ = json.push_str("{\"ok\":0,\"err\":\"busy\"}");
        return 0;
    } else {
        0
    };
    if total == 0 {
        let _ = json.push_str("{\"ok\":0,\"err\":\"none\"}");
        return 0;
    }
    let from = from.min(total);
    let size = ((total - from) as usize).min(data.len());
    // SAFETY: a clip that is ready means `total` bytes of this clip's part of the buffer hold it; an update
    // taking the buffer changes the state first, and runs in the same task as this, never
    // during it.
    unsafe {
        core::ptr::copy_nonoverlapping(
            BUFFER.load(Relaxed).add(2 * which * CLIP_SAMPLES + from as usize) as *const u8,
            data.as_mut_ptr(),
            size,
        );
    }
    let rate_mhz = RATE_MHZ[which].load(Relaxed);
    let clips = (0..CLIPS).filter(|at| TOTAL_BYTES[*at].load(Relaxed) != 0).count();
    let _ = write!(
        json,
        "{{\"ok\":1,\"from\":{},\"size\":{},\"total\":{},\"rate\":{},\"mrate\":{},\"crc\":{},\"how\":{},\"clip\":{}{}}}",
        from,
        size,
        total,
        (rate_mhz + 500) / 1000,
        rate_mhz,
        CRC[which].load(Relaxed),
        HOW.load(Relaxed),
        which,
        Tail { pair: Some(READY_PAIR.load(Relaxed)).filter(|pair| *pair != 0xFF), clips, pin: PIN_NAMES[which] }
    );
    size
}

/// How the answer ends. The ordinary test: how many clips and which this is, as it always has.
/// A pair: which pair, and nothing else, since a piece and its answer must fit one frame
/// (four bytes were to spare).
struct Tail {
    pair: Option<u8>,
    clips: usize,
    pin: &'static str,
}

impl core::fmt::Display for Tail {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self.pair {
            Some(pair) => write!(f, ",\"pair\":{}", pair),
            None => write!(f, ",\"clips\":{},\"pin\":\"{}\"", self.clips, self.pin),
        }
    }
}

/// The processor's clock, counted: core cycles (the debug unit's cycle counter) over twenty
/// milliseconds of the 6 MHz counter every time in Orange is taken from, and the slow counter's
/// ticks over the same time. `None` for the cycles if this core has no cycle counter.
pub fn core_clock() -> (Option<u32>, u32, u32) {
    const DEMCR: *mut u32 = 0xE000_EDFC as *mut u32;
    const DWT_CTRL: *mut u32 = 0xE000_1000 as *mut u32;
    const DWT_CYCCNT: *const u32 = 0xE000_1004 as *const u32;
    const SLOW_TICKS: *const u32 = (orange_pac::base::AON_CMU + orange_pac::cmu::AON_SLOW_TICKS) as *const u32;
    // SAFETY: the core's own debug registers: trace on, cycle counter on, and back as they were.
    unsafe {
        let (demcr, ctrl) = (DEMCR.read_volatile(), DWT_CTRL.read_volatile());
        DEMCR.write_volatile(demcr | (1 << 24));
        let has_counter = DWT_CTRL.read_volatile() & (1 << 25) == 0;
        DWT_CTRL.write_volatile(DWT_CTRL.read_volatile() | 1);
        let (fast0, slow0, cycles0) =
            (orange_hal::time::read_fast_ticks_6mhz(), SLOW_TICKS.read_volatile(), DWT_CYCCNT.read_volatile());
        let mut fast1 = fast0;
        while fast1.wrapping_sub(fast0) < 120_000 {
            fast1 = orange_hal::time::read_fast_ticks_6mhz();
        }
        let (slow1, cycles1) = (SLOW_TICKS.read_volatile(), DWT_CYCCNT.read_volatile());
        DWT_CTRL.write_volatile(ctrl);
        DEMCR.write_volatile(demcr);
        let fast = fast1.wrapping_sub(fast0) as u32;
        let cycles = cycles1.wrapping_sub(cycles0);
        let hz = (has_counter && cycles != 0).then(|| (cycles as u64 * 6_000_000 / fast as u64) as u32);
        (hz, fast, slow1.wrapping_sub(slow0))
    }
}
