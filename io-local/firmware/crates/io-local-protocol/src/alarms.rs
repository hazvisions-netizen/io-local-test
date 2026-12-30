//! Alarms on the system channel (`0x0F`, tag [`TAG_ALARMS`]).
//!
//! ```text
//! phone   [1, 0x09, revision, ask]                      ask how they stand, or do something
//! phone   [1, 0x09, revision, 1, 4 x alarm]             all four, as they are to be
//! glasses [1, 0x09, revision, 2, 4 x alarm, state, ringing, snoozed, missed place, missed minute u16]
//! alarm:  [on, days, minute u16, date u16]
//! ```
//!
//! They have a number, their place among the four, and no name: names stay on the phone. Every
//! message from the phone is answered with how all of it stands, and the glasses say so unasked
//! when an alarm rings, is stopped, is put off or was missed.

use crate::wire::{ProtoError, Reader, Writer};

pub const TAG_ALARMS: u8 = 0x09;
pub const ALARMS: usize = 4;
/// A later revision only adds at the end.
pub const REVISION: u8 = 1;

/// One alarm, by the clocks where the wearer is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Alarm {
    pub on: bool,
    /// The days it rings each week: bit 0 Monday to bit 6 Sunday. 0: once, on `date`.
    pub days: u8,
    /// Minutes after midnight.
    pub minute: u16,
    /// Days since 1 January 1970, for one that rings once.
    pub date: u16,
}

impl Alarm {
    pub const NONE: Self = Self { on: false, days: 0, minute: 0, date: 0 };
}

/// How the alarms stand, from the glasses.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AlarmsTold {
    pub alarms: [Alarm; ALARMS],
    /// The glasses know the time. Without it nothing rings.
    pub clock: bool,
    /// They are on the storage chip and outlast a restart.
    pub saved: bool,
    /// A bit for each alarm that rings now, and for each put off.
    pub ringing: u8,
    pub snoozed: u8,
    /// Nobody answered it: its place and the minute it was for.
    pub missed: Option<(u8, u16)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlarmsMessage {
    Ask,
    Set([Alarm; ALARMS]),
    Told(AlarmsTold),
    /// What rings, or is put off, is over.
    Stop,
    /// What rings is put off.
    Snooze,
    /// The missed one has been seen on the phone.
    Seen,
}

const ASK: u8 = 0;
const SET: u8 = 1;
const TOLD: u8 = 2;
const STOP: u8 = 3;
const SNOOZE: u8 = 4;
const SEEN: u8 = 5;
const NONE: u8 = 0xFF;

impl AlarmsMessage {
    pub fn encode(&self, w: &mut Writer<'_>) -> Result<(), ProtoError> {
        w.write_u8(TAG_ALARMS)?;
        w.write_u8(REVISION)?;
        w.write_u8(match self {
            Self::Ask => ASK,
            Self::Set(_) => SET,
            Self::Told(_) => TOLD,
            Self::Stop => STOP,
            Self::Snooze => SNOOZE,
            Self::Seen => SEEN,
        })?;
        let (Self::Set(alarms) | Self::Told(AlarmsTold { alarms, .. })) = self else { return Ok(()) };
        for alarm in alarms {
            write_alarm(alarm, w)?;
        }
        if let Self::Told(told) = self {
            let (place, minute) = told.missed.unwrap_or((NONE, 0));
            w.write_raw(&[u8::from(told.clock) | u8::from(told.saved) << 1, told.ringing, told.snoozed, place])?;
            w.write_u16(minute)?;
        }
        Ok(())
    }

    /// Reads what follows the tag.
    pub fn decode(r: &mut Reader<'_>) -> Result<Self, ProtoError> {
        let _revision = r.read_u8()?;
        Ok(match r.read_u8()? {
            ASK => Self::Ask,
            SET => Self::Set(read_alarms(r)?),
            TOLD => {
                let alarms = read_alarms(r)?;
                let (state, ringing, snoozed, place) = (r.read_u8()?, r.read_u8()?, r.read_u8()?, r.read_u8()?);
                let minute = r.read_u16()?;
                Self::Told(AlarmsTold {
                    alarms,
                    clock: state & 1 != 0,
                    saved: state & 2 != 0,
                    ringing,
                    snoozed,
                    missed: (place != NONE).then_some((place, minute)),
                })
            }
            STOP => Self::Stop,
            SNOOZE => Self::Snooze,
            SEEN => Self::Seen,
            _ => return Err(ProtoError::InvalidTag),
        })
    }
}

pub fn write_alarm(alarm: &Alarm, w: &mut Writer<'_>) -> Result<(), ProtoError> {
    w.write_bool(alarm.on)?;
    w.write_u8(alarm.days)?;
    w.write_u16(alarm.minute)?;
    w.write_u16(alarm.date)
}

/// All four, or none if one of them is no alarm.
pub fn read_alarms(r: &mut Reader<'_>) -> Result<[Alarm; ALARMS], ProtoError> {
    let mut alarms = [Alarm::NONE; ALARMS];
    for alarm in &mut alarms {
        *alarm = Alarm { on: r.read_bool()?, days: r.read_u8()?, minute: r.read_u16()?, date: r.read_u16()? };
        if alarm.days > 0x7F || alarm.minute >= 1440 {
            return Err(ProtoError::InvalidTag);
        }
    }
    Ok(alarms)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::system::SystemMessage;

    #[test]
    fn alarms_on_the_wire() {
        let mut alarms = [Alarm::NONE; ALARMS];
        alarms[0] = Alarm { on: true, days: 0b0001_1111, minute: 390, date: 0 };
        alarms[2] = Alarm { on: true, days: 0, minute: 1439, date: 20_817 };
        let bytes = [
            1, 0x09, 1, 1, 1, 0x1F, 0x86, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0x9F, 0x05, 0x51, 0x51, 0, 0, 0, 0, 0, 0,
        ];
        let mut buf = [0u8; 64];
        let set = SystemMessage::Alarms(AlarmsMessage::Set(alarms));
        let n = set.encode(&mut buf).unwrap();
        assert_eq!(&buf[..n], &bytes);
        assert_eq!(SystemMessage::decode(&bytes), Ok(set));
        for missed in [None, Some((2, 1439))] {
            let told = SystemMessage::Alarms(AlarmsMessage::Told(AlarmsTold { alarms, clock: true, saved: false, ringing: 1, snoozed: 4, missed }));
            let n = told.encode(&mut buf).unwrap();
            assert_eq!(n, 34);
            assert_eq!(SystemMessage::decode(&buf[..n]), Ok(told));
        }
        for (op, message) in [(0, AlarmsMessage::Ask), (3, AlarmsMessage::Stop), (4, AlarmsMessage::Snooze), (5, AlarmsMessage::Seen)] {
            assert_eq!(SystemMessage::decode(&[1, 9, 1, op]), Ok(SystemMessage::Alarms(message)));
            let n = SystemMessage::Alarms(message).encode(&mut buf).unwrap();
            assert_eq!(&buf[..n], &[1, 9, 1, op]);
        }
        // No such minute, day or question; and cut short: nothing at all is taken.
        for (at, value) in [(6, 0xA0), (5, 0x80), (4, 2), (3, 9)] {
            let mut wrong = bytes;
            wrong[at] = value;
            if at == 6 {
                wrong[7] = 5;
            }
            assert!(SystemMessage::decode(&wrong).is_err(), "byte {at}");
        }
        assert!((2..bytes.len()).all(|n| SystemMessage::decode(&bytes[..n]).is_err()));
    }
}
