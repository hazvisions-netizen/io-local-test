//! A second reader for the volumes `tools/nand_package.py` builds: the block table reader and the
//! LittleFS reader that already run on the glasses, over a list of written pages.
//!
//! `recovery-readback pages.bin out/ path...`: `pages.bin` is records of a page number (u32) and its
//! 2,048 bytes, block 0 included; a page that is not there reads as erased. Each path's content is
//! written to `out/0`, `out/1`, ... Any error ends it with a message.
//!
//! `recovery-readback check pages.bin rules damage...`: what the glasses' own check (`../package`)
//! says about the volume. `rules` is `stock`, or `version,updater_too(0/1),name:size:md5,...`. The first line is for the
//! volume as it is, then one line for each damage: `page:byte:bit` turned, `-page` gone. Each line
//! ends in `same` if every path of the first line's list still reads as before, else `other`.
use recovery_package::md5::{Md5, from_hex};
use recovery_package::{Known, Rules, STOCK_1_0_8_22, Space, check};
use io_local_storage::nand::{PAGE_SIZE, PAGES_PER_BLOCK};
use io_local_storage::{BbtPartition, LfsVolume, NandBbt, NandBlockReader, StorageError};
use std::collections::HashMap;

#[derive(Clone)]
struct Chip {
    pages: HashMap<u32, [u8; PAGE_SIZE]>,
    table: NandBbt,
}

impl NandBlockReader for Chip {
    fn block_size(&self) -> usize {
        PAGE_SIZE * PAGES_PER_BLOCK as usize
    }

    fn block_count(&self) -> u32 {
        self.table.block_count(BbtPartition::Data)
    }

    fn read(&self, block: u32, off: usize, buf: &mut [u8]) -> Result<(), StorageError> {
        if off + buf.len() > self.block_size() {
            return Err(StorageError::OutOfBounds);
        }
        let first = self.table.data_block(block)? * PAGES_PER_BLOCK;
        for (at, byte) in (off..).zip(buf) {
            let page = self.pages.get(&(first + (at / PAGE_SIZE) as u32));
            *byte = page.map_or(0xFF, |data| data[at % PAGE_SIZE]);
        }
        Ok(())
    }
}

fn load(path: &str) -> HashMap<u32, [u8; PAGE_SIZE]> {
    let raw = std::fs::read(path).expect("pages");
    raw.as_chunks::<{ 4 + PAGE_SIZE }>()
        .0
        .iter()
        .map(|r| (u32::from_le_bytes(r[..4].try_into().unwrap()), r[4..].try_into().unwrap()))
        .collect()
}

/// The block table and the volume, or why there is none.
fn mount(pages: HashMap<u32, [u8; PAGE_SIZE]>) -> Result<LfsVolume<Chip>, String> {
    let table = NandBbt::load_with(|page, buf| {
        *buf = pages.get(&page).copied().unwrap_or([0xFF; PAGE_SIZE]);
        Ok(())
    })
    .map_err(|e| format!("table {e:?}"))?;
    if !table.from_flash {
        return Err("no block table in block 0".into());
    }
    LfsVolume::mount(Chip { pages, table }).map_err(|e| format!("mount {e:?}"))
}

/// The sums of all files in the `ota` folder; nothing if one cannot be read.
fn contents(volume: &LfsVolume<Chip>) -> Option<Vec<(String, [u8; 16])>> {
    let mut names = Vec::new();
    volume.list_dir("ota", |name, _| names.push(name.to_string())).ok()?;
    names.sort();
    names
        .into_iter()
        .map(|name| {
            let file = volume.open(&format!("ota/{name}")).ok()?;
            let mut data = vec![0; file.size as usize];
            volume.read_all(&file, &mut data).ok()?;
            let mut sum = Md5::default();
            sum.add(&data);
            Some((name, sum.end()))
        })
        .collect()
}

fn check_all(pages: &str, rules: &str, damages: &[String]) {
    let mut parts = rules.split(',');
    let version = parts.next().unwrap();
    let updater_too = parts.next() == Some("1");
    let images: Vec<Known> = parts
        .map(|image| {
            let [name, size, md5] = image.split(':').collect::<Vec<_>>()[..] else { panic!("{image}") };
            Known { name, size: size.parse().unwrap(), md5: from_hex(md5.as_bytes()).unwrap() }
        })
        .collect();
    let rules = if version == "stock" { STOCK_1_0_8_22 } else { Rules { version, images: &images, updater_too } };
    let whole = load(pages);
    let before = mount(whole.clone()).ok().and_then(|v| contents(&v));
    let mut space = Space::new();
    for damage in std::iter::once("").chain(damages.iter().map(String::as_str)) {
        let mut pages = whole.clone();
        if let Some(page) = damage.strip_prefix('-') {
            pages.remove(&page.parse().unwrap()).expect("page");
        } else if !damage.is_empty() {
            let [page, byte, bit] = damage.split(':').map(|n| n.parse().unwrap()).collect::<Vec<usize>>()[..] else { panic!("{damage}") };
            pages.get_mut(&(page as u32)).expect("page")[byte] ^= 1 << bit;
        }
        match mount(pages) {
            Err(why) => println!("refused {why} other"),
            Ok(volume) => {
                let mut alive = 0;
                let same = if before.is_some() && contents(&volume) == before { "same" } else { "other" };
                match check(&volume, &rules, &mut space, || alive += 1) {
                    Ok(done) => println!("right {} {} {alive} {same}", done.items, done.bytes),
                    Err(no) => println!("refused {:?} {:?} {same}", no.why, no.item),
                }
            }
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let [word, pages, rules, damages @ ..] = &args[..]
        && word == "check"
    {
        return check_all(pages, rules, damages);
    }
    let [pages, out, paths @ ..] = &args[..] else { panic!("pages.bin out/ path...") };
    let volume = mount(load(pages)).unwrap();
    for (index, path) in paths.iter().enumerate() {
        let file = volume.open(path).unwrap_or_else(|e| panic!("{path}: {e:?}"));
        let mut data = vec![0; file.size as usize];
        let count = volume.read_all(&file, &mut data).unwrap_or_else(|e| panic!("{path}: {e:?}"));
        assert_eq!(count, data.len(), "{path}");
        std::fs::write(format!("{out}/{index}"), data).expect("write");
    }
}
