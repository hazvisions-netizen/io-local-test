//! The firmware's RNLink responder on stdin/stdout, so the relay's real transport can be tested
//! against the real firmware code without glasses.
//!
//! Runs the same pieces `orange-firmware` wires together on the device: the 1024-byte GATT
//! frame decoder, [`LinkService`], the dashboard package store (on an in-memory NOR that only
//! clears bits, like the real part), the shell's settings handling and the dashboard feed.
//! The event dispatch below mirrors `handle_ble_app_event` and `send_ble_outbound` in
//! `orange-firmware/src/main.rs`; that file is ARM-only and cannot be linked here.
//!
//! One command per line, hex payloads:
//! - `W <hex>`  bytes written to the RNLink write characteristic
//! - `P`        read the pairing-info characteristic
//! - `F <n>`    read dashboard text field `n`
//! - `B`        power-cycle: drop the BLE session and re-read the package store from flash
//! - `I <what>` the wearer does something: `open` (start the dashboard from the home screen),
//!   `up`, `down`, `press` or `tap`
//! - `T <ms>`   let that much time pass (timers count down only by this)
//! - `C <0|1>`  the phone link goes down or comes up
//! - `S`        read the words on the lens: the open app and view, then top line, body, bottom line
//!
//! Replies: `N <hex>` per notification, `P <hex>`, `F <hex>`, `S <hex of UTF-8 lines>`, then `.`
//! when the command is done.

use std::io::{self, BufRead, Write};

use heapless::String;
use orange_bt::app_store::{
    APP_SLOT_SIZE, APP_STORE_SIZE, DashboardApp, DashboardAppRuntime, PackageError, PackageFlash,
};
use orange_bt::link_service::MAX_LINK_REPLY_BYTES;
use orange_bt::rnlink::{self, Business, FrameDecoder};
use orange_bt::{BleAppEvent, DiagProvider, LinkService};
use orange_desktop_sim::OrangeAppSet;
use orange_protocol::system::SystemMessage;
use orange_shell::{OrangeShell, ShellInput, ShellOutbound};

struct MemoryNor(Vec<u8>);

impl PackageFlash for MemoryNor {
    fn read(&self, offset: u32, out: &mut [u8]) -> Result<(), PackageError> {
        let start = offset as usize;
        let source = self.0.get(start..start + out.len()).ok_or(PackageError::Storage)?;
        out.copy_from_slice(source);
        Ok(())
    }

    fn erase_slot(&mut self, slot: u8) -> Result<(), PackageError> {
        let start = slot as usize * APP_SLOT_SIZE;
        self.0.get_mut(start..start + APP_SLOT_SIZE).ok_or(PackageError::Storage)?.fill(0xFF);
        Ok(())
    }

    fn write(&mut self, offset: u32, data: &[u8]) -> Result<(), PackageError> {
        let start = offset as usize;
        let target = self.0.get_mut(start..start + data.len()).ok_or(PackageError::Storage)?;
        // NOR programming can only clear bits. Writing over unerased flash corrupts the data,
        // which the store must then catch by hash.
        for (old, new) in target.iter_mut().zip(data) {
            *old &= *new;
        }
        Ok(())
    }
}

/// Pretend storage chips for the backup requests, read from the folder named by
/// `ORANGE_SIM_STORE`. `nor.parts` is a run of `[u32 offset][u32 length][bytes]`; `nand.pages`
/// a run of `[u32 page][u8 status][2176 bytes]`, where status `0xFF` makes the page unreadable.
/// All else is blank (`0xFF`), as on erased flash. Numbers are little-endian.
struct SimStore {
    nor: Vec<u8>,
    pages: std::collections::HashMap<u32, (u8, Vec<u8>)>,
}

impl SimStore {
    fn load() -> Option<Self> {
        let folder = std::path::PathBuf::from(std::env::var_os("ORANGE_SIM_STORE")?);
        let word = |bytes: &[u8], at: usize| u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap());
        let mut nor = vec![0xFFu8; orange_bt::store_backup::NOR_BYTES as usize];
        let parts = std::fs::read(folder.join("nor.parts")).expect("ORANGE_SIM_STORE/nor.parts");
        let mut at = 0;
        while at + 8 <= parts.len() {
            let (offset, len) = (word(&parts, at) as usize, word(&parts, at + 4) as usize);
            nor[offset..offset + len].copy_from_slice(&parts[at + 8..at + 8 + len]);
            at += 8 + len;
        }
        let mut pages = std::collections::HashMap::new();
        let raw = std::fs::read(folder.join("nand.pages")).expect("ORANGE_SIM_STORE/nand.pages");
        const RECORD: usize = 5 + 2176;
        for record in raw.chunks_exact(RECORD) {
            pages.insert(word(record, 0), (record[4], record[5..].to_vec()));
        }
        Some(Self { nor, pages })
    }
}

impl orange_bt::store_backup::RawStore for SimStore {
    fn nor_read(&self, offset: u32, out: &mut [u8]) -> Result<(), orange_bt::store_backup::StorageError> {
        let start = offset as usize;
        out.copy_from_slice(self.nor.get(start..start + out.len()).ok_or(orange_bt::store_backup::StorageError::OutOfBounds)?);
        Ok(())
    }

    fn nand_read(&self, page: u32, col: u16, out: &mut [u8]) -> Result<u8, orange_bt::store_backup::StorageError> {
        let col = col as usize;
        match self.pages.get(&page) {
            Some((0xFF, _)) => Err(orange_bt::store_backup::StorageError::Timeout),
            Some((status, bytes)) => {
                out.copy_from_slice(bytes.get(col..col + out.len()).ok_or(orange_bt::store_backup::StorageError::OutOfBounds)?);
                Ok(*status)
            }
            None => {
                out.fill(0xFF);
                Ok(0)
            }
        }
    }

    fn nand_feature(&self, addr: u8) -> Result<u8, orange_bt::store_backup::StorageError> {
        Ok(match addr {
            0xA0 => 0x38,
            0xB0 => 0x10,
            _ => 0x00,
        })
    }
}

struct Provider {
    store: Option<SimStore>,
    dashboard: DashboardAppRuntime<MemoryNor>,
    /// An update being received: how long it is to be, its SHA-256, and what has arrived.
    update: Option<(u32, [u8; 32], Vec<u8>)>,
    /// Once an update has been taken, the glasses call themselves this.
    version: std::string::String,
    /// The microphone stream: made the first time it is asked about.
    audio: Option<SimAudio>,
    /// The one-block storage test, once asked for.
    audio_test: Option<orange_bt::store_backup::audio::BlockTest>,
    /// The log on the pretend chip, and the page the phone is reading.
    audio_log: Option<(orange_bt::store_backup::audio::AudioLog, orange_bt::store_backup::audio::PageCache)>,
}

/// The start of the glasses that "recorded" what the stand-in holds from while the phone was
/// away, and what the phone's clock read when that start's clock read 0.
const SIM_STORED_BOOT: u32 = 0x0A11_D0E5;
const SIM_STORED_WALL0_S: u32 = 1_800_000_000;

/// The stand-in's microphone stream: sound that was "recorded" all at once, put through the
/// firmware's own gate, encoder and blocks, waiting in the firmware's own ring.
struct SimAudio {
    ring: orange_hal::mic_stream::Ring,
    want: bool,
    codec: u8,
    kbps: u8,
    /// The start of the glasses the blocks say they are from: another for each codec, as the
    /// sound made again is not the blocks the phone had.
    boot: u32,
    /// Whether the phone asked to be sent blocks unasked, and the sender that does it.
    push: bool,
    pusher: orange_hal::mic_stream::Pusher,
}

/// The codec and Opus rate the phone asked for before the stand-in's sound was made: ADPCM
/// unless it asks, as on the glasses.
static SIM_AUDIO_CODEC: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(1);
static SIM_AUDIO_KBPS: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(24);

const SIM_AUDIO_BOOT: u32 = 0x51A9_D1A0;
/// The glasses' clock at the first sample of the stand-in's sound.
const SIM_AUDIO_START_MS: u32 = 100_000;

/// The battery trials as the phone last set them (1 the slower clock allowed, 8 the radio may
/// sleep), and 0x80 once it has named either: only then does the status carry `"pw"`.
static SIM_POWER: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);
/// The pair the last microphone test named (0xFF none): its made-up clip then has two channels.
static SIM_MIC_PAIR: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0xFF);

impl SimAudio {
    /// The sound is `ORANGE_STANDIN_WAV` (16 kHz, one channel, 16 bits) if that is set, and
    /// otherwise a second of silence, two seconds of a 440 Hz tone and two more of silence. The
    /// tone is 1,000 high at the microphone, which the firmware's gain makes 8,000.
    /// Two seconds of silence are added after a file so that the last words come out of the gate.
    fn new() -> Self {
        let mut pcm: Vec<i16> = match std::env::var("ORANGE_STANDIN_WAV") {
            Ok(path) => {
                let bytes = std::fs::read(&path).expect("ORANGE_STANDIN_WAV can be read");
                let at = bytes.windows(4).position(|tag| tag == b"data").expect("a WAV file with a data part") + 8;
                bytes[at..].chunks_exact(2).map(|pair| i16::from_le_bytes([pair[0], pair[1]])).collect()
            }
            Err(_) => (0..5 * 16_000)
                .map(|k| {
                    if (16_000..48_000).contains(&k) {
                        (1000.0 * (2.0 * std::f64::consts::PI * 440.0 * k as f64 / 16_000.0).sin()) as i16
                    } else {
                        0
                    }
                })
                .collect(),
        };
        pcm.extend(std::iter::repeat_n(0i16, 2 * 16_000));
        let codec = SIM_AUDIO_CODEC.load(std::sync::atomic::Ordering::Relaxed);
        let kbps = SIM_AUDIO_KBPS.load(std::sync::atomic::Ordering::Relaxed);
        let boot = SIM_AUDIO_BOOT + (codec - 1) as u32;
        let (ring, _) =
            orange_desktop_sim::mic_reference::encode(&pcm, boot, SIM_AUDIO_START_MS, codec, kbps as u32);
        Self { ring, want: false, codec, kbps, boot, push: false, pusher: orange_hal::mic_stream::Pusher::new() }
    }

    /// The same sound as finished blocks under another start's number.
    fn blocks(boot: u32) -> Vec<[u8; orange_hal::mic_stream::BLOCK]> {
        use orange_hal::mic_stream::{BLOCK, FRAME, FRAME_MS, Pipeline, Ring};
        let pcm: Vec<i16> = (0..7 * 16_000)
            .map(|k| if (16_000..48_000).contains(&k) { (1000.0 * (2.0 * std::f64::consts::PI * 440.0 * k as f64 / 16_000.0).sin()) as i16 } else { 0 })
            .collect();
        let mut ring = Ring::new(Box::leak(vec![0u8; 96 * BLOCK].into_boxed_slice()), 0);
        let mut pipeline = Pipeline::new(boot);
        for (at, frame) in pcm.chunks_exact(FRAME).enumerate() {
            let mut frame: [i16; FRAME] = frame.try_into().unwrap();
            pipeline.push(&mut frame, SIM_AUDIO_START_MS + at as u32 * FRAME_MS, &mut ring);
        }
        pipeline.stop(&mut ring);
        (ring.tail()..ring.head())
            .map(|seq| {
                let mut block = [0u8; BLOCK];
                ring.read(seq, 0, &mut block);
                block
            })
            .collect()
    }
}

impl DiagProvider for Provider {
    fn os_version(&self) -> &str {
        &self.version
    }

    // As the glasses take an update, short of writing it: in order, whole, and matching its hash.
    fn fast_ota_begin(&mut self, size: u32, _crc32: u32, sha256: &[u8; 32], out: &mut String<160>) {
        if size > 0xBE000 {
            let _ = out.push_str("{\"ok\":0,\"err\":\"bad_size\",\"max\":778240}");
            return;
        }
        self.update = Some((size, *sha256, Vec::new()));
        let _ = out.push_str("{\"ok\":1,\"max\":778240,\"chunk\":200,\"win\":8}");
    }

    fn fast_ota_data(&mut self, offset: u32, data: &[u8], want_ack: bool, out: &mut String<128>) -> bool {
        use core::fmt::Write as _;
        let Some((size, _, got)) = self.update.as_mut() else {
            let _ = out.push_str("{\"ok\":0,\"err\":\"not_active\"}");
            return true;
        };
        let have = got.len() as u32;
        if offset == have && have + data.len() as u32 <= *size {
            got.extend_from_slice(data);
            let have = got.len() as u32;
            if want_ack || have == *size {
                let _ = write!(out, "{{\"ok\":1,\"next\":{have}}}");
                return true;
            }
            false
        } else if offset < have {
            if want_ack {
                let _ = write!(out, "{{\"ok\":1,\"next\":{have}}}");
            }
            want_ack
        } else {
            let _ = write!(out, "{{\"ok\":0,\"next\":{have}}}");
            true
        }
    }

    fn fast_ota_commit(&mut self, out: &mut String<160>) -> Option<(u32, u32)> {
        let Some((size, sha256, got)) = self.update.take() else {
            let _ = out.push_str("{\"ok\":0,\"err\":\"not_active\"}");
            return None;
        };
        if got.len() as u32 != size {
            let _ = out.push_str("{\"ok\":0,\"err\":\"incomplete\"}");
            return None;
        }
        let mut hasher = orange_bt::link_service::Sha256::new();
        hasher.update(&got);
        if hasher.finalize() != sha256 {
            let _ = out.push_str("{\"ok\":0,\"err\":\"sha256_mismatch\"}");
            return None;
        }
        self.version = "iOrange updated".into();
        let _ = out.push_str("{\"ok\":1,\"flashing\":1}");
        None
    }

    fn write_boot_status_json(&mut self, out: &mut String<384>) {
        let _ = out.push_str("{\"host\":1}");
    }

    fn read_ram_log_chunk(&mut self, from: u32, buf: &mut [u8]) -> (usize, bool) {
        // A made-up log of 3000 numbered lines of which, as on the glasses, only the last 16000
        // bytes are kept: a read from before them starts at the oldest byte kept.
        let log: Vec<u8> = (0..3000).flat_map(|line| format!("[BT] line {line:04}\n").into_bytes()).collect();
        let from = (from as usize).clamp(log.len() - 16000, log.len());
        let size = buf.len().min(log.len() - from);
        buf[..size].copy_from_slice(&log[from..from + size]);
        (size, from + size < log.len())
    }

    fn write_telemetry_json(&mut self, out: &mut String<384>) {
        let _ = out.push_str("{\"host\":1}");
    }

    fn dashboard_app(&mut self) -> Option<&mut dyn DashboardApp> {
        Some(&mut self.dashboard)
    }

    // The microphone stream: every block is there from the start, and it "captures" when told to.
    fn audio_control(&mut self, on: Option<bool>, json: &mut String<192>) -> bool {
        let audio = self.audio.get_or_insert_with(SimAudio::new);
        if let Some(on) = on {
            audio.want = on;
        }
        orange_hal::mic_stream::Status {
            want: audio.want,
            capturing: audio.want,
            why: "",
            boot: audio.boot,
            now_ms: SIM_AUDIO_START_MS + 60_000,
            tail: audio.ring.tail(),
            head: audio.ring.head(),
            lost: audio.ring.lost,
            overruns: 0,
            codec: audio.codec,
            kbps: audio.kbps,
            push: audio.push,
            reader: 70,
            encoder: 20,
        }
        .write(json);
        // As the glasses: how the switches stand, once the phone has named one.
        let power = SIM_POWER.load(std::sync::atomic::Ordering::Relaxed);
        if power & 0x80 != 0 && json.ends_with('}') {
            json.pop();
            let _ = json.push_str(&format!(",\"pw\":{}}}", power & 0x7F));
        }
        true
    }

    fn power_switches(&mut self, slow_clock: Option<bool>, radio_sleep: Option<bool>) {
        use std::sync::atomic::Ordering::Relaxed;
        let mut power = SIM_POWER.load(Relaxed);
        if let Some(on) = slow_clock {
            power = (power & !1) | on as u8 | 0x80;
        }
        if let Some(on) = radio_sleep {
            power = (power & !8) | (on as u8) << 3 | 0x80;
        }
        SIM_POWER.store(power, Relaxed);
    }

    fn audio_settings(&mut self, codec: Option<u32>, kbps: Option<u32>) {
        use std::sync::atomic::Ordering::Relaxed;
        if let Some(codec) = codec.filter(|codec| (1..=2).contains(codec)) {
            // A change of codec after the sound was made makes it again, as new blocks would be.
            if SIM_AUDIO_CODEC.swap(codec as u8, Relaxed) != codec as u8 {
                self.audio = None;
            }
        }
        if let Some(kbps) = kbps {
            SIM_AUDIO_KBPS.store(kbps.clamp(12, 32) as u8, Relaxed);
        }
    }

    fn audio_push(&mut self, push: Option<bool>, boot: Option<u32>, ack: Option<u32>) {
        let audio = self.audio.get_or_insert_with(SimAudio::new);
        if let Some(push) = push {
            if push != audio.push {
                audio.pusher.restart();
            }
            audio.push = push;
        }
        if let (Some(boot), Some(ack)) = (boot, ack) {
            if boot == audio.boot {
                audio.ring.ack(ack);
            }
        }
    }

    fn audio_read(
        &mut self,
        boot: u32,
        ack: u32,
        seq: u32,
        off: u32,
        json: &mut String<192>,
        data: &mut [u8; orange_bt::MIC_CLIP_CHUNK],
    ) -> Option<usize> {
        let audio = self.audio.get_or_insert_with(SimAudio::new);
        let capturing = audio.want;
        Some(orange_hal::mic_stream::answer_read(
            &mut audio.ring,
            audio.boot,
            capturing,
            (boot, ack, seq, off),
            json,
            data,
        ))
    }

    // A microphone test is "recorded" at once.
    fn mic_test_pair(&mut self, pair: Option<u32>) {
        SIM_MIC_PAIR.store(pair.map_or(0xFF, |pair| pair.min(0xFE) as u8), std::sync::atomic::Ordering::Relaxed);
    }

    fn mic_test_request(&mut self, json: &mut String<192>) -> bool {
        if matches!(SIM_MIC_PAIR.load(std::sync::atomic::Ordering::Relaxed), 5..=0xFE) {
            let _ = json.push_str("{\"ok\":0,\"err\":\"pair\"}");
            return true;
        }
        let _ = json.push_str("{\"ok\":1,\"ms\":0}");
        true
    }

    // A made-up microphone test clip, one second at 16 kHz: sample k is (k * 37) % 2001 - 1000.
    // The glasses take one clip a test; a second is asked for in vain.
    fn mic_clip_request(
        &mut self,
        from: u32,
        which: u32,
        json: &mut String<192>,
        data: &mut [u8; orange_bt::MIC_CLIP_CHUNK],
    ) -> Option<usize> {
        if which > 0 {
            let _ = json.push_str("{\"ok\":0,\"err\":\"none\"}");
            return Some(0);
        }
        let sign = if which == 0 { 1 } else { -1 };
        let wave = |k: i32| (sign * ((k * 37).rem_euclid(2001) - 1000)) as i16;
        // With a pair: the two channels' samples in turn. The second is the first three samples
        // later at half the size (pair 0: the same again).
        let pair = Some(SIM_MIC_PAIR.load(std::sync::atomic::Ordering::Relaxed)).filter(|pair| *pair < 5);
        let clip: Vec<u8> = (0..16000i32)
            .flat_map(|k| match pair {
                None => wave(k).to_le_bytes().to_vec(),
                Some(0) => [wave(k).to_le_bytes(), wave(k).to_le_bytes()].concat(),
                Some(_) => [wave(k).to_le_bytes(), (wave(k - 3) / 2).to_le_bytes()].concat(),
            })
            .collect();
        let mut crc = 0xFFFF_FFFFu32;
        for byte in &clip {
            crc ^= *byte as u32;
            for _ in 0..8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (crc & 1).wrapping_neg());
            }
        }
        let from = (from as usize).min(clip.len());
        let size = data.len().min(clip.len() - from);
        data[..size].copy_from_slice(&clip[from..from + size]);
        let _ = json.push_str(&format!(
            "{{\"ok\":1,\"from\":{},\"size\":{},\"total\":{},\"rate\":{},\"mrate\":{}000,\"crc\":{},\"how\":1,\"clip\":{}{}}}",
            from,
            size,
            clip.len(),
            if pair.is_some() { 32000 } else { 16000 },
            if pair.is_some() { 32000 } else { 16000 },
            !crc,
            which,
            match pair {
                Some(pair) => format!(",\"pair\":{}", pair),
                None => format!(",\"clips\":1,\"pin\":\"{}\"", if which == 0 { "found" } else { "high" }),
            }
        ));
        Some(size)
    }

    // The same code the glasses answer with, over pretend chips.
    fn store_request(
        &mut self,
        kind: u32,
        meta: &[u8],
        json: &mut String<192>,
        data: &mut [u8; orange_bt::store_backup::CHUNK],
    ) -> Option<usize> {
        if kind >= 24 {
            return Some(self.audio_request(kind, meta, json, data));
        }
        let store = self.store.as_ref()?;
        let identity = orange_bt::store_backup::Identity {
            firmware: &self.version,
            nor_id: [0xC8, 0x63, 0x17],
            nor_second_id: Some([0xC8, 0x63, 0x17]),
            nor_layout: "venus-ota6-1.0.8.13",
            nand_id: [0xC8, 0x81, 0xC8],
            address: [0x02, 0x00, 0x00, 0x00, 0x00, 0x01],
            address_from_factory: true,
            psram_free: 3 << 20,
            font_bytes: 18 << 20,
            uptime_ms: 90_000,
            battery_pct: 80,
        };
        Some(orange_bt::store_backup::handle(store, &identity, kind, meta, json, data))
    }
}

/// The pretend NAND chip as the audio store writes it: programming clears bits, erasing sets them.
impl orange_bt::store_backup::audio::AudioChip for SimStore {
    fn erase(&mut self, block: u16) -> Result<(), orange_bt::store_backup::audio::ChipFault> {
        assert!((467..=1003).contains(&block), "erase outside the audio store's blocks: {block}");
        for page in 0..64 {
            self.pages.remove(&(block as u32 * 64 + page));
        }
        Ok(())
    }

    fn program(&mut self, page: u32, data: &[u8; 2048]) -> Result<(), orange_bt::store_backup::audio::ChipFault> {
        assert!((467 * 64..1004 * 64).contains(&page), "program outside the audio store's blocks: {page}");
        let cell = self.pages.entry(page).or_insert_with(|| (0, vec![0xFF; 2176]));
        for (old, new) in cell.1.iter_mut().zip(data) {
            *old &= *new;
        }
        Ok(())
    }

    fn read(&mut self, page: u32, col: u16, out: &mut [u8]) -> Result<bool, orange_bt::store_backup::audio::ChipFault> {
        match self.pages.get(&page) {
            Some((0xFF, _)) => return Err(orange_bt::store_backup::audio::ChipFault::Uncorrectable),
            Some((_, bytes)) => out.copy_from_slice(&bytes[col as usize..col as usize + out.len()]),
            None => out.fill(0xFF),
        }
        Ok(false)
    }
}

impl Provider {
    /// The storage test, status, forget, keep and read (kinds 24..=28), with the firmware's own
    /// logic on the pretend chip.
    fn audio_request(&mut self, kind: u32, meta: &[u8], json: &mut String<192>, data: &mut [u8; orange_bt::store_backup::CHUNK]) -> usize {
        use core::fmt::Write;
        use orange_bt::store_backup::audio::{self, AudioLog, BlockTest, PageCache, TestPhase};
        let Some(store) = self.store.as_mut() else {
            let _ = write!(json, "{{\"ok\":1,\"done\":1,\"pass\":0,\"why\":\"the storage chip is locked or did not answer\",\"block\":0}}");
            return 0;
        };
        let get = |key: &str| orange_bt::store_backup::json_u32(meta, key);
        let ring: Vec<u16> = (467..=1003).collect();
        let passed = self.audio_test.as_ref().is_some_and(|test| test.phase() == TestPhase::Passed);
        let (log, cache) = self.audio_log.get_or_insert_with(|| {
            let mut log = AudioLog::new(&ring);
            log.scan(store);
            (log, PageCache::new())
        });
        let _ = match kind {
            24 => {
                let test = self.audio_test.get_or_insert_with(|| BlockTest::new(&ring));
                let mut clock = 0u64;
                match test.step(store, &mut || {
                    clock += 400;
                    clock
                }) {
                    TestPhase::Passed => write!(json, "{{\"ok\":1,\"done\":1,\"pass\":1,\"block\":{},\"eraseUs\":{},\"programUs\":{},\"fixed\":0}}", test.block(), test.erase_us, test.program_us),
                    TestPhase::Failed(why, page) => write!(json, "{{\"ok\":1,\"done\":1,\"pass\":0,\"why\":\"{}\",\"block\":{},\"page\":{}}}", why, test.block(), page),
                    phase => write!(json, "{{\"ok\":1,\"done\":0,\"phase\":\"{}\",\"block\":{},\"page\":{}}}", phase.name(), test.block(), test.page()),
                }
            }
            25 => {
                let counts = log.counts();
                write!(json, "{{\"ok\":1,\"chip\":1,\"tested\":{},\"blocks\":{},\"used\":{},\"bad\":0,\"written\":{},\"lost\":0,\"erases\":{},\"fixed\":0,\"first\":{},\"end\":{}}}",
                    (log.kept() || passed) as u8, counts.blocks, counts.used, counts.written, counts.erases, log.oldest().unwrap_or(log.end()), log.end())
            }
            26 => {
                cache.clear();
                let done = !log.kept() || log.counts().used == 0 || log.forget(store).unwrap_or(false);
                write!(json, "{{\"ok\":1,\"done\":{}}}", done as u8)
            }
            27 => {
                let (mut done, mut why) = (true, "");
                match get("set") {
                    Some(1) if log.kept() => {}
                    Some(1) if !passed => why = "the storage test has not passed since the glasses were switched on",
                    Some(1) => {
                        // The takeover: stock's two root blocks go, the mark comes.
                        for page in 465 * 64..467 * 64 {
                            store.pages.remove(&page);
                        }
                        // What an earlier start of the glasses recorded while the phone was away:
                        // the stand-in's sound again, under another start's number, with the
                        // phone's clock set 200 s into that start.
                        log.set_wall(200_000, SIM_STORED_WALL0_S + 200, 0);
                        log.mark(store).expect("the mark");
                        let blocks = SimAudio::blocks(SIM_STORED_BOOT);
                        for block in &blocks {
                            log.append(store, block).expect("room for the stand-in's stored sound");
                        }
                    }
                    Some(_) => {
                        cache.clear();
                        done = !log.kept() || log.unmark(store);
                    }
                    None => {}
                }
                if why.is_empty() {
                    write!(json, "{{\"ok\":1,\"keep\":{},\"done\":{},\"tested\":{},\"chip\":1}}", log.kept() as u8, done as u8, (passed || log.kept()) as u8)
                } else {
                    write!(json, "{{\"ok\":1,\"keep\":{},\"done\":1,\"why\":\"{}\"}}", log.kept() as u8, why)
                }
            }
            28 => {
                if let Some(below) = get("ack") {
                    cache.clear();
                    log.acknowledge(store, below);
                }
                if let Some(wall) = get("ws") {
                    log.set_wall(300_000, wall, get("wm").unwrap_or(0) as u16);
                }
                return audio::answer_read(log, store, cache, get("c").unwrap_or(0), get("off").unwrap_or(0), json, data);
            }
            _ => write!(json, "{{\"ok\":0,\"err\":\"unsupported\"}}"),
        };
        0
    }
}

fn unhex(text: &str) -> Option<Vec<u8>> {
    let text = text.trim();
    if text.len() % 2 != 0 {
        return None;
    }
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(text.get(i..i + 2)?, 16).ok()).collect()
}

fn hex(bytes: &[u8]) -> std::string::String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Send what the shell wants sent to the phone, as `send_ble_outbound` does on the device.
fn send_outbound(shell: &mut OrangeShell, link: &mut LinkService, out: &mut impl Write) {
    for outbound in shell.drain_outbound().iter() {
        let mut body = [0u8; 128];
        let (business, encoded) = match outbound {
            ShellOutbound::SyncSettings(sync) => (
                Business::System,
                SystemMessage::SettingsSync(*sync).encode(&mut body).ok(),
            ),
            ShellOutbound::SendDashboardAction(action) => (
                Business::AppUpdate,
                orange_bt::dashboard_wire::encode_action(
                    action.kind.wire_name(),
                    action.index,
                    action.rev,
                    action.arg,
                    &mut body,
                )
                .ok(),
            ),
            _ => continue,
        };
        let Some(len) = encoded else { continue };
        let mut frame = [0u8; MAX_LINK_REPLY_BYTES];
        let sequence = link.next_sequence();
        if let Ok(n) = rnlink::encode_data_frame(sequence, business, false, &body[..len], &mut frame) {
            writeln!(out, "N {}", hex(&frame[..n])).unwrap();
        }
    }
}

fn main() {
    let mac_arg = std::env::args().nth(1).unwrap_or_else(|| "020000000001".into());
    let mac: [u8; 6] = unhex(&mac_arg).and_then(|v| v.try_into().ok()).expect("MAC: 12 hex digits");

    let mut link = LinkService::new("iOrange", mac);
    let mut decoder: FrameDecoder<1024> = FrameDecoder::new();
    let mut provider = Provider {
        store: SimStore::load(),
        audio_test: None,
        audio_log: None,
        dashboard: DashboardAppRuntime::new(MemoryNor(vec![0xFF; APP_STORE_SIZE])),
        update: None,
        version: "iOrange 0.1.0".into(),
        audio: None,
    };
    let mut apps = OrangeAppSet::new();
    let mut shell = OrangeShell::new_active(&mut apps);
    let _ = shell.drain_outbound();
    // How long the glasses have been running: it moves only when `T` says time passes.
    let mut uptime_ms = 0u32;

    // link speed: when this stand-in started.
    let started = std::time::Instant::now();
    let stdin = io::stdin();
    let mut out = io::stdout().lock();
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let (command, rest) = line.split_at(line.len().min(1));
        match command {
            "W" => {
                let Some(bytes) = unhex(rest) else {
                    writeln!(out, "E bad hex").unwrap();
                    continue;
                };
                if decoder.push(&bytes).is_err() {
                    decoder.reset();
                    writeln!(out, "E rx overflow").unwrap();
                }
                loop {
                    let mut payload = [0u8; 512];
                    let mut ack = [0u8; 16];
                    let mut reply = [0u8; MAX_LINK_REPLY_BYTES];
                    // link speed: the test reads a real clock, and a link like a good real one.
                    link.speed.set_now(started.elapsed().as_millis() as u64);
                    *link.speed.facts_mut() = orange_bt::link_speed::LinkFacts {
                        mtu: 247, interval: 12, latency: 0, timeout: 600,
                        tx_octets: 251, tx_time: 2120, rx_octets: 251, rx_time: 2120,
                        tx_phy: 2, rx_phy: 2, credits: 8,
                    };
                    let outcome = match decoder.next_frame(&mut payload) {
                        Ok(Some(frame)) => link.handle_frame(&frame, 247, &mut provider, &mut ack, &mut reply),
                        Ok(None) => break,
                        Err(rnlink::RnLinkError::BufferTooSmall) => {
                            writeln!(out, "E dropped oversized frame").unwrap();
                            continue;
                        }
                        Err(_) => continue,
                    };
                    if outcome.ack_len > 0 {
                        writeln!(out, "N {}", hex(&ack[..outcome.ack_len])).unwrap();
                    }
                    if outcome.reply_len > 0 {
                        writeln!(out, "N {}", hex(&reply[..outcome.reply_len])).unwrap();
                    }
                    // link speed: a running test sends its pieces behind the answer, as the
                    // Bluetooth task does on the glasses. Here they go 64 to a write from the
                    // phone and then wait for the next, so that a long test can be stopped.
                    for _ in 0..64 {
                        link.speed.set_now(started.elapsed().as_millis() as u64);
                        let len = link.next_speed_frame(247, &mut reply);
                        if len == 0 {
                            break;
                        }
                        writeln!(out, "N {}", hex(&reply[..len])).unwrap();
                    }
                    match outcome.event {
                        Some(BleAppEvent::DashboardSync { field, index, count, rev, value }) => {
                            orange_app_dashboard::update(field, index, count, rev, value.as_slice());
                        }
                        Some(BleAppEvent::AppMessage { business: Business::System, payload }) => {
                            if let Ok(message) = SystemMessage::decode(payload.as_slice()) {
                                shell.on_system_message(message, &mut apps);
                            }
                        }
                        _ => {}
                    }
                    send_outbound(&mut shell, &mut link, &mut out);
                    // Blocks a phone asked to be sent go behind the answer, as the listening
                    // task queues them on the glasses: here at most 64 pieces to a write.
                    if let Some(audio) = provider.audio.as_mut().filter(|audio| audio.push) {
                        let mut piece = [0u8; 234];
                        for _ in 0..64 {
                            let len = audio.pusher.piece(&audio.ring, &mut piece);
                            if len == 0 {
                                break;
                            }
                            audio.pusher.sent(&audio.ring, len);
                            let business = Business::Other(orange_hal::mic_stream::PUSH_BUSINESS);
                            let sequence = link.next_sequence();
                            if let Ok(n) = rnlink::encode_data_frame(sequence, business, false, &piece[..len], &mut reply) {
                                writeln!(out, "N {}", hex(&reply[..n])).unwrap();
                            }
                        }
                    }
                }
            }
            "I" => {
                let inputs: &[ShellInput] = match rest.trim() {
                    // On the home screen the dashboard is one step back from the clock.
                    "open" => &[ShellInput::CrownRotate(2), ShellInput::CrownShortPress],
                    "up" => &[ShellInput::CrownRotate(-1)],
                    "down" => &[ShellInput::CrownRotate(1)],
                    "press" => &[ShellInput::CrownShortPress],
                    "tap" => &[ShellInput::TempleTap],
                    _ => {
                        writeln!(out, "E unknown input").unwrap();
                        &[]
                    }
                };
                for input in inputs {
                    shell.handle_input(*input, &mut apps);
                    shell.tick(0.05, &mut apps);
                }
                send_outbound(&mut shell, &mut link, &mut out);
            }
            "T" => {
                let mut left = rest.trim().parse::<u32>().unwrap_or(0);
                while left > 0 {
                    let step = left.min(50);
                    uptime_ms = uptime_ms.wrapping_add(step);
                    // As the firmware's sensors task does: a timer that has run out gets a banner.
                    orange_app_dashboard::uptime(uptime_ms);
                    while let Some(label) = orange_app_dashboard::timer_rings() {
                        shell.on_notify_message(orange_protocol::notify::NotifyMessage::Toast(orange_protocol::notify::NotificationToast {
                            id: orange_app_sdk::OWN_TOAST_ID,
                            app: orange_protocol::notify::NotifyAppKind::Calendar,
                            ttl_ms: 10_000,
                            sender: "Timer done".try_into().unwrap(),
                            preview: label.as_str().try_into().unwrap(),
                            icon_16x16: None,
                        }));
                    }
                    shell.tick(step as f32 / 1000.0, &mut apps);
                    left -= step;
                }
                send_outbound(&mut shell, &mut link, &mut out);
            }
            "C" => {
                shell.system_mut().ble_connected = rest.trim() == "1";
            }
            "S" => {
                let app = shell.active_app();
                let dashboard = apps.dashboard();
                let screen = dashboard.compose(shell.system(), &|text: &str| text.chars().count() as f32 * 8.0);
                let mut text = format!("{:?} {:?}", app, dashboard.view());
                // While a route is running the resting dashboard is the driving screen.
                let board = orange_app_dashboard::board();
                if !board.nav().is_empty() {
                    text.push_str(&format!(
                        " Driving roads={} route={} pose={:?} | {}",
                        board.roads().len(),
                        board.route().len(),
                        board.pose().map(|pose| (pose.at, pose.cos, pose.sin)),
                        board.nav().replace('\u{1f}', " | "),
                    ));
                }
                if board.wants_notifications() {
                    text.push_str(&format!(
                        " notify={} teams={:?} other={:?}",
                        board.notify_count(),
                        board.notify_name("COM.MICROSOFT.SKYPE.TEAMS"),
                        board.notify_name("com.example.unlisted"),
                    ));
                }
                if !board.text(orange_app_dashboard::FIELD_AGENDA).unwrap_or("").is_empty() {
                    let home = orange_app_dashboard::home::home(board, shell.system());
                    text.push_str(&format!(
                        " home={}|{}|{}|{}|{}|{}|{}",
                        home.label,
                        home.title,
                        home.sub,
                        home.rain.map(|rain| rain.words).unwrap_or_default(),
                        home.sunset,
                        home.place,
                        home.rows.iter().map(|row| format!("{} ({})", row.text, row.when)).collect::<Vec<_>>().join("; "),
                    ));
                }
                // A timer counting down, and the banner of one that has run out.
                if !screen.timer.is_empty() {
                    text.push_str(&format!(" timer={}", screen.timer));
                }
                if let Some(toast) = shell.toast().active_toast().filter(|_| shell.toast().is_presenting()) {
                    text.push_str(&format!(" banner={}|{}", toast.sender, toast.preview));
                }
                text.push_str(&format!("\n{}\n", screen.header));
                for line in &screen.lines {
                    text.push_str(&line.text);
                    text.push('\n');
                }
                text.push_str(&screen.footer);
                writeln!(out, "S {}", hex(text.as_bytes())).unwrap();
            }
            "P" => {
                let mut info = [0u8; 20];
                info[..6].copy_from_slice(&mac);
                writeln!(out, "P {}", hex(&info)).unwrap();
            }
            "F" => {
                let value = rest.trim().parse().ok().and_then(orange_app_dashboard::feed_value).unwrap_or("");
                writeln!(out, "F {}", hex(value.as_bytes())).unwrap();
            }
            "B" => {
                link.reset_session();
                decoder.reset();
                provider.dashboard = DashboardAppRuntime::new(provider.dashboard.into_flash());
            }
            _ => writeln!(out, "E unknown command").unwrap(),
        }
        writeln!(out, ".").unwrap();
        out.flush().unwrap();
    }
}
