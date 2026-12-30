//! The scripts on the glasses: taking them from the phone, and keeping them on the storage chip.
//!
//! They lie beside the dashboards made in Lens (`io_local_storage::dash_log`): one place for the
//! list of scripts, and 32 for pages of text. A script's pages are written into places the list
//! does not name, and then the list, once; so a script that was cut short, by the link or by the
//! power, was never there, and one that replaces another leaves the old one whole until then.
//!
//! The desk touches neither the link nor the chip. [`Desk::take`] is given a message and
//! [`Desk::work`] the chip, so the firmware and the desktop simulator run the same rules.
//!
//! To the glasses, `[1, 7, op, ..]`, numbers little-endian (5 to 7 are for the page:
//! `io_local_protocol::prompter`):
//!
//! ```text
//! 1 List    part                                    two scripts of the list, part 0 to 3
//! 2 Begin   id slot len:2 crc:4 name..              a script comes; slot 1..8 is replaced, 0 is a new one
//! 3 Part    id at:2 bytes..                         a piece of it, 440 bytes at most, within one page
//! 4 Delete  id slot
//! ```
//!
//! From the glasses: `0x81` the list ([`Desk::state`]) and `0x82` an answer ([`Answer`]). A script is
//! sent a page of [`PAGE`] bytes at a time: the answer to `Begin` and to the last piece of each page
//! says where the next one starts, once the page is on the chip. A script is stored when that is
//! its length.

use heapless::String;
use io_local_layout::MAX_BYTES;
use io_local_layout::link::{Keep, NotKept};

pub const HEAD: [u8; 2] = [1, 7];
/// Which messages these are; goes up when the phone must know the difference.
pub const REVISION: u8 = 1;
/// Scripts there is room for, pages in one, and pages in all.
pub const SCRIPTS: usize = 8;
pub const PAGES: usize = 8;
pub const PLACES: usize = 32;
pub const PAGE: usize = MAX_BYTES;
/// The longest script, in bytes.
pub const MAX_TEXT: usize = PAGES * PAGE;
pub const NAME: usize = 40;
/// Where the list and the first page of text are in the store: after the dashboards.
const LIST_AT: u8 = io_local_layout::link::SLOTS as u8;
const TEXT_AT: u8 = LIST_AT + 1;

pub const LIST: u8 = 1;
pub const BEGIN: u8 = 2;
pub const PART: u8 = 3;
pub const DELETE: u8 = 4;
pub const STATE: u8 = 0x81;
pub const ANSWER: u8 = 0x82;

pub const PARTS: u8 = 4;
const ENTRY: usize = 7 + NAME;
pub const MAX_REPLY: usize = 9 + ENTRY * SCRIPTS / PARTS as usize;

/// Words a minute, and the speed a script has until the wearer changes it.
pub const SLOWEST: u16 = 60;
pub const FASTEST: u16 = 300;
pub const SPEED: u16 = 130;

const VERSION: u8 = 1;
/// The list as it is stored: version, speed in tens, and for each script its length, checksum, the
/// places of its pages counted from 1, the length of its name, and the name.
const STORED: usize = 2 + SCRIPTS * (2 + 4 + PAGES + 1 + NAME);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Result {
    Done = 0,
    /// Not a name, or no text, or too much of it.
    Refused = 1,
    /// Something is still being stored: ask again soon.
    Busy = 2,
    /// Go on from `next`: what was sent after that is not here.
    Again = 3,
    NoSuch = 4,
    /// There are eight scripts, or no pages for this one.
    Full = 5,
    /// The storage chip does not take it, or may not be written.
    NotKept = 6,
    /// The place for it still holds sound the phone has not taken.
    OldSound = 7,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Answer {
    pub op: u8,
    pub id: u8,
    pub result: Result,
    pub next: u16,
    /// The script's slot, once it has one.
    pub slot: u8,
}

impl Answer {
    pub fn encode(&self) -> [u8; 9] {
        let next = self.next.to_le_bytes();
        [HEAD[0], HEAD[1], ANSWER, self.op, self.id, self.result as u8, next[0], next[1], self.slot]
    }
}

/// A script in the list. No bytes: the slot is empty.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Script {
    pub len: u16,
    pub crc: u32,
    pub name: String<NAME>,
    /// Where its pages are, counted from 1; 0 past its end.
    pages: [u8; PAGES],
}

impl Script {
    const NONE: Self = Self { len: 0, crc: 0, name: String::new(), pages: [0; PAGES] };
}

/// The scripts there are, and the speed they are read at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct List {
    pub scripts: [Script; SCRIPTS],
    /// Tens of words a minute; 0 until the wearer has set it.
    speed: u8,
}

impl List {
    pub const fn new() -> Self {
        Self { scripts: [Script::NONE; SCRIPTS], speed: 0 }
    }

    pub fn get(&self, slot: u8) -> Option<&Script> {
        self.scripts.get(slot as usize).filter(|script| script.len > 0)
    }

    pub fn speed(&self) -> u16 {
        if self.speed == 0 { SPEED } else { (self.speed as u16 * 10).clamp(SLOWEST, FASTEST) }
    }

    fn used(&self) -> u32 {
        self.scripts.iter().flat_map(|script| script.pages).fold(0, |used, page| used | bit(page))
    }

    fn store(&self) -> [u8; STORED] {
        let mut out = [0; STORED];
        (out[0], out[1]) = (VERSION, self.speed);
        for (script, to) in self.scripts.iter().zip(out[2..].chunks_exact_mut(STORED / SCRIPTS)) {
            to[..2].copy_from_slice(&script.len.to_le_bytes());
            to[2..6].copy_from_slice(&script.crc.to_le_bytes());
            to[6..6 + PAGES].copy_from_slice(&script.pages);
            to[6 + PAGES] = script.name.len() as u8;
            to[7 + PAGES..7 + PAGES + script.name.len()].copy_from_slice(script.name.as_bytes());
        }
        out
    }

    /// `None` if this is not a list, or one that cannot be: then there are no scripts.
    fn load(from: &[u8]) -> Option<Self> {
        let mut list = Self::new();
        if from.len() != STORED || from[0] != VERSION {
            return None;
        }
        list.speed = from[1];
        for (script, from) in list.scripts.iter_mut().zip(from[2..].chunks_exact(STORED / SCRIPTS)) {
            script.len = u16::from_le_bytes([from[0], from[1]]);
            script.crc = number(&from[2..6]);
            script.pages.copy_from_slice(&from[6..6 + PAGES]);
            script.name = name(from[7 + PAGES..].get(..from[6 + PAGES] as usize)?)?;
            let pages = (script.len as usize).div_ceil(PAGE);
            if pages > PAGES || script.pages[..pages].iter().any(|page| bit(*page) == 0) {
                return None;
            }
        }
        Some(list)
    }
}

impl Default for List {
    fn default() -> Self {
        Self::new()
    }
}

/// A page's place as one bit of a set; 0 for a number that is not one.
fn bit(page: u8) -> u32 {
    if (1..=PLACES as u8).contains(&page) { 1 << (page - 1) } else { 0 }
}

fn number(bytes: &[u8]) -> u32 {
    bytes.iter().rev().fold(0, |sum, &byte| sum << 8 | byte as u32)
}

fn name(bytes: &[u8]) -> Option<String<NAME>> {
    let name = core::str::from_utf8(bytes).ok()?;
    if name.chars().any(char::is_control) { None } else { String::try_from(name).ok() }
}

/// The checksum of a zip file, a piece at a time: start with 0.
pub fn crc(sum: u32, bytes: &[u8]) -> u32 {
    !bytes.iter().fold(!sum, |sum, &byte| (0..8).fold(sum ^ byte as u32, |sum, _| sum >> 1 ^ (0xEDB8_8320 & (sum & 1).wrapping_neg())))
}

/// A script on its way from the phone.
#[derive(Debug, Clone)]
struct Coming {
    id: u8,
    slot: u8,
    script: Script,
    /// Bytes that are here, and the checksum of those that are stored.
    got: u16,
    crc: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Job {
    None,
    /// The page that is here.
    Page,
    /// The list, for this message.
    List { op: u8, id: u8, slot: u8 },
}

/// All zeros when new, so that it takes no room in the firmware.
pub struct Desk {
    list: List,
    /// Goes up when the list is another.
    changes: u8,
    page: [u8; PAGE],
    /// Of use while `comes`.
    coming: Coming,
    comes: bool,
    job: Job,
    /// What the list will be, while it is being written.
    next: List,
    known: bool,
}

impl Desk {
    pub const fn new() -> Self {
        Self { list: List::new(), changes: 0, page: [0; PAGE], coming: Coming { id: 0, slot: 0, script: Script::NONE, got: 0, crc: 0 }, comes: false, job: Job::None, next: List::new(), known: false }
    }

    pub fn list(&self) -> &List {
        &self.list
    }

    pub fn changes(&self) -> u8 {
        self.changes
    }

    /// Whether the store has been looked at.
    pub fn known(&self) -> bool {
        self.known
    }

    /// At the start: which scripts there are.
    pub fn start(&mut self, keep: &mut impl Keep) {
        self.known = true;
        self.list = keep.read(LIST_AT, &mut self.page).and_then(|len| List::load(&self.page[..len])).unwrap_or_default();
        self.changes = self.changes.wrapping_add(1);
    }

    /// Two scripts of the list, for the phone.
    pub fn state(&self, part: u8) -> [u8; MAX_REPLY] {
        let part = part.min(PARTS - 1);
        let mut out = [0; MAX_REPLY];
        let free = PLACES as u32 - self.list.used().count_ones();
        let speed = self.list.speed();
        out[..9].copy_from_slice(&[HEAD[0], HEAD[1], STATE, REVISION, part, free as u8, self.known as u8, speed as u8, (speed >> 8) as u8]);
        let from = part as usize * SCRIPTS / PARTS as usize;
        for (script, to) in self.list.scripts[from..].iter().zip(out[9..].chunks_exact_mut(ENTRY)) {
            to[..2].copy_from_slice(&script.len.to_le_bytes());
            to[2..6].copy_from_slice(&script.crc.to_le_bytes());
            to[6] = script.name.len() as u8;
            to[7..7 + script.name.len()].copy_from_slice(script.name.as_bytes());
        }
        out
    }

    /// Takes a message that starts with [`HEAD`]. `Err`: it is not for the desk. A [`LIST`] is
    /// answered with [`Self::state`] by the caller.
    pub fn take(&mut self, message: &[u8]) -> core::result::Result<Option<Answer>, ()> {
        let (op, id, rest) = match message.strip_prefix(&HEAD) {
            Some([op @ BEGIN..=DELETE, id, rest @ ..]) => (*op, *id, rest),
            _ => return Err(()),
        };
        let (mut next, mut slot) = (0, 0);
        let result = if self.waits() {
            // A piece of the page that is being stored has come twice: its answer is on the way.
            if op == PART {
                return Ok(None);
            }
            Result::Busy
        } else {
            match (op, rest) {
                (BEGIN, [to, l0, l1, c0, c1, c2, c3, name @ ..]) => {
                    self.comes = false;
                    match self.begin(id, *to, u16::from_le_bytes([*l0, *l1]), number(&[*c0, *c1, *c2, *c3]), name) {
                        Ok((from, at)) => {
                            (next, slot) = (from, at);
                            Result::Done
                        }
                        Err(why) => why,
                    }
                }
                (PART, [a0, a1, bytes @ ..]) => match self.piece(id, u16::from_le_bytes([*a0, *a1]) as usize, bytes) {
                    // The page is not whole yet, and nothing is said.
                    None => return Ok(None),
                    Some((result, at)) => {
                        next = at;
                        result
                    }
                },
                (DELETE, [from]) => {
                    slot = *from;
                    if self.list.get(slot.wrapping_sub(1)).is_none() {
                        Result::NoSuch
                    } else {
                        self.comes = false;
                        self.next = self.list.clone();
                        self.next.scripts[slot as usize - 1] = Script::NONE;
                        self.job = Job::List { op, id, slot };
                        return Ok(None);
                    }
                }
                _ => Result::Refused,
            }
        };
        Ok(Some(Answer { op, id, result, next, slot }))
    }

    fn begin(&mut self, id: u8, to: u8, len: u16, crc: u32, called: &[u8]) -> core::result::Result<(u16, u8), Result> {
        let name = name(called).filter(|name| !name.is_empty()).ok_or(Result::Refused)?;
        if len == 0 || len as usize > MAX_TEXT || to as usize > SCRIPTS {
            return Err(Result::Refused);
        }
        let same = |script: &Script| (script.len, script.crc, &script.name) == (len, crc, &name);
        if to != 0 && self.list.get(to - 1).is_some_and(same) {
            return Ok((len, to));
        }
        let free = |slot: &u8| self.list.get(*slot - 1).is_none();
        let slot = if to != 0 { to } else { (1..=SCRIPTS as u8).find(free).ok_or(Result::Full)? };
        let mut used = self.list.used();
        let mut pages = [0; PAGES];
        for page in &mut pages[..(len as usize).div_ceil(PAGE)] {
            if used == u32::MAX {
                return Err(Result::Full);
            }
            *page = used.trailing_ones() as u8 + 1;
            used |= bit(*page);
        }
        self.coming = Coming { id, slot, script: Script { len, crc, name, pages }, got: 0, crc: 0 };
        self.comes = true;
        Ok((0, slot))
    }

    /// `None`: more is to come before anything is said.
    fn piece(&mut self, id: u8, at: usize, bytes: &[u8]) -> Option<(Result, u16)> {
        let coming = &mut self.coming;
        if !self.comes || coming.id != id {
            return Some((Result::Again, 0));
        }
        let got = coming.got as usize;
        // A full page is stored before more is taken, so what is here is of the page begun.
        let from = got - got % PAGE;
        let end = (from + PAGE).min(coming.script.len as usize);
        if at < from || at > got || at + bytes.len() > end {
            return Some((Result::Again, from as u16));
        }
        self.page[at - from..at - from + bytes.len()].copy_from_slice(bytes);
        coming.got = coming.got.max((at + bytes.len()) as u16);
        if coming.got as usize == end {
            self.job = Job::Page;
        }
        None
    }

    /// The speed the wearer reads at, to be kept with the list. `false`: not now.
    pub fn keep_speed(&mut self, wpm: u16) -> bool {
        if self.list.speed() == wpm {
            return true;
        }
        if self.waits() || !self.known {
            return false;
        }
        self.next = self.list.clone();
        self.next.speed = (wpm / 10) as u8;
        self.job = Job::List { op: 0, id: 0, slot: 0 };
        true
    }

    /// Whether [`Self::work`] has something to do: always writing.
    pub fn waits(&self) -> bool {
        self.job != Job::None
    }

    /// Goes on with what is to be stored, by one short step. `Err`: not now, try again in a while.
    pub fn work(&mut self, keep: &mut impl Keep) -> core::result::Result<Option<Answer>, ()> {
        let job = self.job;
        let put = match job {
            Job::None => return Ok(None),
            Job::Page => {
                let coming = &self.coming;
                let last = (coming.got as usize - 1) / PAGE;
                let len = coming.got as usize - last * PAGE;
                keep.put(TEXT_AT + coming.script.pages[last] - 1, Some(("", &self.page[..len])))
            }
            Job::List { .. } => keep.put(LIST_AT, Some(("", &self.next.store()))),
        };
        match put {
            Ok(false) => Ok(None),
            Err(NotKept::Later) => Err(()),
            Err(why) => Ok(self.gave_up(if why == NotKept::OldSound { Result::OldSound } else { Result::NotKept })),
            Ok(true) => Ok(self.stored(job)),
        }
    }

    fn stored(&mut self, job: Job) -> Option<Answer> {
        self.job = Job::None;
        match job {
            Job::None => None,
            Job::List { op, id, slot } => {
                self.list = self.next.clone();
                self.changes = self.changes.wrapping_add(1);
                let next = if op == PART { self.list.get(slot - 1).map_or(0, |script| script.len) } else { 0 };
                (op != 0).then_some(Answer { op, id, result: Result::Done, next, slot })
            }
            Job::Page => {
                let coming = &mut self.coming;
                let len = (coming.got as usize - 1) % PAGE + 1;
                coming.crc = crc(coming.crc, &self.page[..len]);
                let (id, slot) = (coming.id, coming.slot);
                if coming.got < coming.script.len {
                    return Some(Answer { op: PART, id, result: Result::Done, next: coming.got, slot });
                }
                self.comes = false;
                if coming.crc != coming.script.crc {
                    return Some(Answer { op: PART, id, result: Result::Again, next: 0, slot });
                }
                self.next = self.list.clone();
                self.next.scripts[slot as usize - 1] = coming.script.clone();
                self.job = Job::List { op: PART, id, slot };
                None
            }
        }
    }

    /// The chip cannot be reached, and will not be soon: what was to be done is given up.
    pub fn cannot(&mut self) -> Option<Answer> {
        self.gave_up(Result::NotKept)
    }

    fn gave_up(&mut self, result: Result) -> Option<Answer> {
        self.comes = false;
        let (op, id, slot) = match core::mem::replace(&mut self.job, Job::None) {
            Job::None => return None,
            Job::List { op, id, slot } => (op, id, slot),
            Job::Page => (PART, self.coming.id, self.coming.slot),
        };
        (op != 0).then_some(Answer { op, id, result, next: 0, slot })
    }

    /// Reads page `at` of the script in `slot` into `out`.
    pub fn read(&self, keep: &mut impl Keep, slot: u8, at: usize, out: &mut [u8; PAGE]) -> Option<usize> {
        let page = *self.list.get(slot)?.pages.get(at)?;
        if bit(page) == 0 { None } else { keep.read(TEXT_AT + page - 1, out) }
    }
}

impl Default for Desk {
    fn default() -> Self {
        Self::new()
    }
}
