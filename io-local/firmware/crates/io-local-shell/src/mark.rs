//! "Mark this moment": two taps on the temple while the dashboard is in front.
//!
//! One tap already wakes the display and otherwise does nothing on the dashboard; the crown's
//! turn, press, double press and hold are all taken. So a pair of taps is free there, and only
//! there: in every other app each tap acts as it always has.
//!
//! What must not count as a pair: the jolt of pressing the crown, one knock felt twice, a row of
//! jolts (steps, putting the glasses straight, taking them off). Hence [`TapPair`]: exactly two
//! taps, [`GAP_MIN_MS`] to [`GAP_MAX_MS`] apart, with quiet before and after them.
//!
//! A mark is kept in [`MarkList`] until the phone says it has it, over a restart as well.

use heapless::Vec;
use io_local_app_sdk::SystemSnapshot;

use crate::days_in_month;

/// The shortest and the longest time between the two taps. The sensor itself finds none closer
/// than about 165 ms; one just over that may be the same knock again.
pub const GAP_MIN_MS: u32 = 180;
pub const GAP_MAX_MS: u32 = 500;
/// No other tap may have come for this long before the first, nor for this long after the second.
/// The second is longer than the longest gap, so that a row of steps is never two taps.
pub const QUIET_BEFORE_MS: u32 = 1_000;
pub const QUIET_AFTER_MS: u32 = 600;
/// Nor may the crown have been touched, whose press is felt as a tap.
pub const CROWN_QUIET_MS: u32 = 500;
/// Nor the temples been opened: unfolding the glasses and putting them on is all jolts.
pub const OPENED_QUIET_MS: u32 = 3_000;
/// How long "Marked 14:32" is shown.
pub const MARK_TOAST_MS: u16 = 2_000;

#[derive(Debug, Clone, Copy, PartialEq)]
struct First {
    at: u32,
    /// This tap put the display on.
    woke: bool,
    /// How long nothing had been touched before it, in seconds.
    idle_s: f32,
}

/// A pair that has been made.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Pair {
    /// When the first tap came.
    pub at_ms: u32,
    pub woke: bool,
    pub idle_s: f32,
}

/// Finds two taps that belong together. All times are the glasses' own clock in milliseconds.
#[derive(Debug, Clone, Copy, Default)]
pub struct TapPair {
    first: Option<First>,
    second: Option<u32>,
    last_tap: Option<u32>,
    /// Taps do not count before this.
    deaf_until: Option<u32>,
}

fn since(now: u32, then: u32) -> u32 {
    now.wrapping_sub(then)
}

impl TapPair {
    pub const fn new() -> Self {
        Self { first: None, second: None, last_tap: None, deaf_until: None }
    }

    /// Lets go of what has been tapped so far.
    pub fn cancel(&mut self) {
        (self.first, self.second) = (None, None);
    }

    /// Something that jolts the glasses, or is no tap at all: nothing counts for `ms` from now.
    pub fn disturb(&mut self, now: u32, ms: u32) {
        self.cancel();
        let until = now.wrapping_add(ms);
        // A longer wait that still runs is kept.
        if self.deaf_until.is_none_or(|deaf| (deaf.wrapping_sub(until) as i32) < 0) {
            self.deaf_until = Some(until);
        }
    }

    /// A tap where a mark can be made (`may`), or somewhere else.
    pub fn tap(&mut self, now: u32, may: bool, woke: bool, idle_s: f32) {
        let before = self.last_tap.replace(now);
        if self.deaf_until.is_some_and(|deaf| (deaf.wrapping_sub(now) as i32) > 0) || !may {
            return self.cancel();
        }
        self.deaf_until = None;
        match (self.first, self.second) {
            // A third: a row of jolts, not a pair.
            (Some(_), Some(_)) => self.cancel(),
            (Some(first), None) if (GAP_MIN_MS..=GAP_MAX_MS).contains(&since(now, first.at)) => self.second = Some(now),
            (Some(_), None) => self.cancel(),
            (None, _) => {
                if before.is_none_or(|before| since(now, before) >= QUIET_BEFORE_MS) {
                    self.first = Some(First { at: now, woke, idle_s });
                }
            }
        }
    }

    /// The pair, once it is known that no third tap follows. Given once.
    pub fn take(&mut self, now: u32) -> Option<Pair> {
        let first = self.first?;
        let Some(second) = self.second else {
            // The first of what never became two.
            if since(now, first.at) >= QUIET_BEFORE_MS {
                self.cancel();
            }
            return None;
        };
        if since(now, second) < QUIET_AFTER_MS {
            return None;
        }
        self.cancel();
        Some(Pair { at_ms: first.at, woke: first.woke, idle_s: first.idle_s })
    }

    /// In how many milliseconds [`Self::take`] is to be called at the latest.
    pub fn due_in(&self, now: u32) -> Option<u32> {
        self.second.map(|second| QUIET_AFTER_MS.saturating_sub(since(now, second)))
    }
}

// ---------------------------------------------------------------------------------------

/// How many marks are kept until the phone takes them.
pub const MAX_MARKS: usize = 15;
/// The list as it is saved: a version, how many, and four bytes for each.
pub const MARKS_BYTES: usize = 2 + 4 * MAX_MARKS;
const VERSION: u8 = 1;
/// Set in a saved time that was read off a clock the phone had not set since the start.
const UNSURE: u32 = 1 << 31;

/// Seconds from the start of 2020 to the time on the glasses' clock, which is the time of day
/// where the wearer is. It serves as a mark's name too.
pub fn clock_seconds(sys: &SystemSnapshot) -> u32 {
    let mut days = sys.day.max(1) as u32 - 1;
    for year in 2020..sys.year.clamp(2020, 2087) {
        days += if days_in_month(year, 2) == 29 { 366 } else { 365 };
    }
    for month in 1..sys.month.clamp(1, 12) {
        days += days_in_month(sys.year, month) as u32;
    }
    days * 86_400 + sys.hour as u32 * 3_600 + sys.minute as u32 * 60 + sys.second as u32
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Kept {
    at: u32,
    sure: bool,
    /// The glasses' own clock when it was made, if that was since they started: then how long
    /// ago it was is known exactly, whatever has been done to the time of day meanwhile.
    made_ms: Option<u32>,
}

/// A mark as the phone is told of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mark {
    /// Its name: see [`clock_seconds`]. The phone gives it back once it has the mark.
    pub at: u32,
    /// How many seconds ago it was, if that is known.
    pub age_s: Option<u32>,
}

/// The marks the phone does not have yet, oldest first.
#[derive(Debug, Clone, Default)]
pub struct MarkList {
    marks: Vec<Kept, MAX_MARKS>,
    /// The phone has set the clock since the glasses started.
    clock_set: bool,
}

impl MarkList {
    pub const fn new() -> Self {
        Self { marks: Vec::new(), clock_set: false }
    }

    pub fn len(&self) -> usize {
        self.marks.len()
    }

    pub fn is_empty(&self) -> bool {
        self.marks.is_empty()
    }

    /// Adds the mark of `made_ms`. `false`: there is no room, and it is not kept.
    pub fn add(&mut self, sys: &SystemSnapshot, made_ms: u32) -> bool {
        let mut at = clock_seconds(sys).saturating_sub(since(sys.now_ms, made_ms) / 1_000);
        // Its name is its own, even if the clock was put back.
        while self.marks.iter().any(|mark| mark.at == at) {
            at += 1;
        }
        self.marks.push(Kept { at, sure: self.clock_set, made_ms: Some(made_ms) }).is_ok()
    }

    /// The phone has set the clock: what was marked before is put right by it.
    pub fn clock_was_set(&mut self, sys: &SystemSnapshot) -> bool {
        self.clock_set = true;
        let now = clock_seconds(sys);
        let mut changed = false;
        for n in 0..self.marks.len() {
            let mark = self.marks[n];
            if let (false, Some(made)) = (mark.sure, mark.made_ms) {
                let mut at = now.saturating_sub(since(sys.now_ms, made) / 1_000);
                while self.marks.iter().enumerate().any(|(other, mark)| other != n && mark.at == at) {
                    at += 1;
                }
                self.marks[n] = Kept { at, sure: true, ..mark };
                changed = true;
            }
        }
        changed
    }

    /// The oldest, to be sent to the phone.
    pub fn next(&self, sys: &SystemSnapshot) -> Option<Mark> {
        let mark = self.marks.first()?;
        let age_s = match mark.made_ms {
            Some(made) => Some(since(sys.now_ms, made) / 1_000),
            // From before a restart: only by the time of day, which has to be right at both ends.
            None if mark.sure && self.clock_set => clock_seconds(sys).checked_sub(mark.at),
            None => None,
        };
        Some(Mark { at: mark.at, age_s })
    }

    /// The phone has it. `false`: there is none by that name.
    pub fn taken(&mut self, at: u32) -> bool {
        let Some(n) = self.marks.iter().position(|mark| mark.at == at) else { return false };
        self.marks.remove(n);
        true
    }

    /// The list to be saved, and how many of the bytes it takes.
    pub fn save(&self) -> ([u8; MARKS_BYTES], usize) {
        let mut out = [0; MARKS_BYTES];
        (out[0], out[1]) = (VERSION, self.marks.len() as u8);
        for (mark, place) in self.marks.iter().zip(out[2..].chunks_exact_mut(4)) {
            place.copy_from_slice(&(mark.at | if mark.sure { 0 } else { UNSURE }).to_le_bytes());
        }
        (out, 2 + 4 * self.marks.len())
    }

    /// What was saved before the glasses started, put before what has been marked since.
    pub fn load(&mut self, saved: &[u8]) {
        let [VERSION, count, rest @ ..] = saved else { return };
        let new = core::mem::take(&mut self.marks);
        for bytes in rest.chunks_exact(4).take(*count as usize) {
            let value = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
            let at = value & !UNSURE;
            if !self.marks.iter().any(|mark| mark.at == at) {
                let _ = self.marks.push(Kept { at, sure: value & UNSURE == 0, made_ms: None });
            }
        }
        for mut mark in new {
            while self.marks.iter().any(|other| other.at == mark.at) {
                mark.at += 1;
            }
            let _ = self.marks.push(mark);
        }
    }
}

#[cfg(test)]
mod tests;
