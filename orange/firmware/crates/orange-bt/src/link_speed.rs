//! What the Bluetooth link is running at, and a test of how fast it carries bytes each way
//! (`0xF3` kind 40).
//!
//! The phone asks `{"down":N}` and the glasses answer, then send N bytes of a fixed pattern as
//! fast as the radio takes them, one notification a piece, and last a `{"done":1}` with how long
//! it took by their own clock. For the other way the phone says `{"up":1}`, sends pieces
//! `{"o":offset}` that are counted and not answered, and asks `{"end":1}` for the count.
//! Every answer carries the link's facts, so one test says both how fast and why.

use core::fmt::Write;

use heapless::String;

use crate::link_service::extract_json_u32;

/// The `0xF3` kind of the link speed test.
pub const LINK_SPEED_KIND: u32 = 40;
/// The most the glasses send in one test.
pub const MAX_DOWN_BYTES: u32 = 4 * 1024 * 1024;
/// The most pattern bytes in one piece.
pub const MAX_PIECE: usize = 212;
/// Bytes of a piece's frame that are not pattern: the RNLink frame, the envelope and `{"o":N}`.
const PIECE_OVERHEAD: usize = 32;
/// How many questions about storage the phone may have in the air at once, now that answers
/// leave faster than they are asked for. Firmware that does not say gets eight.
pub const STORAGE_WINDOW: u32 = 12;

/// Byte `at` of the pattern both sides know.
#[inline]
pub const fn pattern(at: u32) -> u8 {
    (at as u8) ^ ((at >> 8) as u8).wrapping_mul(7)
}

/// What the connection is running at, as the controller reported it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LinkFacts {
    /// ATT MTU.
    pub mtu: u16,
    /// Connection interval in units of 1.25 ms; 0 when not known.
    pub interval: u16,
    /// Connection events the glasses may skip.
    pub latency: u16,
    /// Supervision timeout in units of 10 ms.
    pub timeout: u16,
    /// Most bytes in one radio packet the glasses send, and how long it may take, microseconds.
    pub tx_octets: u16,
    pub tx_time: u16,
    /// The same for packets the glasses receive.
    pub rx_octets: u16,
    pub rx_time: u16,
    /// Radio speed each way: 1 = 1M, 2 = 2M, 3 = coded; 0 when the controller has not said.
    pub tx_phy: u8,
    pub rx_phy: u8,
    /// How many packets the controller holds for sending.
    pub credits: u16,
}

impl LinkFacts {
    /// What a connection starts with before anything is agreed.
    pub const fn at_connect() -> Self {
        Self {
            mtu: 23,
            interval: 0,
            latency: 0,
            timeout: 0,
            tx_octets: 27,
            tx_time: 328,
            rx_octets: 27,
            rx_time: 328,
            tx_phy: 0,
            rx_phy: 0,
            credits: 0,
        }
    }

    /// The facts as JSON members, with a leading comma: `,"mtu":247,"int":24,...`.
    pub fn write_members<const N: usize>(&self, out: &mut String<N>) {
        let _ = write!(
            out,
            ",\"mtu\":{},\"int\":{},\"lat\":{},\"to\":{},\"txo\":{},\"txt\":{},\"rxo\":{},\"rxt\":{},\"phy\":{},\"rphy\":{},\"pkts\":{}",
            self.mtu,
            self.interval,
            self.latency,
            self.timeout,
            self.tx_octets,
            self.tx_time,
            self.rx_octets,
            self.rx_time,
            self.tx_phy,
            self.rx_phy,
            self.credits
        );
    }
}

/// The name of a radio speed for the log.
pub const fn phy_name(phy: u8) -> &'static str {
    match phy {
        1 => "1M",
        2 => "2M",
        3 => "coded",
        _ => "?",
    }
}

/// The link's facts and the state of a speed test.
pub struct LinkSpeed {
    facts: LinkFacts,
    now_ms: u64,
    down_total: u32,
    down_sent: u32,
    down_started_ms: u64,
    /// The `{"done":1}` that ends a run is still to be sent.
    down_closing: bool,
    up_bytes: u32,
    up_first_ms: u64,
    up_last_ms: u64,
    /// A test asked for the link to be made fast. Reading it clears it.
    wants_fast: bool,
}

impl Default for LinkSpeed {
    fn default() -> Self {
        Self::new()
    }
}

impl LinkSpeed {
    pub const fn new() -> Self {
        Self {
            facts: LinkFacts::at_connect(),
            now_ms: 0,
            down_total: 0,
            down_sent: 0,
            down_started_ms: 0,
            down_closing: false,
            up_bytes: 0,
            up_first_ms: 0,
            up_last_ms: 0,
            wants_fast: false,
        }
    }

    /// A new connection: nothing agreed, no test running.
    pub fn reset(&mut self) {
        let now = self.now_ms;
        *self = Self::new();
        self.now_ms = now;
    }

    pub const fn facts(&self) -> &LinkFacts {
        &self.facts
    }

    pub fn facts_mut(&mut self) -> &mut LinkFacts {
        &mut self.facts
    }

    /// Tell the test what time it is, in milliseconds since the glasses started.
    pub fn set_now(&mut self, now_ms: u64) {
        self.now_ms = now_ms;
    }

    /// A long transfer is under way (a backup, an update): the link should be fast.
    pub fn busy(&mut self) {
        self.wants_fast = true;
    }

    /// Whether a test or a long transfer has asked for the fast connection interval since this
    /// was last read.
    pub fn take_wants_fast(&mut self) -> bool {
        core::mem::take(&mut self.wants_fast)
    }

    /// Whether the fast interval has been asked for and not yet read.
    pub const fn wants_fast(&self) -> bool {
        self.wants_fast
    }

    /// Whether pattern bytes or their closing message are waiting to be sent.
    pub const fn down_pending(&self) -> bool {
        self.down_sent < self.down_total || self.down_closing
    }

    /// How many pattern bytes go in one piece at this MTU, so a piece is one notification.
    pub const fn piece(mtu: u16) -> usize {
        let room = (mtu as usize).saturating_sub(3 + PIECE_OVERHEAD);
        if room < 20 {
            20
        } else if room > MAX_PIECE {
            MAX_PIECE
        } else {
            room
        }
    }

    /// Answer a request. Returns whether `json` is to be sent back (pieces going up are not
    /// answered).
    pub fn request(&mut self, meta: &[u8], binary: &[u8], mtu: u16, json: &mut String<256>) -> bool {
        self.facts.mtu = mtu;
        if let Some(wanted) = extract_json_u32(meta, "down") {
            let total = wanted.min(MAX_DOWN_BYTES);
            self.down_total = total;
            self.down_sent = 0;
            self.down_started_ms = self.now_ms;
            self.down_closing = total > 0;
            self.wants_fast = true;
            let _ = write!(json, "{{\"ok\":1,\"down\":{},\"piece\":{}", total, Self::piece(mtu));
            self.facts.write_members(json);
            let _ = json.push('}');
            return true;
        }
        if extract_json_u32(meta, "up").is_some() {
            self.up_bytes = 0;
            self.up_first_ms = 0;
            self.up_last_ms = 0;
            self.wants_fast = true;
            let _ = json.push_str("{\"ok\":1,\"up\":0");
            self.facts.write_members(json);
            let _ = json.push('}');
            return true;
        }
        if extract_json_u32(meta, "end").is_some() {
            let _ = write!(
                json,
                "{{\"ok\":1,\"got\":{},\"ms\":{}",
                self.up_bytes,
                self.up_last_ms.saturating_sub(self.up_first_ms)
            );
            self.facts.write_members(json);
            let _ = json.push('}');
            return true;
        }
        if !binary.is_empty() {
            if self.up_bytes == 0 {
                self.up_first_ms = self.now_ms;
            }
            self.up_last_ms = self.now_ms;
            self.up_bytes = self.up_bytes.saturating_add(binary.len() as u32);
            return false;
        }
        // Nothing asked for: just the facts.
        let _ = json.push_str("{\"ok\":1");
        self.facts.write_members(json);
        let _ = json.push('}');
        true
    }

    /// The next piece of a running test: its JSON part, and pattern bytes written to `data`.
    /// `None` when there is nothing to send.
    pub fn next_piece(&mut self, mtu: u16, json: &mut String<256>, data: &mut [u8; MAX_PIECE]) -> Option<usize> {
        if self.down_sent < self.down_total {
            let size = Self::piece(mtu).min((self.down_total - self.down_sent) as usize);
            for (i, byte) in data[..size].iter_mut().enumerate() {
                *byte = pattern(self.down_sent + i as u32);
            }
            let _ = write!(json, "{{\"o\":{}}}", self.down_sent);
            self.down_sent += size as u32;
            return Some(size);
        }
        if self.down_closing {
            self.down_closing = false;
            self.facts.mtu = mtu;
            let _ = write!(
                json,
                "{{\"done\":1,\"n\":{},\"ms\":{}",
                self.down_total,
                self.now_ms.saturating_sub(self.down_started_ms)
            );
            self.facts.write_members(json);
            let _ = json.push('}');
            self.down_total = 0;
            self.down_sent = 0;
            return Some(0);
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_test_down_sends_every_byte_once_and_then_says_how_long_it_took() {
        let mut speed = LinkSpeed::new();
        speed.set_now(1_000);
        let mut json = String::<256>::new();
        assert!(speed.request(b"{\"down\":1000}", &[], 247, &mut json));
        assert!(json.starts_with("{\"ok\":1,\"down\":1000,\"piece\":212,\"mtu\":247,"), "{json}");
        assert!(speed.take_wants_fast());
        assert!(!speed.take_wants_fast());

        let mut got = std::vec::Vec::new();
        let mut data = [0u8; MAX_PIECE];
        loop {
            assert!(speed.down_pending());
            json.clear();
            speed.set_now(1_250);
            let size = speed.next_piece(247, &mut json, &mut data).expect("a piece");
            if size == 0 {
                break;
            }
            assert_eq!(extract_json_u32(json.as_bytes(), "o"), Some(got.len() as u32));
            got.extend_from_slice(&data[..size]);
        }
        assert_eq!(got.len(), 1000);
        assert!(got.iter().enumerate().all(|(i, b)| *b == pattern(i as u32)));
        assert!(json.starts_with("{\"done\":1,\"n\":1000,\"ms\":250,"), "{json}");
        assert!(!speed.down_pending());
        json.clear();
        assert_eq!(speed.next_piece(247, &mut json, &mut data), None);
    }

    #[test]
    fn a_test_up_counts_what_arrives_and_never_answers_a_piece() {
        let mut speed = LinkSpeed::new();
        let mut json = String::<256>::new();
        speed.set_now(10);
        assert!(speed.request(b"{\"up\":1}", &[], 247, &mut json));
        json.clear();
        speed.set_now(20);
        assert!(!speed.request(b"{\"o\":0}", &[0u8; 200], 247, &mut json));
        speed.set_now(70);
        assert!(!speed.request(b"{\"o\":200}", &[0u8; 100], 247, &mut json));
        assert!(json.is_empty());
        assert!(speed.request(b"{\"end\":1}", &[], 247, &mut json));
        assert!(json.starts_with("{\"ok\":1,\"got\":300,\"ms\":50,"), "{json}");
    }

    #[test]
    fn a_piece_fits_one_notification_and_the_most_is_capped() {
        assert_eq!(LinkSpeed::piece(247), 212);
        assert_eq!(LinkSpeed::piece(185), 150);
        assert_eq!(LinkSpeed::piece(23), 20);
        let mut speed = LinkSpeed::new();
        let mut json = String::<256>::new();
        assert!(speed.request(b"{\"down\":999999999}", &[], 247, &mut json));
        assert_eq!(extract_json_u32(json.as_bytes(), "down"), Some(MAX_DOWN_BYTES));
        // The longest answer still fits.
        assert!(json.len() < 250, "{}", json.len());
    }
}
