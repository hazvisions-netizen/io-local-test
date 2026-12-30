//! Alarms: up to four, by the clocks where the wearer is, with the phone near or away.
//!
//! What they are comes from Lens ([`Alarm`]); when each rings next, what is put off and what was
//! missed is worked out and kept here. An alarm rings for a minute. Unanswered, it rings again
//! after nine minutes, three times over, and is then missed. While the glasses are folded it
//! waits for them to be opened, and after half an hour it is missed.

use io_local_protocol::alarms::{ALARMS, Alarm, AlarmsMessage, AlarmsTold, read_alarms, write_alarm};
use io_local_protocol::time::{DAY_S, Zone, weekday_of};
use io_local_protocol::wire::{ProtoError, Reader, Writer};

pub const RING_MS: u64 = 60_000;
pub const SNOOZE_S: u32 = 9 * 60;
/// How often it is put off by itself before it is missed.
const UNANSWERED: u8 = 3;
/// Later than this it does not ring any more.
const LATE_S: u32 = 30 * 60;
/// How long "Missed 7:00" stands.
const MISSED_S: u32 = 12 * 3600;

/// One that rings, for the picture.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ringing {
    /// The first of them, 0 to 3; and the minute of the day it is set for.
    pub place: u8,
    pub minute: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Turn {
    /// It rings now: a page over everything.
    Ring(Ringing),
    /// It has come due with the glasses folded: only the light.
    Hold,
    /// The ringing is over with no answer; it rings again later or was missed.
    Unanswered,
    /// One was missed without ringing.
    Missed,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct State {
    /// It rings at the first of its times after this, in UTC. 0: from now on.
    from: u32,
    /// Put off until then; 0 if it is not.
    again: u32,
    unanswered: u8,
}

#[derive(Clone, Debug, Default)]
pub struct Alarms {
    alarms: [Alarm; ALARMS],
    states: [State; ALARMS],
    /// Bits by place: what rings now, and what waits for the glasses to be opened.
    ringing: u8,
    held: u8,
    ends_ms: u64,
    missed: Option<(u8, u16)>,
    missed_at: u32,
}

/// Bytes in the store: what they are, and how they stand.
pub const LIST: usize = 1 + 6 * ALARMS;
pub const STATE: usize = 8 + 9 * ALARMS;
const VERSION: u8 = 1;
const NONE: u8 = 0xFF;

/// The first time after `from` that `alarm` is set for.
fn after(alarm: &Alarm, from: u32, zone: &Zone) -> Option<u32> {
    if !alarm.on {
        return None;
    }
    let at = |day: u32| Some(zone.utc(day.checked_mul(DAY_S)?.checked_add(alarm.minute as u32 * 60)?)).filter(|utc| *utc > from);
    if alarm.days == 0 {
        return at(alarm.date as u32);
    }
    let today = zone.local(from) / DAY_S;
    (today..=today + 7).filter(|day| alarm.days >> weekday_of(*day) & 1 != 0).find_map(at)
}

impl Alarms {
    fn bits(mask: u8) -> impl Iterator<Item = usize> {
        (0..ALARMS).filter(move |place| mask >> place & 1 != 0)
    }

    /// When the one at `place` rings next, in UTC.
    fn due(&self, place: usize, zone: &Zone) -> Option<u32> {
        let state = &self.states[place];
        if state.again != 0 { Some(state.again) } else { after(&self.alarms[place], state.from, zone) }
    }

    pub fn list(&self) -> &[Alarm; ALARMS] {
        &self.alarms
    }

    /// All four from Lens. One that is as it was goes on as it stood, put off or not. True if
    /// something changed.
    pub fn set(&mut self, alarms: &[Alarm; ALARMS], now: Option<u32>) -> bool {
        let mut changed = false;
        for (place, alarm) in alarms.iter().enumerate() {
            if self.alarms[place] != *alarm {
                self.alarms[place] = *alarm;
                self.done(place, now.unwrap_or(0));
                changed = true;
            }
        }
        changed
    }

    /// What the phone says about them. True if something changed.
    pub fn take(&mut self, ask: &AlarmsMessage, now: Option<u32>) -> bool {
        match (ask, now) {
            (AlarmsMessage::Set(alarms), now) => self.set(alarms, now),
            (AlarmsMessage::Stop, Some(now)) => self.stop(now),
            (AlarmsMessage::Snooze, Some(now)) => self.snooze(now),
            (AlarmsMessage::Seen, _) => self.seen(),
            _ => false,
        }
    }

    /// The one at `place` is over until its next time.
    fn done(&mut self, place: usize, now: u32) {
        // Put off or late, `now` is past its time; never before it, or it would ring again.
        self.states[place] = State { from: now, ..State::default() };
        self.ringing &= !(1 << place);
        self.held &= !(1 << place);
    }

    fn miss(&mut self, place: usize, now: u32) {
        self.done(place, now);
        self.missed = Some((place as u8, self.alarms[place].minute));
        self.missed_at = now;
    }

    /// The time zone is another: times that went by with the change are not missed.
    pub fn zone_changed(&mut self, now: u32) {
        for place in 0..ALARMS {
            if self.states[place].again == 0 && (self.ringing | self.held) >> place & 1 == 0 {
                self.states[place].from = now;
            }
        }
    }

    /// To be called about once a second while the time is known. `open`: the wearer can see it.
    pub fn step(&mut self, now: u32, up_ms: u64, open: bool, zone: &Zone) -> Option<Turn> {
        if self.missed.is_some() && now.saturating_sub(self.missed_at) >= MISSED_S {
            self.missed = None;
        }
        let mut turn = None;
        for place in 0..ALARMS {
            let state = &mut self.states[place];
            // New, or the clock has been put back.
            if state.from == 0 || state.from > now {
                state.from = now;
            }
            if state.again > now + SNOOZE_S {
                state.again = now + SNOOZE_S;
            }
            let Some(late) = self.due(place, zone).and_then(|due| now.checked_sub(due)) else { continue };
            let bit = 1 << place;
            if self.ringing & bit != 0 {
                continue;
            }
            if late > LATE_S {
                self.miss(place, now);
                turn = Some(Turn::Missed);
            } else if self.held & bit == 0 {
                self.held |= bit;
                turn = Some(Turn::Hold);
            }
        }
        if self.held != 0 && open {
            self.ringing |= core::mem::take(&mut self.held);
            self.ends_ms = up_ms + RING_MS;
            self.missed = None;
            return self.rings().map(Turn::Ring);
        }
        if self.ringing != 0 && up_ms >= self.ends_ms {
            for place in Self::bits(self.ringing) {
                self.states[place].unanswered += 1;
                if self.states[place].unanswered > UNANSWERED {
                    self.miss(place, now);
                } else {
                    self.states[place].again = now + SNOOZE_S;
                }
            }
            self.ringing = 0;
            return Some(Turn::Unanswered);
        }
        turn
    }

    pub fn rings(&self) -> Option<Ringing> {
        let place = Self::bits(self.ringing).next()?;
        Some(Ringing { place: place as u8, minute: self.alarms[place].minute })
    }

    /// The wearer, or the phone: what rings, waits or is put off is over. False: there was nothing.
    pub fn stop(&mut self, now: u32) -> bool {
        let mut any = false;
        for place in 0..ALARMS {
            if (self.ringing | self.held) >> place & 1 != 0 || self.states[place].again != 0 {
                self.done(place, now);
                any = true;
            }
        }
        any
    }

    /// Nine minutes more, for all that ring or wait. The three times it does so by itself begin again.
    pub fn snooze(&mut self, now: u32) -> bool {
        let asked = self.ringing | self.held;
        for place in Self::bits(asked) {
            self.states[place] = State { again: now + SNOOZE_S, unanswered: 0, ..self.states[place] };
        }
        (self.ringing, self.held) = (0, 0);
        asked != 0
    }

    pub fn seen(&mut self) -> bool {
        self.missed.take().is_some()
    }

    /// The minute of an alarm nobody answered.
    pub fn missed(&self) -> Option<u16> {
        self.missed.map(|(_, minute)| minute)
    }

    /// The next to ring, in UTC, if that is within a day.
    pub fn next(&self, now: u32, zone: &Zone) -> Option<u32> {
        (0..ALARMS).filter_map(|place| self.due(place, zone)).min().filter(|due| *due <= now.saturating_add(DAY_S))
    }

    pub fn told(&self, clock: bool, saved: bool) -> AlarmsTold {
        let snoozed = (0..ALARMS).filter(|place| self.states[*place].again != 0).fold(0, |mask, place| mask | 1 << place);
        AlarmsTold { alarms: self.alarms, clock, saved, ringing: self.ringing | self.held, snoozed: snoozed & !(self.ringing | self.held), missed: self.missed }
    }

    pub fn save_list(&self) -> [u8; LIST] {
        let mut out = [0; LIST];
        let mut w = Writer::new(&mut out);
        let _ = w.write_u8(VERSION);
        for alarm in &self.alarms {
            let _ = write_alarm(alarm, &mut w);
        }
        out
    }

    pub fn save_state(&self) -> [u8; STATE] {
        let mut out = [0; STATE];
        let mut w = Writer::new(&mut out);
        let (place, minute) = self.missed.unwrap_or((NONE, 0));
        let mut write = || -> Result<(), ProtoError> {
            w.write_u8(VERSION)?;
            w.write_u8(place)?;
            w.write_u16(minute)?;
            w.write_u32(self.missed_at)?;
            for state in &self.states {
                w.write_u32(state.from)?;
                w.write_u32(state.again)?;
                w.write_u8(state.unanswered)?;
            }
            Ok(())
        };
        let _ = write();
        out
    }

    /// As saved. A state that is missing or cannot be read leaves the alarms as if just set.
    pub fn load(list: &[u8], state: &[u8]) -> Self {
        let mut found = Self::default();
        if list.first() == Some(&VERSION) {
            found.alarms = read_alarms(&mut Reader::new(&list[1..])).unwrap_or_default();
        }
        let mut r = Reader::new(state);
        let mut read = || -> Result<Option<Self>, ProtoError> {
            if r.read_u8()? != VERSION {
                return Ok(None);
            }
            let mut found = found.clone();
            let (place, minute) = (r.read_u8()?, r.read_u16()?);
            found.missed = ((place as usize) < ALARMS && minute < 1440).then_some((place, minute));
            found.missed_at = r.read_u32()?;
            for state in &mut found.states {
                *state = State { from: r.read_u32()?, again: r.read_u32()?, unanswered: r.read_u8()?.min(UNANSWERED) };
            }
            Ok(Some(found))
        };
        read().ok().flatten().unwrap_or(found)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use io_local_protocol::system::ClockSync;
    use io_local_protocol::time::seconds;

    // New York, up to the change of 14 March 2027.
    const ZONE: Zone = Zone { offset_min: -300, change_utc: 1_805_007_600, after_min: -240 };
    const EVERY_DAY: u8 = 0x7F;

    /// UTC when the clocks in New York show this.
    fn at(month: u8, day: u8, hour: u8, minute: u8) -> u32 {
        let year = if month > 6 { 2026 } else { 2027 };
        ZONE.utc(seconds(&ClockSync { year, month, day, weekday: 0, hour, minute, second: 0 }).unwrap())
    }

    fn weekly(days: u8, hour: u16, minute: u16) -> Alarm {
        Alarm { on: true, days, minute: hour * 60 + minute, date: 0 }
    }

    fn once(month: u8, day: u8, hour: u16, minute: u16) -> Alarm {
        Alarm { on: true, days: 0, minute: hour * 60 + minute, date: (ZONE.local(at(month, day, 12, 0)) / DAY_S) as u16 }
    }

    fn with(alarms: &[Alarm], now: u32) -> Alarms {
        let mut list = [Alarm::NONE; ALARMS];
        list[..alarms.len()].copy_from_slice(alarms);
        let mut all = Alarms::default();
        assert!(all.set(&list, Some(now)));
        assert!(!all.set(&list, Some(now + 9)));
        all
    }

    /// Runs the seconds from `from` to `to`; what happened and when.
    fn run(alarms: &mut Alarms, from: u32, to: u32, open: bool) -> Vec<(u32, Turn)> {
        (from..=to).filter_map(|now| Some((now, alarms.step(now, now as u64 * 1000, open, &ZONE)?))).collect()
    }

    // 29 December 2026 is a Tuesday.
    #[test]
    fn the_next_time_of_an_alarm() {
        let now = at(12, 29, 21, 0);
        let next = |alarm: Alarm, now| after(&alarm, now, &ZONE);
        assert_eq!(next(weekly(EVERY_DAY, 7, 0), now), Some(at(12, 30, 7, 0)));
        assert_eq!(next(weekly(EVERY_DAY, 21, 1), now), Some(at(12, 29, 21, 1)));
        // At the very minute it is the next one.
        assert_eq!(next(weekly(EVERY_DAY, 21, 0), now), Some(at(12, 30, 21, 0)));
        // Only on Tuesdays, just gone by: in a week. Weekdays, on a Friday evening: Monday.
        assert_eq!(next(weekly(0b10, 20, 0), now), Some(at(1, 5, 20, 0)));
        assert_eq!(next(weekly(0b1_1111, 7, 0), at(1, 1, 21, 0)), Some(at(1, 4, 7, 0)));
        assert_eq!(next(once(1, 1, 0, 0), now), Some(at(1, 1, 0, 0)));
        assert_eq!(next(once(12, 29, 20, 0), now), None);
        assert_eq!(next(Alarm { on: false, ..weekly(EVERY_DAY, 7, 0) }, now), None);
        // The night the clocks go forward: 7:00 by the new time, and 2:30, which is not shown,
        // when they are moved; the next day as always.
        assert_eq!(next(weekly(EVERY_DAY, 7, 0), at(3, 13, 21, 0)), Some(ZONE.change_utc + 4 * 3600));
        assert_eq!(next(weekly(EVERY_DAY, 2, 30), at(3, 13, 21, 0)), Some(ZONE.change_utc));
        assert_eq!(next(weekly(EVERY_DAY, 2, 30), ZONE.change_utc), Some(at(3, 15, 2, 30)));
        // The night they go back 1:30 comes twice and rings once.
        let back = Zone { offset_min: -240, change_utc: 1_825_567_200, after_min: -300 };
        let first = after(&weekly(EVERY_DAY, 1, 30), back.change_utc - 6 * 3600, &back).unwrap();
        assert_eq!(first, back.change_utc - 1800);
        assert_eq!(after(&weekly(EVERY_DAY, 1, 30), first, &back), Some(first + 25 * 3600));
    }

    #[test]
    fn it_rings_for_a_minute_and_is_stopped_until_the_next_day() {
        let due = at(12, 30, 7, 0);
        let mut alarms = with(&[weekly(EVERY_DAY, 7, 0)], due - 600);
        let ringing = Ringing { place: 0, minute: 420 };
        assert_eq!(run(&mut alarms, due - 600, due + 20, true), [(due, Turn::Ring(ringing))]);
        assert_eq!(alarms.rings(), Some(ringing));
        assert_eq!(alarms.told(true, true).ringing, 1);
        assert!(alarms.stop(due + 21));
        assert!(!alarms.stop(due + 21));
        assert_eq!(run(&mut alarms, due + 22, due + 7200, true), []);
        assert_eq!(alarms.next(due + 7200, &ZONE), Some(due + DAY_S));
        assert_eq!(alarms.missed(), None);
    }

    #[test]
    fn with_no_answer_it_rings_four_times_and_is_missed() {
        let due = at(12, 30, 7, 0);
        let mut alarms = with(&[once(12, 30, 7, 0)], due - 60);
        let ring = Turn::Ring(Ringing { place: 0, minute: 420 });
        let round = 60 + SNOOZE_S;
        let expected: Vec<_> = (0..4).flat_map(|n| [(due + n * round, ring), (due + n * round + 60, Turn::Unanswered)]).collect();
        assert_eq!(run(&mut alarms, due - 60, due + 7200, true), expected);
        assert_eq!((alarms.missed(), alarms.next(due + 7200, &ZONE)), (Some(420), None));
        assert_eq!(alarms.told(true, true).missed, Some((0, 420)));
        // It stands for half a day, or until it is seen on the phone.
        let mut seen = alarms.clone();
        assert!(seen.seen() && !seen.seen() && seen.missed().is_none());
        run(&mut alarms, due + 7200, due + 3 * round + 60 + MISSED_S - 1, true);
        assert_eq!(alarms.missed(), Some(420));
        run(&mut alarms, due + 3 * round + 60 + MISSED_S, due + 3 * round + 60 + MISSED_S, true);
        assert_eq!(alarms.missed(), None);
    }

    #[test]
    fn put_off_by_hand_it_comes_back_after_nine_minutes_as_often_as_asked() {
        let due = at(12, 30, 7, 0);
        let mut alarms = with(&[weekly(EVERY_DAY, 7, 0)], due - 60);
        assert!(!alarms.snooze(due - 30));
        let mut now = due;
        for _ in 0..6 {
            assert!(matches!(run(&mut alarms, now, now + 5, true)[..], [(when, Turn::Ring(_))] if when == now));
            assert!(alarms.snooze(now + 5));
            assert_eq!((alarms.told(true, true).ringing, alarms.told(true, true).snoozed), (0, 1));
            now += 5 + SNOOZE_S;
            assert_eq!(alarms.next(now - 60, &ZONE), Some(now));
        }
        // Stopped from the phone while it is put off.
        assert!(alarms.stop(now - 60));
        assert_eq!(run(&mut alarms, now - 59, now + 3600, true), []);
    }

    #[test]
    fn folded_it_waits_for_the_glasses_to_be_opened_but_not_for_ever() {
        let due = at(12, 30, 7, 0);
        let start = with(&[weekly(EVERY_DAY, 7, 0)], due - 60);
        let mut alarms = start.clone();
        assert_eq!(run(&mut alarms, due, due + 600, false), [(due, Turn::Hold)]);
        // The phone hears that it is due.
        assert_eq!(alarms.told(true, true).ringing, 1);
        assert!(matches!(run(&mut alarms, due + 601, due + 630, true)[..], [(when, Turn::Ring(_))] if when == due + 601));
        // Folded away while it rings: as with no answer.
        assert_eq!(run(&mut alarms, due + 631, due + 661, false), [(due + 661, Turn::Unanswered)]);
        // Never opened: missed after half an hour, and not rung when it is opened then.
        let mut alarms = start;
        assert_eq!(run(&mut alarms, due, due + 7200, false), [(due, Turn::Hold), (due + LATE_S + 1, Turn::Missed)]);
        assert_eq!(run(&mut alarms, due + 7201, due + 7300, true), []);
        assert_eq!(alarms.missed(), Some(420));
    }

    #[test]
    fn it_outlasts_a_restart() {
        let due = at(12, 30, 7, 0);
        let mut alarms = with(&[weekly(EVERY_DAY, 7, 0), once(12, 30, 7, 5)], due - 60);
        let again = |alarms: &Alarms| Alarms::load(&alarms.save_list(), &alarms.save_state());
        // Restarted before it, off at the time and on again soon after: it rings.
        assert!(matches!(run(&mut again(&alarms), due + 200, due + 210, true)[..], [(when, Turn::Ring(_))] if when == due + 200));
        // On again hours later: both missed, and said once.
        let mut late = again(&alarms);
        assert_eq!(run(&mut late, due + 9000, due + 9100, true), [(due + 9000, Turn::Missed)]);
        assert_eq!(again(&late).missed(), Some(425));
        // Put off, and restarted.
        run(&mut alarms, due, due + 1, true);
        alarms.snooze(due + 2);
        assert_eq!(again(&alarms).next(due + 3, &ZONE), Some(due + 300));
        run(&mut alarms, due + 3, due + 300, true);
        alarms.stop(due + 301);
        assert_eq!(run(&mut again(&alarms), due + 302, due + 3600, true), []);
        // Nothing saved, or something else: no alarms, and none that never were.
        for bytes in [&[][..], &[0xFF; 64], &[1, 2, 3]] {
            assert_eq!(Alarms::load(bytes, bytes).list(), &[Alarm::NONE; ALARMS]);
        }
        // The list without its state: from now on.
        let mut fresh = Alarms::load(&alarms.save_list(), &[]);
        assert_eq!(run(&mut fresh, due + 60, due + 299, true), []);
    }

    #[test]
    fn two_at_once_are_one_ringing_and_changing_one_leaves_the_other() {
        let due = at(12, 30, 7, 0);
        let mut alarms = with(&[weekly(EVERY_DAY, 7, 0), once(12, 30, 7, 0)], due - 60);
        assert_eq!(run(&mut alarms, due - 60, due + 5, true).len(), 1);
        assert_eq!(alarms.told(true, false).ringing, 3);
        alarms.snooze(due + 5);
        // The second is changed in Lens: the first is still put off.
        let mut list = *alarms.list();
        list[1].minute = 600;
        assert!(alarms.set(&list, Some(due + 60)));
        assert_eq!(alarms.told(true, true).snoozed, 1);
        assert_eq!(alarms.next(due + 60, &ZONE), Some(due + 5 + SNOOZE_S));
        // Switched off while it rings: over.
        run(&mut alarms, due + 5 + SNOOZE_S, due + 6 + SNOOZE_S, true);
        list[0].on = false;
        alarms.set(&list, Some(due + 7 + SNOOZE_S));
        assert_eq!(alarms.rings(), None);
        // One past when it was set never rings.
        list[1] = once(12, 30, 7, 0);
        alarms.set(&list, Some(due + 700));
        assert_eq!(run(&mut alarms, due + 700, due + 900, true), []);
        assert_eq!(alarms.missed(), None);
    }

    #[test]
    fn a_clock_put_back_or_another_zone_rings_nothing_twice_and_misses_nothing() {
        let due = at(12, 30, 7, 0);
        let mut alarms = with(&[weekly(EVERY_DAY, 7, 0)], due - 60);
        run(&mut alarms, due, due + 1, true);
        alarms.stop(due + 2);
        // The clock was a day ahead: put back, the alarm still rings the next morning.
        assert_eq!(run(&mut alarms, due - DAY_S + 60, due - DAY_S + 90, true), []);
        assert_eq!(alarms.next(due - 100, &ZONE), Some(due));
        // Landed in London at 10:00: 7:00 there went by on the way, and is not missed.
        let london = Zone::default();
        let now = at(12, 31, 5, 0);
        alarms.zone_changed(now);
        assert_eq!(alarms.step(now, 0, true, &london), None);
        assert_eq!(alarms.next(now, &london), Some(now + 21 * 3600));
    }
}
