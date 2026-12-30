//! "Mark my own voice": the bone-conduction pickup open beside the left microphone while the
//! glasses listen, to tell which of the sound is the wearer speaking. Off as it comes, switched
//! from Lens (link kind 52), saved (key 15). How it is told is in `io_local_hal::mic_wearer`; the
//! steps that open and close the pickup are in `mic_capture`, the marks go out with `mic_live`'s
//! blocks. The pickup's own sound is measured and let go: it is not kept, sent or logged.
//!
//! Until the order of the two channels is proven on the glasses (`mic_wearer::ORDER_PROVEN`), the
//! switch only measures ([`measure`]): both levels go to the log, no sound of that opening goes
//! anywhere, so the glasses do not listen, and after ten minutes they do again by themselves. It
//! is not saved then: a restart ends it too.
//!
//! What it costs: the second channel in the codec, and the timer as reader (8,000 looks a second)
//! in place of the DMA unit, at full pace.

use core::cell::RefCell;
use core::sync::atomic::{AtomicBool, AtomicU8, AtomicU32, Ordering::Relaxed};

use embassy_sync::blocking_mutex::Mutex;
use embassy_sync::blocking_mutex::raw::CriticalSectionRawMutex;
use embassy_time::{Duration, Timer};
use io_local_hal::log_println;
use io_local_hal::mic_stream::{FRAME, Pipeline};
use io_local_hal::mic_wearer::{self, AfterReset, Arrivals, MEASURE_MS, MEASURE_ONLY_MS, Meter, ORDER_PROVEN, SLIPS, Slips, Wearer, Why, Window};
use io_local_hal::probe;
use io_local_hal::time::now_ms;
use io_local_storage::saved_log::key;

use crate::mic_capture::{self, Report};
use crate::mic_clip;

/// The switch, as the phone set it or as it was saved.
static WANT: AtomicBool = AtomicBool::new(false);
/// The pickup is to be opened with the microphone: switched on, and not given up. The one flag
/// that listening looks at.
static USE: AtomicBool = AtomicBool::new(false);
static OPEN: AtomicBool = AtomicBool::new(false);
static WHY: AtomicU8 = AtomicU8::new(Why::Fine as u8);
/// Until when the levels are logged each second; 0 for once a minute.
static MEASURE_UNTIL_MS: AtomicU32 = AtomicU32::new(0);
/// The pickup makes way for the storage until then (`mic_wearer::STORE_HOLD_MS`); 0 not at all.
static HELD_UNTIL_MS: AtomicU32 = AtomicU32::new(0);

struct Shared {
    /// The last second or minute, for the phone.
    last: Window,
    slips: Slips,
}
static SHARED: Mutex<CriticalSectionRawMutex, RefCell<Shared>> =
    Mutex::new(RefCell::new(Shared { last: EMPTY, slips: Slips::new() }));
const EMPTY: Window = Window::new();

#[inline]
pub fn wanted() -> bool {
    USE.load(Relaxed) && (ORDER_PROVEN || time_left()) && !mic_wearer::still(HELD_UNTIL_MS.load(Relaxed), now_ms() as u32)
}

/// The phone wants something of the storage chip. `true`: not now, the pickup is open. While it
/// marks, it is closed for that, and the microphone alone listens on; while it only measures, the
/// storage waits for the end of it.
pub fn store_waits() -> bool {
    if open() && ORDER_PROVEN {
        HELD_UNTIL_MS.store(mic_wearer::until(now_ms() as u32, mic_wearer::STORE_HOLD_MS), Relaxed);
    }
    open()
}

/// For listening, while the phone is away: whether the oldest block must not go to the storage
/// yet, because the pickup is open (`two`). If one is `waiting` the pickup is closed for it, and
/// stays closed until the phone is back.
pub fn spill_waits(two: bool, waiting: impl FnOnce() -> bool) -> bool {
    if !USE.load(Relaxed) {
        return false;
    }
    if (!two || waiting()) && crate::audio_store::keeping() {
        HELD_UNTIL_MS.store(mic_wearer::until(now_ms() as u32, mic_wearer::STORE_HOLD_MS), Relaxed);
    }
    two
}

/// Measuring only: whether its ten minutes still run. When they are over it is switched off.
fn time_left() -> bool {
    if measuring() {
        return true;
    }
    log_println!("[WEARER] the time for measuring is over: switched off, the microphone alone from here");
    leave(Why::Time);
    false
}

/// The two are open and only measured: the glasses hear nothing for the wearer now.
#[inline]
pub fn only_measuring() -> bool {
    !ORDER_PROVEN && open()
}

/// Both channels are open now, or being opened: the reader needs the processor's full pace.
#[inline]
pub fn open() -> bool {
    OPEN.load(Relaxed)
}

/// Both are about to be opened.
pub fn opening() {
    OPEN.store(true, Relaxed);
}

fn measuring() -> bool {
    let until = MEASURE_UNTIL_MS.load(Relaxed);
    if until == 0 {
        return false;
    }
    let going = until.wrapping_sub(now_ms() as u32) as i32 > 0;
    if !going {
        MEASURE_UNTIL_MS.store(0, Relaxed);
    }
    going
}

/// At the start: the switch as it was saved.
pub fn load() {
    let on = crate::saved::get_bool(key::WEARER, false) && ORDER_PROVEN;
    WANT.store(on, Relaxed);
    USE.store(on, Relaxed);
    if on {
        log_println!("[WEARER] on, as saved: the pickup in the temple is opened with the microphone");
    }
}

/// The phone switches it, or only asks. The answer goes into `json`.
pub fn answer(on: Option<bool>, json: &mut heapless::String<192>) {
    if let Some(on) = on {
        WHY.store(Why::Fine as u8, Relaxed);
        probe::pickup_resets_write(0);
        SHARED.lock(|shared| *shared.borrow_mut() = Shared { last: EMPTY, slips: Slips::new() });
        let ms = if ORDER_PROVEN { MEASURE_MS } else { MEASURE_ONLY_MS };
        MEASURE_UNTIL_MS.store(if on { (now_ms() as u32).wrapping_add(ms).max(1) } else { 0 }, Relaxed);
        // Measuring only is never saved as on.
        if WANT.swap(on, Relaxed) != on && (ORDER_PROVEN || !on) {
            crate::saved::set_bool(key::WEARER, on);
        }
        USE.store(on, Relaxed);
        log_println!("[WEARER] the phone switches it {}", if on { "on; levels each second for ten minutes" } else { "off" });
    }
    // Its time may have run out with the microphone closed.
    let _ = wanted();
    let last = SHARED.lock(|shared| shared.borrow().last);
    mic_wearer::answer(json, WANT.load(Relaxed), open(), open() && measuring(), !ORDER_PROVEN, &last, Why::from_u8(WHY.load(Relaxed)));
}

fn leave(why: Why) {
    WHY.store(why as u8, Relaxed);
    USE.store(false, Relaxed);
    if !ORDER_PROVEN {
        // Measuring that has ended is over: it is not a switch that stays on.
        WANT.store(false, Relaxed);
    }
}

/// The start found that a reset came while the pickup was open. It may have been the pickup's
/// doing: in its first minute, or for the second time, it is switched off, before the microphone is
/// opened again. (Measuring only is off after any restart.)
pub fn after_reset(after: AfterReset) {
    probe::pickup_resets_write(after.pickup_resets);
    let off = after.pickup_off || !ORDER_PROVEN;
    log_println!(
        "[WEARER] a reset came with the pickup open ({} since it was switched on): {}",
        after.pickup_resets,
        if off { "switched off" } else { "one more switches it off" }
    );
    if off {
        leave(Why::Reset);
        WANT.store(false, Relaxed);
        crate::saved::set_bool(key::WEARER, false);
    }
}

/// The two did not open, or opened and gave nothing (`silent`). The left microphone alone is
/// tried next.
pub fn would_not_open(silent: bool) {
    OPEN.store(false, Relaxed);
    log_println!(
        "[WEARER] the pickup and the microphone {}: the microphone alone from here",
        if silent { "opened together and gave nothing for two seconds" } else { "could not be opened together" }
    );
    leave(Why::Open);
}

/// The FIFO filled up with both open, and which channel comes next is not certain.
pub fn slipped() {
    let by_store = mic_clip::slipped_by_store();
    let over = SHARED.lock(|shared| shared.borrow_mut().slips.another(now_ms() as u32, by_store));
    log_println!(
        "[WEARER] the reader came too late and the two channels may have changed places: both are opened again{}",
        if by_store { " (the storage kept it away: not counted)" } else if over { "; it happens too often, so the microphone alone from here" } else { "" }
    );
    if over {
        log_println!("[WEARER] given up after {} times in ten minutes, until it is switched on again or the next start", SLIPS);
        leave(Why::Full);
    }
}

/// The pickup beside the listening task's own frame, while both are open.
pub struct Beside {
    pub frame: [i16; FRAME],
    wearer: Wearer,
    window: Window,
    arrivals: Arrivals,
}

impl Beside {
    /// Both have been opened.
    pub fn new(pipeline: &mut Pipeline) -> Self {
        pipeline.mark_by_pickup();
        Self { frame: [0; FRAME], wearer: Wearer::new(), window: EMPTY, arrivals: Arrivals::new(now_ms() as u32) }
    }

    /// Whether the two have stopped delivering, or never began.
    pub fn silent(&self) -> bool {
        self.arrivals.stopped(now_ms() as u32)
    }

    /// The left microphone's frame has just gone into the pipeline: `frame` is the pickup's of
    /// the same moment.
    pub fn heard(&mut self, pipeline: &mut Pipeline) {
        let (left, pickup) = (pipeline.last_power(), mic_wearer::pickup_power(&self.frame));
        let own = self.wearer.frame(pickup, left);
        pipeline.pickup(own);
        self.arrivals.came(now_ms() as u32);
        self.window.add(left, pickup, own, pipeline.last_marked());
        if self.window.frames >= 50 && (self.window.frames >= 3000 || measuring()) {
            self.say();
        }
    }

    fn say(&mut self) {
        let window = core::mem::replace(&mut self.window, EMPTY);
        let [left, left_most, pickup, pickup_most] = window.levels();
        log_println!(
            "[WEARER] {} frames: left rms {} loudest {}; pickup rms {} loudest {}; marked {} by the pickup, {} by loudness",
            window.frames, left, left_most, pickup, pickup_most, window.marked, window.loud
        );
        SHARED.lock(|shared| shared.borrow_mut().last = window);
    }
}

impl Drop for Beside {
    /// Listening ended, whatever ended it: `mic_capture::close` closes both.
    fn drop(&mut self) {
        OPEN.store(false, Relaxed);
        if self.window.frames != 0 {
            self.say();
        }
    }
}

/// What the switch does until the order of the two channels is proven: both are opened, measured
/// and closed again. Nothing here knows the ring of blocks, the store or the link, so none of the
/// sound can get there. `stop`: as for listening. `meanwhile` is done each pass: what was heard
/// before goes on to the phone.
pub async fn measure(report: &mut Report, stop: impl Fn() -> bool, meanwhile: impl Fn()) {
    opening();
    let Some(open) = mic_capture::open(report, true).await else {
        would_not_open(false);
        return;
    };
    log_println!("[WEARER] measuring only, for ten minutes at most: the glasses do NOT listen, and no sound is kept or sent");
    let began_ms = now_ms() as u32;
    let mut steady = false;
    let (mut left, mut pickup) = ([0i16; FRAME], [0i16; FRAME]);
    let (mut meter, mut looks) = (Meter::new(), mic_clip::looks());
    let mut arrivals = Arrivals::new(began_ms);
    let why = loop {
        if stop() {
            break "asked to stop";
        }
        while mic_clip::take_pair(&mut left, &mut pickup) {
            arrivals.came(now_ms() as u32);
            if let Some(window) = meter.pair(&left, &pickup) {
                let ([left, left_most, pickup, pickup_most], seen) = (window.levels(), mic_clip::looks());
                log_println!(
                    "[WEARER] measured {} frames: left rms {} loudest {}; pickup rms {} loudest {}; marked {} by the pickup, {} by loudness; {} looks at the FIFO, longest wait {} us",
                    window.frames, left, left_most, pickup, pickup_most, window.marked, window.loud, seen.wrapping_sub(looks), mic_clip::stream_counts()[3]
                );
                looks = seen;
                SHARED.lock(|shared| shared.borrow_mut().last = window);
            }
        }
        if !wanted() {
            break "switched off, or its time is over";
        }
        if mic_clip::slipped() {
            slipped();
            break "the two channels may be out of step";
        }
        if arrivals.stopped(now_ms() as u32) {
            would_not_open(true);
            break "the two channels gave nothing";
        }
        meanwhile();
        if !steady && (now_ms() as u32).wrapping_sub(began_ms) >= 60_000 {
            steady = true;
            probe::marker_write(probe::MARKER_STEADY);
        }
        Timer::after(Duration::from_millis(10)).await;
    };
    log_println!("[WEARER] measuring ends ({}) after {} s", why, (now_ms() as u32).wrapping_sub(began_ms) / 1000);
    mic_capture::close(report, open).await;
    OPEN.store(false, Relaxed);
}
