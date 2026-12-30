//! A script set in lines: where each line starts, and how long it takes to say.

use heapless::Vec;

/// The size of the text, and the width of the column it is set in, in pixels.
pub const SIZE: u8 = 28;
pub const WIDTH: u32 = 428;

/// Lines a script can have. A full one of ordinary writing has about 650.
pub const MAX_LINES: usize = 1200;

/// Set in a line's start when the line begins a paragraph.
const FIRST: u16 = 1 << 15;
/// And when it is a blank one.
const EMPTY: u16 = 1 << 14;
const AT: u16 = EMPTY - 1;
/// The least a line counts for, in letters, so that a short one is not gone at once; and a blank one.
const LEAST: u32 = 18;
const BLANK: u32 = 10;

/// Advances of the letters of ASCII in the glasses' font, in hundredths of the size, rounded up.
const WIDTHS: [u8; 95] = [
    23, 33, 48, 56, 56, 93, 68, 28, 34, 34, 47, 56, 28, 35, 28, 40, 56, 56, 56, 56, 56, 56, 56, 56, 56, 56, 28, 28, 56, 56, 56, 48, //
    95, 61, 66, 64, 69, 59, 56, 69, 73, 30, 54, 65, 55, 82, 73, 75, 64, 75, 64, 60, 60, 73, 58, 88, 58, 54, 61, 34, 40, 34, 56, 56, //
    61, 57, 62, 51, 62, 56, 33, 57, 61, 28, 28, 56, 29, 93, 61, 61, 62, 62, 39, 47, 38, 61, 53, 81, 50, 53, 48, 34, 27, 34, 56,
];

fn width(ch: char) -> u32 {
    match ch as u32 {
        code @ 0x20..=0x7E => WIDTHS[code as usize - 0x20] as u32,
        0..0x20 => 0,
        // The accented letters: none is wider than this but the capitals with two letters in them.
        0xA0..0x2000 => 75,
        _ => 100,
    }
}

/// The lines of a text of at most 16,383 bytes.
#[derive(Debug, Clone)]
pub struct Lines {
    starts: Vec<u16, MAX_LINES>,
    /// The text had more lines than there is room for.
    pub cut: bool,
}

impl Lines {
    pub const fn new() -> Self {
        Self { starts: Vec::new(), cut: false }
    }

    pub fn len(&self) -> usize {
        self.starts.len()
    }

    pub fn is_empty(&self) -> bool {
        self.starts.is_empty()
    }

    pub fn clear(&mut self) {
        self.starts.clear();
        self.cut = false;
    }

    /// Sets `text` anew. A line break in it begins a paragraph; several running leave one blank line.
    pub fn set(&mut self, text: &str) {
        self.clear();
        let mut at = 0;
        let mut blanks = 0;
        for paragraph in text.split('\n') {
            let start = at;
            at += paragraph.len() + 1;
            if paragraph.trim().is_empty() {
                // None before the first line.
                if blanks == 0 && !self.is_empty() {
                    self.push(start, EMPTY);
                }
                blanks += 1;
                continue;
            }
            blanks = 0;
            self.paragraph(start, paragraph);
        }
        // Nor after the last.
        if !self.is_empty() && self.is_blank(self.len() - 1) {
            self.starts.pop();
        }
    }

    fn push(&mut self, start: usize, kind: u16) {
        self.cut |= self.starts.push(start as u16 | kind).is_err();
    }

    fn paragraph(&mut self, start: usize, words: &str) {
        let room = WIDTH * 100 / SIZE as u32;
        let mut line = words.len() - words.trim_start().len();
        self.push(start + line, FIRST);
        // Up to where the line may be broken, and how wide the text is there and here.
        let (mut stop, mut wide_stop, mut wide) = (line, 0, 0);
        let begins = line;
        for (at, ch) in words[begins..].char_indices() {
            let at = begins + at;
            let next = at + ch.len_utf8();
            wide += width(ch);
            if ch == ' ' {
                (stop, wide_stop) = (next, wide);
                continue;
            }
            if wide > room {
                // A word longer than a line is broken where the line ends.
                if stop <= line {
                    (stop, wide_stop) = (at, wide - width(ch));
                }
                line = stop;
                wide -= wide_stop;
                wide_stop = 0;
                self.push(start + line, 0);
            }
            if ch as u32 >= 0x2E80 {
                (stop, wide_stop) = (next, wide);
            }
        }
    }

    pub fn start(&self, line: usize) -> usize {
        self.starts.get(line).map_or(0, |start| (start & AT) as usize)
    }

    /// The gap between two paragraphs.
    pub fn is_blank(&self, line: usize) -> bool {
        self.starts.get(line).is_some_and(|start| start & EMPTY != 0)
    }

    pub fn line<'a>(&self, text: &'a str, line: usize) -> &'a str {
        let Some(from) = self.starts.get(line) else { return "" };
        let rest = text.get((from & AT) as usize..).unwrap_or("");
        let end = self.starts.get(line + 1).map_or(rest.len(), |_| self.start(line + 1) - self.start(line));
        let line = rest.get(..end).unwrap_or("");
        line.split('\n').next().unwrap_or("").trim_end()
    }

    /// The line that byte `at` of the text is in.
    pub fn of(&self, at: usize) -> usize {
        self.starts.partition_point(|start| (start & AT) as usize <= at).saturating_sub(1)
    }

    /// How much there is to say in a line, in letters.
    pub fn weight(&self, line: usize, len: usize) -> u32 {
        let to = if line + 1 < self.len() { self.start(line + 1) } else { len };
        let letters = to.saturating_sub(self.start(line)) as u32;
        if self.is_blank(line) { BLANK } else { letters.max(LEAST) }
    }

    /// Where a step back goes from `line`: the start of its paragraph, or of the one before it when
    /// this one has only just begun.
    pub fn back(&self, line: usize) -> usize {
        let begins = |line: &usize| self.starts[*line] & FIRST != 0;
        match (0..self.len().min(line + 1)).rev().find(begins) {
            Some(first) if line >= first + 2 => first,
            Some(first) => (0..first).rev().find(begins).unwrap_or(0),
            None => 0,
        }
    }
}

impl Default for Lines {
    fn default() -> Self {
        Self::new()
    }
}
