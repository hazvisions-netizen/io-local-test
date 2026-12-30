//! Is the stock package on the NAND whole, and is it stock?
//!
//! The maker's updater does not look: it installs a damaged main program, and it switches the old
//! program off before it finds some of the faults (`tools/test_installer.py`). So this is asked
//! after the package has been written, and again right before the updater is started. It only reads.
//!
//! It asks for more than the updater does. A refusal means "write the package again".
#![cfg_attr(not(test), no_std)]

pub mod manifest;
pub mod md5;

use io_local_storage::{LfsFile, LfsFileStorage, LfsVolume, NandBlockReader, StorageError, ctz_header_len, ctz_index};
use manifest::{Row, rows, version};
use md5::{Md5, from_hex};

/// An image as the maker made it.
#[derive(Clone, Copy, Debug)]
pub struct Known<'a> {
    pub name: &'a str,
    pub size: u32,
    pub md5: [u8; 16],
}

const fn known(name: &'static str, size: u32, md5: &str) -> Known<'static> {
    match from_hex(md5.as_bytes()) {
        Some(md5) => Known { name, size, md5 },
        None => panic!("not an MD5"),
    }
}

pub struct Rules<'a> {
    pub version: &'a str,
    /// Every image for the NOR and the sensor chip must be one of these. The manifest's own sums
    /// only say that the package agrees with itself, which one of io-local's packages also does.
    pub images: &'a [Known<'a>],
    /// Let the package replace the maker's updater. The installer copies any `nuttx_ota.bin` into the
    /// other updater slot and chooses it without a look, so a fault there takes the last way back.
    pub updater_too: bool,
}

pub const MAIN: &str = "nuttx_ap.bin";
pub const UPDATER: &str = "nuttx_ota.bin";

/// The owner's version of stock. Sizes and sums, not contents.
pub const STOCK_1_0_8_22: Rules<'static> = Rules {
    version: "1.0.8.22",
    images: &[
        known(MAIN, 9_472_576, "7c9fc6a9b2778f34b20da3e0e1c17b53"),
        known("nuttx_bth.bin", 1_335_184, "6b2e9ba3fbc89da82a4d760a999e7d4b"),
        known("nuttx_apc1.bin", 1_483_352, "5b838cb8984fcbb723c7c6c98d086ae6"),
        known("pil_algo_vad_demo.dll", 433_452, "58fa7259eb0dd3a5840a0af375dcdd62"),
    ],
    updater_too: false,
};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Why {
    /// The NAND could not be read, or the volume is damaged.
    Read(StorageError),
    /// Not the kind of volume the updater mounts.
    Volume,
    /// `OtaFileInfo.json` is missing, too long, or not as the maker writes it.
    Manifest,
    /// The installer would switch the old program off and then stop.
    EmptyList,
    /// `OtaRuntimeInfo.json` is missing or unreadable: the installer would stop.
    NoVersion,
    OtherVersion,
    NoMainProgram,
    Twice,
    /// An image, a place or a way of installing that is not on our list.
    NotAllowed,
    UpdaterInside,
    /// The file is not there.
    Missing,
    /// The file does not have the length in the list.
    Length,
    /// The file does not start as this kind has to.
    FirstWord,
    /// The file does not have the sum in the list.
    Sum,
    /// Whole, but not the maker's.
    NotStock,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Refusal {
    /// Place in the list, from 0, if it is about one file.
    pub item: Option<u8>,
    pub why: Why,
}

/// The package was read in full and is right. Only `check` can make one.
#[derive(Debug)]
#[non_exhaustive]
pub struct Checked {
    pub items: u8,
    pub bytes: u32,
}

impl recovery_choice::PackageIsRight for Checked {}

/// Memory for the check: too much for a stack.
pub struct Space {
    list: [u8; 8192],
    page: [u8; 2048],
    /// The blocks of the file being read.
    blocks: [u32; BLOCKS],
}

/// Logical blocks in the data partition.
const BLOCKS: usize = 539;

impl Space {
    pub const fn new() -> Self {
        Self { list: [0; 8192], page: [0; 2048], blocks: [0; BLOCKS] }
    }
}

impl Default for Space {
    fn default() -> Self {
        Self::new()
    }
}

const FOLDER: &str = "ota/";
const BLANK: [u8; 4] = [0xFF; 4];
const MAGIC: [u8; 4] = 0xBE57_EC1C_u32.to_le_bytes();

/// Whether a file of this kind may start like this. For files on the NAND every start is right.
fn starts_right(row: &Row, head: [u8; 4]) -> bool {
    match (row.mode, row.name) {
        // The installer writes the maker's word itself, last; the file must leave it blank.
        (1, UPDATER) => head == MAGIC,
        (1, _) => head == BLANK,
        // The sensor libraries: 0xBE57 in the low half.
        (2, _) => head[..2] == [0x57, 0xBE],
        _ => true,
    }
}

fn open<R: NandBlockReader>(volume: &LfsVolume<R>, name: &str, missing: Why) -> Result<LfsFile, Why> {
    let mut path = [0; 128];
    let end = FOLDER.len() + name.len();
    if name.is_empty() || name.contains('/') || end > path.len() {
        return Err(Why::NotAllowed);
    }
    path[..FOLDER.len()].copy_from_slice(FOLDER.as_bytes());
    path[FOLDER.len()..end].copy_from_slice(name.as_bytes());
    let path = core::str::from_utf8(&path[..end]).map_err(|_| Why::NotAllowed)?;
    volume.open(path).map_err(|error| match error {
        StorageError::NotFound | StorageError::IsDirectory => missing,
        other => Why::Read(other),
    })
}

fn read_small<'a, R: NandBlockReader>(volume: &LfsVolume<R>, name: &str, missing: Why, space: &'a mut [u8]) -> Result<&'a [u8], Why> {
    let file = open(volume, name, missing)?;
    let to = space.get_mut(..file.size as usize).ok_or(missing)?;
    let mut cursor = volume.seq_cursor(file);
    if cursor.read_next(volume, to).map_err(Why::Read)? != to.len() {
        return Err(missing);
    }
    Ok(to)
}

/// What the list alone can tell about one row.
fn row_is_allowed(row: &Row, rules: &Rules) -> Result<(), Why> {
    match row.mode {
        1 if row.name == UPDATER && !rules.updater_too => return Err(Why::UpdaterInside),
        1 | 2 => {
            let image = rules.images.iter().find(|k| k.name == row.name).ok_or(Why::NotAllowed)?;
            let place = if row.mode == 1 { "0" } else { "0x2830B000" };
            if row.name.ends_with(".dll") != (row.mode == 2) || row.address != place || !row.path.is_empty() {
                return Err(Why::NotAllowed);
            }
            if row.size != image.size || row.md5 != image.md5 {
                return Err(Why::NotStock);
            }
        }
        3 => {
            let folders = ["/mnt/nand_resource/", "/mnt/nand_resource_backup/", "/mnt/nand_ota/"];
            let inside = folders.iter().any(|f| row.path.strip_prefix(f).is_some_and(|rest| !rest.is_empty()));
            if row.address != "M" || !inside || row.path.contains("..") || row.path.contains("//") {
                return Err(Why::NotAllowed);
            }
        }
        _ => return Err(Why::NotAllowed),
    }
    Ok(())
}

/// Calls `each` for the content of a file, in order.
///
/// Not io-local's own reader: block n of a file starts with pointers to blocks n-1, n-2, n-4, ...
/// and that one uses only some of them. The maker's reader may use others, so all are compared.
fn read_file<R: NandBlockReader>(
    volume: &LfsVolume<R>, file: LfsFile, page: &mut [u8; 2048], blocks: &mut [u32; BLOCKS],
    mut each: impl FnMut(&[u8]) -> Result<(), Why>,
) -> Result<(), Why> {
    let head = match file.storage {
        LfsFileStorage::Ctz { head } if file.size > 0 => head,
        _ => {
            let mut cursor = volume.seq_cursor(file);
            while cursor.remaining() > 0 {
                let count = cursor.read_next(volume, page).map_err(Why::Read)?;
                each(&page[..count])?;
            }
            return Ok(());
        }
    };
    let (last, end) = ctz_index(volume.block_size(), file.size - 1);
    let last = last as usize;
    let damaged = Why::Read(StorageError::InvalidFormat);
    *blocks.get_mut(last).ok_or(damaged)? = head;
    for n in (0..last).rev() {
        let mut pointer = [0; 4];
        volume.reader().read(blocks[n + 1], 0, &mut pointer).map_err(Why::Read)?;
        blocks[n] = u32::from_le_bytes(pointer);
    }
    for n in 0..=last {
        let end = if n == last { end + 1 } else { volume.block_size() };
        let mut skip = ctz_header_len(n as u32);
        for at in (0..end).step_by(page.len()) {
            let piece = &mut page[..(end - at).min(2048)];
            volume.reader().read(blocks[n], at, piece).map_err(Why::Read)?;
            for (i, pointer) in piece[..skip].as_chunks::<4>().0.iter().enumerate() {
                if *pointer != blocks[n - (1 << i)].to_le_bytes() {
                    return Err(damaged);
                }
            }
            each(&piece[core::mem::take(&mut skip)..])?;
        }
    }
    Ok(())
}

fn file_is_right<R: NandBlockReader>(
    volume: &LfsVolume<R>, row: &Row, page: &mut [u8; 2048], blocks: &mut [u32; BLOCKS], alive: &mut impl FnMut(),
) -> Result<(), Why> {
    let file = open(volume, row.name, Why::Missing)?;
    if file.size != row.size {
        return Err(Why::Length);
    }
    let (mut sum, mut first) = (Md5::default(), true);
    read_file(volume, file, page, blocks, |piece| {
        alive();
        if core::mem::take(&mut first) {
            let mut head = [0; 4];
            let have = piece.len().min(4);
            head[..have].copy_from_slice(&piece[..have]);
            if !starts_right(row, head) {
                return Err(Why::FirstWord);
            }
        }
        sum.add(piece);
        Ok(())
    })?;
    // An empty image has no first word at all.
    if first && row.mode != 3 {
        return Err(Why::FirstWord);
    }
    if sum.end() == row.md5 { Ok(()) } else { Err(Why::Sum) }
}

/// Reads the whole package in the `ota` folder. `alive` is called for every 2 KiB, for the watchdog.
pub fn check<R: NandBlockReader>(
    volume: &LfsVolume<R>, rules: &Rules, space: &mut Space, mut alive: impl FnMut(),
) -> Result<Checked, Refusal> {
    let whole = |why| Refusal { item: None, why };
    // The updater refuses longer names than 128 (its own message, `tools/nand_package.py`).
    if volume.disk_version() != 0x2_0001 || volume.name_max() > 128 {
        return Err(whole(Why::Volume));
    }
    let found = read_small(volume, "OtaRuntimeInfo.json", Why::NoVersion, &mut space.list).map_err(whole)?;
    if version(found).ok_or(whole(Why::NoVersion))? != rules.version {
        return Err(whole(Why::OtherVersion));
    }
    let list = read_small(volume, "OtaFileInfo.json", Why::Manifest, &mut space.list).map_err(whole)?;

    // First the list alone, to its end: it is quick, and nothing in it is trusted before.
    let (mut item, mut main, mut bytes) = (0, false, 0u32);
    let items = rows(list, |n, row| {
        item = n;
        row_is_allowed(&row, rules)?;
        // A path twice is as wrong as a name twice: the last file would win.
        rows(list, |other, r| {
            let same = r.name == row.name || (!r.path.is_empty() && r.path == row.path);
            if other < n && same { Err(Why::Twice) } else { Ok(()) }
        })
        .or_else(|why| if why == Why::Twice { Err(why) } else { Ok(0) })?;
        main |= row.mode == 1 && row.name == MAIN;
        bytes = bytes.checked_add(row.size).ok_or(Why::Manifest)?;
        Ok(())
    })
    .map_err(|why| Refusal { item: (!matches!(why, Why::Manifest | Why::EmptyList)).then_some(item), why })?;
    if !main {
        return Err(whole(Why::NoMainProgram));
    }
    rows(list, |n, row| {
        item = n;
        file_is_right(volume, &row, &mut space.page, &mut space.blocks, &mut alive)
    })
    .map_err(|why| Refusal { item: Some(item), why })?;
    Ok(Checked { items, bytes })
}
