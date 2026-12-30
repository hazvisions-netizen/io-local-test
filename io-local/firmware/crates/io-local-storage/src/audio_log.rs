//! A log of microphone blocks on the NAND chip, for the hours the phone is away.
//!
//! One NAND page holds one 2,048-byte block exactly as the microphone made it (it carries its
//! own boot number, sequence, time and checksum; this module never looks inside). The log lives
//! in the blocks of stock's data partition and nowhere else. Page 0 of every block it uses is
//! its own header with a generation number that only grows, so after a restart the log is found
//! again by reading one header from each block, and a place in it is a *cursor*:
//! `generation << 6 | page`, pages 1 to 63.
//!
//! Blocks are used in a ring. A block is always erased before it is written; every page is read
//! back and compared after it is programmed. A block whose erase or program fails is left alone
//! for the rest of this boot: nothing here ever touches stock's bad-block map or its spare
//! blocks. When the ring is full the oldest block is erased and what the phone had not taken
//! from it is counted as lost. A power cut can leave at most the page being written torn; the
//! next boot starts a new block and never writes into a block it did not just erase.

/// Bytes in a page, and in a microphone block.
pub const PAGE: usize = 2048;
/// Pages in a block; the first is the header.
pub const PAGES: u32 = 64;
/// Most blocks a log may span (stock's data partition has 539).
pub const MAX_BLOCKS: usize = 539;
const MAGIC: u32 = 0x4455_414F; // "OAUD"
const VERSION: u32 = 2;
/// Bytes of a block's first page that are its header.
pub const HEADER: usize = 40;

/// What the chip did not do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChipFault {
    /// The chip said the erase or program failed, or did not answer.
    Failed,
    /// The page could not be corrected when read.
    Uncorrectable,
}

/// The chip as the log needs it. `block` and `page` are physical.
pub trait AudioChip {
    fn erase(&mut self, block: u16) -> Result<(), ChipFault>;
    fn program(&mut self, page: u32, data: &[u8; PAGE]) -> Result<(), ChipFault>;
    /// Reads `out.len()` bytes of a page from `col`. `Ok(true)`: the chip had to correct it.
    fn read(&mut self, page: u32, col: u16, out: &mut [u8]) -> Result<bool, ChipFault>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogError {
    /// No block could be made ready to write: every one failed.
    NoRoom,
    /// Nothing is stored at that cursor (never written, acknowledged, or overwritten).
    Missing,
    /// The page is there and the chip could not read it right.
    Damaged,
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum Slot {
    /// Not known to be erased: erased before use.
    Unknown = 0,
    /// Erased in this boot and not written since.
    Erased,
    /// Holds a header and pages.
    Used,
    /// An erase or program failed here in this boot.
    Bad,
}

/// Counts for the report.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Counts {
    pub blocks: u16,
    pub used: u16,
    pub bad: u16,
    pub erases: u32,
    pub written: u32,
    pub lost: u32,
    pub corrected: u32,
    pub rewrites: u32,
}

pub struct AudioLog {
    blocks: [u16; MAX_BLOCKS],
    state: [Slot; MAX_BLOCKS],
    generation: [u32; MAX_BLOCKS],
    /// How many pages of the block hold (or held) data: 0 for a block found at boot means "ask the chip".
    count: usize,
    /// The block being written, the next page in it (64: full), and whether one is open.
    head: usize,
    head_page: u32,
    open: bool,
    next_generation: u32,
    /// Where the newest block found at boot stops (0: nothing was found, or it has gone).
    found_end: u32,
    /// Everything below this cursor has been taken by the phone.
    acked: u32,
    counts: Counts,
    /// What is kept of each block's header's [`Stamp`]: which start wrote it, and [`Zero`].
    boots: [u32; MAX_BLOCKS],
    zeros_s: [u32; MAX_BLOCKS],
    zeros_ms: [u16; MAX_BLOCKS],
    /// This start of the glasses: one more than the highest number found on the chip.
    boot: u32,
    /// Seconds since this start, as last told.
    uptime_s: u32,
    /// The phone's clock when this start's clock read 0, once the phone has said.
    wall0: Option<(u32, u16)>,
    /// The latest moment an earlier start knew had passed (0: none did).
    earlier_floor_s: u32,
    /// Blocks numbered this and up are never written: see [`AudioLog::retire_from`]. 0: none.
    retired_from: u16,
}

/// What a block's header says about when it was written. The glasses have no clock that keeps
/// going while they are off, so every start counts time from 0; the phone says what its clock
/// reads, and from then on headers carry the phone's time at this start's 0.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Stamp {
    /// Which start of the glasses wrote the block: 1, 2, 3... in order, kept on the chip.
    boot: u32,
    /// Seconds since that start when the header was written.
    uptime_s: u32,
    /// The phone's clock (seconds since 1970, and milliseconds) at that start's 0. 0: not known then.
    wall0_s: u32,
    wall0_ms: u16,
    /// A moment (seconds since 1970) known to have passed when the header was written: the
    /// phone's time if known, else the last such moment of an earlier start plus this start's
    /// uptime. Time spent switched off is not in it. 0: nothing known.
    floor_s: u32,
}

/// The phone's clock at the 0 of the start that wrote a block, as [`AudioLog::when`] needs it: half the
/// room of the [`Stamp`] it is made from, and 539 of them are kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Zero {
    s: u32,
    ms: u16,
    /// The phone had said it by then. Otherwise `s` is the earliest it can have been (0: nothing known).
    sure: bool,
}

/// Beside the milliseconds, which are under 1,000: [`Zero::sure`].
const SURE: u16 = 1 << 15;

impl Stamp {
    fn zero(&self) -> Zero {
        if self.wall0_s != 0 {
            Zero { s: self.wall0_s, ms: self.wall0_ms, sure: true }
        } else {
            Zero { s: self.floor_s.saturating_sub(self.uptime_s), ms: 0, sure: false }
        }
    }
}

/// When the sound at a cursor was recorded, as well as the glasses can say.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct When {
    /// Which start of the glasses.
    pub boot: u32,
    /// The phone's clock at that start's 0: seconds since 1970 and milliseconds. 0 if nothing is known.
    pub wall0_s: u32,
    pub wall0_ms: u16,
    /// True: the phone set the clock during that start. False: `wall0_s` is only the earliest
    /// it can have been (the glasses were off for an unknown time before it).
    pub sure: bool,
}

fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &byte in bytes {
        crc ^= byte as u32;
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xEDB8_8320 & (crc & 1).wrapping_neg());
        }
    }
    !crc
}

fn header(generation: u32, stamp: Stamp) -> [u8; PAGE] {
    // The rest of the page is zeros, not blank, so a header page never looks erased.
    let mut page = [0u8; PAGE];
    let words = [MAGIC, VERSION, generation, !generation, stamp.boot, stamp.uptime_s, stamp.wall0_s, stamp.wall0_ms as u32, stamp.floor_s];
    for (at, word) in words.iter().enumerate() {
        page[at * 4..at * 4 + 4].copy_from_slice(&word.to_le_bytes());
    }
    let sum = crc32(&page[..HEADER - 4]);
    page[HEADER - 4..HEADER].copy_from_slice(&sum.to_le_bytes());
    page
}

/// Whether these bytes, the start of a block's first page, are the log's header.
pub fn is_header(head: &[u8; HEADER]) -> bool {
    header_read(head).is_some()
}

fn header_read(head: &[u8; HEADER]) -> Option<(u32, Stamp)> {
    let word = |at: usize| u32::from_le_bytes([head[at], head[at + 1], head[at + 2], head[at + 3]]);
    if word(0) != MAGIC || word(4) != VERSION || word(12) != !word(8) || word(HEADER - 4) != crc32(&head[..HEADER - 4]) {
        return None;
    }
    Some((word(8), Stamp { boot: word(16), uptime_s: word(20), wall0_s: word(24), wall0_ms: word(28) as u16, floor_s: word(32) }))
}

/// The cursor of `page` in the block of `generation`.
pub const fn cursor(generation: u32, page: u32) -> u32 {
    (generation << 6) + page
}

impl AudioLog {
    /// A log over `blocks` (physical, in ring order). Nothing is read yet: see [`Self::scan`].
    pub fn new(blocks: &[u16]) -> Self {
        let mut log = Self::empty();
        log.reset(blocks);
        log
    }

    /// A log over no blocks, every byte of it zero: what a static holds (it is 9 KB, too much
    /// to make on a stack or to carry in the firmware's image) until [`Self::reset`].
    pub const fn empty() -> Self {
        Self {
            blocks: [0; MAX_BLOCKS],
            state: [Slot::Unknown; MAX_BLOCKS],
            generation: [0; MAX_BLOCKS],
            count: 0,
            head: 0,
            head_page: 0,
            open: false,
            next_generation: 0,
            found_end: 0,
            acked: 0,
            counts: Counts { blocks: 0, used: 0, bad: 0, erases: 0, written: 0, lost: 0, corrected: 0, rewrites: 0 },
            boots: [0; MAX_BLOCKS],
            zeros_s: [0; MAX_BLOCKS],
            zeros_ms: [0; MAX_BLOCKS],
            boot: 0,
            uptime_s: 0,
            wall0: None,
            earlier_floor_s: 0,
            retired_from: 0,
        }
    }

    /// Makes this, in place, a log over `blocks` with nothing read yet.
    pub fn reset(&mut self, blocks: &[u16]) {
        let count = blocks.len().min(MAX_BLOCKS);
        self.blocks[..count].copy_from_slice(&blocks[..count]);
        self.state.fill(Slot::Unknown);
        self.generation.fill(0);
        self.boots.fill(0);
        self.zeros_s.fill(0);
        self.zeros_ms.fill(0);
        self.count = count;
        // The ring is entered at its first block: the one after this.
        self.head = count.saturating_sub(1);
        self.head_page = PAGES;
        self.open = false;
        self.next_generation = 1;
        self.found_end = 0;
        self.acked = 0;
        self.counts = Counts { blocks: count as u16, ..Counts::default() };
        self.boot = 1;
        self.uptime_s = 0;
        self.wall0 = None;
        self.earlier_floor_s = 0;
        self.retired_from = 0;
    }

    /// Blocks numbered `first` and up are no longer the log's to write (they are set aside for
    /// `crate::saved_log`). Call after [`Self::reset`], before [`Self::scan`]. Sound an earlier
    /// firmware left in them is still found, read and, once the phone has it, erased; no
    /// header and no page is ever programmed there again, and a block there without the log's
    /// header is not touched at all.
    pub fn retire_from(&mut self, first: u16) {
        self.retired_from = first;
        self.counts.blocks = self.blocks[..self.count].iter().filter(|&&block| block < first).count() as u16;
    }

    /// Whether `block` holds sound of the log's (it carried the log's header when the log was
    /// found, and has not been erased since).
    pub fn holds(&self, block: u16) -> bool {
        (0..self.count).any(|slot| self.blocks[slot] == block && self.state[slot] == Slot::Used)
    }

    fn retired(&self, slot: usize) -> bool {
        self.retired_from != 0 && self.blocks[slot] >= self.retired_from
    }

    /// How long the glasses have been on, told before anything is written.
    pub fn set_uptime(&mut self, uptime_ms: u64) {
        self.uptime_s = (uptime_ms / 1000) as u32;
    }

    /// The phone says what its clock reads now (seconds since 1970, and milliseconds), with the
    /// glasses on for `uptime_ms`. Headers written from now on carry it.
    pub fn set_wall(&mut self, uptime_ms: u64, wall_s: u32, wall_ms: u16) {
        let wall = wall_s as u64 * 1000 + wall_ms as u64;
        if wall_s < 1_600_000_000 || wall <= uptime_ms {
            return;
        }
        let at_zero = wall - uptime_ms;
        self.uptime_s = (uptime_ms / 1000) as u32;
        self.wall0 = Some(((at_zero / 1000) as u32, (at_zero % 1000) as u16));
    }

    /// Which start of the glasses this is, counted on the chip.
    pub fn boot(&self) -> u32 {
        self.boot
    }

    fn stamp_now(&self) -> Stamp {
        let (wall0_s, wall0_ms) = self.wall0.unwrap_or((0, 0));
        let floor_s = if wall0_s != 0 {
            wall0_s.saturating_add(self.uptime_s)
        } else if self.earlier_floor_s != 0 {
            self.earlier_floor_s.saturating_add(self.uptime_s)
        } else {
            0
        };
        Stamp { boot: self.boot, uptime_s: self.uptime_s, wall0_s, wall0_ms, floor_s }
    }

    fn note_stamp(&mut self, slot: usize, stamp: Stamp) {
        let zero = stamp.zero();
        self.boots[slot] = stamp.boot;
        self.zeros_s[slot] = zero.s;
        self.zeros_ms[slot] = zero.ms & !SURE | if zero.sure { SURE } else { 0 };
    }

    fn zero(&self, slot: usize) -> Zero {
        let ms = self.zeros_ms[slot];
        Zero { s: self.zeros_s[slot], ms: ms & !SURE, sure: ms & SURE != 0 }
    }

    /// When the sound at `at` was recorded. `None` if nothing is stored there.
    pub fn when(&self, at: u32) -> Option<When> {
        let slot = self.slot_of(at >> 6)?;
        let boot = self.boots[slot];
        // The phone may have set the clock after this block was begun: any block of the same
        // start that knows the time knows it for all of them. So does this start itself.
        let known = (0..self.count)
            .filter(|&slot| self.state[slot] == Slot::Used && self.boots[slot] == boot)
            .map(|slot| self.zero(slot))
            .find(|zero| zero.sure)
            .or(if boot == self.boot { self.wall0.map(|(s, ms)| Zero { s, ms, sure: true }) } else { None });
        let Zero { s, ms, sure } = known.unwrap_or(self.zero(slot));
        Some(When { boot, wall0_s: s, wall0_ms: ms, sure })
    }

    /// Whether the chip carries the log's mark: at least one block with its header.
    pub fn kept(&self) -> bool {
        self.counts.used > 0
    }

    /// Puts the mark down if there is none: one erased block with a header and nothing after it.
    pub fn mark<C: AudioChip>(&mut self, chip: &mut C) -> Result<(), LogError> {
        if self.kept() { Ok(()) } else { self.open_next(chip) }
    }

    /// Takes everything away, the mark too: one block a call, the newest last. True when no
    /// block carries a header any more.
    pub fn unmark<C: AudioChip>(&mut self, chip: &mut C) -> bool {
        self.acked = self.end();
        if let Some(slot) = self.oldest_slot() {
            self.erase(chip, slot);
        }
        !self.kept()
    }

    /// Finds what an earlier boot left: one short read from each block. Returns whether any
    /// block carries the log's header, which is also the sign that the storage was once tested
    /// and taken for this.
    pub fn scan<C: AudioChip>(&mut self, chip: &mut C) -> bool {
        let mut newest: Option<usize> = None;
        self.counts.used = 0;
        self.boot = 1;
        self.earlier_floor_s = 0;
        for slot in 0..self.count {
            let mut head = [0u8; HEADER];
            self.state[slot] = Slot::Unknown;
            if chip.read(self.blocks[slot] as u32 * PAGES, 0, &mut head).is_err() {
                continue;
            }
            if let Some((generation, stamp)) = header_read(&head) {
                self.state[slot] = Slot::Used;
                self.generation[slot] = generation;
                self.note_stamp(slot, stamp);
                self.boot = self.boot.max(stamp.boot.saturating_add(1));
                self.earlier_floor_s = self.earlier_floor_s.max(stamp.floor_s);
                self.counts.used += 1;
                if newest.is_none_or(|at| generation > self.generation[at]) {
                    newest = Some(slot);
                }
            }
        }
        self.open = false;
        self.head_page = PAGES;
        self.found_end = 0;
        if let Some(at) = newest {
            // Writing goes on after the newest block, in a block erased for it.
            self.head = at;
            self.next_generation = self.generation[at] + 1;
            // Pages are written in order, so the newest block ends at its first blank page.
            let mut fill = 1;
            while fill < PAGES {
                let mut start = [0u8; 32];
                let read = chip.read(self.blocks[at] as u32 * PAGES + fill, 0, &mut start);
                if read.is_ok() && start.iter().all(|&byte| byte == 0xFF) {
                    break;
                }
                fill += 1;
            }
            self.found_end = cursor(self.generation[at], fill);
        }
        newest.is_some()
    }

    pub fn counts(&self) -> Counts {
        self.counts
    }

    fn slot_of(&self, generation: u32) -> Option<usize> {
        (0..self.count).find(|&slot| self.state[slot] == Slot::Used && self.generation[slot] == generation)
    }

    fn oldest_slot(&self) -> Option<usize> {
        (0..self.count).filter(|&slot| self.state[slot] == Slot::Used).min_by_key(|&slot| self.generation[slot])
    }

    /// One past the newest page.
    pub fn end(&self) -> u32 {
        if self.open {
            cursor(self.generation[self.head], self.head_page)
        } else if self.found_end != 0 {
            self.found_end
        } else {
            cursor(self.next_generation, 1)
        }
    }

    /// The first page the phone has not taken, if anything is stored.
    pub fn oldest(&self) -> Option<u32> {
        let slot = self.oldest_slot()?;
        let first = cursor(self.generation[slot], 1).max(self.acked);
        if first >= self.end() { None } else if first & 63 == 0 { self.next(first) } else { Some(first) }
    }

    /// The next cursor after `after` that can hold a page, in order.
    pub fn next(&self, after: u32) -> Option<u32> {
        let (generation, page) = (after >> 6, after & 63);
        if page + 1 < PAGES && self.slot_of(generation).is_some() && cursor(generation, page + 1) < self.end() {
            return Some(cursor(generation, page + 1));
        }
        let following = (0..self.count)
            .filter(|&slot| self.state[slot] == Slot::Used && self.generation[slot] > generation)
            .map(|slot| self.generation[slot])
            .min()?;
        let first = cursor(following, 1);
        (first < self.end()).then_some(first)
    }

    pub fn lost(&self) -> u32 {
        self.counts.lost
    }

    fn erase<C: AudioChip>(&mut self, chip: &mut C, slot: usize) -> bool {
        if self.state[slot] == Slot::Used {
            self.counts.used -= 1;
        }
        self.counts.erases += 1;
        if slot == self.head {
            self.open = false;
            self.head_page = PAGES;
        }
        if self.found_end >> 6 == self.generation[slot] {
            self.found_end = 0;
        }
        if chip.erase(self.blocks[slot]).is_ok() {
            self.state[slot] = Slot::Erased;
            true
        } else {
            self.state[slot] = Slot::Bad;
            self.counts.bad += 1;
            false
        }
    }

    /// Programs a page and reads it back whole. Anything but the same bytes is a failure.
    fn write<C: AudioChip>(&mut self, chip: &mut C, page: u32, data: &[u8; PAGE]) -> bool {
        if chip.program(page, data).is_err() {
            return false;
        }
        let mut back = [0u8; 64];
        for at in (0..PAGE).step_by(back.len()) {
            match chip.read(page, at as u16, &mut back) {
                Ok(corrected) => {
                    if corrected && at == 0 {
                        self.counts.corrected += 1;
                    }
                }
                Err(_) => return false,
            }
            if back != data[at..at + back.len()] {
                return false;
            }
        }
        true
    }

    /// Makes the next block of the ring ready: erased, with a header. The oldest block is given
    /// up for it when the ring is full.
    fn open_next<C: AudioChip>(&mut self, chip: &mut C) -> Result<(), LogError> {
        self.open = false;
        for step in 1..=self.count {
            let slot = (self.head + step) % self.count;
            if self.state[slot] == Slot::Bad || self.retired(slot) {
                continue;
            }
            if self.state[slot] == Slot::Used {
                // Full circle: this is the oldest. What the phone had not taken from it is lost.
                let first = cursor(self.generation[slot], 1);
                let last = cursor(self.generation[slot], PAGES);
                self.counts.lost += last.saturating_sub(first.max(self.acked)).min(PAGES - 1);
            }
            if self.state[slot] != Slot::Erased && !self.erase(chip, slot) {
                continue;
            }
            let generation = self.next_generation;
            let stamp = self.stamp_now();
            if !self.write(chip, self.blocks[slot] as u32 * PAGES, &header(generation, stamp)) {
                self.state[slot] = Slot::Bad;
                self.counts.bad += 1;
                continue;
            }
            self.next_generation += 1;
            self.state[slot] = Slot::Used;
            self.generation[slot] = generation;
            self.note_stamp(slot, stamp);
            self.counts.used += 1;
            self.head = slot;
            self.head_page = 1;
            self.open = true;
            self.found_end = 0;
            return Ok(());
        }
        Err(LogError::NoRoom)
    }

    /// Stores one block and returns its cursor. A page that does not read back as written is
    /// left behind (it will fail the microphone's own checksum) and the block is written again
    /// in the next place, twice at most.
    pub fn append<C: AudioChip>(&mut self, chip: &mut C, data: &[u8; PAGE]) -> Result<u32, LogError> {
        for attempt in 0..3 {
            if !self.open || self.head_page >= PAGES {
                self.open_next(chip)?;
            }
            let at = cursor(self.generation[self.head], self.head_page);
            let page = self.blocks[self.head] as u32 * PAGES + self.head_page;
            self.head_page += 1;
            if self.write(chip, page, data) {
                self.counts.written += 1;
                return Ok(at);
            }
            self.counts.rewrites += 1;
            if attempt == 1 {
                // Twice in one block: stop using it. What it holds stays readable.
                self.head_page = PAGES;
            }
        }
        Err(LogError::NoRoom)
    }

    /// Reads the page at `at`. The caller checks the microphone's checksum: a page torn by a
    /// power cut, or erased by stock since, reads without a chip error and fails that.
    pub fn read<C: AudioChip>(&mut self, chip: &mut C, at: u32, out: &mut [u8; PAGE]) -> Result<(), LogError> {
        let (generation, page) = (at >> 6, at & 63);
        let slot = self.slot_of(generation).ok_or(LogError::Missing)?;
        if page == 0 || at >= self.end() || at < self.acked {
            return Err(LogError::Missing);
        }
        let physical = self.blocks[slot] as u32 * PAGES + page;
        let mut blank = true;
        for start in (0..PAGE).step_by(64) {
            match chip.read(physical, start as u16, &mut out[start..start + 64]) {
                Ok(corrected) => {
                    if corrected && start == 0 {
                        self.counts.corrected += 1;
                    }
                }
                Err(_) => return Err(LogError::Damaged),
            }
            blank &= out[start..start + 64].iter().all(|&byte| byte == 0xFF);
        }
        if blank { Err(LogError::Missing) } else { Ok(()) }
    }

    /// The phone has everything below `below`. Blocks wholly below it are erased, one a call
    /// (an erase takes a few milliseconds), and once the phone has everything, the block being
    /// written as well. Returns true when none is left to erase.
    pub fn acknowledge<C: AudioChip>(&mut self, chip: &mut C, below: u32) -> bool {
        self.acked = self.acked.max(below.min(self.end()));
        let done = |log: &Self, slot: usize| {
            log.state[slot] == Slot::Used && !(log.open && slot == log.head) && cursor(log.generation[slot], PAGES) <= log.acked
        };
        if let Some(slot) = (0..self.count).find(|&slot| done(self, slot)) {
            self.erase(chip, slot);
            return !(0..self.count).any(|slot| done(self, slot)) && self.acked < self.end();
        }
        // The phone has all of it: the block being written goes too, or a restart would offer
        // its pages again. An empty block with a header stays, as the mark.
        if self.acked >= self.end() && self.kept() && !(self.open && self.head_page == 1 && self.counts.used == 1) {
            return self.forget(chip).unwrap_or(true);
        }
        true
    }

    /// Erases one stored block a call, the newest header last, so a power cut part-way leaves a
    /// shorter log and not a confused one. Returns true when only an empty, headed block is
    /// left: the mark that the storage was taken for this, with nothing in it.
    pub fn forget<C: AudioChip>(&mut self, chip: &mut C) -> Result<bool, LogError> {
        self.acked = self.end();
        let keep = if self.open && self.head_page == 1 { Some(self.head) } else { None };
        if let Some(slot) = (0..self.count).find(|&slot| self.state[slot] == Slot::Used && Some(slot) != keep) {
            if keep.is_none() && self.counts.used == 1 {
                // The last one: put the empty mark down before taking this away.
                self.open_next(chip)?;
                self.acked = self.end();
                return Ok(false);
            }
            self.erase(chip, slot);
            return Ok(false);
        }
        if keep.is_none() {
            self.open_next(chip)?;
            self.acked = self.end();
        }
        Ok(true)
    }
}

/// The page last read for the phone, so the four pieces of it it asks for cost one read.
pub struct PageCache {
    cursor: u32,
    page: [u8; PAGE],
}

impl PageCache {
    pub const fn new() -> Self {
        Self { cursor: 0, page: [0; PAGE] }
    }

    /// Forget the page: something was erased.
    pub fn clear(&mut self) {
        self.cursor = 0;
    }
}

/// Most bytes of a page in one answer: with the answer's words (125 bytes at most) and the
/// link's own wrapping it has to fit one reply of 640 bytes.
pub const READ_PIECE: usize = 448;

/// Answers the phone reading stored sound. It asks for `off` bytes into the page at cursor `c`
/// (0: the oldest); the answer says which page it is really for (one that is gone or damaged is
/// passed over), the cursor after it (`next`, 0 when it is the last), one past the newest
/// (`end`), and when it was recorded (`n`, `w`, `wm`, `sure`: see [`When`]). `size` 0 with
/// `c` 0 means nothing is stored.
pub fn answer_read<C: AudioChip, W: core::fmt::Write>(
    log: &mut AudioLog,
    chip: &mut C,
    cache: &mut PageCache,
    asked: u32,
    off: u32,
    json: &mut W,
    data: &mut [u8],
) -> usize {
    let mut at = if asked == 0 { log.oldest() } else { Some(asked) };
    // A page that is not there is passed over, a few a request so no request takes long.
    for _ in 0..8 {
        let Some(cursor) = at else { break };
        if cache.cursor != cursor {
            cache.cursor = 0;
            match log.read(chip, cursor, &mut cache.page) {
                Ok(()) => cache.cursor = cursor,
                Err(_) => {
                    at = log.next(cursor);
                    continue;
                }
            }
        }
        let off = if cursor == asked { (off as usize).min(PAGE) } else { 0 };
        let size = (PAGE - off).min(READ_PIECE).min(data.len());
        data[..size].copy_from_slice(&cache.page[off..off + size]);
        let when = log.when(cursor).unwrap_or(When { boot: 0, wall0_s: 0, wall0_ms: 0, sure: false });
        let _ = write!(
            json,
            "{{\"ok\":1,\"c\":{},\"off\":{},\"size\":{},\"next\":{},\"end\":{},\"n\":{},\"w\":{},\"wm\":{},\"sure\":{}}}",
            cursor, off, size, log.next(cursor).unwrap_or(0), log.end(), when.boot, when.wall0_s, when.wall0_ms, when.sure as u8
        );
        return size;
    }
    // Nothing there, or eight in a row were gone: the phone asks again from `next`.
    let _ = write!(json, "{{\"ok\":1,\"c\":0,\"off\":0,\"size\":0,\"next\":{},\"end\":{}}}", at.unwrap_or(0), log.end());
    0
}

/// The one-block test that a pair of glasses must pass before anything is kept on its chip: a
/// block is erased, written whole, read back and erased again, a small piece a call.
///
/// It looks from the last block it may use backwards, where a filesystem that fills from the front
/// is least likely to be, and through all of them, for one with nothing in it. Stock never
/// blanks a block it has let go of, so a pair that was used for long may have none. Then one with
/// something in it is used if, and only if, the wearer has given the area up (`any`).
/// A block that fails is passed over, as the log itself passes over it: [`MOST_TRIES`] have to fail.
pub struct BlockTest {
    /// A bit for each block of the area that may still be used, from its first.
    may: [u32; TEST_WORDS],
    any: bool,
    /// No blank one was found, and one with something in it is being used.
    taking: bool,
    /// Some page could be read.
    readable: bool,
    at: u16,
    phase: TestPhase,
    page: u32,
    /// Blocks that failed, and what was wrong with the last of them: why, block and page. (An option,
    /// so that an idle test is all zeros: a static that holds one then takes no room in the image.)
    pub tries: u8,
    pub last: Option<(&'static str, u16, u32)>,
    /// Longest erase and longest page program seen, in microseconds, and pages the chip corrected.
    pub erase_us: u32,
    pub program_us: u32,
    pub corrected: u32,
}

const TEST_FIRST: u16 = crate::nand::AUDIO_FIRST_BLOCK as u16;
const TEST_WORDS: usize = (crate::nand::AUDIO_LAST_BLOCK - crate::nand::AUDIO_FIRST_BLOCK) as usize / 32 + 1;
/// So many blocks fail before the test has.
pub const MOST_TRIES: u8 = 3;
/// How many pages are looked at in one step.
const LOOKS: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TestPhase {
    /// Looking for a block with nothing in it.
    Pick,
    Erase,
    Program,
    Verify,
    EraseAgain,
    CheckBlank,
    Passed,
    /// What went wrong, and at which page of the block.
    Failed(&'static str, u32),
}

impl TestPhase {
    pub fn name(&self) -> &'static str {
        match self {
            Self::Pick => "pick",
            Self::Erase => "erase",
            Self::Program => "program",
            Self::Verify => "verify",
            Self::EraseAgain => "erase again",
            Self::CheckBlank => "check blank",
            Self::Passed => "passed",
            Self::Failed(why, _) => why,
        }
    }
}

fn test_pattern(block: u16, page: u32, out: &mut [u8; PAGE]) {
    // Different in every page and at every byte, so a page written to the wrong place or a
    // column that slipped is seen; never all ones, so nothing is mistaken for blank.
    let mut state = (block as u32) << 16 | page << 8 | 0xA5;
    for byte in out.iter_mut() {
        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        *byte = (state >> 24) as u8;
    }
    out[0] = 0x5A;
}

/// Whether a page looks never written: its first and last bytes, read in two short pieces.
fn page_blank<C: AudioChip>(chip: &mut C, page: u32) -> Result<bool, ChipFault> {
    let mut piece = [0u8; 32];
    chip.read(page, 0, &mut piece)?;
    let start = piece.iter().all(|&byte| byte == 0xFF);
    chip.read(page, (PAGE - 32) as u16, &mut piece)?;
    Ok(start && piece.iter().all(|&byte| byte == 0xFF))
}

impl BlockTest {
    /// `blocks`: those it may use. Only a blank one of them.
    pub fn new(blocks: &[u16]) -> Self {
        let mut test = Self::idle();
        test.reset(blocks, false);
        test
    }

    /// A test of nothing, for a static to hold until [`Self::reset`].
    pub const fn idle() -> Self {
        Self {
            may: [0; TEST_WORDS],
            any: false,
            taking: false,
            readable: false,
            at: 0,
            phase: TestPhase::Pick,
            page: 0,
            tries: 0,
            last: None,
            erase_us: 0,
            program_us: 0,
            corrected: 0,
        }
    }

    /// Makes this, in place, a new test over `blocks`. `any`: see [`BlockTest`].
    pub fn reset(&mut self, blocks: &[u16], any: bool) {
        *self = Self::idle();
        self.any = any;
        for at in blocks.iter().filter_map(|block| block.checked_sub(TEST_FIRST)) {
            if let Some(word) = self.may.get_mut(at as usize / 32) {
                *word |= 1 << (at % 32);
            }
        }
        self.at = self.below(u16::MAX).unwrap_or(0);
    }

    /// The last block before `block` that may be used.
    #[inline(never)]
    fn below(&self, block: u16) -> Option<u16> {
        let mut at = block.saturating_sub(TEST_FIRST).min(TEST_WORDS as u16 * 32);
        while at > 0 {
            at -= 1;
            if self.may.get(at as usize / 32).is_some_and(|word| word >> (at % 32) & 1 == 1) {
                return Some(TEST_FIRST + at);
            }
        }
        None
    }

    pub fn phase(&self) -> TestPhase {
        self.phase
    }

    /// The block under test (meaningful once past `Pick`; 0 if there was none).
    pub fn block(&self) -> u16 {
        self.at
    }

    pub fn page(&self) -> u32 {
        self.page
    }

    /// Whether the block under test had something in it.
    pub fn taking(&self) -> bool {
        self.taking
    }

    pub fn finished(&self) -> bool {
        matches!(self.phase, TestPhase::Passed | TestPhase::Failed(..))
    }

    /// On to the block before this one, or to those with something in them, or the end.
    fn go_on(&mut self) -> TestPhase {
        self.page = 0;
        let mut from = self.at;
        loop {
            if let Some(block) = self.below(from) {
                self.at = block;
                return if self.taking { TestPhase::Erase } else { TestPhase::Pick };
            }
            if !self.any || self.taking {
                break;
            }
            (self.taking, from) = (true, u16::MAX);
        }
        match self.last {
            Some(_) => self.give_up(),
            None => {
                self.at = 0;
                TestPhase::Failed(if self.readable { "no blank block" } else { "no block could be read" }, 0)
            }
        }
    }

    fn give_up(&mut self) -> TestPhase {
        let (why, block, page) = self.last.unwrap_or_default();
        self.at = block;
        TestPhase::Failed(why, page)
    }

    /// This block did not do.
    fn failed<C: AudioChip>(&mut self, chip: &mut C, why: &'static str) -> TestPhase {
        self.last = Some((why, self.at, self.page));
        self.tries += 1;
        // What was written there is taken away, if the chip lets us.
        if why != "erase" {
            let _ = chip.erase(self.at);
        }
        let at = self.at.wrapping_sub(TEST_FIRST);
        if let Some(word) = self.may.get_mut(at as usize / 32) {
            *word &= !(1 << (at % 32));
        }
        if self.tries >= MOST_TRIES { self.give_up() } else { self.go_on() }
    }

    /// Does the next small piece of the test. `now_us` is a clock, for the timings.
    pub fn step<C: AudioChip>(&mut self, chip: &mut C, now_us: &mut dyn FnMut() -> u64) -> TestPhase {
        let first = self.at as u32 * PAGES;
        self.phase = match self.phase {
            TestPhase::Pick if self.at == 0 => self.go_on(),
            picking @ (TestPhase::Pick | TestPhase::CheckBlank) => {
                let mut next = picking;
                for _ in 0..LOOKS {
                    let blank = page_blank(chip, self.at as u32 * PAGES + self.page);
                    if blank == Ok(true) {
                        self.page += 1;
                        if self.page == PAGES {
                            self.page = 0;
                            next = if picking == TestPhase::Pick { TestPhase::Erase } else { TestPhase::Passed };
                        }
                    } else if picking == TestPhase::Pick {
                        // A block with anything in it, or that cannot be read, is passed over: on to the
                        // next one in the same step, there may be hundreds of them.
                        self.readable |= blank.is_ok();
                        next = self.go_on();
                    } else {
                        next = self.failed(chip, if blank.is_ok() { "not blank after erase" } else { "read" });
                    }
                    if next != picking {
                        break;
                    }
                }
                next
            }
            TestPhase::Erase | TestPhase::EraseAgain => {
                let began = now_us();
                let erased = chip.erase(self.at);
                self.erase_us = self.erase_us.max((now_us() - began) as u32);
                match (erased, self.phase) {
                    (Err(_), _) => self.failed(chip, "erase"),
                    (Ok(()), TestPhase::Erase) => TestPhase::Program,
                    (Ok(()), _) => TestPhase::CheckBlank,
                }
            }
            TestPhase::Program => {
                let mut data = [0u8; PAGE];
                test_pattern(self.at, self.page, &mut data);
                let began = now_us();
                let programmed = chip.program(first + self.page, &data);
                self.program_us = self.program_us.max((now_us() - began) as u32);
                if programmed.is_err() {
                    self.failed(chip, "program")
                } else {
                    self.page += 1;
                    if self.page == PAGES {
                        self.page = 0;
                        TestPhase::Verify
                    } else {
                        TestPhase::Program
                    }
                }
            }
            TestPhase::Verify => {
                let mut data = [0u8; PAGE];
                test_pattern(self.at, self.page, &mut data);
                let mut back = [0u8; 64];
                let mut wrong = None;
                for at in (0..PAGE).step_by(back.len()) {
                    match chip.read(first + self.page, at as u16, &mut back) {
                        Ok(corrected) => self.corrected += (corrected && at == 0) as u32,
                        Err(_) => wrong = Some("read back"),
                    }
                    if wrong.is_none() && back != data[at..at + back.len()] {
                        wrong = Some("read back differs");
                    }
                    if wrong.is_some() {
                        break;
                    }
                }
                if let Some(why) = wrong {
                    self.failed(chip, why)
                } else {
                    self.page += 1;
                    if self.page == PAGES {
                        self.page = 0;
                        TestPhase::EraseAgain
                    } else {
                        TestPhase::Verify
                    }
                }
            }
            done => done,
        };
        self.phase
    }
}

#[cfg(test)]
mod tests;
