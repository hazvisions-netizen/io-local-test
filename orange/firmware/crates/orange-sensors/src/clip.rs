//! What the charging cable asks and what it is told.
//!
//! The cable (the stock firmware calls it the charging clip) takes its power away for a moment
//! and, over the same contacts, asks the glasses what to supply. Stock answers with a voltage, a
//! current and how long to wait before asking again; a cable that gets no answer asks again about
//! every 27 seconds and the batteries gain next to nothing. Read out of Strix OS 1.0.8.22
//! (`TypeCToChargingClip.c` and its charger-box service).
//!
//! A frame is `AA 55`, a command, then data: 33 bytes in all (53 for command 5), the last being
//! a check on the ones before it. The cable's frames end in a CRC-8 (polynomial 7); the answer
//! stock sends ends in a plain sum.

/// Length of the frames used here.
pub const FRAME_LEN: usize = 33;
/// The cable's question, and the command of the answer.
pub const ASK: u8 = 0xA0;

const LONG_FRAME_LEN: usize = 53;
const LONG_COMMAND: u8 = 5;
/// The current stock always asks for, in milliamps.
const CURRENT_MA: u16 = 1000;

/// The sum that ends the answer.
pub fn checksum(bytes: &[u8]) -> u8 {
    bytes.iter().fold(0u8, |sum, b| sum.wrapping_add(*b))
}

/// The CRC-8 (polynomial 7, starting from 0) that ends the cable's frames.
pub fn crc8(bytes: &[u8]) -> u8 {
    let mut crc = 0u8;
    for byte in bytes {
        crc ^= *byte;
        for _ in 0..8 {
            crc = if crc & 0x80 != 0 { (crc << 1) ^ 0x07 } else { crc << 1 };
        }
    }
    crc
}

/// What the cable said about itself in its question.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Asked {
    pub command: u8,
    pub hw_id: u8,
    pub min_mv: u16,
    pub max_mv: u16,
    pub min_ma: u16,
    pub max_ma: u16,
    /// Whether the frame's last byte matched either check. The glasses answer either way: the
    /// answer only says what the batteries need.
    pub checked: bool,
    /// The frame's last byte.
    pub check: u8,
}

/// The first whole frame in what has been received, if there is one yet.
pub fn find_frame(received: &[u8]) -> Option<Asked> {
    let mut at = 0;
    while at + 3 <= received.len() {
        if received[at] != 0xAA || received[at + 1] != 0x55 {
            at += 1;
            continue;
        }
        let command = received[at + 2];
        let len = if command == LONG_COMMAND { LONG_FRAME_LEN } else { FRAME_LEN };
        let Some(frame) = received.get(at..at + len) else {
            return None;
        };
        let check = frame[len - 1];
        let checked = crc8(&frame[..len - 1]) == check || checksum(&frame[..len - 1]) == check;
        let word = |i: usize| u16::from_le_bytes([frame[i], frame[i + 1]]);
        return Some(Asked {
            command,
            hw_id: frame[4],
            min_mv: word(5),
            max_mv: word(7),
            min_ma: word(9),
            max_ma: word(11),
            checked,
            check,
        });
    }
    None
}

/// The voltage to ask for and the seconds until the cable should ask again, from the lower of
/// the two batteries' voltages (`None` when neither could be read). Stock's rule: 750 mV above
/// the battery, between 4100 and 5000; ask again in 60 seconds once at 5000, in 5 seconds for a
/// battery at or under 3799 mV, otherwise in 30.
pub fn answer_for(lowest_battery_mv: Option<u16>) -> (u16, u16) {
    let Some(low) = lowest_battery_mv else {
        return (4500, 5);
    };
    let mv = low.saturating_add(750).clamp(4100, 5000);
    let wait_s = if mv >= 5000 {
        60
    } else if low <= 3799 {
        5
    } else {
        30
    };
    (mv, wait_s)
}

/// The answer frame.
pub fn answer(mv: u16, wait_s: u16) -> [u8; FRAME_LEN] {
    let mut frame = [0u8; FRAME_LEN];
    frame[..4].copy_from_slice(&[0xAA, 0x55, ASK, 0x01]);
    frame[4..6].copy_from_slice(&mv.to_le_bytes());
    frame[6..8].copy_from_slice(&CURRENT_MA.to_le_bytes());
    frame[8..10].copy_from_slice(&wait_s.to_le_bytes());
    frame[10..12].copy_from_slice(&1u16.to_le_bytes());
    frame[12] = 0x01;
    frame[13] = 0x00;
    frame[14] = 0x10;
    frame[FRAME_LEN - 1] = checksum(&frame[..FRAME_LEN - 1]);
    frame
}

#[cfg(test)]
mod tests {
    extern crate std;

    use super::*;
    use std::vec::Vec;

    fn question() -> Vec<u8> {
        let mut frame = std::vec![0u8; FRAME_LEN];
        frame[..3].copy_from_slice(&[0xAA, 0x55, ASK]);
        frame[4] = 7;
        frame[5..7].copy_from_slice(&3600u16.to_le_bytes());
        frame[7..9].copy_from_slice(&5200u16.to_le_bytes());
        frame[9..11].copy_from_slice(&100u16.to_le_bytes());
        frame[11..13].copy_from_slice(&1500u16.to_le_bytes());
        frame[FRAME_LEN - 1] = crc8(&frame[..FRAME_LEN - 1]);
        frame
    }

    #[test]
    fn the_crc_is_the_common_one() {
        // CRC-8 of "123456789" with polynomial 7 and no start value is 0xF4.
        assert_eq!(crc8(b"123456789"), 0xF4);
    }

    #[test]
    fn the_cables_question_is_found_after_noise_and_read() {
        let mut received = std::vec![0x00, 0xFF, 0xAA, 0x13];
        received.extend(question());
        let asked = find_frame(&received).unwrap();
        assert_eq!(
            asked,
            Asked { command: ASK, hw_id: 7, min_mv: 3600, max_mv: 5200, min_ma: 100, max_ma: 1500, checked: true, check: received[36] }
        );
    }

    #[test]
    fn a_frame_still_arriving_is_not_a_question_and_a_wrong_check_is_marked() {
        let whole = question();
        assert_eq!(find_frame(&whole[..FRAME_LEN - 1]), None);
        let mut wrong = whole.clone();
        wrong[10] ^= 1;
        assert_eq!(find_frame(&wrong).map(|f| f.checked), Some(false));
        assert_eq!(find_frame(&[]), None);
        assert_eq!(find_frame(&[0xAA, 0x55]), None);
    }

    #[test]
    fn the_voltage_follows_the_lower_battery_as_stock_does() {
        assert_eq!(answer_for(None), (4500, 5));
        assert_eq!(answer_for(Some(3000)), (4100, 5));
        assert_eq!(answer_for(Some(3799)), (4549, 5));
        assert_eq!(answer_for(Some(3800)), (4550, 30));
        assert_eq!(answer_for(Some(4249)), (4999, 30));
        assert_eq!(answer_for(Some(4250)), (5000, 60));
        assert_eq!(answer_for(Some(4400)), (5000, 60));
    }

    #[test]
    fn the_answer_is_laid_out_and_summed_as_stock_sends_it() {
        let frame = answer(5000, 60);
        assert_eq!(&frame[..15], &[0xAA, 0x55, 0xA0, 0x01, 0x88, 0x13, 0xE8, 0x03, 0x3C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x10]);
        assert!(frame[15..32].iter().all(|b| *b == 0));
        assert_eq!(frame[32], checksum(&frame[..32]));
        // An answer is itself a well-formed frame.
        assert_eq!(find_frame(&frame).map(|f| f.command), Some(ASK));
    }
}
