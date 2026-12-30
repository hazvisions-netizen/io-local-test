//! The calendar clock of the power chip (PMU registers `0x17D..=0x180`), which goes on through a
//! restart. What it counts is not taken for the time of day: `io_local_app_sdk::clock` keeps how
//! far it is from UTC and decides whether it can be trusted.
//!
//! The four registers are read one after the other, so a read can fall on a change of the minute
//! or the day. They are read until two reads running are the same. A read that fails, or numbers
//! that are no date, are `None`: never zeros.

use crate::ispi::{SLAVE_PMU, try_modify_reg, try_read_reg};

/// Whether the calendar is set to UTC when it is off (the five writes of [`set_steps`]). OFF until the
/// `[CLOCK]` lines have shown how it behaves over a restart and the 10-second hold of the crown.
/// The owner approved these writes on 29 December 2026, and no other of this clock's: not its
/// alarm, its interrupt, the crystal's trim or the power domains.
pub const SET_THE_CALENDAR: bool = false;

/// Minute and second; hour; weekday, month and day; year. All BCD.
const NOW: [u16; 4] = [0x17D, 0x17E, 0x17F, 0x180];
/// Pairs of reads before giving up. The second pair is right unless a change fell in it too.
const TRIES: usize = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CalendarTime {
    pub year: u16,
    pub month: u8,
    pub day: u8,
    /// As it is counted there, 1 Monday to 7 Sunday. Only for the log: it follows from the date.
    pub weekday: u8,
    pub hour: u8,
    pub minute: u8,
    pub second: u8,
}

fn bcd(value: u16) -> Option<u8> {
    let (tens, units) = (value >> 4, value & 0xF);
    (tens < 10 && units < 10).then_some((tens * 10 + units) as u8)
}

const fn days_in(year: u16, month: u8) -> u8 {
    match month {
        4 | 6 | 9 | 11 => 30,
        // 2000 to 2099: every fourth year.
        2 if year % 4 == 0 => 29,
        2 => 28,
        _ => 31,
    }
}

/// The registers as a time, if they hold one.
pub fn decode(words: [u16; 4]) -> Option<CalendarTime> {
    let [minute_second, hour, date, year] = words;
    let time = CalendarTime {
        year: 2000 + bcd(year & 0xFF)? as u16,
        month: bcd((date >> 8) & 0x1F)?,
        day: bcd(date & 0x3F)?,
        weekday: (date >> 13) as u8,
        hour: bcd(hour & 0x3F)?,
        minute: bcd((minute_second >> 8) & 0x7F)?,
        second: bcd(minute_second & 0x7F)?,
    };
    let good = (1..=12).contains(&time.month)
        && (1..=days_in(time.year, time.month)).contains(&time.day)
        && time.hour < 24
        && time.minute < 60
        && time.second < 60;
    good.then_some(time)
}

/// The four registers, the same in two reads running. `None`: one did not answer, or no two agreed.
pub fn read_words(mut read: impl FnMut(u16) -> Option<u16>) -> Option<[u16; 4]> {
    let mut all = || Some([read(NOW[0])?, read(NOW[1])?, read(NOW[2])?, read(NOW[3])?]);
    let mut last = all()?;
    for _ in 0..TRIES {
        let next = all()?;
        if next == last {
            return Some(next);
        }
        last = next;
    }
    None
}

/// What the power chip's calendar holds now, as it is there. Reads only.
pub fn read() -> Option<[u16; 4]> {
    read_words(|reg| try_read_reg(SLAVE_PMU, reg))
}

const fn to_bcd(value: u8) -> u16 {
    ((value / 10) as u16) << 4 | (value % 10) as u16
}

/// What stock does to set it, in stock's order: a register, the bits cleared, the bits set. The
/// last has the four before it taken over.
pub const fn set_steps(time: &CalendarTime) -> [(u16, u16, u16); 5] {
    [
        (0x17C, 0x00FF, to_bcd((time.year % 100) as u8)),
        (0x17B, 0xFF3F, (time.weekday as u16) << 13 | to_bcd(time.month) << 8 | to_bcd(time.day)),
        (0x17A, 0x003F, to_bcd(time.hour)),
        (0x179, 0x7F7F, to_bcd(time.minute) << 8 | to_bcd(time.second)),
        (0x178, 0x0000, 0x0001),
    ]
}

/// Sets the calendar, if [`SET_THE_CALENDAR`]. True if every write went through.
pub fn set(time: &CalendarTime) -> bool {
    if !SET_THE_CALENDAR {
        return false;
    }
    let done = set_steps(time).iter().all(|(reg, clear, bits)| try_modify_reg(SLAVE_PMU, *reg, *clear, *bits).is_some());
    crate::time::delay_us(100);
    done
}

#[cfg(test)]
mod tests {
    use super::*;

    // Tuesday 2026-12-29 21:05:30.
    const WORDS: [u16; 4] = [0x0530, 0x0021, 0x5229, 0x0026];
    const TIME: CalendarTime = CalendarTime { year: 2026, month: 12, day: 29, weekday: 2, hour: 21, minute: 5, second: 30 };

    #[test]
    fn the_registers_are_a_time_or_nothing() {
        assert_eq!(decode(WORDS), Some(TIME));
        // Bits that are not the clock's change nothing.
        assert_eq!(decode([0x8080 | 0x0530, 0xFFC0 | 0x0021, 0x00C0 | 0x5229, 0xFF26]), Some(TIME));
        // Not BCD, no such month, day, hour, minute or second; and all zeros, which is no date.
        for words in [
            [0x053A, 0x21, 0x5229, 0x26], [0x0A30, 0x21, 0x5229, 0x26], [0x0530, 0x2A, 0x5229, 0x26], [0x0530, 0x21, 0x522A, 0x26],
            [0x0530, 0x21, 0x5229, 0xA6], [0x0530, 0x24, 0x5229, 0x26], [0x6030, 0x21, 0x5229, 0x26], [0x0560, 0x21, 0x5229, 0x26],
            [0x0530, 0x21, 0x5329, 0x26], [0x0530, 0x21, 0x5032, 0x26], [0x0530, 0x21, 0x5200, 0x26], [0; 4], [0xFFFF; 4],
        ] {
            assert_eq!(decode(words), None, "{words:04X?}");
        }
        // The 29th of February only in a leap year; 2000 was one.
        assert!(decode([0, 0, 0x0229, 0x28]).is_some() && decode([0, 0, 0x0229, 0x00]).is_some());
        assert_eq!(decode([0, 0, 0x0229, 0x27]), None);
    }

    /// Answers one word after another, as the calendar goes on.
    fn play(words: &[Option<u16>]) -> Option<[u16; 4]> {
        let mut at = 0;
        read_words(|_| {
            at += 1;
            words.get(at - 1).copied().flatten()
        })
    }

    #[test]
    fn a_read_that_falls_on_a_change_is_made_again_and_one_that_fails_is_nothing() {
        let whole = |words: [u16; 4]| words.map(Some);
        let old = [0x5959, 0x23, 0x5229, 0x26];
        let new = [0x0000, 0x00, 0x7230, 0x26];
        // The seconds are read before midnight and the rest after it: 30 December, 23:59:59, or worse.
        let torn = [old[0], new[1], new[2], new[3]];
        let mut seen = [None; 12];
        for (at, words) in [whole(torn), whole(new), whole(new)].iter().enumerate() {
            seen[at * 4..at * 4 + 4].copy_from_slice(words);
        }
        assert_eq!(play(&seen), Some(new));
        // Any one of the reads failing, first time or second: nothing, never a zero.
        let good: [Option<u16>; 8] = core::array::from_fn(|at| Some(WORDS[at % 4]));
        assert_eq!(play(&good), Some(WORDS));
        for at in 0..8 {
            let mut failed = good;
            failed[at] = None;
            assert_eq!(play(&failed), None, "read {at}");
        }
        // It never holds still: given up, not read for ever.
        let mut reads = 0u16;
        assert_eq!(read_words(|_| { reads += 1; Some(reads) }), None);
        assert_eq!(reads as usize, 4 * (TRIES + 1));
    }

    #[test]
    fn it_would_be_set_as_stock_sets_it_and_is_not_set_now() {
        assert!(!SET_THE_CALENDAR);
        let steps = set_steps(&TIME);
        assert_eq!(steps.map(|(reg, ..)| reg), [0x17C, 0x17B, 0x17A, 0x179, 0x178]);
        assert_eq!(steps.map(|(_, _, bits)| bits), [0x0026, 0x5229, 0x0021, 0x0530, 0x0001]);
        // The bits stock keeps: 17C and 17A the rest, 17B 00C0, 179 8080, 178 all.
        assert_eq!(steps.map(|(_, clear, _)| !clear), [0xFF00, 0x00C0, 0xFFC0, 0x8080, 0xFFFF]);
        // What is written reads back as the same time, for dates of every kind.
        for (year, month, day, weekday, hour, minute, second) in [
            (2000, 1, 1, 6, 0, 0, 0), (2024, 2, 29, 4, 23, 59, 59), (2026, 12, 31, 4, 23, 59, 59), (2027, 1, 1, 5, 0, 0, 1),
            (2027, 3, 14, 7, 7, 0, 0), (2028, 2, 29, 2, 12, 30, 45), (2030, 10, 10, 4, 10, 10, 10), (2039, 9, 9, 5, 19, 9, 9),
            (2058, 11, 20, 3, 20, 48, 37), (2099, 12, 31, 4, 9, 8, 7),
        ] {
            let time = CalendarTime { year, month, day, weekday, hour, minute, second };
            let [year, date, hour, minute_second, _] = set_steps(&time).map(|(_, _, bits)| bits);
            assert_eq!(decode([minute_second, hour, date, year]), Some(time));
        }
    }
}
