//! The moments the wearer marked, kept over a restart until the phone has them.
//!
//! What a mark is and the list are in `io_local_shell::mark`; this is only the way to and from the
//! storage chip (`saved`, key [`key::MARKS`]). A mark in the last three seconds before a crash is
//! lost: nothing is written sooner, and a restart the glasses choose writes it first.

use core::sync::atomic::{AtomicBool, Ordering::Relaxed};

use io_local_hal::log_println;
use io_local_shell::IoLocalShell;
use io_local_shell::mark::MARKS_BYTES;
use io_local_storage::saved_log::key;

/// What was saved has been read: the list may be written over it.
static LOADED: AtomicBool = AtomicBool::new(false);
/// The list is to be saved.
static CHANGED: AtomicBool = AtomicBool::new(false);

pub fn changed() {
    CHANGED.store(true, Relaxed);
}

/// Each turn of the display's loop: two loads when there is nothing to do.
pub fn step(shell: &mut IoLocalShell) {
    if !LOADED.load(Relaxed) {
        // Not while the chip cannot be read: what is on it must not be lost to a new mark.
        if !crate::saved::readable() {
            return;
        }
        let mut saved = [0; MARKS_BYTES];
        if let Some(len) = crate::saved::get_bytes(key::MARKS, &mut saved) {
            shell.load_marks(&saved[..len]);
        }
        LOADED.store(true, Relaxed);
        if !shell.marks().is_empty() {
            log_println!("[MARK] {} not sent yet", shell.marks().len());
        }
    }
    if CHANGED.swap(false, Relaxed) {
        let (list, len) = shell.marks().save();
        crate::saved::set_bytes(key::MARKS, &list[..len]);
        log_println!("[MARK] {} waiting for the phone", shell.marks().len());
    }
}
