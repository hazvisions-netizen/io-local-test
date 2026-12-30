//! When the phone's alerts show on the glasses, and how long a look keeps the dashboard up.
//!
//! Set in Lens and kept on the glasses. One message on `CHANNEL_SYSTEM`, both ways
//! (`ios/Lens/Link/AlertRules.swift` writes and reads these bytes):
//!
//! ```text
//! [0x01][0x0C][revision 1][kind 0 ask, 1 set, 2 told]
//! [show s][hold bits][through bits][quiet 0/1][from u16][to u16][look s]   not in an ask
//! [head i16]                                                              only when told
//! ```
//!
//! `head` is how far up the wearer looks now, tenths of a degree, -32768 when not known.
//! A later revision only adds bytes at the end. Glasses without this do not answer.

use crate::wire::{ProtoError, Reader, Writer};

/// `system.rs`'s tag for it.
pub const TAG_ALERT_RULES: u8 = 0x0C;
const REVISION: u8 = 1;

/// What alerts can be held for, a bit each.
pub const HOLD_MEETING: u8 = 1;
pub const HOLD_TELEPROMPTER: u8 = 2;
pub const HOLD_NAVIGATION: u8 = 4;
pub const HOLD_MIRROR: u8 = 8;
/// What may come through all the same, a bit each.
pub const THROUGH_CALLS: u8 = 1;
pub const THROUGH_ALARMS: u8 = 2;

/// The dashboard stays after a look for as long as it always has.
pub const LOOK_AS_IT_COMES: u8 = 0;
/// It stays until it is put away.
pub const LOOK_UNTIL_DISMISSED: u8 = 255;
/// Longer than this nothing is left on by a look alone: glasses that were put down looking up
/// would shine until they are empty.
pub const LOOK_LONGEST_S: f32 = 600.0;

const DAY_MIN: u16 = 1440;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AlertRules {
    /// Seconds an alert shows: 5, 7 or 10.
    pub show_s: u8,
    /// While what alerts are kept to the history (`HOLD_*`).
    pub hold: u8,
    /// What shows all the same (`THROUGH_*`).
    pub through: u8,
    /// Alerts are also kept to the history from this minute of the day to that one, which may
    /// be on the next day.
    pub quiet: bool,
    pub from: u16,
    pub to: u16,
    /// Seconds the dashboard stays after a look: 3, 5, 10 or 15, or one of the two above.
    pub look_s: u8,
}

impl AlertRules {
    /// As it has always been: seven seconds, nothing held.
    pub const DEFAULT: Self = Self { show_s: 7, hold: 0, through: 0, quiet: false, from: 22 * 60, to: 7 * 60, look_s: LOOK_AS_IT_COMES };
    /// Bytes of it, as sent and as saved.
    pub const BYTES: usize = 9;

    pub fn to_bytes(&self) -> [u8; Self::BYTES] {
        let ([f0, f1], [t0, t1]) = (self.from.to_le_bytes(), self.to.to_le_bytes());
        [self.show_s, self.hold, self.through, self.quiet as u8, f0, f1, t0, t1, self.look_s]
    }

    /// `None` for anything there is not.
    pub fn from_bytes(bytes: &[u8; Self::BYTES]) -> Option<Self> {
        let [show_s, hold, through, quiet, f0, f1, t0, t1, look_s] = *bytes;
        let (from, to) = (u16::from_le_bytes([f0, f1]), u16::from_le_bytes([t0, t1]));
        let known = matches!(show_s, 5 | 7 | 10)
            && hold <= 15
            && through <= 3
            && quiet <= 1
            && from < DAY_MIN
            && to < DAY_MIN
            && matches!(look_s, LOOK_AS_IT_COMES | 3 | 5 | 10 | 15 | LOOK_UNTIL_DISMISSED);
        known.then_some(Self { show_s, hold, through, quiet: quiet != 0, from, to, look_s })
    }

    /// Whether an alert is kept to the history: at `minute` of the day, with the wearer `doing`
    /// this (`HOLD_*`).
    pub fn holds(&self, alert: AlertKind, minute: u16, doing: u8) -> bool {
        let through = match alert {
            AlertKind::Call => self.through & THROUGH_CALLS != 0,
            AlertKind::Alarm => self.through & THROUGH_ALARMS != 0,
            AlertKind::Other => false,
        };
        let quiet = self.quiet
            && if self.from <= self.to { (self.from..self.to).contains(&minute) } else { minute >= self.from || minute < self.to };
        !through && (quiet || self.hold & doing != 0)
    }
}

impl Default for AlertRules {
    fn default() -> Self {
        Self::DEFAULT
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlertKind {
    Other,
    /// Somebody is calling now.
    Call,
    /// From the phone's own Clock.
    Alarm,
}

/// The number of the banner for a phone's notification: these are the ones the rules are for.
/// The phone's own number is in it, so that the banner can go when the notification does.
pub fn banner_id(uid: u32, kind: AlertKind) -> u32 {
    (8 + kind as u32) << 28 | uid & 0x0FFF_FFFF
}

/// What a banner's number says it is, if it is a phone notification's.
pub fn banner_kind(id: u32) -> Option<AlertKind> {
    match id >> 28 {
        8 => Some(AlertKind::Other),
        9 => Some(AlertKind::Call),
        10 => Some(AlertKind::Alarm),
        _ => None,
    }
}

/// Whether two numbers are of banners for the same notification.
pub fn same_banner(a: u32, b: u32) -> bool {
    a == b || banner_kind(a).is_some() && banner_kind(b).is_some() && (a ^ b) & 0x0FFF_FFFF == 0
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlertRulesMessage {
    Ask,
    Set(AlertRules),
    /// The rules as they are, and how far up the wearer looks in tenths of a degree.
    Told { rules: AlertRules, head: Option<i16> },
}

impl AlertRulesMessage {
    /// Everything after the tag.
    pub(crate) fn encode(&self, w: &mut Writer<'_>) -> Result<(), ProtoError> {
        w.write_u8(REVISION)?;
        match self {
            Self::Ask => w.write_u8(0),
            Self::Set(rules) => {
                w.write_u8(1)?;
                w.write_raw(&rules.to_bytes())
            }
            Self::Told { rules, head } => {
                w.write_u8(2)?;
                w.write_raw(&rules.to_bytes())?;
                w.write_raw(&head.unwrap_or(i16::MIN).to_le_bytes())
            }
        }
    }

    pub(crate) fn decode(r: &mut Reader<'_>) -> Result<Self, ProtoError> {
        let _revision = r.read_u8()?;
        let kind = r.read_u8()?;
        if kind == 0 {
            return Ok(Self::Ask);
        }
        let mut bytes = [0u8; AlertRules::BYTES];
        for byte in &mut bytes {
            *byte = r.read_u8()?;
        }
        let rules = AlertRules::from_bytes(&bytes).ok_or(ProtoError::InvalidTag)?;
        match kind {
            1 => Ok(Self::Set(rules)),
            2 => {
                let head = i16::from_le_bytes([r.read_u8()?, r.read_u8()?]);
                Ok(Self::Told { rules, head: (head != i16::MIN).then_some(head) })
            }
            _ => Err(ProtoError::InvalidTag),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::system::SystemMessage;

    const RULES: AlertRules = AlertRules { show_s: 10, hold: HOLD_MEETING | HOLD_MIRROR, through: THROUGH_CALLS, quiet: true, from: 22 * 60 + 30, to: 7 * 60, look_s: 15 };

    #[test]
    fn the_rules_are_as_lens_writes_them() {
        let set = [1, 0x0C, 1, 1, 10, 9, 1, 1, 0x46, 0x05, 0xA4, 0x01, 15];
        let mut buf = [0u8; 32];
        let n = SystemMessage::AlertRules(AlertRulesMessage::Set(RULES)).encode(&mut buf).unwrap();
        assert_eq!(buf[..n], set);
        for message in [AlertRulesMessage::Ask, AlertRulesMessage::Set(RULES), AlertRulesMessage::Told { rules: RULES, head: Some(-123) }, AlertRulesMessage::Told { rules: AlertRules::DEFAULT, head: None }] {
            let n = SystemMessage::AlertRules(message).encode(&mut buf).unwrap();
            assert_eq!(SystemMessage::decode(&buf[..n]), Ok(SystemMessage::AlertRules(message)));
            // Cut short it is nothing; a later one with more at the end is read.
            assert!(SystemMessage::decode(&buf[..n - 1]).is_err());
            assert_eq!(SystemMessage::decode(&buf[..n + 1]), Ok(SystemMessage::AlertRules(message)));
        }
        // A value there is not changes nothing.
        for (at, value) in [(4, 6), (5, 16), (6, 4), (7, 2), (9, 0x06), (11, 0x05), (12, 4)] {
            let mut bad = set;
            bad[at] = value;
            assert_eq!(SystemMessage::decode(&bad), Err(ProtoError::InvalidTag), "byte {at}");
        }
    }

    #[test]
    fn alerts_are_held_in_quiet_hours_over_midnight_and_not_at_their_end() {
        let quiet = AlertRules { hold: 0, through: 0, ..RULES };
        for (minute, held) in [(22 * 60 + 29, false), (22 * 60 + 30, true), (0, true), (7 * 60 - 1, true), (7 * 60, false), (12 * 60, false)] {
            assert_eq!(quiet.holds(AlertKind::Other, minute, 0), held, "{minute}");
        }
        let nap = AlertRules { from: 13 * 60, to: 14 * 60, ..quiet };
        assert!(nap.holds(AlertKind::Call, 13 * 60, 0) && !nap.holds(AlertKind::Call, 14 * 60, 0));
        // No hours at all.
        assert!(!AlertRules { from: 60, to: 60, ..quiet }.holds(AlertKind::Other, 60, 0));
        assert!(!AlertRules { quiet: false, ..quiet }.holds(AlertKind::Other, 0, 0));
    }

    #[test]
    fn alerts_are_held_for_what_was_chosen_and_calls_and_alarms_only_if_not_let_through() {
        let rules = AlertRules { quiet: false, ..RULES };
        assert!(rules.holds(AlertKind::Other, 0, HOLD_MEETING) && rules.holds(AlertKind::Other, 0, HOLD_MIRROR | HOLD_NAVIGATION));
        assert!(!rules.holds(AlertKind::Other, 0, 0) && !rules.holds(AlertKind::Other, 0, HOLD_NAVIGATION | HOLD_TELEPROMPTER));
        assert!(!rules.holds(AlertKind::Call, 0, HOLD_MEETING) && rules.holds(AlertKind::Alarm, 0, HOLD_MEETING));
        assert!(!AlertRules { through: THROUGH_ALARMS, ..rules }.holds(AlertKind::Alarm, 0, HOLD_MEETING));
        // As it comes nothing is held, whatever goes on.
        assert!(!AlertRules::DEFAULT.holds(AlertKind::Other, 0, 15));
    }

    #[test]
    fn a_banner_number_says_whose_it_is() {
        for (kind, uid) in [(AlertKind::Other, 0), (AlertKind::Call, 77), (AlertKind::Alarm, u32::MAX)] {
            let id = banner_id(uid, kind);
            assert_eq!(banner_kind(id), Some(kind));
            assert!(same_banner(id, banner_id(uid, AlertKind::Other)) && !same_banner(id, banner_id(uid ^ 1, kind)));
        }
        // The glasses' own banners, and one Lens sends, are nobody's.
        assert_eq!((banner_kind(0x5449_4D45), banner_kind(12)), (None, None));
        assert!(same_banner(12, 12) && !same_banner(12, 13));
    }
}
