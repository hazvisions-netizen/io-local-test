//! Whether it is the wearer who speaks, told from the bone-conduction pickup in the temple.
//!
//! The pickup is opened as a second channel beside the left microphone (`mic::two`), only while
//! the wearer has switched that on in Lens. Its sound is measured here, 20 ms at a time, and goes
//! nowhere else: what leaves is one bit a frame (`mic_stream::FLAG_PICKUP`). No registers here.
//!
//! The lines below are guesses. They come from stock's own firmware, read by somebody else: the
//! pickup at 0.124 of full scale and the room's channel at 0.010 while the wearer speaks, 0.002
//! and 0.007 in a quiet room, with stock's 12 dB of gain on both. This firmware leaves that gain
//! out, so here the pickup should read an RMS of about 1000 out of 32,768 while the wearer speaks
//! and about 16 in quiet. The `[WEARER]` lines of one run on the glasses are to set them.

use crate::mic_stream::{FRAME, GAIN, Gate, Loud};

/// Whether it is proven on the glasses that the FIFO's first word of a pair is the left
/// microphone's and the second the pickup's. Until it is, an opening of the two is only measured:
/// were they the other way round, the pickup's sound would be sent, kept and written down as the
/// microphone's. What the log has to show first is in the hand-over note `wearer-mark.md`.
pub const ORDER_PROVEN: bool = false;
/// So long after the phone switched it on, a measuring that hears nothing for the wearer ends by
/// itself, and the glasses listen again with the microphone alone.
pub const MEASURE_ONLY_MS: u32 = 10 * 60_000;

/// Whether what an opening gives may be used as sound: one of the microphone alone always, one of
/// the two only once their order is proven. The one question listening asks before it takes any.
pub const fn sound_may_go(two: bool, order_proven: bool) -> bool {
    !two || order_proven
}

/// The pickup counts from this RMS of a 20 ms frame, out of 32,768...
pub const FLOOR_RMS: u32 = 100;
/// ...if it is also at least this much of the left microphone's RMS in the same frame, in
/// hundredths: somebody else's voice is in the air and not in the bone.
pub const RATIO_PERCENT: u32 = 100;
/// So many such frames running are the wearer (one alone is a knock on the frame)...
pub const ON_FRAMES: u8 = 2;
/// ...until so many running are not (200 ms: the gaps between syllables are shorter).
pub const HOLD_FRAMES: u8 = 10;
/// Frames after the opening that count for nothing: both channels settling.
const SETTLE_FRAMES: u8 = 8;

/// How long the levels are logged once a second after the phone switches the mark on. After that
/// it is one line a minute.
pub const MEASURE_MS: u32 = 10 * 60_000;

/// Powers are compared as they are after the left microphone's gain.
const GAIN_POWER: u64 = (GAIN * GAIN) as u64;

/// Decides frame by frame.
pub struct Wearer {
    on: bool,
    run: u8,
    settle: u8,
}

impl Wearer {
    pub const fn new() -> Self {
        Self { on: false, run: 0, settle: SETTLE_FRAMES }
    }

    /// Whether the pickup is as loud as the wearer's own voice makes it, by itself and beside
    /// the left microphone. Both are a frame's power, after the gain.
    fn over(pickup: u64, left: u64) -> bool {
        const FLOOR: u64 = (FLOOR_RMS as u64 * FLOOR_RMS as u64) * GAIN_POWER;
        const RATIO: u64 = RATIO_PERCENT as u64 * RATIO_PERCENT as u64;
        pickup >= FLOOR && pickup * 10_000 >= left * RATIO
    }

    pub fn frame(&mut self, pickup: u64, left: u64) -> bool {
        if self.settle > 0 {
            self.settle -= 1;
            return false;
        }
        // Running frames that say the other thing than it stands at now.
        self.run = if Self::over(pickup, left) != self.on { self.run + 1 } else { 0 };
        if self.run >= if self.on { HOLD_FRAMES } else { ON_FRAMES } {
            (self.on, self.run) = (!self.on, 0);
        }
        self.on
    }
}

/// The power of a frame of the pickup, on the left microphone's scale after its gain.
pub fn pickup_power(frame: &[i16; FRAME]) -> u64 {
    Gate::power(frame) * GAIN_POWER
}

/// An RMS at the microphone, from a power after the gain.
pub fn rms(power: u64) -> u32 {
    power.isqrt() as u32 / GAIN as u32
}

/// Both levels and the decision over a second, or a minute, for the log and the phone.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Window {
    pub frames: u32,
    left: u64,
    left_most: u64,
    pickup: u64,
    pickup_most: u64,
    /// Frames marked by the pickup, and those marked by how loud the left microphone was.
    pub marked: u32,
    pub loud: u32,
}

impl Window {
    pub const fn new() -> Self {
        Self { frames: 0, left: 0, left_most: 0, pickup: 0, pickup_most: 0, marked: 0, loud: 0 }
    }

    pub fn add(&mut self, left: u64, pickup: u64, marked: bool, loud: bool) {
        self.frames += 1;
        self.left = self.left.saturating_add(left);
        self.left_most = self.left_most.max(left);
        self.pickup = self.pickup.saturating_add(pickup);
        self.pickup_most = self.pickup_most.max(pickup);
        self.marked += marked as u32;
        self.loud += loud as u32;
    }

    /// The RMS over all of it and of the loudest frame: the left microphone, then the pickup.
    pub fn levels(&self) -> [u32; 4] {
        let frames = self.frames.max(1) as u64;
        [rms(self.left / frames), rms(self.left_most), rms(self.pickup / frames), rms(self.pickup_most)]
    }
}

/// While the two are only measured: both channels' frames to levels and decisions. No sound comes
/// out of it, whichever way round the channels are.
pub struct Meter {
    wearer: Wearer,
    loud: Loud,
    window: Window,
}

impl Meter {
    pub const fn new() -> Self {
        Self { wearer: Wearer::new(), loud: Loud::new(), window: Window::new() }
    }

    /// A frame of each, of the same moment. The window, once it is a second long.
    pub fn pair(&mut self, left: &[i16; FRAME], pickup: &[i16; FRAME]) -> Option<Window> {
        let (left, pickup) = (pickup_power(left), pickup_power(pickup));
        self.window.add(left, pickup, self.wearer.frame(pickup, left), self.loud.frame(rms(left)));
        (self.window.frames >= 50).then(|| core::mem::replace(&mut self.window, Window::new()))
    }
}

/// The glasses' storage holds interrupts off for about 0.1 ms at a time, and with two channels the
/// FIFO is full after 0.25. So the pickup makes way: it is closed before sound is written there or
/// read back, the glasses listen with the microphone alone meanwhile, and it is opened again so
/// long after the storage was last wanted. (Longer than the minute Lens leaves between two looks
/// for kept sound: the one that found the pickup in the way is followed by one that does not.)
pub const STORE_HOLD_MS: u32 = 90_000;

/// A time `ms` from now, as [`still`] takes it. Never 0, which is no time.
pub const fn until(now_ms: u32, ms: u32) -> u32 {
    let until = now_ms.wrapping_add(ms);
    if until == 0 { 1 } else { until }
}

/// Whether that time is still to come. The clock may come round in between.
pub const fn still(until: u32, now_ms: u32) -> bool {
    until != 0 && until.wrapping_sub(now_ms) as i32 > 0
}

/// Times the FIFO filled up with two channels open. It holds a quarter of a millisecond of the
/// two; what came after that is lost, and which channel comes next is not certain any more. Both
/// are then closed and opened again. So often in so short a time, and the pickup is left closed.
pub struct Slips {
    at_ms: [u32; SLIPS],
    count: usize,
}
pub const SLIPS: usize = 3;
pub const SLIPS_IN_MS: u32 = 10 * 60_000;

impl Slips {
    pub const fn new() -> Self {
        Self { at_ms: [0; SLIPS], count: 0 }
    }

    /// Another one. `true`: too many. One that came while the storage was at work (`by_store`) says
    /// nothing against the pickup and is not counted.
    pub fn another(&mut self, now_ms: u32, by_store: bool) -> bool {
        if by_store {
            return false;
        }
        self.at_ms.rotate_left(1);
        self.at_ms[SLIPS - 1] = now_ms;
        self.count += 1;
        self.count >= SLIPS && now_ms.wrapping_sub(self.at_ms[0]) < SLIPS_IN_MS
    }
}

/// Whether the two channels deliver: so long without a whole frame of each, and the pickup is given
/// up. The timer goes on looking at an empty FIFO, so nothing else would notice.
pub struct Arrivals {
    last_ms: u32,
}
pub const NOTHING_MS: u32 = 2_000;

impl Arrivals {
    /// Both have just been opened.
    pub const fn new(now_ms: u32) -> Self {
        Self { last_ms: now_ms }
    }

    /// A frame of each has come.
    pub fn came(&mut self, now_ms: u32) {
        self.last_ms = now_ms;
    }

    pub const fn stopped(&self, now_ms: u32) -> bool {
        now_ms.wrapping_sub(self.last_ms) >= NOTHING_MS
    }
}

/// What a start makes of a reset that came while the microphone was open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AfterReset {
    /// It counts towards leaving the left microphone closed (two in a row in the first minute).
    pub counts_for_left: bool,
    /// Resets with the pickup open so far, this one with them.
    pub pickup_resets: u8,
    /// The pickup is switched off.
    pub pickup_off: bool,
}
/// So many resets with the pickup open switch it off, however long it had run.
pub const PICKUP_RESETS: u8 = 2;

/// `first_minute`: the microphone had not yet run for a minute. `pickup`: the pickup was open or
/// being opened, which is then what the reset is put down to, and not the left microphone. `before`:
/// the resets with the pickup open before this one.
pub const fn after_reset(first_minute: bool, pickup: bool, before: u8) -> AfterReset {
    let pickup_resets = before.saturating_add(pickup as u8);
    AfterReset {
        counts_for_left: first_minute && !pickup,
        pickup_resets,
        pickup_off: pickup && (first_minute || pickup_resets >= PICKUP_RESETS),
    }
}

/// Why the pickup is not used although it is switched on, or why it was switched off.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Why {
    Fine = 0,
    /// The two could not be opened together, or gave nothing ([`Arrivals`]).
    Open = 1,
    /// The FIFO filled up too often ([`Slips`]).
    Full = 2,
    /// A reset came while the pickup was open, in its first minute or for the second time: switched off.
    Reset = 3,
    /// The time for measuring ([`MEASURE_ONLY_MS`]) is over: switched off.
    Time = 4,
}

impl Why {
    pub const fn from_u8(value: u8) -> Self {
        match value {
            1 => Self::Open,
            2 => Self::Full,
            3 => Self::Reset,
            4 => Self::Time,
            _ => Self::Fine,
        }
    }

    pub const fn word(self) -> &'static str {
        match self {
            Self::Fine => "",
            Self::Open => "open",
            Self::Full => "full",
            Self::Reset => "reset",
            Self::Time => "time",
        }
    }
}

/// The answer to the phone: whether it is switched on, whether the pickup is open now, whether the
/// levels are logged each second, the last second's or minute's levels, how many of its frames were
/// marked, whether this firmware only measures and does not listen meanwhile (`only`), and why
/// the pickup is not used.
pub fn answer(json: &mut impl core::fmt::Write, on: bool, open: bool, measuring: bool, only: bool, last: &Window, why: Why) {
    let [left, _, pickup, _] = last.levels();
    let _ = write!(
        json,
        "{{\"ok\":1,\"on\":{},\"open\":{},\"mea\":{},\"l\":{},\"p\":{},\"n\":{},\"of\":{}",
        on as u8, open as u8, measuring as u8, left, pickup, last.marked, last.frames
    );
    if only {
        let _ = json.write_str(",\"only\":1");
    }
    if why != Why::Fine {
        let _ = write!(json, ",\"why\":\"{}\"", why.word());
    }
    let _ = json.write_str("}");
}

#[cfg(test)]
mod tests {
    extern crate std;
    use super::*;
    use std::string::String;
    use std::vec::Vec;

    /// A power after the gain, from an RMS at the microphone.
    fn power(rms: u32) -> u64 {
        (rms as u64 * GAIN as u64).pow(2)
    }

    fn settled() -> Wearer {
        let mut wearer = Wearer::new();
        for _ in 0..SETTLE_FRAMES {
            // The microphones starting are a bang.
            assert!(!wearer.frame(power(20_000), power(20_000)));
        }
        wearer
    }

    #[test]
    fn the_wearer_is_marked_and_a_loud_other_voice_a_quiet_room_and_a_knock_are_not() {
        let mut wearer = settled();
        let said = |wearer: &mut Wearer, frames: u32, pickup: u32, left: u32| {
            (0..frames).filter(|_| wearer.frame(power(pickup), power(left))).count()
        };
        assert_eq!(said(&mut wearer, 50, 16, 7), 0, "a quiet room, where the pickup's own noise is the louder");
        assert_eq!(said(&mut wearer, 50, 40, 105), 0, "somebody across the table");
        assert_eq!(said(&mut wearer, 50, 150, 900), 0, "somebody close and loud, some of it in the frame");
        assert_eq!(said(&mut wearer, 1, 8000, 300), 0, "a knock");
        assert_eq!(said(&mut wearer, 20, 16, 7), 0);
        assert_eq!(said(&mut wearer, 50, 1000, 300), 49, "the wearer, from the second frame");
        assert_eq!(said(&mut wearer, 6, 16, 7), 6, "the gap between two syllables");
        assert_eq!(said(&mut wearer, 20, 1000, 300), 20);
        assert_eq!(said(&mut wearer, 50, 16, 7), 9, "held for 200 ms and let go");
    }

    #[test]
    fn the_floor_and_the_ratio_are_where_they_are_named() {
        assert!(Wearer::over(power(FLOOR_RMS), 0) && !Wearer::over(power(FLOOR_RMS - 1), 0));
        let left = 2_000;
        let line = left * RATIO_PERCENT / 100;
        assert!(Wearer::over(power(line), power(left)) && !Wearer::over(power(line - 1), power(left)));
        // The loudest there can be does not run over.
        assert!(Wearer::over(power(32_768), power(32_768)));
        let frame: [i16; FRAME] = core::array::from_fn(|n| if n % 2 == 0 { 1000 } else { -1000 });
        assert_eq!((pickup_power(&frame), rms(pickup_power(&frame))), (power(1000), 1000));
    }

    #[test]
    fn a_window_says_both_levels_and_how_much_was_marked() {
        let mut window = Window::default();
        assert_eq!(window.levels(), [0; 4]);
        for at in 0..50 {
            window.add(power(100), power(if at < 25 { 1000 } else { 0 }), at < 30, at < 10);
        }
        assert_eq!(window.levels(), [100, 100, 707, 1000]);
        assert_eq!((window.frames, window.marked, window.loud), (50, 30, 10));
    }

    #[test]
    fn two_channels_give_no_sound_until_their_order_is_proven_on_the_glasses() {
        assert!(sound_may_go(false, false) && sound_may_go(false, true), "the microphone alone is as it was");
        assert!(!sound_may_go(true, false) && sound_may_go(true, true));
        // To be changed together with the constant, once the log has shown it (`wearer-mark.md`).
        assert!(!sound_may_go(true, ORDER_PROVEN));
        assert_eq!(MEASURE_ONLY_MS, 600_000);
    }

    #[test]
    fn measuring_says_both_levels_each_second_and_shows_channels_the_wrong_way_round() {
        let tone = |rms: i16| -> [i16; FRAME] { core::array::from_fn(|n| if n % 2 == 0 { rms } else { -rms }) };
        let second = |meter: &mut Meter, left: i16, pickup: i16| {
            let said: Vec<Window> = (0..50).filter_map(|_| meter.pair(&tone(left), &tone(pickup))).collect();
            assert_eq!(said.len(), 1);
            said[0]
        };
        let mut meter = Meter::new();
        second(&mut meter, 7, 16);
        // The wearer speaks: marked by the pickup, and by loudness.
        let window = second(&mut meter, 300, 1000);
        assert_eq!((window.levels(), window.marked, window.loud), ([300, 300, 1000, 1000], 49, 49));
        second(&mut meter, 7, 16);
        // Somebody else at a metre: the left microphone rises and the pickup does not...
        assert_eq!(second(&mut meter, 105, 20).levels(), [105, 105, 20, 20]);
        // ...and the other way round if the channels are.
        assert_eq!(second(&mut meter, 20, 105).levels(), [20, 20, 105, 105]);
    }

    #[test]
    fn three_slips_in_ten_minutes_are_too_many_and_three_in_an_hour_are_not() {
        let mut slips = Slips::new();
        let start = u32::MAX - 1000; // The clock may wrap in between.
        assert_eq!([0, 200_000, 599_999].map(|at| slips.another(start.wrapping_add(at), false)), [false, false, true]);
        let mut slips = Slips::new();
        let many: Vec<bool> = (0..20).map(|n| slips.another(n * 300_000, false)).collect();
        assert!(many.iter().all(|over| !over));
        // However many the storage caused, they count for nothing among the others.
        let mut slips = Slips::new();
        assert!(!slips.another(0, false) && !slips.another(1, false));
        assert!((2..100).all(|at| !slips.another(at, true)));
        assert!(slips.another(100, false));
    }

    #[test]
    fn the_pickup_makes_way_for_the_storage_past_the_next_look_for_kept_sound() {
        for now in [0, 5_000, u32::MAX - 10, u32::MAX - STORE_HOLD_MS + 1] {
            let held = until(now, STORE_HOLD_MS);
            assert!(held != 0);
            assert!(still(held, now) && still(held, now.wrapping_add(61_000)) && !still(held, now.wrapping_add(STORE_HOLD_MS + 1)));
        }
        assert!(!still(0, 0) && !still(0, u32::MAX));
    }

    #[test]
    fn two_channels_that_give_nothing_for_two_seconds_are_given_up_and_a_slow_pass_is_not() {
        let opened = u32::MAX - 500; // The clock may come round in between.
        let mut arrivals = Arrivals::new(opened);
        assert!(!arrivals.stopped(opened) && !arrivals.stopped(opened.wrapping_add(NOTHING_MS - 1)));
        assert!(arrivals.stopped(opened.wrapping_add(NOTHING_MS)));
        arrivals.came(opened.wrapping_add(1_000));
        assert!(!arrivals.stopped(opened.wrapping_add(NOTHING_MS + 500)));
        assert!(arrivals.stopped(opened.wrapping_add(NOTHING_MS + 1_000)), "or that stop later");
    }

    #[test]
    fn a_reset_in_the_first_minute_is_the_pickups_if_it_was_open_and_the_microphones_if_not() {
        let after = |first_minute, pickup| {
            let after = after_reset(first_minute, pickup, 0);
            (after.counts_for_left, after.pickup_off)
        };
        assert_eq!([after(true, true), after(true, false), after(false, false)], [(false, true), (true, false), (false, false)]);
    }

    #[test]
    fn a_second_reset_with_the_pickup_open_switches_it_off_however_long_it_had_run() {
        let first = after_reset(false, true, 0);
        assert_eq!((first.pickup_resets, first.pickup_off), (1, false));
        // One with the microphone alone in between changes nothing.
        let other = after_reset(false, false, first.pickup_resets);
        assert_eq!((other.pickup_resets, other.pickup_off), (1, false));
        let second = after_reset(false, true, other.pickup_resets);
        assert_eq!((second.pickup_resets, second.pickup_off, second.counts_for_left), (2, true, false));
        assert!(after_reset(false, true, u8::MAX).pickup_off);
    }

    #[test]
    fn the_answer_is_short_and_says_why_only_when_there_is_something_to_say() {
        let mut window = Window::default();
        window.add(power(20), power(400), true, false);
        let mut json = String::new();
        answer(&mut json, true, true, true, false, &window, Why::Fine);
        assert_eq!(json, "{\"ok\":1,\"on\":1,\"open\":1,\"mea\":1,\"l\":20,\"p\":400,\"n\":1,\"of\":1}");
        for why in [Why::Open, Why::Full, Why::Reset, Why::Time] {
            assert_eq!(Why::from_u8(why as u8), why);
            let mut json = String::new();
            let most = Window { frames: 9999, left: u64::MAX, pickup: u64::MAX, marked: 9999, ..Window::default() };
            answer(&mut json, true, false, false, true, &most, why);
            assert!(json.ends_with(&std::format!(",\"only\":1,\"why\":\"{}\"}}", why.word())) && json.len() < 192, "{json}");
        }
    }
}
