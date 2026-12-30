//! The stock package on the NAND: written as the phone sends it, then checked as a whole.

use super::*;
use io_local_storage::nand::{self, AUDIO_ERASE_FAILED, AUDIO_PIECE, AUDIO_PROGRAM_FAILED};
use io_local_storage::{LfsVolume, NandBbt, NandFlash, NandPartitionReader};
use recovery_choice::BLANK;
use recovery_package::{Checked, STOCK_1_0_8_22, Space, check};
use recovery_plan::{Checker, Step};

static mut PAGE: [u8; 2048] = [0; 2048];
static mut SPACE: Space = Space::new();
static mut PLAN: Option<Checker<'static>> = None;
static STARTED: AtomicBool = AtomicBool::new(false);

/// The controller is set up once, when it is first needed.
fn start() -> bool {
    if !STARTED.load(Relaxed) {
        STARTED.store(NandFlash::new().init_controller().is_ok(), Relaxed);
    }
    STARTED.load(Relaxed)
}

async fn finished(failed: u8) -> bool {
    loop {
        match nand::audio_busy() {
            Ok(Some(status)) => return status & failed == 0,
            Ok(None) => Timer::after(Duration::from_micros(200)).await,
            Err(_) => return false,
        }
    }
}

/// Before any change: the plan allows it, and no record still says that the package is checked.
fn may(step: Step) -> bool {
    let plan = unsafe { &mut *core::ptr::addr_of_mut!(PLAN) };
    if plan.is_none() {
        *plan = Checker::new(2, &[]).ok();
    }
    let blank = || (0..8).all(|n| recovery_chip::r32(recovery_chip::FLASH + place::PACKAGE + 4 * n) == BLANK);
    plan.as_mut().is_some_and(|p| p.step(step).is_ok()) && start() && (blank() || flash(|| recovery_chip::forget(place::PACKAGE)))
}

async fn erase(block: u32) -> bool {
    may(Step::NandErase { block }) && nand::audio_erase_begin(block).is_ok() && finished(AUDIO_ERASE_FAILED).await
}

async fn program(page: u32, data: &[u8; 2048]) -> bool {
    if !may(Step::NandProgram { page }) {
        return false;
    }
    for (n, part) in data.chunks(AUDIO_PIECE).enumerate() {
        if nand::audio_program_load((n * AUDIO_PIECE) as u16, part, n == 0).is_err() {
            return false;
        }
    }
    nand::audio_program_begin(page).is_ok() && finished(AUDIO_PROGRAM_FAILED).await && same(page, data)
}

fn same(page: u32, data: &[u8; 2048]) -> bool {
    let mut back = [0; 2048];
    NandFlash::new().read_page(page, &mut back).is_ok() && back == *data
}

/// Calls `with` for the volume and the result of a full check of the package in it.
pub fn checked<R>(with: impl FnOnce(&LfsVolume<NandPartitionReader>, Checked) -> R) -> Option<R> {
    if !start() {
        return None;
    }
    let chip = NandFlash::new();
    let table = NandBbt::load(&chip).ok()?;
    let volume = LfsVolume::mount(NandPartitionReader::data(&chip, &table)).ok()?;
    let space = unsafe { &mut *core::ptr::addr_of_mut!(SPACE) };
    let right = check(&volume, &STOCK_1_0_8_22, space, alive).ok()?;
    Some(with(&volume, right))
}

/// Read everything back and, only if it is right, write the record the switcher looks for.
/// Before that the old record goes: it may be wrong by now.
pub fn check_all() -> Option<Checked> {
    let right = checked(|_, right| right);
    let written = flash(|| recovery_chip::forget(place::PACKAGE) && right.as_ref().is_some_and(recovery_chip::package_is_ready));
    right.filter(|_| written)
}

pub async fn message(what: u8, number: u32, bytes: &[u8]) -> Answer {
    let page = unsafe { &mut *core::ptr::addr_of_mut!(PAGE) };
    match what {
        1 => (start() && nand::clear_protection().is_ok_and(|p| !p.locked())).into(),
        2 => erase(number).await.into(),
        3 => match page.get_mut(number as usize..).and_then(|to| to.get_mut(..bytes.len())) {
            Some(to) => {
                to.copy_from_slice(bytes);
                Answer::Done
            }
            None => Answer::No,
        },
        4 => program(number, page).await.into(),
        _ if check_all().is_some() => Answer::Done,
        _ => Answer::Package,
    }
}
