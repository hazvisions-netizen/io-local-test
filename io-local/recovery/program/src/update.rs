//! A new io-local, as io-local itself takes one: into memory, checked, written in one go.

use core::fmt::Write;
use heapless::String;
use io_local_boot::fast_ota::{FAST_OTA_EXPECTED_TRAMP, FAST_OTA_MAGIC, FAST_OTA_MIN_SIZE, FAST_OTA_SLOT_MAX, commit_and_reboot, compute_io_local_payload_crc32};

const MOST: usize = FAST_OTA_SLOT_MAX as usize;
static mut STAGED: [u8; MOST] = [0; MOST];

#[derive(Default)]
pub struct Update {
    size: u32,
    crc32: u32,
    sha256: [u8; 32],
    have: u32,
}

/// Not io-local-boot's `validate_staged_payload`: that one refuses unless a good start of io-local
/// lies in its slot already, and the recovery is there for when none does.
fn right(data: &[u8], crc32: u32) -> bool {
    let word = |at: usize| data.get(at..at + 4).map_or(0, |b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]));
    word(0) == FAST_OTA_MAGIC && word(8) as usize == data.len() && word(0x64) == FAST_OTA_EXPECTED_TRAMP
        && word(0x20) == crc32 && compute_io_local_payload_crc32(data) == crc32
}

impl Update {
    pub fn begin(&mut self, size: u32, crc32: u32, sha256: &[u8; 32], out: &mut String<160>) {
        let good = (FAST_OTA_MIN_SIZE..=FAST_OTA_SLOT_MAX).contains(&size) && size % 4 == 0;
        *self = Self { size: if good { size } else { 0 }, crc32, sha256: *sha256, have: 0 };
        let _ = write!(out, "{{\"ok\":{},\"max\":{},\"chunk\":200,\"win\":8}}", good as u8, MOST);
    }
    pub fn data(&mut self, offset: u32, data: &[u8], want_ack: bool, out: &mut String<128>) -> bool {
        io_local_boot::watchdog_feed();
        let end = offset.saturating_add(data.len() as u32);
        let next = offset == self.have && end <= self.size;
        if next {
            let to = core::ptr::addr_of_mut!(STAGED) as *mut u8;
            unsafe { core::ptr::copy_nonoverlapping(data.as_ptr(), to.add(offset as usize), data.len()) };
            self.have = end;
        }
        let _ = write!(out, "{{\"ok\":{},\"next\":{}}}", (next || offset < self.have) as u8, self.have);
        want_ack || offset > self.have || self.have == self.size
    }
    pub fn commit(&mut self, out: &mut String<160>) -> Option<(u32, u32)> {
        let staged = unsafe { core::slice::from_raw_parts(core::ptr::addr_of!(STAGED) as *const u8, self.size as usize) };
        let whole = self.size != 0 && self.have == self.size;
        let good = whole && right(staged, self.crc32) && io_local_bt::link_service::sha256(staged) == self.sha256;
        let _ = write!(out, "{{\"ok\":{},\"flashing\":{}}}", good as u8, good as u8);
        good.then_some((self.size, self.crc32))
    }
}

pub fn write(size: u32, crc32: u32) -> ! {
    unsafe { commit_and_reboot(core::ptr::addr_of!(STAGED) as *const u8, size, crc32) }
}
