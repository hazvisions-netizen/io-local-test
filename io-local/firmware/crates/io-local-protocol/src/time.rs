//! The time of day: UTC, the time zone's rule, and the two turned into what a clock shows.
//!
//! Seconds are counted from 1970 in 32 bits (enough until 2106). "Local seconds" are the same
//! count for what the clocks on the wall show there and then.

use crate::system::ClockSync;

pub const DAY_S: u32 = 86_400;

/// How far the clocks are from UTC now, when that next changes (summer time), and how far they
/// are after that. One change ahead: the phone tells it again long before the one after.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Zone {
    /// Minutes to add to UTC.
    pub offset_min: i16,
    /// In UTC; 0 when no change is known.
    pub change_utc: u32,
    pub after_min: i16,
}

const fn moved(seconds: u32, minutes: i16) -> u32 {
    seconds.wrapping_add_signed(minutes as i32 * 60)
}

impl Zone {
    /// Minutes to add to UTC at `utc`.
    pub const fn offset_at(&self, utc: u32) -> i16 {
        if self.change_utc != 0 && utc >= self.change_utc { self.after_min } else { self.offset_min }
    }

    pub const fn local(&self, utc: u32) -> u32 {
        moved(utc, self.offset_at(utc))
    }

    /// When the clocks show `local`. A time they show twice is the first of the two; one they
    /// skip is the moment they are moved.
    pub const fn utc(&self, local: u32) -> u32 {
        let before = moved(local, -self.offset_min);
        if self.change_utc == 0 || before < self.change_utc {
            return before;
        }
        let after = moved(local, -self.after_min);
        if after >= self.change_utc { after } else { self.change_utc }
    }
}

/// 0 for a Monday to 6 for a Sunday; `day` is days since 1 January 1970, a Thursday.
pub const fn weekday_of(day: u32) -> u8 {
    ((day + 3) % 7) as u8
}

/// A count of seconds as a date and a time of day.
pub const fn civil(seconds: u32) -> ClockSync {
    let (day, of_day) = (seconds / DAY_S, seconds % DAY_S);
    // Years that begin on 1 March, counted from the year 0 (Howard Hinnant's `civil_from_days`).
    let z = day + 719_468;
    let (era, doe) = (z / 146_097, z % 146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    ClockSync {
        year: (yoe + era * 400 + (month <= 2) as u32) as u16,
        month: month as u8,
        day: (doy - (153 * mp + 2) / 5 + 1) as u8,
        weekday: weekday_of(day) + 1,
        hour: (of_day / 3600) as u8,
        minute: (of_day / 60 % 60) as u8,
        second: (of_day % 60) as u8,
    }
}

/// The count of seconds for a date and a time of day; `None` for one that is not, or is outside
/// 1970 to 2105. The weekday is not looked at.
pub fn seconds(time: &ClockSync) -> Option<u32> {
    if !(1970..2106).contains(&time.year) || !(1..=12).contains(&time.month) || time.hour > 23 || time.minute > 59 || time.second > 59 {
        return None;
    }
    let (month, day) = (time.month as u32, time.day as u32);
    let year = time.year as u32 - (month <= 2) as u32;
    let (era, yoe) = (year / 400, year % 400);
    let doy = (153 * (if month > 2 { month - 3 } else { month + 9 }) + 2) / 5 + day.checked_sub(1)?;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    let count = days * DAY_S + time.hour as u32 * 3600 + time.minute as u32 * 60 + time.second as u32;
    // The 31st of a month with 30 days would come back as the 1st of the next.
    (civil(count).day == time.day).then_some(count)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(year: u16, month: u8, day: u8, hour: u8, minute: u8, second: u8) -> u32 {
        seconds(&ClockSync { year, month, day, weekday: 0, hour, minute, second }).unwrap()
    }

    #[test]
    fn dates_and_seconds_go_both_ways() {
        // By `date -u -d @N`.
        for (count, year, month, day, weekday, hour, minute, second) in [
            (0, 1970, 1, 1, 4, 0, 0, 0), (951_782_399, 2000, 2, 28, 1, 23, 59, 59), (951_782_400, 2000, 2, 29, 2, 0, 0, 0),
            (1_798_578_330, 2026, 12, 29, 2, 21, 5, 30), (1_798_761_599, 2026, 12, 31, 4, 23, 59, 59),
            (1_798_761_600, 2027, 1, 1, 5, 0, 0, 0), (1_835_395_200, 2028, 2, 29, 2, 0, 0, 0), (4_102_444_800, 2100, 1, 1, 5, 0, 0, 0),
        ] {
            let time = ClockSync { year, month, day, weekday, hour, minute, second };
            assert_eq!(civil(count), time);
            assert_eq!(seconds(&time), Some(count));
        }
        // Every day from 1970 to 2105, and back.
        for day in 0..49_670 {
            assert_eq!(seconds(&civil(day * DAY_S + 43_199)), Some(day * DAY_S + 43_199));
        }
        let day = |year, month, day| seconds(&ClockSync { year, month, day, weekday: 0, hour: 0, minute: 0, second: 0 });
        for none in [day(2026, 2, 29), day(2026, 4, 31), day(2026, 13, 1), day(2026, 0, 1), day(2026, 1, 0), day(1969, 12, 31), day(2100, 2, 29)] {
            assert_eq!(none, None);
        }
    }

    #[test]
    fn summer_time_begins_and_ends_by_the_rule_without_the_phone() {
        // New York, 2027: clocks forward on 14 March at 2:00 (7:00 UTC), back on 7 November at 2:00 (6:00 UTC).
        let forward = Zone { offset_min: -300, change_utc: at(2027, 3, 14, 7, 0, 0), after_min: -240 };
        assert_eq!(civil(forward.local(at(2027, 3, 14, 6, 59, 59))).hour, 1);
        assert_eq!(civil(forward.local(at(2027, 3, 14, 7, 0, 0))).hour, 3);
        assert_eq!(forward.utc(at(2027, 3, 14, 1, 30, 0)), at(2027, 3, 14, 6, 30, 0));
        assert_eq!(forward.utc(at(2027, 3, 14, 3, 0, 0)), at(2027, 3, 14, 7, 0, 0));
        assert_eq!(forward.utc(at(2027, 3, 14, 7, 0, 0)), at(2027, 3, 14, 11, 0, 0));
        // 2:30 is not shown that night: it is when the clocks are moved.
        assert_eq!(forward.utc(at(2027, 3, 14, 2, 30, 0)), at(2027, 3, 14, 7, 0, 0));

        let back = Zone { offset_min: -240, change_utc: at(2027, 11, 7, 6, 0, 0), after_min: -300 };
        assert_eq!(civil(back.local(at(2027, 11, 7, 5, 59, 59))).hour, 1);
        assert_eq!(civil(back.local(at(2027, 11, 7, 6, 0, 0))).hour, 1);
        // 1:30 comes twice: the first.
        assert_eq!(back.utc(at(2027, 11, 7, 1, 30, 0)), at(2027, 11, 7, 5, 30, 0));
        assert_eq!(back.utc(at(2027, 11, 7, 2, 0, 0)), at(2027, 11, 7, 7, 0, 0));
        // No change known, and half-hour zones.
        let india = Zone { offset_min: 330, ..Zone::default() };
        assert_eq!(civil(india.local(at(2026, 12, 31, 18, 30, 0))), civil(at(2027, 1, 1, 0, 0, 0)));
        assert_eq!(india.utc(at(2027, 1, 1, 0, 0, 0)), at(2026, 12, 31, 18, 30, 0));
    }
}
