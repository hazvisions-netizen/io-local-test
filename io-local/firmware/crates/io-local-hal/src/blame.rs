//! What a crash is put down to. A crash sends the glasses back to stock, unless something that can
//! be switched off was being tried and the next start will find it off: then io-local starts again.
//! `io_local_boot` asks this from its crash handlers.

use core::sync::atomic::{AtomicU8, Ordering::SeqCst};

/// Collecting the microphone's sound in blocks: off after any reset.
pub const BLOCKS: u8 = 1;
/// The extra memory: off after a reset that finds its note on the storage chip
/// ([`crate::psram_keep`]).
pub const MEMORY: u8 = 2;

pub struct Blame(AtomicU8);

impl Default for Blame {
    fn default() -> Self {
        Self::new()
    }
}

impl Blame {
    pub const fn new() -> Self {
        Self(AtomicU8::new(0))
    }

    /// Each has its own bit: one that is over does not end the other's.
    pub fn set(&self, what: u8, on: bool) {
        if on { self.0.fetch_or(what, SeqCst) } else { self.0.fetch_and(!what, SeqCst) };
    }

    /// Whether a crash now starts stock.
    pub fn crash_starts_stock(&self) -> bool {
        self.0.load(SeqCst) == 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_crash_starts_stock_unless_something_is_being_tried_and_one_does_not_end_the_other() {
        let blame = Blame::new();
        assert!(blame.crash_starts_stock());
        blame.set(MEMORY, true);
        blame.set(BLOCKS, true);
        blame.set(BLOCKS, false);
        assert!(!blame.crash_starts_stock(), "the memory is still being tried");
        blame.set(MEMORY, false);
        blame.set(MEMORY, false);
        assert!(blame.crash_starts_stock());
    }
}
