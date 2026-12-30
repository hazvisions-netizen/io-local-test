//! The last twenty ends of the link to the phone (`io_local_bt::link_ends` has the list and what
//! is said of it), in retained RAM. They are still there after a warm restart: a fault, the
//! watchdog, an update. The ten-second hold of the crown and an empty battery take them: the
//! saved settings on the storage chip have no room for them, and nothing new is written there.

use core::cell::RefCell;

use embassy_sync::blocking_mutex::Mutex;
use embassy_sync::blocking_mutex::raw::CriticalSectionRawMutex;
use io_local_bt::link_ends::{Ends, WORDS, seconds};
use io_local_hal::{log_plain, time};
use io_local_pac::{mem, read32, write32};
use io_local_protocol::system::ClockSync;

/// The list, and after it when this run was last alive, in seconds since its start. Above `black_box`'s.
const LIST: u32 = mem::BOOT_RECORD_ADDR + 0x1A00;
const ALIVE: u32 = LIST + 4 * WORDS as u32;
const _: () = assert!(ALIVE + 4 <= mem::RAM_LOG_ADDR);
/// Above the seconds, to tell them from noise.
const SAID: u32 = 0x4C00_0000;
/// A phone that reads the log asks for piece after piece. After so long a silence it is another reading.
const READING_S: u32 = 30;

struct State {
    ends: Ends,
    read_s: Option<u32>,
}

static STATE: Mutex<CriticalSectionRawMutex, RefCell<State>> = Mutex::new(RefCell::new(State { ends: Ends::new(), read_s: None }));

fn now_s() -> u32 {
    (time::now_ms() / 1_000) as u32
}

fn change(what: impl FnOnce(&mut Ends)) {
    STATE.lock(|state| {
        let mut state = state.borrow_mut();
        what(&mut state.ends);
        for (i, word) in state.ends.to_words().iter().enumerate() {
            // SAFETY: retained RAM kept for this.
            unsafe { write32(LIST + 4 * i as u32, *word) };
        }
    });
    cortex_m::asm::dsb();
}

/// Before any task runs.
pub fn start() {
    let mut words = [0u32; WORDS];
    for (i, word) in words.iter_mut().enumerate() {
        // SAFETY: as above.
        *word = unsafe { read32(LIST + 4 * i as u32) };
    }
    // SAFETY: as above.
    let alive = unsafe { read32(ALIVE) };
    let alive_s = (alive & 0xFF00_0000 == SAID).then_some(alive & 0x00FF_FFFF);
    change(|ends| *ends = Ends::from_run_before(&words, alive_s));
    beat();
}

/// Each beat of the watchdog's task.
pub fn beat() {
    // SAFETY: as above.
    unsafe { write32(ALIVE, SAID | now_s().min(0x00FF_FFFF)) };
}

pub fn came() {
    change(|ends| ends.came(now_s()));
}

pub fn lost(reason: u8) {
    change(|ends| ends.lost(now_s(), reason));
}

/// The phone told the time.
pub fn told(clock: &ClockSync) {
    if let Some(wall_s) = seconds(clock.year, clock.month, clock.day, clock.hour, clock.minute, clock.second) {
        change(|ends| ends.told(now_s(), wall_s));
    }
}

/// A piece of the log was read. At the first of a reading the ends go into the log: a phone looks for
/// the log's end first, so they are in the part it then takes.
pub fn log_is_read() {
    let now = now_s();
    let ends = STATE.lock(|state| {
        let mut state = state.borrow_mut();
        let first = state.read_s.is_none_or(|last| now.saturating_sub(last) >= READING_S);
        state.read_s = Some(now);
        first.then_some(state.ends)
    });
    if let Some(ends) = ends {
        ends.say(|line| log_plain!("{}", line));
    }
}
