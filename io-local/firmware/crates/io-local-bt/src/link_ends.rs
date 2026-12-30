//! The last twenty times the link to the phone ended: when, why, and how long until it was back.
//! The device's log holds a few hours at best, and a drop is asked about days later.
//!
//! Nothing but numbers can be put in. The firmware keeps the words (`link_ends.rs` there) in
//! memory that survives a warm restart; this is the list and what is said of it.

use core::fmt::{self, Write};

pub const KEPT: usize = 20;
/// The list in memory: [`MAGIC`], whether the link is up and the count; a sum; the clock; the ends.
pub const WORDS: usize = 3 + 3 * KEPT;
const MAGIC: u32 = 0x4C45_0000; // "LE" + up + count
const UP: u32 = 0x100;

/// Reasons no controller gives. The glasses restarted because they were asked to (an update, or going
/// back to the maker's firmware); they stopped with the link up; the end was never told.
pub const RESTART: u8 = 0xFE;
pub const STOPPED: u8 = 0xFD;
pub const UNTOLD: u8 = 0xFF;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct End {
    /// The phone's local time, in seconds since 2000; 0 if no phone had told it.
    pub wall_s: u32,
    /// Seconds since the glasses had started.
    pub up_s: u32,
    pub reason: u8,
    /// Seconds until a phone was there again.
    pub back_s: Option<u32>,
}

/// `back_s` in its word: 0 is not yet, and one more than the seconds after that. The upper word
/// has the uptime in 24 bits (half a year) and the reason.
impl End {
    const NONE: Self = Self { wall_s: 0, up_s: 0, reason: 0, back_s: None };

    fn words(&self) -> [u32; 3] {
        [self.wall_s, self.up_s.min(0xFF_FFFF) << 8 | u32::from(self.reason), self.back_s.map_or(0, |s| s.saturating_add(1))]
    }

    fn from_words(words: &[u32]) -> Self {
        Self { wall_s: words[0], up_s: words[1] >> 8, reason: words[1] as u8, back_s: words[2].checked_sub(1) }
    }
}

const fn why(reason: u8) -> &'static str {
    match reason {
        0x08 => "the phone was not heard any more",
        0x13 => "the phone hung up",
        0x14 | 0x15 => "the phone is switching off",
        0x16 => "the glasses hung up",
        0x22 => "the phone did not answer the controller",
        0x3B => "the timing was not agreed",
        0x3D => "a packet failed its check",
        0x3E => "it never got going",
        RESTART => "the glasses restarted as asked",
        STOPPED => "the glasses stopped",
        UNTOLD => "nobody said",
        _ => "",
    }
}

impl fmt::Display for End {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.wall_s {
            0 => f.write_str("(no clock)")?,
            wall => {
                let (_, month, day) = date(wall / 86_400);
                let s = wall % 86_400;
                write!(f, "{month:02}-{day:02} {:02}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)?;
            }
        }
        write!(f, " up {}s 0x{:02X} {}", self.up_s, self.reason, why(self.reason))?;
        match self.back_s {
            Some(s) => write!(f, ", back after {s}s"),
            None => f.write_str(", not back"),
        }
    }
}

/// Seconds from 2000 to a local date and time. `None` for what is no date.
pub fn seconds(year: u16, month: u8, day: u8, hour: u8, minute: u8, second: u8) -> Option<u32> {
    if !(2000..2100).contains(&year) || !(1..=12).contains(&month) || !(1..=31).contains(&day) || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let (y, m) = (u32::from(year) - 2000, u32::from(month));
    let leap = |y: u32| y % 4 == 0;
    let mut days = y * 365 + y.div_ceil(4);
    for past in 1..m {
        days += month_days(past, leap(y));
    }
    Some((days + u32::from(day) - 1) * 86_400 + u32::from(hour) * 3600 + u32::from(minute) * 60 + u32::from(second))
}

const fn month_days(month: u32, leap: bool) -> u32 {
    match month {
        2 => 28 + leap as u32,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn date(mut days: u32) -> (u32, u32, u32) {
    let mut year = 0;
    loop {
        let long = 365 + u32::from(year % 4 == 0);
        if days < long {
            break;
        }
        days -= long;
        year += 1;
    }
    let mut month = 1;
    while days >= month_days(month, year % 4 == 0) {
        days -= month_days(month, year % 4 == 0);
        month += 1;
    }
    (2000 + year, month, days + 1)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ends {
    n: usize,
    up: bool,
    /// The clock less the uptime, once a phone has told the clock in this run.
    clock: u32,
    /// The last end was in this run, so that its time can be told without a clock.
    same_run: bool,
    list: [End; KEPT],
}

impl Default for Ends {
    fn default() -> Self {
        Self::new()
    }
}

impl Ends {
    pub const fn new() -> Self {
        Self { n: 0, up: false, clock: 0, same_run: false, list: [End::NONE; KEPT] }
    }

    /// At a start: what the run before left in memory, and when it was last alive, by its own uptime.
    /// A link that was up then ended with that run.
    pub fn from_run_before(words: &[u32; WORDS], alive_s: Option<u32>) -> Self {
        let n = (words[0] & 0xFF) as usize;
        if words[0] & !(0xFF | UP) != MAGIC || n > KEPT || words[1] != sum(words) {
            return Self::new();
        }
        let mut ends = Self { n, up: words[0] & UP != 0, clock: words[2], ..Self::new() };
        for (end, words) in ends.list[..n].iter_mut().zip(words[3..].chunks_exact(3)) {
            *end = End::from_words(words);
        }
        ends.lost(alive_s.unwrap_or(0), STOPPED);
        (ends.clock, ends.same_run) = (0, false);
        ends
    }

    pub fn to_words(&self) -> [u32; WORDS] {
        let mut words = [0; WORDS];
        words[0] = MAGIC | if self.up { UP } else { 0 } | self.n as u32;
        words[2] = self.clock;
        for (out, end) in words[3..].chunks_exact_mut(3).zip(&self.list[..self.n]) {
            out.copy_from_slice(&end.words());
        }
        words[1] = sum(&words);
        words
    }

    pub fn iter(&self) -> impl Iterator<Item = &End> {
        self.list[..self.n].iter()
    }

    pub const fn is_up(&self) -> bool {
        self.up
    }

    /// A phone is there.
    pub fn came(&mut self, now_s: u32) {
        // The controller was started afresh under the last link.
        self.lost(now_s, UNTOLD);
        self.up = true;
        if self.same_run
            && let Some(last) = self.last()
        {
            last.back_s = Some(now_s.saturating_sub(last.up_s));
        }
    }

    /// The link ended. Told twice of the same one, the first counts.
    pub fn lost(&mut self, now_s: u32, reason: u8) {
        if !self.up {
            return;
        }
        self.up = false;
        self.same_run = true;
        if self.n == KEPT {
            self.list.copy_within(1.., 0);
            self.n -= 1;
        }
        let wall_s = if self.clock == 0 { 0 } else { self.clock.wrapping_add(now_s) };
        self.list[self.n] = End { wall_s, up_s: now_s, reason, back_s: None };
        self.n += 1;
    }

    /// The phone told the clock, as it does at each connection.
    pub fn told(&mut self, now_s: u32, wall_s: u32) {
        self.clock = wall_s.wrapping_sub(now_s);
        // An end before this start: only the clock can say how long ago it was.
        if self.up
            && !self.same_run
            && let Some(last) = self.last()
            && last.back_s.is_none()
            && last.wall_s != 0
        {
            last.back_s = wall_s.checked_sub(last.wall_s);
        }
    }

    fn last(&mut self) -> Option<&mut End> {
        self.list[..self.n].last_mut()
    }

    /// As lines of the log, oldest first.
    pub fn say(&self, mut line: impl FnMut(&str)) {
        for end in self.iter() {
            let mut text = heapless::String::<112>::new();
            let _ = write!(text, "[ENDS] {end}");
            line(&text);
        }
    }
}

fn sum(words: &[u32; WORDS]) -> u32 {
    let n = ((words[0] & 0xFF) as usize).min(KEPT);
    words[2..3 + 3 * n].iter().fold(0x2B1D_4C45 ^ words[0], |sum, word| sum.rotate_left(5).wrapping_add(*word))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::string::{String, ToString};
    use std::vec::Vec;

    fn said(ends: &Ends) -> Vec<String> {
        let mut lines = Vec::new();
        ends.say(|line| lines.push(line.to_string()));
        lines
    }

    #[test]
    fn the_clock_goes_there_and_back() {
        assert_eq!(seconds(2000, 1, 1, 0, 0, 0), Some(0));
        assert_eq!(seconds(2000, 3, 1, 0, 0, 0), Some(60 * 86_400));
        // 2026-12-29 18:04:05 UTC is 1798567445 since 1970, and 2000 began at 946684800.
        assert_eq!(seconds(2026, 12, 29, 18, 4, 5), Some(1_798_567_445 - 946_684_800));
        for day in 0..36_500 {
            let (y, m, d) = date(day);
            assert_eq!(seconds(y as u16, m as u8, d as u8, 0, 0, 0), Some(day * 86_400));
        }
        assert_eq!(seconds(1999, 1, 1, 0, 0, 0), None);
        assert_eq!(seconds(2026, 13, 1, 0, 0, 0), None);
    }

    #[test]
    fn an_end_has_its_reason_its_time_and_how_long_it_took_to_be_back() {
        let mut ends = Ends::new();
        ends.came(5);
        ends.lost(9, 0x3E);
        ends.came(20);
        ends.told(21, seconds(2026, 12, 29, 18, 0, 0).unwrap());
        ends.lost(81, 0x08);
        ends.lost(82, 0x16);
        assert_eq!(said(&ends), [
            "[ENDS] (no clock) up 9s 0x3E it never got going, back after 11s",
            "[ENDS] 12-29 18:01:00 up 81s 0x08 the phone was not heard any more, not back",
        ]);
        ends.came(93);
        assert_eq!(ends.iter().last().unwrap().back_s, Some(12));
        // The controller was started afresh, and nobody told of the end.
        ends.came(200);
        assert_eq!(ends.iter().last().unwrap().reason, UNTOLD);
    }

    #[test]
    fn it_goes_on_over_a_restart_and_a_run_that_stopped_under_the_link_is_an_end() {
        let noon = seconds(2027, 1, 1, 12, 0, 0).unwrap();
        let mut ends = Ends::new();
        ends.came(5);
        ends.told(6, noon + 6);
        // An update: noted before the glasses hang up, and the end that follows is the same one.
        ends.lost(100, RESTART);
        ends.lost(100, 0x16);
        let mut ends = Ends::from_run_before(&ends.to_words(), Some(101));
        assert!(!ends.is_up());
        ends.came(8);
        assert_eq!(ends.iter().last().unwrap().back_s, None, "no clock yet");
        ends.told(9, noon + 130);
        assert_eq!(ends.iter().last().unwrap().back_s, Some(30));
        // A fault with the link up.
        let ends = Ends::from_run_before(&ends.to_words(), Some(509));
        assert_eq!(said(&ends), [
            "[ENDS] 01-01 12:01:40 up 100s 0xFE the glasses restarted as asked, back after 30s",
            "[ENDS] 01-01 12:10:30 up 509s 0xFD the glasses stopped, not back",
        ]);
    }

    #[test]
    fn twenty_are_kept_and_noise_is_no_list() {
        let mut ends = Ends::new();
        for at in 0..30 {
            ends.came(at * 10);
            ends.lost(at * 10 + 5, 0x13);
        }
        assert_eq!(ends.iter().count(), KEPT);
        assert_eq!(ends.iter().next().unwrap().up_s, 105);
        let words = ends.to_words();
        assert_eq!(Ends::from_run_before(&words, None).iter().count(), KEPT);
        for at in 0..WORDS {
            let mut noise = words;
            noise[at] ^= 1 << (at % 32);
            assert!(Ends::from_run_before(&noise, None).iter().next().is_none(), "word {at}");
        }
        assert!(Ends::from_run_before(&[0xFFFF_FFFF; WORDS], None).iter().next().is_none());
        assert!(said(&ends).iter().all(|line| line.len() < 112));
    }
}
