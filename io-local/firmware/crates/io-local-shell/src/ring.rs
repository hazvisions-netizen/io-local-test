//! The page of an alarm that rings: over everything, whatever was on the display or if it was off.
//!
//! A press of the crown, short or long, stops it. A turn of the crown or a tap on the temple puts it
//! off. What belongs to that same movement (a second press, the rest of a turn, the crown still
//! held) reaches nothing under the page. Nothing moves on it: it is drawn once a minute.

use core::fmt::Write as _;

use heapless::String;
use io_local_app_sdk::SystemSnapshot;
use io_local_app_sdk::alarms::Ringing;
use io_local_ui::stroke::{self, Glyph, tier};
use io_local_ui::{RenderBackend, StateHasher, StereoPainter, TextAlign, VIEWPORT_W};

use crate::ShellInput;

/// An answer sooner than this was on its way before the page came.
const UNSEEN_MS: u32 = 400;
/// A pause this long ends a turn of the crown.
const TURN_ENDS_MS: u32 = 400;
/// Word of a second press comes within this, or not at all.
const PRESS_ENDS_MS: u32 = 1_500;

/// What the shell does with an input.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Taken {
    /// Nothing to do with an alarm.
    No,
    Swallowed,
    Stop,
    Snooze,
}

/// The rest of the movement that answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Rest {
    None,
    Press(u32),
    Hold,
    Turn(u32),
}

#[derive(Debug, Clone, Copy)]
pub struct AlarmPage {
    rings: Option<(Ringing, u32)>,
    /// It is answered, and the firmware has not said yet that it is over.
    answered: bool,
    rest: Rest,
}

impl AlarmPage {
    pub const fn new() -> Self {
        Self { rings: None, answered: false, rest: Rest::None }
    }

    /// What rings now, as the firmware says before every tick. True when that is news.
    pub fn set(&mut self, rings: Option<Ringing>, now_ms: u32) -> bool {
        if rings.is_none() {
            self.answered = false;
        }
        let rings = rings.filter(|_| !self.answered);
        if self.rings.map(|(rings, _)| rings) == rings {
            return false;
        }
        self.rings = rings.map(|rings| (rings, now_ms));
        true
    }

    pub fn is_up(&self) -> bool {
        self.rings.is_some()
    }

    pub fn take(&mut self, input: ShellInput, now_ms: u32) -> Taken {
        let Some((_, since)) = self.rings else { return self.take_rest(input, now_ms) };
        let answer = match input {
            ShellInput::CrownFirstPress | ShellInput::CrownShortPress | ShellInput::CrownDoubleClick => Some((Taken::Stop, Rest::Press(now_ms))),
            ShellInput::CrownLongPressStart | ShellInput::CrownHoldProgress { holding: true, .. } => Some((Taken::Stop, Rest::Hold)),
            ShellInput::CrownRotate(steps) if steps != 0 => Some((Taken::Snooze, Rest::Turn(now_ms))),
            ShellInput::TempleTap => Some((Taken::Snooze, Rest::None)),
            _ => None,
        };
        let Some((taken, rest)) = answer.filter(|_| now_ms.wrapping_sub(since) >= UNSEEN_MS) else { return Taken::Swallowed };
        (self.rings, self.answered, self.rest) = (None, true, rest);
        taken
    }

    fn take_rest(&mut self, input: ShellInput, now_ms: u32) -> Taken {
        let swallowed = match (self.rest, input) {
            (Rest::Press(at), ShellInput::CrownPressSettled | ShellInput::CrownDoubleClick) => {
                self.rest = Rest::None;
                now_ms.wrapping_sub(at) < PRESS_ENDS_MS
            }
            (Rest::Hold, ShellInput::CrownHoldProgress { holding: true, .. }) => true,
            (Rest::Hold, ShellInput::CrownHoldProgress { holding: false, .. } | ShellInput::CrownLongPressEnd) => {
                self.rest = Rest::None;
                true
            }
            (Rest::Turn(at), ShellInput::CrownRotate(_)) if now_ms.wrapping_sub(at) < TURN_ENDS_MS => {
                self.rest = Rest::Turn(now_ms);
                true
            }
            _ => false,
        };
        if swallowed { Taken::Swallowed } else { Taken::No }
    }

    pub fn state_hash(&self, h: &mut StateHasher) {
        if let Some((rings, _)) = self.rings {
            h.write_u8(rings.place + 1);
            h.write_u16(rings.minute);
        }
    }

    pub fn render<B: RenderBackend>(&self, painter: &mut StereoPainter<'_, B>, sys: &SystemSnapshot) {
        let Some((rings, _)) = self.rings else { return };
        let middle = VIEWPORT_W * 0.5;
        let mut words = String::<24>::new();
        let _ = write!(words, "Alarm {} \u{b7} ", rings.place + 1);
        time_words(rings.minute, &mut words);
        let wide = painter.measure_text(&words, 19).0;
        stroke::draw_glyph(painter, Glyph::Bell, middle - wide * 0.5 - 2.0, 33.0, 22.0, tier::PEAK);
        painter.draw_text(&words, middle + 14.0, 33.0, 19, tier::TEXT, 255, TextAlign::Center);
        let mut time = String::<24>::new();
        time_words(sys.hour as u16 * 60 + sys.minute as u16, &mut time);
        stroke::draw_numerals(painter, &time, middle, 58.0, 76.0, 6.0, tier::PEAK, TextAlign::Center);
        painter.draw_text("Press to stop", middle, 164.0, 19, tier::PEAK, 255, TextAlign::Center);
        painter.draw_text("Turn the crown for 9 more minutes", middle, 192.0, 16, tier::TEXT, 255, TextAlign::Center);
    }
}

/// "7:05", as the dashboard writes it.
pub fn time_words(minute: u16, out: &mut String<24>) {
    let hour = minute / 60 % 12;
    let _ = write!(out, "{}:{:02}", if hour == 0 { 12 } else { hour }, minute % 60);
}
