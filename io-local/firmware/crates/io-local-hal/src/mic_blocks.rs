//! The microphone's sound collected in blocks by the chip's DMA unit, with no interrupt at all:
//! the listening task finds what has arrived when it wakes for its own work, a hundred times a
//! second. A switch for one start of the glasses, off as it comes (link kind 60).
//!
//! `mic_dma` tried the same unit as stock does and nothing ever moved. What it lacked, from stock
//! 1.0.8.22 (`nuttx_bth.bin`, the M33's image; every `fo` below is a file offset in it):
//! - each DMA unit has sixteen lines to be asked on, and a word that says which part of the chip
//!   asks on each: six bits a line, five lines a word. The M33 writes these words first thing when
//!   it starts (fo 0x5b8, called at fo 0x672). io-local never starts the M33, so they stood as the
//!   chip comes out of reset;
//! - for the unit at `0x5013_0000` they are `0x5000_00E0`, `E4`, `E8` and the low six bits of
//!   `EC`. The codec's capture FIFO is on line 6 (tables at fo 0x115298 and 0x1152a8): bits 6 to 11
//!   of `E4`, which stock makes 0x17 (fo 0x5e6);
//! - no clock, reset or delay is written for the unit anywhere in stock.
//!
//! That these words mean this is read out of the tables, not out of a manual. So two attempts are
//! made: first that one field, and if no sound arrives, all seven words as stock writes them.
//! Whatever is changed is noted where a reset cannot lose it before it is changed, and put back.
//!
//! One channel only. With the pickup open beside the microphone the timer reads.

use core::fmt;

use crate::mic::{self, Bus, Op, ops};
use crate::mic_dma::{self, CLEAR_ERR, CLEAR_TC, ENABLE, FLAGS, Found, LEVEL, LEVEL_MOST, RAW_ERR, UNIT_CONFIG, Verdict, channel_words};
use crate::mic_stream::FRAME;
use crate::probe::Word;

const CMU: u32 = 0x5000_0000;
/// The codec's capture FIFO asks on this line; stock takes the first free channel, which is 0.
pub const LINE: u8 = 6;
pub const CHANNEL: u8 = 0;

/// The M33 side's memory: a list of stretches, then the ring they fill in turn: 512 ms, as long
/// as the ring the timer fills. (A stretch cannot be longer than 4,095 samples.)
const LIST: u32 = mic_dma::STRETCH;
const STRETCHES: u32 = 4;
const STRETCH_SAMPLES: u32 = 2048;
pub const RING: u32 = LIST + 16 * STRETCHES;
pub const SAMPLES: u32 = STRETCHES * STRETCH_SAMPLES;
/// The newest samples the unit says it has written are left for the next look: a burst of four
/// may still be on its way to the memory.
const MARGIN: u32 = 8;
/// A listening task that stayed away longer than this cannot tell how often the ring went round.
const AWAY_US: u32 = 450_000;
/// Between two looks of an attempt.
pub const LOOK_MS: u32 = 50;

/// A change to one of the words that say who asks: the address, the bits, their value.
pub type Route = (u32, u32, u32);

/// The one field that serves the microphone.
pub const ONE: &[Route] = &[(CMU + 0xE4, 0x0000_0FC0, 0x0000_05C0)]; // fo 0x5e6
/// All seven words, as stock writes them.
pub const ALL: &[Route] = &[
    (CMU + 0x14C, 0xFFFF_FFFF, 0x1E04_034C), // fo 0x5be
    (CMU + 0x150, 0xFFFF_FFFF, 0x0B28_921F), // fo 0x5c4
    (CMU + 0x154, 0xFFFF_FFFF, 0x0249_19E6), // fo 0x5ca
    (CMU + 0x0E0, 0xFFFF_FFFF, 0x1C65_86DA), // fo 0x5e0
    (CMU + 0x0E4, 0xFFFF_FFFF, 0x2181_05DD), // fo 0x5e6
    (CMU + 0x0E8, 0xFFFF_FFFF, 0x2C96_48E2), // fo 0x5ec
    (CMU + 0x0EC, 0x0000_0FFF, 0x0000_00D6), // fo 0x5da and 0x5fc
];
const ATTEMPTS: [&[Route]; 2] = [ONE, ALL];

/// The M33's side of the chip is powered, clocked and out of its bus reset: only then may a word
/// of it be touched. Three words of the always-on side say so: the bits looked at, and their value.
const SIDE_ON: [(u32, u32, u32); 3] = [
    (0x4008_5044, 0x0000_010F, 0),
    (0x4008_00A0, 0x0001_1000, 0x0001_1000),
    (0x4008_00CC, 0x0000_0100, 0x0000_0100),
];

/// How far an attempt got: the step it stopped at, or `Reads`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd)]
pub enum Step {
    /// The M33's side of the chip is on.
    Side,
    /// The unit and its words answer, and nobody else is using it.
    Unit,
    /// The words that say who asks kept what was written.
    Lines,
    /// The ring's memory holds and the channel is set up.
    Armed,
    /// The codec was started.
    Started,
    /// The first sound arrived, 50 ms after the start.
    Arrives,
    /// It is the microphone's: its rate, varying, nothing lost.
    Sound,
    /// All of it: the unit reads the microphone.
    Reads,
}

impl Step {
    pub const fn words(self) -> &'static str {
        match self {
            Step::Side => "that side of the chip is not on: nothing touched",
            Step::Unit => "the unit did not answer, or is in use: nothing touched",
            Step::Lines => "the lines' words did not keep what was written",
            Step::Armed => "the channel could not be set up",
            Step::Started => "the codec did not start",
            Step::Arrives => "no block arrived in 50 ms",
            Step::Sound => "what arrived is not the microphone's sound",
            Step::Reads => "DELIVERS",
        }
    }
    /// The same for the phone.
    pub const fn word(self) -> &'static str {
        match self {
            Step::Side => "side",
            Step::Unit => "unit",
            Step::Lines => "lines",
            Step::Armed => "armed",
            Step::Started => "started",
            Step::Arrives => "arrives",
            Step::Sound => "sound",
            Step::Reads => "",
        }
    }
}

/// What an opening of the microphone does about the switch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Plan {
    /// The switch is off: nothing here runs, and the microphone opens as it always has.
    AsEver,
    /// The unit is tried first, and the timer reads if it does not deliver.
    Blocks,
    /// The pickup is opened beside the microphone. Stock feeds the unit a word at a time then,
    /// which has not been tried here: the timer reads both, and the switch waits.
    TimerForTwo,
}

pub const fn plan(on: bool, two: bool) -> Plan {
    match (on, two) {
        (false, _) => Plan::AsEver,
        (true, false) => Plan::Blocks,
        (true, true) => Plan::TimerForTwo,
    }
}

/// Whether the microphone, open now, must be opened again for the switch: it stands otherwise than
/// the way the sound is read. (A try that fails switches it off, so this ends after one.)
pub const fn turned(on: bool, reading: bool, two: bool) -> bool {
    on != reading && !two
}

/// What is done when the phone asks for the switch to be turned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Turn {
    /// It only asked how it stands.
    No,
    To(bool),
    /// Not on again in this start: the reset before it was put down to this. A second one so soon
    /// would have the microphone taken for the cause, and not opened again.
    Refused,
}

pub const fn turn(asked: Option<bool>, reset_by_it: bool) -> Turn {
    match asked {
        None => Turn::No,
        Some(true) if reset_by_it => Turn::Refused,
        Some(on) => Turn::To(on),
    }
}

// ---- What was there before ----

/// The lines' words and the unit as they were, for putting back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Before {
    /// Beside each other as in `ALL`.
    pub lines: [u32; 7],
    pub unit: Found,
    /// All seven words were written since, and not only the microphone's field.
    pub all: bool,
}

pub const BEFORE_WORDS: usize = 18;
const BEFORE_MARK: u32 = 0x4D42_0002; // "MB", layout 2

impl Before {
    /// Read them all. Nothing is written. `None` if a word did not answer or a channel is running
    /// that is not ours: then somebody else uses the unit.
    fn read(bus: &mut impl Bus) -> Option<Self> {
        let mut lines = [0u32; 7];
        for (line, route) in lines.iter_mut().zip(ALL) {
            *line = bus.read(route.0)?;
        }
        let unit = bus.read(UNIT_CONFIG)?;
        let mut configs = [0u32; 8];
        for (channel, config) in configs.iter_mut().enumerate() {
            *config = bus.read(channel_words(channel as u8) + 0x10)?;
        }
        configs.iter().all(|config| config & ENABLE == 0).then_some(Self { lines, unit: Found { unit, configs }, all: false })
    }

    pub fn pack(&self) -> [u32; BEFORE_WORDS] {
        let mut words = [0u32; BEFORE_WORDS];
        words[..7].copy_from_slice(&self.lines);
        words[7] = self.unit.unit;
        words[8..16].copy_from_slice(&self.unit.configs);
        words[16] = self.all as u32;
        words[17] = words[..17].iter().fold(BEFORE_MARK, |sum, word| sum.rotate_left(5) ^ word);
        words
    }

    pub fn unpack(words: &[u32; BEFORE_WORDS]) -> Option<Self> {
        let mut before = Self { lines: [0; 7], unit: Found { unit: words[7], configs: [0; 8] }, all: words[16] == 1 };
        before.lines.copy_from_slice(&words[..7]);
        before.unit.configs.copy_from_slice(&words[8..16]);
        (before.pack() == *words).then_some(before)
    }
}

/// Whether the M33's side of the chip is on. Reads three words that are always there.
pub fn side_on(bus: &mut impl Bus) -> bool {
    SIDE_ON.iter().all(|(at, bits, value)| bus.read(*at).is_some_and(|word| word & bits == *value))
}

/// Put back everything an attempt or a run changed: the channel stopped as stock stops it, the
/// unit, then the lines' words. Safe to do twice. `false` if it could not all be done.
///
/// In the start that wrote them (`same_start`) the bits written are put back whatever they read as:
/// a word may not have taken all it was given. After a reset only a word that still reads as it was
/// written is: one that reads as before needs nothing, and one that reads as neither is left alone,
/// which is not all done.
pub fn put_back(bus: &mut impl Bus, before: &Before, same_start: bool) -> bool {
    if !side_on(bus) {
        return false;
    }
    mic_dma::stop(bus, CHANNEL);
    mic_dma::close(bus, &before.unit);
    let mut done = bus.read(channel_words(CHANNEL) + 0x10).is_some_and(|word| word & ENABLE == 0);
    for (at, bits, value) in ATTEMPTS[before.all as usize] {
        let was = ALL.iter().zip(before.lines).find(|(route, _)| route.0 == *at).map_or(0, |(_, was)| was) & bits;
        if reads(bus, *at, *bits, was) {
            continue;
        }
        if same_start || reads(bus, *at, *bits, *value) {
            let _ = bus.modify(*at, *bits, was);
        }
        done &= reads(bus, *at, *bits, was);
    }
    done
}

fn reads(bus: &mut impl Bus, at: u32, bits: u32, value: u32) -> bool {
    bus.read(at).is_some_and(|word| word & bits == value)
}

// ---- The start, in steps ----

/// The registers, and what a start needs beside them. The glasses' own is in the firmware's
/// `mic_blocks`; the tests have one with the unit and the codec made up.
#[allow(async_fn_in_trait)]
pub trait Side: Bus {
    fn now_us(&mut self) -> u32;
    async fn rest_ms(&mut self, ms: u32);
    /// Before anything is written: note how it was, where a reset cannot lose it.
    fn keep(&mut self, before: &Before);
    /// The note of an earlier opening in this start that could not all be put back.
    fn owed(&mut self) -> Option<Before>;
    /// Everything has been put back (`true`), or could not all be.
    fn kept(&mut self, back: bool);
    fn say(&mut self, attempt: &Attempt);
}

/// One attempt as it went, for the log.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Attempt {
    /// 1: the one field; 2: all seven words.
    pub number: u8,
    pub step: Step,
    pub verdict: Verdict,
    pub before: Option<Before>,
    pub looks: u8,
    pub moved: u32,
    pub rate: u32,
    /// Read back where it stopped: the line's word, the unit's `+0x30` and raw errors, the
    /// channel's five words, the codec's `+0x700`, `+0x708`, `+0x70C` and `+0x714`, and two words
    /// of that side's clocks (`+0x00`) and resets (`+0x34`).
    pub found: [Option<u32>; 14],
}

impl Attempt {
    const fn new(number: u8) -> Self {
        Self { number, step: Step::Side, verdict: Verdict::Pending, before: None, looks: 0, moved: 0, rate: 0, found: [None; 14] }
    }

    fn read_back(&mut self, bus: &mut impl Bus) {
        if self.step == Step::Side {
            return;
        }
        let channel = channel_words(CHANNEL);
        self.found = [
            CMU + 0xE4,
            UNIT_CONFIG,
            RAW_ERR,
            channel,
            channel + 4,
            channel + 8,
            channel + 0xC,
            channel + 0x10,
            mic::CODEC + 0x700,
            mic::CODEC + 0x708,
            FLAGS,
            LEVEL,
            CMU,
            CMU + 0x34,
        ]
        .map(|at| bus.read(at));
    }
}

impl fmt::Display for Attempt {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "attempt {} of 2 ({}): {}",
            self.number,
            if self.number == 1 { "the microphone's line alone" } else { "all lines as stock has them" },
            self.step.words()
        )?;
        if self.step >= Step::Arrives {
            write!(f, " ({} samples in {} looks, {} a second; {})", self.moved, self.looks, self.rate, self.verdict.words())?;
        }
        if let Some(before) = &self.before {
            f.write_str("; lines before")?;
            for word in before.lines {
                write!(f, " {:08X}", word)?;
            }
            write!(f, ", unit {:08X}", before.unit.unit)?;
        }
        let r = &self.found;
        write!(
            f,
            "; now E4={} unit+30={} error={} channel={}/{}/{}/{}/{} codec 700={} 708={} 70C={} 714={} clocks={} resets={}",
            Word(r[0]), Word(r[1]), Word(r[2]), Word(r[3]), Word(r[4]), Word(r[5]), Word(r[6]), Word(r[7]),
            Word(r[8]), Word(r[9]), Word(r[10]), Word(r[11]), Word(r[12]), Word(r[13])
        )
    }
}

/// The codec back to where it was before `ops::START_B_DMA`, so that the next start is a whole
/// one: stock's stop of the stream (`STOP_A`'s first four steps), the threshold, the FIFO
/// emptied, the master off.
pub const fn stream_back(threshold: u32) -> [Op; 9] {
    [
        Op::M(0x700, 0x0000_01FF, 0),
        Op::M(0x700, 0x0010_0000, 0),
        Op::M(0x780, 0x0000_0001, 0),
        Op::M(0x7B0, 0x01FE_0001, 0),
        Op::M(0x708, 0x0000_000F, threshold & 0xF),
        Op::M(0x704, 0, 0x0000_00FF),
        Op::Us(2),
        Op::M(0x704, 0x0000_00FF, 0),
        Op::M(0x080, 0x0000_0001, 0),
    ]
}

/// Start the microphone with the unit reading it, in place of `ops::START_B` and the timer. The
/// codec is set up and not started. At most two attempts, each ended 50 ms after the codec's start
/// if nothing arrives and after 200 ms in any case.
///
/// `Reads`: the unit is reading, and everything heard since the codec's start is in the ring;
/// the reader takes it from there. Anything else: the unit, the lines and the codec are back as they
/// were found, and the timer can start the microphone as it always has.
pub async fn start(side: &mut impl Side, threshold: u32) -> (Step, Reader) {
    let mut step = Step::Side;
    let mut first = side.owed();
    for (at, routes) in ATTEMPTS.iter().enumerate() {
        let mut attempt = Attempt::new(at as u8 + 1);
        let reader = try_one(side, routes, &mut attempt, first).await;
        attempt.read_back(side);
        side.say(&attempt);
        step = attempt.step;
        if let Some(reader) = reader {
            return (step, reader);
        }
        if step >= Step::Started {
            let _ = mic::run(side, &stream_back(threshold));
        }
        let Some(before) = attempt.before else {
            // Nothing was written, and the other attempt would find the same.
            break;
        };
        first = Some(before);
        let back = put_back(side, &before, true);
        side.kept(back);
        // The other words can only help where nobody asked on the line.
        if !back || !matches!(step, Step::Lines | Step::Arrives) {
            break;
        }
    }
    (step, Reader::new(0, false))
}

async fn try_one(side: &mut impl Side, routes: &[Route], attempt: &mut Attempt, first: Option<Before>) -> Option<Reader> {
    if !side_on(side) {
        return None;
    }
    attempt.step = Step::Unit;
    // What an earlier attempt or opening could not put back is not how it was: the older note holds.
    let found = Before::read(side)?;
    let mut before = first.unwrap_or(found);
    before.all |= attempt.number == 2;
    // From here on things are changed.
    side.keep(&before);
    attempt.before = Some(before);

    attempt.step = Step::Lines;
    for (at, bits, value) in routes {
        if side.modify(*at, *bits, *value).is_none() || side.read(*at).is_none_or(|word| word & bits != *value) {
            return None;
        }
    }

    attempt.step = Step::Armed;
    if let Err(verdict) = arm(side) {
        attempt.verdict = verdict;
        return None;
    }
    let flags_before = side.read(FLAGS).unwrap_or(0);

    attempt.step = Step::Started;
    let began_us = side.now_us();
    if mic::run(side, ops::START_B_DMA).is_err() {
        return None;
    }

    attempt.step = Step::Arrives;
    let (mut seen, mut from, mut full) = (0, (0, 0), false);
    for look in 0..4 {
        side.rest_ms(LOOK_MS).await;
        let now = side.now_us();
        let (Some(at), Some(level), Some(flags)) = (position(side), side.read(LEVEL), side.read(FLAGS)) else {
            attempt.verdict = Verdict::Silent;
            return None;
        };
        attempt.looks = look + 1;
        attempt.moved += (at + SAMPLES - seen) % SAMPLES;
        seen = at;
        if attempt.moved == 0 {
            attempt.verdict = Verdict::Nothing;
            return None;
        }
        attempt.step = Step::Sound;
        if side.read(RAW_ERR).is_none_or(|word| word & (1 << CHANNEL) != 0) {
            attempt.verdict = Verdict::UnitError;
            return None;
        }
        if level & 0xF > LEVEL_MOST {
            attempt.verdict = Verdict::Full;
            return None;
        }
        if flags & !flags_before & 1 != 0 {
            attempt.verdict = Verdict::Overflowed;
            return None;
        }
        full = flags & 1 != 0;
        if look == 0 {
            from = (now, attempt.moved);
        }
        attempt.rate =
            ((attempt.moved - from.1) as u64 * 1_000_000 / now.wrapping_sub(from.0).max(1) as u64) as u32;
    }
    if !(15_200..=16_800).contains(&attempt.rate) {
        attempt.verdict = Verdict::Rate;
        return None;
    }
    // A microphone says nothing for a moment after its clock starts, so all of it is looked at.
    let words = attempt.moved / 2;
    let first = side.read(RING);
    if !(1..words).any(|at| side.read(RING + 4 * at) != first) {
        attempt.verdict = Verdict::Flat;
        return None;
    }
    attempt.verdict = Verdict::Delivers;
    attempt.step = Step::Reads;
    Some(Reader::new(began_us, full))
}

/// Stock's opening of the unit, the ring's memory tried at both ends, the list, then the channel's
/// words in stock's order. The unit's interrupts stay off: nothing here needs one.
fn arm(bus: &mut impl Bus) -> Result<(), Verdict> {
    mic_dma::open(bus).ok_or(Verdict::Silent)?;
    bus.modify(UNIT_CONFIG, 0, 1 << (12 + CHANNEL)).ok_or(Verdict::Silent)?;
    let last = RING + 2 * SAMPLES - 4;
    hold(bus, RING, 0x5A5A_A5A5)?;
    hold(bus, last, 0xA5A5_5A5A)?;
    // Nothing of the test is left where the samples go.
    hold(bus, RING, 0)?;
    hold(bus, last, 0)?;
    let control = mic_dma::control(STRETCH_SAMPLES, false);
    let to = |stretch: u32| RING + 2 * STRETCH_SAMPLES * stretch;
    let next = |stretch: u32| LIST + 16 * ((stretch + 1) % STRETCHES);
    for stretch in 0..STRETCHES {
        let at = LIST + 16 * stretch;
        hold(bus, at, mic::FIFO)?;
        hold(bus, at + 4, to(stretch))?;
        hold(bus, at + 8, next(stretch))?;
        hold(bus, at + 12, control)?;
    }
    let channel = channel_words(CHANNEL);
    bus.modify(mic_dma::UNIT + 0x210 + 0x20 * CHANNEL as u32, 3, 0).ok_or(Verdict::Silent)?;
    bus.write(CLEAR_TC, 1 << CHANNEL);
    bus.write(CLEAR_ERR, 1 << CHANNEL);
    bus.write(channel, mic::FIFO);
    bus.write(channel + 4, to(0));
    bus.write(channel + 8, next(0));
    bus.write(channel + 0xC, control);
    let config = mic_dma::config(LINE, false);
    bus.write(channel + 0x10, config);
    bus.write(channel + 0x10, config | ENABLE);
    Ok(())
}

/// Write a word of memory and see that it holds.
fn hold(bus: &mut impl Bus, at: u32, value: u32) -> Result<(), Verdict> {
    bus.read(at).ok_or(Verdict::Silent)?;
    bus.write(at, value);
    if bus.read(at) == Some(value) { Ok(()) } else { Err(Verdict::Memory) }
}

// ---- While it reads ----

/// How many samples into the ring the unit has got.
pub fn position(bus: &mut impl Bus) -> Option<u32> {
    let at = bus.read(channel_words(CHANNEL) + 4)?.wrapping_sub(RING);
    (at % 2 == 0 && at / 2 <= SAMPLES).then_some(at / 2 % SAMPLES)
}

/// Where the listening task is in the ring.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Reader {
    /// Where the unit was at the last look, and when that was.
    seen: u32,
    look_us: u32,
    /// Samples behind that, not taken yet.
    waiting: u32,
    /// The FIFO's flags said at the last look that it had overflowed.
    full: bool,
}

/// One look at the ring.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Look {
    /// `frame` holds the next 20 ms.
    pub whole: bool,
    /// The unit has moved on since the last look.
    pub moved: bool,
    /// Samples lost because the task stayed away longer than the ring lasts.
    pub lost: u32,
    /// Since the last look.
    pub since_us: u32,
    /// The FIFO has overflowed since the last look: sound was lost before the unit took it, how
    /// much is not known. The flag stays once it is set, so this is seen once in an opening.
    pub overran: bool,
    /// The unit or the memory did not answer.
    pub fault: bool,
}

impl Reader {
    /// From the first sample on: the ring began to fill at `began_us`.
    pub const fn new(began_us: u32, full: bool) -> Self {
        Self { seen: 0, look_us: began_us, waiting: 0, full }
    }

    /// The next frame, if a whole one has arrived.
    pub fn take(&mut self, bus: &mut impl Bus, now_us: u32, frame: &mut [i16; FRAME]) -> Look {
        let mut look = Look { since_us: now_us.wrapping_sub(self.look_us), ..Look::default() };
        let Some(at) = position(bus) else {
            look.fault = true;
            return look;
        };
        let moved = (at + SAMPLES - self.seen) % SAMPLES;
        (self.seen, self.look_us) = (at, now_us);
        look.moved = moved != 0;
        self.waiting += moved;
        if let Some(flags) = bus.read(FLAGS) {
            let full = flags & 1 != 0;
            look.overran = full && !self.full;
            self.full = full;
        }
        if look.since_us > AWAY_US || self.waiting >= SAMPLES - MARGIN {
            // The oldest have been written over. On from the newest, as the count says.
            look.lost = self.waiting.max((look.since_us as u64 * 16 / 1000) as u32);
            self.waiting = 0;
            return look;
        }
        if self.waiting < FRAME as u32 + MARGIN {
            return look;
        }
        let from = at + SAMPLES - self.waiting;
        let mut pair = 0u32;
        for (n, sample) in frame.iter_mut().enumerate() {
            let index = (from + n as u32) % SAMPLES;
            if n == 0 || index % 2 == 0 {
                pair = bus.read(RING + 2 * (index & !1)).unwrap_or_else(|| {
                    look.fault = true;
                    0
                });
            }
            *sample = (pair >> (16 * (index % 2))) as u16 as i16;
        }
        self.waiting -= FRAME as u32;
        look.whole = true;
        look
    }
}

/// The answer to the phone: whether it is switched on, whether the unit is reading now, and if
/// not why.
pub fn answer(json: &mut impl fmt::Write, on: bool, reading: bool, why: &str) {
    let _ = write!(json, "{{\"ok\":1,\"on\":{},\"reads\":{}", on as u8, reading as u8);
    if !why.is_empty() {
        let _ = write!(json, ",\"why\":\"{}\"", why);
    }
    let _ = json.write_str("}");
}

#[cfg(test)]
mod tests {
    extern crate std;
    use super::*;
    use crate::mic::Journal;
    use crate::mic_stream::{BLOCK, Pipeline, Ring, Work};
    use std::boxed::Box;
    use std::collections::BTreeMap;
    use std::string::{String, ToString};
    use std::vec::Vec;

    const CONFIG: u32 = channel_words(CHANNEL) + 0x10;

    /// Which part of the chip must be on the microphone's line for the unit to be asked.
    #[derive(Clone, Copy, PartialEq)]
    enum Asks {
        /// As read out of stock's tables: bits 6 to 11 of `E4` are 0x17.
        AsThought,
        /// The other set of words serves this unit: bits 6 to 11 of `0x150` are 0x08.
        OtherWords,
        Never,
    }

    /// The unit, the codec and the memory, made up: the unit follows its list word by word.
    struct Chip {
        held: BTreeMap<u32, u32>,
        writes: Vec<(u32, u32)>,
        asks: Asks,
        us: u32,
        /// Samples the codec has made since it was started, and those the unit has taken.
        made: u32,
        /// What the microphone hears.
        sound: fn(u32) -> i16,
        /// Samples a second.
        rate: u32,
        /// The unit stops taking after so many.
        stops_at: u32,
        silent: Option<u32>,
        /// Bits of a word that no write changes, and bits that stay once they are set.
        stuck: Vec<(u32, u32)>,
        latch: Vec<(u32, u32)>,
        journal: Journal,
        note: Option<Before>,
        said: Vec<String>,
    }

    fn speech(n: u32) -> i16 {
        // Two seconds of a loud hum with an edge, two of next to nothing.
        let noise = (n.wrapping_mul(0x9E37_79B1) >> 27) as i32 - 16;
        let loud = if n / 32_000 % 2 == 0 { 3000 } else { 0 };
        (((n % 80) as i32 - 40) * loud / 40 + noise) as i16
    }

    fn chip(asks: Asks) -> Chip {
        let mut held = BTreeMap::new();
        for (at, _, value) in SIDE_ON {
            held.insert(at, value);
        }
        held.insert(UNIT_CONFIG, 0x800F_F000);
        // The lines as they might stand; what they are out of reset is not known.
        for (n, (at, _, _)) in ALL.iter().enumerate() {
            held.insert(*at, 0x0C30_C30C ^ (n as u32) << 12);
        }
        held.insert(mic::CODEC + 0x708, 0x0000_0102);
        Chip {
            held,
            writes: Vec::new(),
            asks,
            us: 4_294_900_000, // the counter goes round during the test
            made: 0,
            sound: speech,
            rate: 16_000,
            stops_at: u32::MAX,
            silent: None,
            stuck: Vec::new(),
            latch: Vec::new(),
            journal: Journal::default(),
            note: None,
            said: Vec::new(),
        }
    }

    impl Bus for Chip {
        fn read(&mut self, addr: u32) -> Option<u32> {
            (self.silent != Some(addr)).then(|| self.held.get(&addr).copied().unwrap_or(0))
        }
        fn write(&mut self, addr: u32, value: u32) {
            // Nothing outside the codec is written before how it was has been noted.
            assert!(self.note.is_some() || (mic::CODEC..mic::CODEC + 0x1000).contains(&addr), "{addr:08X} written with no note");
            self.writes.push((addr, value));
            let was = self.held.get(&addr).copied().unwrap_or(0);
            let bits = |list: &[(u32, u32)]| list.iter().filter(|(at, _)| *at == addr).fold(0, |all, (_, bits)| all | bits);
            let stuck = bits(&self.stuck);
            self.held.insert(addr, value & !stuck | was & stuck | was & bits(&self.latch));
        }
        fn wait_us(&mut self, us: u32) {
            self.us = self.us.wrapping_add(us);
        }
    }

    impl Side for Chip {
        fn now_us(&mut self) -> u32 {
            self.us
        }
        async fn rest_ms(&mut self, ms: u32) {
            self.run(ms * self.rate / 1000);
            self.us = self.us.wrapping_add(ms * 1000);
        }
        fn keep(&mut self, before: &Before) {
            self.note = Some(*before);
            self.journal.blocks = true;
        }
        fn owed(&mut self) -> Option<Before> {
            self.note.filter(|_| self.journal.blocks)
        }
        fn kept(&mut self, back: bool) {
            self.journal.blocks = !back;
        }
        fn say(&mut self, attempt: &Attempt) {
            self.said.push(attempt.to_string());
        }
    }

    impl Chip {
        fn word(&self, at: u32) -> u32 {
            self.held.get(&at).copied().unwrap_or(0)
        }
        fn asked(&self) -> bool {
            let field = |at: u32| self.word(CMU + at) >> 6 & 0x3F;
            let line = match self.asks {
                Asks::AsThought => field(0xE4) == 0x17,
                Asks::OtherWords => field(0x150) == 0x08,
                Asks::Never => false,
            };
            let codec = self.word(mic::CODEC + 0x700) & 0x0010_0003 == 0x0010_0003 && self.word(mic::CODEC + 0x080) & 1 != 0;
            line && codec && self.word(CONFIG) >> 1 & 0xF == LINE as u32 && self.word(UNIT_CONFIG) & 0x1001 == 0x1001
        }
        /// The codec makes `samples` more, and the unit takes what is there four at a time.
        fn run(&mut self, samples: u32) {
            for _ in 0..samples {
                let n = self.made;
                self.made += 1;
                if !self.asked() || self.word(CONFIG) & ENABLE == 0 || n >= self.stops_at {
                    self.held.insert(LEVEL, 8);
                    self.held.insert(FLAGS, 1);
                    continue;
                }
                self.held.insert(LEVEL, (n + 1) % 4);
                if n % 4 != 3 {
                    continue;
                }
                let channel = channel_words(CHANNEL);
                assert_eq!(self.word(channel), mic::FIFO);
                for n in n - 3..=n {
                    let to = self.word(channel + 4);
                    let half = (self.sound)(n) as u16 as u32;
                    let (word, shift) = (to & !3, 8 * (to & 2));
                    let kept = self.word(word) & !(0xFFFF << shift);
                    self.held.insert(word, kept | half << shift);
                    self.held.insert(channel + 4, to + 2);
                    let control = self.word(channel + 0xC);
                    self.held.insert(channel + 0xC, control - 1);
                    if control & 0xFFF == 1 {
                        let next = self.word(channel + 8);
                        for word in 0..4 {
                            let value = self.word(next + 4 * word);
                            self.held.insert(channel + 4 * word, value);
                        }
                    }
                }
            }
        }
        /// What a restart does not undo or the timer would notice, as it stands: everything but
        /// the ring's memory.
        fn outside(&self) -> BTreeMap<u32, u32> {
            let made_up = [LEVEL, FLAGS, CLEAR_TC, CLEAR_ERR];
            self.held
                .iter()
                .filter(|(at, value)| !(LIST..LIST + 0x1_0000).contains(*at) && !made_up.contains(at) && **value != 0)
                // The channel's address words are left where it stopped; it is off.
                .filter(|(at, _)| !(channel_words(CHANNEL)..CONFIG).contains(*at))
                .map(|(at, value)| (*at, *value))
                .collect()
        }
    }

    /// Run a future that never truly waits.
    fn now<T>(future: impl core::future::Future<Output = T>) -> T {
        let mut future = core::pin::pin!(future);
        let mut context = core::task::Context::from_waker(core::task::Waker::noop());
        match future.as_mut().poll(&mut context) {
            core::task::Poll::Ready(value) => value,
            core::task::Poll::Pending => panic!("it waited"),
        }
    }

    fn lines(chip: &Chip) -> [u32; 7] {
        core::array::from_fn(|n| chip.word(ALL[n].0))
    }

    fn begin(chip: &mut Chip) -> (Step, Reader) {
        let threshold = chip.word(mic::CODEC + 0x708);
        now(start(chip, threshold))
    }

    #[test]
    fn the_lines_are_stocks_and_the_first_attempt_writes_one_field_of_them() {
        let (at, bits, value) = ONE[0];
        let whole = ALL.iter().find(|route| route.0 == at).unwrap();
        assert_eq!((whole.2 & bits, value >> 6), (value, 0x17));
        // Five lines a word: line 6 is the second of the second word.
        assert_eq!((at, bits), (0x5000_00E4, 0x3F << (6 * (LINE as u32 % 5))));
        assert!(ALL.iter().all(|(_, bits, value)| value & !bits == 0));
        assert!(RING + 2 * SAMPLES <= 0x2326_0000 && STRETCH_SAMPLES <= 0xFFF && RING % 4 == 0);
        assert_eq!(SAMPLES, 8192);
    }

    #[test]
    fn with_the_microphones_line_set_the_unit_reads_it_and_nothing_else_is_touched() {
        let mut chip = chip(Asks::AsThought);
        let was = chip.held.clone();
        let (step, _) = begin(&mut chip);
        assert_eq!(step, Step::Reads, "{:?}", chip.said);
        assert!(chip.said[0].contains("attempt 1 of 2") && chip.said[0].contains("DELIVERS") && chip.said.len() == 1, "{:?}", chip.said);
        assert_eq!(chip.word(CMU + 0xE4), was[&(CMU + 0xE4)] & !0xFC0 | 0x5C0);
        for (at, _) in &chip.writes {
            let codec = (mic::CODEC..mic::CODEC + 0x1000).contains(at);
            let unit = (mic_dma::UNIT..mic_dma::UNIT + 0x1000).contains(at);
            let memory = (LIST..RING + 2 * SAMPLES).contains(at);
            assert!(codec || unit || memory || *at == CMU + 0xE4, "{at:08X}");
        }
        // No interrupt is asked for: not by the channel, not at the end of a stretch.
        assert_eq!(chip.word(CONFIG), 0x0008_100D);
        assert_eq!(chip.word(LIST + 12), 0x0824_9800);

        // The close: all as it was, the codec's stream aside, which has its own stop.
        assert!(chip.journal.blocks);
        let before = chip.note.unwrap();
        mic::run(&mut chip, &stream_back(0x102)).unwrap();
        assert!(put_back(&mut chip, &before, true));
        for (at, _, _) in ALL {
            assert_eq!(chip.word(*at), was[at]);
        }
        assert_eq!((chip.word(UNIT_CONFIG), chip.word(CONFIG)), (0x800F_F000, 0));
        // Twice does no harm.
        assert!(put_back(&mut chip, &before, true));
    }

    #[test]
    fn if_other_words_serve_the_unit_the_second_attempt_finds_it() {
        let mut chip = chip(Asks::OtherWords);
        assert_eq!(begin(&mut chip).0, Step::Reads, "{:?}", chip.said);
        assert!(chip.said[0].contains("no block arrived in 50 ms"), "{}", chip.said[0]);
        assert!(chip.said[1].contains("attempt 2 of 2"));
        assert_eq!(chip.word(CMU + 0xEC) & 0xFFF, 0x0D6);
    }

    /// An attempt that fails, whichever way, leaves the chip as the timer's start expects it.
    fn falls_back(mut chip: Chip, step: Step, attempts: usize) -> Chip {
        let was = chip.outside();
        let us = chip.us;
        assert_eq!(begin(&mut chip).0, step, "{:?}", chip.said);
        assert_eq!(chip.said.len(), attempts);
        assert_eq!(chip.word(CONFIG) & ENABLE, 0);
        assert!(chip.us.wrapping_sub(us) < 500_000);
        assert!(!chip.journal.blocks);
        // The codec's reset pulse and its interface bit are the timer's own first steps.
        let mut now = chip.outside();
        let mut was = was;
        for at in [0x700, 0x7B0, 0x0AC, 0x704] {
            now.remove(&(mic::CODEC + at));
            was.remove(&(mic::CODEC + at));
        }
        assert_eq!(now, was);
        assert_eq!(chip.word(mic::CODEC + 0x700) & 0x0010_01FF, 0);
        chip
    }

    #[test]
    fn when_nothing_arrives_everything_is_put_back_and_the_line_says_where_it_stopped() {
        let chip = falls_back(chip(Asks::Never), Step::Arrives, 2);
        for line in &chip.said {
            assert!(line.contains("no block arrived") && line.contains("0 samples in 1 looks") && line.contains("lines before 0C30C30C"), "{line}");
        }
        assert!(chip.said[0].contains("now E4=0C3085CC"), "{}", chip.said[0]);
        assert!(chip.said[1].contains("now E4=218105DD"), "{}", chip.said[1]);
    }

    #[test]
    fn each_step_that_fails_falls_back_by_itself() {
        // Sound that is not this microphone's: another rate, nothing in it, a unit that stops.
        let mut wrong = chip(Asks::AsThought);
        wrong.rate = 48_000;
        falls_back(wrong, Step::Sound, 1);
        let mut flat = chip(Asks::AsThought);
        flat.sound = |_| 0;
        falls_back(flat, Step::Sound, 1);
        let mut stops = chip(Asks::AsThought);
        stops.stops_at = 1000;
        falls_back(stops, Step::Sound, 1);
        // The codec's last word does not answer.
        let mut codec = chip(Asks::AsThought);
        codec.silent = Some(mic::CODEC + 0x7B0);
        falls_back(codec, Step::Started, 1);
        // The memory is not there.
        let mut memory = chip(Asks::AsThought);
        memory.silent = Some(RING);
        falls_back(memory, Step::Armed, 1);
    }

    #[test]
    fn a_side_that_is_off_or_a_unit_in_use_is_not_written_to() {
        for (at, bits, value) in SIDE_ON {
            let mut chip = chip(Asks::AsThought);
            chip.held.insert(at, !value & bits);
            assert_eq!(begin(&mut chip).0, Step::Side);
            assert!(chip.writes.is_empty() && chip.said.len() == 1);
        }
        let mut used = chip(Asks::AsThought);
        used.held.insert(channel_words(3) + 0x10, 0x801);
        assert_eq!(begin(&mut used).0, Step::Unit);
        assert!(used.writes.is_empty());
        let mut silent = chip(Asks::AsThought);
        silent.silent = Some(CMU + 0x154);
        assert_eq!(begin(&mut silent).0, Step::Unit);
        assert!(silent.writes.is_empty());
    }

    #[test]
    fn after_a_reset_what_the_note_says_is_put_back_and_what_the_reset_undid_is_left() {
        // The words kept what was written: put back from the note, as it is read after a reset.
        let mut chip = chip(Asks::OtherWords);
        let was = chip.outside();
        begin(&mut chip);
        let journal = Journal::unpack(&chip.journal.pack()).unwrap();
        assert!(journal.blocks && !journal.is_empty());
        let note = Before::unpack(&chip.note.unwrap().pack()).unwrap();
        assert!(note.all && put_back(&mut chip, &note, false));
        for (at, _, _) in ALL {
            assert_eq!(chip.word(*at), was[at]);
        }
        // The reset undid them: nothing to do. Or a word reads as neither: not touched, and said.
        chip.writes.clear();
        assert!(put_back(&mut chip, &note, false));
        chip.held.insert(CMU + 0xE0, 0x1234_5678);
        assert!(!put_back(&mut chip, &note, false));
        assert!(!chip.writes.iter().any(|(at, _)| (CMU..CMU + 0x1000).contains(at)));
        // The side is off: nothing at all.
        chip.held.insert(0x4008_00CC, 0);
        chip.writes.clear();
        assert!(!put_back(&mut chip, &note, false) && chip.writes.is_empty());
    }

    #[test]
    fn the_note_is_only_believed_whole() {
        let before = Before { lines: [1, 2, 3, 4, 5, 6, 7], unit: Found { unit: 0x800F_F000, configs: [8; 8] }, all: true };
        let words = before.pack();
        assert_eq!(Before::unpack(&words), Some(before));
        for at in 0..BEFORE_WORDS {
            let mut wrong = words;
            wrong[at] ^= 0x100;
            assert_eq!(Before::unpack(&wrong), None);
        }
        assert_eq!(Before::unpack(&[0; BEFORE_WORDS]), None);
        assert_eq!(Before::unpack(&[0xFFFF_FFFF; BEFORE_WORDS]), None);
        // A journal from an older build has no such thing in it.
        assert!(!Journal::unpack(&Journal { gate: true, pads: Some(0xFFFF), tries: 255, ..Journal::default() }.pack()).unwrap().blocks);
    }

    /// What the phone is sent of the frames `next` gives.
    fn sent(mut next: impl FnMut(&mut [i16; FRAME]) -> bool, frames: usize) -> Vec<Vec<u8>> {
        let mut ring = Ring::new(Box::leak(std::vec![0u8; 256 * BLOCK].into_boxed_slice()), Box::leak(Box::new(Work::new())), 0);
        let mut pipeline = Pipeline::new(7);
        pipeline.mark_by_loudness();
        let mut frame = [0i16; FRAME];
        for n in 0..frames {
            assert!(next(&mut frame), "frame {n}");
            pipeline.push(&mut frame, 5000 + 20 * n as u32, &mut ring);
        }
        pipeline.stop(&mut ring);
        (ring.tail()..ring.head())
            .map(|seq| {
                let mut block = std::vec![0u8; BLOCK];
                assert_eq!(ring.read(seq, 0, &mut block).2, BLOCK);
                block
            })
            .collect()
    }

    /// What this proves: the unit's list, its ring and `Reader` hand the pipeline the FIFO's low
    /// halves, all of them, in order, however late the task looks. What it does not: the timer's
    /// reader (`mic_clip::drain` and its ring) needs the glasses' interrupt and is not run here;
    /// that it keeps the same half of each word is read in its code.
    #[test]
    fn the_units_ring_gives_the_pipeline_every_sample_in_order_as_if_read_by_hand() {
        const FRAMES: usize = 1500; // half a minute: the ring goes round sixty times
        // The low half of each word of the FIFO, one after the other.
        let mut at = 0u32;
        let by_hand = sent(
            |frame| {
                for sample in frame.iter_mut() {
                    let word = speech(at) as i32 as u32;
                    *sample = word as u16 as i16;
                    at += 1;
                }
                true
            },
            FRAMES,
        );

        // The unit, looked at when the listening task gets its turn: mostly every ten
        // milliseconds, now and then after a long wait.
        let mut chip = chip(Asks::AsThought);
        let (step, mut reader) = begin(&mut chip);
        assert_eq!(step, Step::Reads);
        let mut turns = 0u32;
        let unit = sent(
            |frame| {
                loop {
                    let now_us = chip.us;
                    let look = reader.take(&mut chip, now_us, frame);
                    assert_eq!((look.lost, look.fault), (0, false));
                    if look.whole {
                        return true;
                    }
                    turns += 1;
                    let wait = if turns % 97 == 0 { 437 } else { 10 + turns % 7 };
                    now(chip.rest_ms(wait));
                }
            },
            FRAMES,
        );
        assert!(by_hand.len() > 20, "only {} blocks", by_hand.len());
        assert_eq!(by_hand, unit);
    }

    #[test]
    fn a_task_that_stayed_away_too_long_counts_what_was_lost_and_goes_on() {
        let mut chip = chip(Asks::AsThought);
        let (_, mut reader) = begin(&mut chip);
        let mut frame = [0i16; FRAME];
        let mut frames = 0;
        while { let us = chip.us; reader.take(&mut chip, us, &mut frame).whole } {
            frames += 1;
        }
        // Everything since the codec's start was there, less the margin.
        assert_eq!(frames, 9);
        now(chip.rest_ms(700));
        let us = chip.us;
        let look = reader.take(&mut chip, us, &mut frame);
        assert_eq!((look.whole, look.moved, look.lost), (false, true, 11_200));
        now(chip.rest_ms(30));
        let us = chip.us;
        assert!(reader.take(&mut chip, us, &mut frame).whole);
        assert_eq!(frame[0], speech(900 * 16));
        // A unit that has stopped shows as one that does not move.
        chip.stops_at = 0;
        now(chip.rest_ms(30));
        let us = chip.us;
        let look = reader.take(&mut chip, us, &mut frame);
        assert_eq!((look.whole, look.moved, look.lost), (false, false, 0));
    }

    #[test]
    fn a_fifo_that_overflows_while_the_unit_reads_is_counted_once() {
        let mut chip = chip(Asks::AsThought);
        let (_, mut reader) = begin(&mut chip);
        let mut frame = [0i16; FRAME];
        let mut looks = |chip: &mut Chip| (0..5).filter(|_| { let us = chip.us; reader.take(chip, us, &mut frame).overran }).count();
        assert_eq!(looks(&mut chip), 0);
        chip.held.insert(FLAGS, 0x101);
        assert_eq!((looks(&mut chip), looks(&mut chip)), (1, 0));
        // One that had overflowed before the start is not this reader's.
        let mut reader = Reader::new(chip.us, true);
        let us = chip.us;
        assert!(!reader.take(&mut chip, us, &mut frame).overran);
    }

    #[test]
    fn a_word_that_takes_only_part_of_what_is_written_is_put_back_all_the_same() {
        // As the review had it: a bit no write changes, in a word of the second attempt, in the
        // microphone's field, and in both.
        for stuck in [&[(CMU + 0x150, 0x200)][..], &[(CMU + 0xE4, 0x200)], &[(CMU + 0x150, 0x200), (CMU + 0xE4, 0x200)]] {
            let mut chip = chip(Asks::Never);
            chip.stuck = stuck.to_vec();
            for (at, bits) in stuck {
                // The bit stands against what is written.
                let value = ALL.iter().find(|route| route.0 == *at).unwrap().2;
                *chip.held.get_mut(at).unwrap() ^= (chip.held[at] ^ !value) & bits;
            }
            let chip = falls_back(chip, Step::Lines, 2);
            let note = chip.note.unwrap();
            assert_eq!(lines(&chip), note.lines);
        }
    }

    #[test]
    fn a_word_that_cannot_be_put_back_is_said_and_the_first_note_is_kept() {
        let mut chip = chip(Asks::Never);
        chip.latch = std::vec![(CMU + 0xE4, 0x40)];
        *chip.held.get_mut(&(CMU + 0xE4)).unwrap() &= !0x40;
        let was = lines(&chip);
        assert_eq!(begin(&mut chip).0, Step::Arrives);
        // No second attempt on top of it, and the journal still says so.
        assert!(chip.said.len() == 1 && chip.journal.blocks);
        // The switch again in the same start: how it was is still how it was at first.
        begin(&mut chip);
        assert_eq!(chip.note.unwrap().lines, was);
        chip.latch.clear();
        let note = chip.note.unwrap();
        assert!(put_back(&mut chip, &note, true));
        assert_eq!(lines(&chip), was);
    }

    #[test]
    fn after_a_reset_put_down_to_it_the_switch_does_not_go_on_again() {
        assert_eq!([None, Some(false), Some(true)].map(|asked| turn(asked, true)), [Turn::No, Turn::To(false), Turn::Refused]);
        assert_eq!([None, Some(false), Some(true)].map(|asked| turn(asked, false)), [Turn::No, Turn::To(false), Turn::To(true)]);
    }

    #[test]
    fn two_channels_and_a_switch_that_is_off_are_the_timers() {
        assert_eq!([plan(false, false), plan(false, true)], [Plan::AsEver; 2]);
        assert_eq!(plan(true, false), Plan::Blocks);
        assert_eq!(plan(true, true), Plan::TimerForTwo);
        // Turned while open: opened again, unless both channels are, where it changes nothing.
        assert!(turned(true, false, false) && turned(false, true, false));
        assert!(!turned(true, false, true) && !turned(true, true, false) && !turned(false, false, false));
    }

    #[test]
    fn the_phone_is_told_whether_it_reads_and_if_not_why() {
        let said = |on, reading, why| {
            let mut json = String::new();
            answer(&mut json, on, reading, why);
            json
        };
        assert_eq!(said(true, true, ""), "{\"ok\":1,\"on\":1,\"reads\":1}");
        assert_eq!(said(false, false, Step::Arrives.word()), "{\"ok\":1,\"on\":0,\"reads\":0,\"why\":\"arrives\"}");
    }
}
