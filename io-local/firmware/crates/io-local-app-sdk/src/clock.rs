//! What time it is, and how the glasses know it.
//!
//! The phone gives UTC and the time zone, and the time is counted on from there. The power
//! chip's calendar goes on through a restart, but it is not set to anything known. So how far it
//! is from UTC is saved, and after a restart the time comes from the two, if the calendar has
//! not stopped or begun again. Otherwise the time is not known, and the clock shows "--:--" until the phone
//! tells it: a wrong time is never shown as if it were right.

use io_local_protocol::system::ClockSync;
use io_local_protocol::time::{Zone, civil, seconds};
use io_local_protocol::wire::{ProtoError, Reader, Writer};

/// The time of day. `up_ms` is time since the start throughout.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Clock {
    /// UTC, in milliseconds from 1970, when the glasses started. 0: not known.
    start_ms: u64,
    pub zone: Zone,
    /// It is UTC. Not so with a phone app that tells only what its own clock shows: enough to
    /// show the time, not to ring by or to save.
    real: bool,
}

impl Clock {
    pub const UNKNOWN: Self = Self { start_ms: 0, zone: Zone { offset_min: 0, change_utc: 0, after_min: 0 }, real: false };

    /// The phone's time, or the calendar's when it can be trusted.
    pub fn set(&mut self, utc: u32, ms: u16, zone: Zone, up_ms: u64) {
        *self = Self { start_ms: (utc as u64 * 1000 + ms as u64).saturating_sub(up_ms), zone, real: true };
    }

    /// What the phone's clock shows, from an app that does not say more. Nothing new if this
    /// clock shows the same. False if it was no time at all.
    pub fn set_local(&mut self, time: &ClockSync, up_ms: u64) -> bool {
        let Some(told) = seconds(time) else { return false };
        if self.local_seconds(up_ms).is_none_or(|here| here.abs_diff(told) > 2) {
            *self = Self { start_ms: (told as u64 * 1000).saturating_sub(up_ms), zone: Zone::default(), real: false };
        }
        true
    }

    fn now(&self, up_ms: u64) -> Option<u32> {
        (self.start_ms != 0).then(|| ((self.start_ms + up_ms) / 1000) as u32)
    }

    /// UTC in seconds, if it is known.
    pub fn utc(&self, up_ms: u64) -> Option<u32> {
        self.now(up_ms).filter(|_| self.real)
    }

    fn local_seconds(&self, up_ms: u64) -> Option<u32> {
        self.now(up_ms).map(|utc| self.zone.local(utc))
    }

    /// What the clock shows here, if the time is known.
    pub fn local(&self, up_ms: u64) -> Option<ClockSync> {
        self.local_seconds(up_ms).map(civil)
    }

    /// Thousandths of the second it is in.
    pub fn ms(&self, up_ms: u64) -> u16 {
        ((self.start_ms + up_ms) % 1000) as u16
    }

    /// Time since the start when it is `utc`: 0 for a time before it.
    pub fn up_at(&self, utc: u32) -> u64 {
        (utc as u64 * 1000).saturating_sub(self.start_ms)
    }
}

/// How far the power chip's calendar is from UTC, as saved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Kept {
    /// Seconds to add to the calendar for UTC.
    pub ahead: i32,
    /// UTC when this was found.
    pub at: u32,
    pub zone: Zone,
}

/// Bytes of it in the store.
pub const KEPT: usize = 17;
const KEPT_VERSION: u8 = 1;
/// Saved again after this long though nothing has changed, so that a calendar that began again
/// is found out by being behind it.
const KEEP_AGAIN_S: u32 = 24 * 3600;
/// Less than this is the reading, not the calendar.
const SAME_S: u32 = 2;

impl Kept {
    pub fn new(utc: u32, calendar: u32, zone: Zone) -> Self {
        Self { ahead: utc.wrapping_sub(calendar) as i32, at: utc, zone }
    }

    /// Whether this is worth a write, with `last` saved.
    pub fn worth_saving(&self, last: Option<&Self>) -> bool {
        last.is_none_or(|last| {
            self.zone != last.zone || self.ahead.abs_diff(last.ahead) >= SAME_S || self.at.abs_diff(last.at) >= KEEP_AGAIN_S
        })
    }

    /// UTC by a calendar that has been seen to run. `None` if it stands before where it was when
    /// this was saved: it began again meanwhile, and says nothing.
    pub fn utc(&self, calendar: u32) -> Option<u32> {
        let utc = calendar.wrapping_add_signed(self.ahead);
        (utc.saturating_add(SAME_S) >= self.at && utc - self.at.min(utc) < i32::MAX as u32).then_some(utc)
    }

    pub fn encode(&self) -> [u8; KEPT] {
        let mut out = [0; KEPT];
        let mut w = Writer::new(&mut out);
        let _ = self.write(&mut w);
        out
    }

    fn write(&self, w: &mut Writer<'_>) -> Result<(), ProtoError> {
        w.write_u8(KEPT_VERSION)?;
        w.write_i32(self.ahead)?;
        w.write_u32(self.at)?;
        w.write_i16(self.zone.offset_min)?;
        w.write_u32(self.zone.change_utc)?;
        w.write_i16(self.zone.after_min)
    }

    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let mut r = Reader::new(bytes);
        let mut read = || -> Result<Option<Self>, ProtoError> {
            if r.read_u8()? != KEPT_VERSION {
                return Ok(None);
            }
            let (ahead, at) = (r.read_i32()?, r.read_u32()?);
            let zone = Zone { offset_min: r.read_i16()?, change_utc: r.read_u32()?, after_min: r.read_i16()? };
            Ok(Some(Self { ahead, at, zone }))
        };
        read().ok().flatten()
    }
}

/// Watches the calendar just after the start, until its second changes: then it runs, and the
/// second has just begun. One that stands still is no clock, whatever it shows.
#[derive(Clone, Copy, Debug, Default)]
pub struct Watch {
    first: Option<(u32, u64)>,
    tries: u8,
    pub over: bool,
}

/// How often to look, and for how long at most.
pub const LOOK_MS: u64 = 100;
const LOOKS: u8 = 25;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Seen {
    Looking,
    /// It runs, and this is what it shows.
    Runs(u32),
    /// It did not answer, holds no date, or does not go on as time does.
    No,
}

impl Watch {
    pub const fn new() -> Self {
        Self { first: None, tries: 0, over: false }
    }

    /// One look. `calendar`: seconds by it, if it could be read and is a date.
    pub fn look(&mut self, calendar: Option<u32>, up_ms: u64) -> Seen {
        self.tries += 1;
        let seen = match (self.first, calendar) {
            (None, Some(now)) => {
                self.first = Some((now, up_ms));
                Seen::Looking
            }
            (Some((first, _)), Some(now)) if now == first => Seen::Looking,
            // On by as much as the time that passed, or it is not a clock.
            (Some((first, at)), Some(now)) => {
                let passed = (up_ms - at) / 1000;
                if now > first && ((now - first) as u64) <= passed + 1 { Seen::Runs(now) } else { Seen::No }
            }
            (_, None) => Seen::Looking,
        };
        let seen = if seen == Seen::Looking && self.tries >= LOOKS { Seen::No } else { seen };
        self.over = seen != Seen::Looking;
        seen
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NEW_YORK: Zone = Zone { offset_min: -300, change_utc: 1_805_007_600, after_min: -240 };
    // Tuesday 2026-12-29 21:05:30 UTC.
    const UTC: u32 = 1_798_578_330;

    #[test]
    fn the_time_is_not_known_until_it_is_told_and_then_goes_on() {
        let mut clock = Clock::UNKNOWN;
        assert_eq!((clock.local(5_000), clock.utc(5_000)), (None, None));
        clock.set(UTC, 600, NEW_YORK, 5_000);
        assert_eq!(clock.utc(5_399), Some(UTC));
        assert_eq!(clock.utc(5_400), Some(UTC + 1));
        let shown = clock.local(5_000).unwrap();
        assert_eq!((shown.month, shown.day, shown.weekday, shown.hour, shown.minute, shown.second), (12, 29, 2, 16, 5, 30));
        // Into the new year here, five hours after it is there.
        let shown = clock.local(5_000 + 50 * 3_600_000).unwrap();
        assert_eq!((shown.year, shown.month, shown.day, shown.hour), (2026, 12, 31, 18));
        // Summer time comes with no word from the phone: 14 March 2027, 1:59:59 and 3:00:00.
        let change = clock.up_at(NEW_YORK.change_utc);
        assert_eq!(clock.local(change - 1).map(|t| (t.hour, t.minute)), Some((1, 59)));
        assert_eq!(clock.local(change).map(|t| (t.hour, t.minute)), Some((3, 0)));
        assert_eq!(clock.up_at(UTC - 1_000_000), 0);
    }

    #[test]
    fn an_app_that_tells_only_what_its_clock_shows_is_enough_to_show_it() {
        let told = |hour, second| ClockSync { year: 2026, month: 12, day: 29, weekday: 2, hour, minute: 5, second };
        let mut clock = Clock::UNKNOWN;
        assert!(clock.set_local(&told(16, 30), 1_000));
        assert_eq!(clock.local(3_000), Some(told(16, 32)));
        assert_eq!(clock.utc(3_000), None);
        // After the full time it changes nothing, unless it is another time.
        clock.set(UTC, 0, NEW_YORK, 1_000);
        let before = clock;
        assert!(clock.set_local(&told(16, 31), 1_000));
        assert_eq!(clock, before);
        assert!(clock.set_local(&told(21, 30), 1_000));
        assert_eq!((clock.local(1_000), clock.utc(1_000)), (Some(told(21, 30)), None));
        // No time at all: as it was.
        assert!(!clock.set_local(&ClockSync { month: 0, ..told(1, 1) }, 1_000));
        assert_eq!(clock.local(1_000), Some(told(21, 30)));
    }

    #[test]
    fn the_calendar_gives_the_time_back_after_a_restart() {
        // It counts from some other date altogether.
        let calendar = 1_000_000_000;
        let kept = Kept::new(UTC, calendar, NEW_YORK);
        assert_eq!(Kept::decode(&kept.encode()), Some(kept));
        assert_eq!(kept.utc(calendar + 40_000), Some(UTC + 40_000));
        // Ahead of UTC, too.
        let ahead = Kept::new(UTC, UTC + 777, NEW_YORK);
        assert_eq!(ahead.utc(UTC + 777 + 60), Some(UTC + 60));
        // It began again, at 2000 or 1970: not known.
        assert_eq!(kept.utc(946_684_800), None);
        assert_eq!(kept.utc(0), None);
        // A second behind is only the reading.
        assert_eq!(kept.utc(calendar - 1), Some(UTC - 1));
        for wrong in [&[][..], &[2; KEPT], &kept.encode()[..KEPT - 1]] {
            assert_eq!(Kept::decode(wrong), None);
        }
    }

    #[test]
    fn it_is_saved_only_when_it_says_something_new() {
        let kept = Kept::new(UTC, 1_000, NEW_YORK);
        assert!(kept.worth_saving(None));
        for (now, calendar, zone, worth) in [
            (UTC + 3600, 4_600, NEW_YORK, false), (UTC + 3600, 4_599, NEW_YORK, false), (UTC + 3600, 4_598, NEW_YORK, true),
            (UTC + 3600, 4_600, Zone::default(), true), (UTC + 86_400, 87_400, NEW_YORK, true),
        ] {
            assert_eq!(Kept::new(now, calendar, zone).worth_saving(Some(&kept)), worth, "{now} {calendar}");
        }
    }

    #[test]
    fn only_a_calendar_that_runs_is_believed() {
        let watch = |seen: &dyn Fn(u64) -> Option<u32>| {
            let mut watch = Watch::default();
            (0..100u64).find_map(|at| Some(watch.look(seen(at * LOOK_MS), at * LOOK_MS)).filter(|_| watch.over).map(|seen| (seen, at)))
        };
        // Its second changes 0.4 s in; then a first read that fails; then it stands still, says
        // nothing, jumps or goes back.
        assert_eq!(watch(&|ms| Some(((ms + 600) / 1000) as u32 + 50)), Some((Seen::Runs(51), 4)));
        assert_eq!(watch(&|ms| (ms > 0).then_some(((ms + 600) / 1000) as u32 + 50)), Some((Seen::Runs(51), 4)));
        assert_eq!(watch(&|_| Some(50)), Some((Seen::No, 24)));
        assert_eq!(watch(&|_| None), Some((Seen::No, 24)));
        assert_eq!(watch(&|ms| Some(if ms < 500 { 50 } else { 90 })), Some((Seen::No, 5)));
        assert_eq!(watch(&|ms| Some(if ms < 500 { 50 } else { 49 })), Some((Seen::No, 5)));
    }
}
