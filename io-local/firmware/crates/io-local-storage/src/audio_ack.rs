//! What the glasses say when the phone has told them "I have the sound up to here" (`"ack"` in a
//! read request, `0xF3` kind 28), put at the end of the answer to that request:
//!
//! - `"acked":0`: not taken. Nothing may be written now (the first 75 s after a start, an update,
//!   a locked chip) or the store was busy. The sound is still there and comes again after a
//!   restart, so the phone has to say it once more later.
//! - `"acked":1,"left":1`: taken, and there is more to erase: a block goes with each request, so the
//!   phone says it again now.
//! - `"acked":1,"left":0`: taken, and nothing of it is left on the chip.
//!
//! A phone that knows nothing of this leaves the words where they are. An answer without them is
//! from a firmware before this, which did not say.

use heapless::String;

/// `result`: what became of it, `Ok(true)` when nothing is left to erase.
pub fn add<const N: usize, E>(json: &mut String<N>, result: &Result<bool, E>) {
    let words = match result {
        Err(_) => ",\"acked\":0}",
        Ok(false) => ",\"acked\":1,\"left\":1}",
        Ok(true) => ",\"acked\":1,\"left\":0}",
    };
    // Whole, or not at all: half an answer could not be read.
    if json.ends_with('}') && json.len() - 1 + words.len() <= N {
        json.pop();
        let _ = json.push_str(words);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backup::json_u32;
    use core::fmt::Write;

    #[test]
    fn a_refusal_is_said_plainly() {
        let mut json: String<192> = String::new();
        let _ = json.push_str("{\"ok\":1,\"c\":0}");
        add(&mut json, &Err(()));
        assert_eq!(json, "{\"ok\":1,\"c\":0,\"acked\":0}");
        for (done, left) in [(false, 1), (true, 0)] {
            let mut json: String<192> = String::new();
            let _ = json.push_str("{\"ok\":1,\"c\":0}");
            add(&mut json, &Ok::<_, ()>(done));
            assert_eq!((json_u32(json.as_bytes(), "acked"), json_u32(json.as_bytes(), "left")), (Some(1), Some(left)));
        }
    }

    #[test]
    fn it_fits_the_longest_answer_and_never_leaves_half_of_one() {
        // As `audio_log::answer_read` writes it, with every number at its longest.
        let mut json: String<192> = String::new();
        let most = u32::MAX;
        let _ = write!(
            json,
            "{{\"ok\":1,\"c\":{most},\"off\":2048,\"size\":2048,\"next\":{most},\"end\":{most},\"n\":{most},\"w\":{most},\"wm\":65535,\"sure\":1}}"
        );
        add(&mut json, &Ok::<_, ()>(false));
        assert!(json.ends_with(",\"acked\":1,\"left\":1}"), "{json}");
        let mut full: String<16> = String::new();
        let _ = full.push_str("{\"ok\":1}");
        add(&mut full, &Err(()));
        assert_eq!(full, "{\"ok\":1}");
    }
}
