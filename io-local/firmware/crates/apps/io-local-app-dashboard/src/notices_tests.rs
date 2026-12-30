//! The history of the phone's notifications: what it keeps, and how it is read.

use crate::tests::{Glasses, rows};
use crate::*;
use std::vec::Vec as List;

fn said(uid: u32, from: &'static str, body: &'static str) -> Seen<'static> {
    Seen { uid: Some(uid), app: "Messages", from, body, positive: "", negative: "Clear" }
}

fn came(uid: u32, from: &'static str, body: &'static str) -> bool {
    from_phone(FromPhone::New(said(uid, from, body)))
}

fn kept() -> List<&'static str> {
    board().notices().iter().map(|notice| notice.body.as_str()).collect()
}

/// The glasses with these on the phone, the last of them the newest, and the list open.
fn list(seen: &[Seen<'static>]) -> Glasses {
    let mut glasses = Glasses::new();
    clock(glasses.sys.hour, glasses.sys.minute);
    for one in seen {
        from_phone(FromPhone::New(*one));
    }
    glasses.app.open_notices(0);
    glasses.rest(500);
    glasses
}

impl Glasses {
    fn options(&self) -> std::string::String {
        self.screen().lines.last().map(|line| line.text.as_str().into()).unwrap_or_default()
    }

    /// A press, and which button it has the phone press.
    fn press_button(&mut self) -> Option<(u32, bool)> {
        let mut cmds = ShellCmdQueue::new();
        let sys = self.sys.clone();
        self.app.on_input(AppInput::CrownPress, &sys, &mut self.anim, &mut cmds);
        cmds.iter().find_map(|cmd| match cmd {
            ShellCmd::PressNotification { uid, positive } => Some((*uid, *positive)),
            _ => None,
        })
    }
}

#[test]
fn a_notification_told_of_again_is_one_entry_and_one_banner() {
    let _glasses = Glasses::new();
    uptime(1_000);
    assert!(came(1, "Jo", "Running late"));
    uptime(20_000);
    // The phone puts the same one up again, under its number and under another.
    assert!(!came(1, "Jo", "Running late"));
    assert!(!came(2, "Jo", "Running late"));
    assert_eq!((kept().len(), board().unread()), (1, 1));
    // The words of another are another's.
    assert!(came(3, "Priya", "Running late"));
    // Said again much later, with the first still on the phone: somebody said it twice.
    uptime(400_000);
    assert!(came(4, "Jo", "Running late"));
    assert_eq!((kept().len(), board().unread()), (3, 3));
    // More said under the same number: one entry, with a banner for the new words.
    assert!(came(4, "Jo", "Running late, start without me"));
    assert_eq!(kept(), ["Running late, start without me", "Running late", "Running late"]);
}

#[test]
fn one_that_changes_moves_to_the_front_without_a_banner_and_only_when_its_words_change() {
    let _glasses = Glasses::new();
    for (uid, body) in [(1, "one"), (2, "two"), (3, "three")] {
        came(uid, "Jo", body);
    }
    read_notices();
    assert!(!from_phone(FromPhone::Changed(Seen { negative: "Delete", ..said(1, "Jo", "one") })));
    assert_eq!((kept(), board().unread()), (vec!["three", "two", "one"], 0));
    assert_eq!(board().notices()[2].buttons().collect::<List<_>>(), [("Delete", false)]);
    assert!(!from_phone(FromPhone::Changed(said(1, "Jo", "one and more"))));
    assert_eq!((kept(), board().unread()), (vec!["one and more", "three", "two"], 1));
}

#[test]
fn one_removed_on_the_phone_is_gone_here_and_no_longer_counted_new() {
    let _glasses = Glasses::new();
    for (uid, body) in [(1, "one"), (2, "two"), (3, "three")] {
        came(uid, "Jo", body);
    }
    from_phone(FromPhone::Gone(2));
    assert_eq!((kept(), board().unread()), (vec!["three", "one"], 2));
    read_notices();
    from_phone(FromPhone::Gone(1));
    from_phone(FromPhone::Gone(77));
    assert_eq!((kept(), board().unread()), (vec!["three"], 0));
}

#[test]
fn after_a_lost_connection_an_entry_is_found_again_by_what_it_says() {
    let _glasses = Glasses::new();
    came(1, "Jo", "one");
    came(2, "Jo", "two");
    read_notices();
    assert!(board().has_notice(1) && !board().has_lost_notices());
    from_phone(FromPhone::Lost);
    // The numbers mean nothing now: 1 is somebody else's at the next connection.
    assert!(!board().has_notice(1) && board().has_lost_notices());
    assert_eq!(board().notices()[0].buttons().count(), 0);
    from_phone(FromPhone::Gone(1));
    assert_eq!(kept(), ["two", "one"]);
    assert!(!from_phone(FromPhone::Old(said(11, "Jo", "one"))));
    // One never seen here is not brought in.
    from_phone(FromPhone::Old(said(12, "Jo", "from last week")));
    assert_eq!((kept(), board().unread()), (vec!["two", "one"], 0));
    from_phone(FromPhone::Gone(11));
    assert_eq!(kept(), ["two"]);
}

#[test]
fn a_full_history_lets_the_oldest_go() {
    let _glasses = Glasses::new();
    for uid in 0..30 {
        let body = std::format!("message {uid}");
        from_phone(FromPhone::New(Seen { uid: Some(uid), app: "Mail", from: "Jo", body: &body, ..Seen::default() }));
    }
    assert_eq!((board().notices().len(), board().unread()), (MAX_NOTICES, MAX_NOTICES));
    assert_eq!((kept()[0], kept()[MAX_NOTICES - 1]), ("message 29", "message 10"));
    assert!(!board().has_notice(9) && board().has_notice(10));
}

#[test]
fn a_press_opens_one_in_full_and_a_press_goes_back_to_it_in_the_list() {
    let long = "The car is at the north gate, not the south one. Take the lift to level two, turn left at the bakery and go out by the glass doors. I have your bag and the tickets.";
    let mut glasses = list(&[said(1, "Dana", long), said(2, "Jo", "Hello")]);
    glasses.down();
    glasses.press();
    assert_eq!(glasses.app.view(), View::Notice);
    assert_eq!(glasses.screen().header, "Messages - Dana - now");
    let lines = glasses.body();
    assert_eq!(lines.len(), 5);
    assert_eq!(lines[..4].join(" ").trim(), long);
    assert_eq!((lines[4].as_str(), glasses.footer().as_str()), ("[Back]  Clear", "Press: back - turn: what the phone can do"));
    glasses.press();
    assert_eq!((glasses.app.view(), glasses.body()[1].as_str()), (View::Notices, "> Messages - Dana - now"));
    // Taken back, when it was the first of two presses.
    let sys = glasses.sys.clone();
    assert!(!glasses.app.press_waits(&sys));
    glasses.press();
    glasses.app.undo_press();
    assert_eq!(glasses.app.view(), View::Notices);
}

#[test]
fn a_button_is_chosen_with_the_crown_and_pressed_once() {
    let mut glasses = list(&[Seen { positive: "Answer", negative: "Decline", ..said(7, "Dana", "Incoming call") }]);
    glasses.press();
    assert_eq!(glasses.options(), "[Back]  Decline  Answer");
    glasses.down();
    glasses.down();
    glasses.down();
    assert_eq!((glasses.options().as_str(), glasses.footer().as_str()), ("Back  Decline  [Answer]", "Press: do it on the phone"));
    let sys = glasses.sys.clone();
    assert!(glasses.app.press_waits(&sys), "it cannot be taken back");
    assert_eq!(glasses.press_button(), Some((7, true)));
    assert_eq!(glasses.options(), "Sent to the phone: Answer");
    assert_eq!(glasses.press_button(), None, "once");
    // The phone would not: it can be tried again.
    from_phone(FromPhone::Acted { uid: 7, taken: false });
    glasses.rest(100);
    assert_eq!((glasses.options().as_str(), glasses.footer().as_str()), ("Back  Decline  [Answer]", "The phone did not take it."));
    glasses.up();
    assert_eq!(glasses.press_button(), Some((7, false)));
    from_phone(FromPhone::Acted { uid: 7, taken: true });
    from_phone(FromPhone::Gone(7));
    glasses.rest(100);
    assert_eq!((glasses.app.view(), glasses.body()[0].as_str()), (View::Notices, "Nothing from your phone yet."));
}

#[test]
fn without_the_phone_there_are_no_buttons() {
    let mut glasses = list(&[said(1, "Jo", "Hello")]);
    glasses.press();
    glasses.down();
    assert_eq!(glasses.options(), "Back  [Clear]");
    from_phone(FromPhone::Lost);
    glasses.rest(100);
    // One is not left under the crown to be pressed on nothing.
    assert_eq!((glasses.options().as_str(), glasses.footer().as_str()), ("[Back]", "Press: back"));
    glasses.press();
    assert_eq!(glasses.app.view(), View::Notices);
}

#[test]
fn what_comes_and_goes_does_not_move_the_reader_to_another() {
    let mut glasses = list(&[said(1, "Jo", "one"), said(2, "Jo", "two"), said(3, "Jo", "three")]);
    glasses.down();
    came(4, "Jo", "four");
    // Pressed before the glasses have looked again: still the one that was under the crown.
    glasses.press();
    assert_eq!((glasses.app.view(), glasses.body()[0].as_str()), (View::Notice, "two"));
    came(5, "Jo", "five");
    from_phone(FromPhone::Gone(3));
    assert_eq!(glasses.body()[0], "two");
    // Gone while it is read: the list, and a press meant for it does nothing.
    from_phone(FromPhone::Gone(2));
    glasses.press();
    assert_eq!((glasses.app.view(), glasses.footer().as_str()), (View::Notices, "It is gone from the phone."));
    assert_eq!(glasses.body()[1], "> Messages - Jo - now");
    assert_eq!(glasses.body()[2], "one");
}

#[test]
fn a_long_press_clears_the_list_and_the_next_one_goes_home() {
    let mut glasses = list(&[said(1, "Jo", "one"), said(2, "Jo", "two")]);
    assert_eq!(glasses.footer(), "Press: open - hold: clear all");
    glasses.press();
    assert!(!glasses.app.held(), "not while one is open");
    glasses.press();
    assert!(glasses.app.held());
    assert_eq!((glasses.app.view(), board().notices().len(), board().unread()), (View::Notices, 0, 0));
    assert!(!glasses.app.held());
    let sys = glasses.sys.clone();
    assert!(glasses.app.go_home(&sys, &mut ShellCmdQueue::new()));
}

#[test]
fn a_meeting_and_a_route_are_things_alerts_can_be_held_for() {
    use io_local_protocol::alerts::{HOLD_MEETING, HOLD_NAVIGATION};
    let mut glasses = Glasses::new();
    assert_eq!(doing(&glasses.sys), 0);
    update_feed(FIELD_MODE, b"LISTENING 2h");
    assert_eq!(doing(&glasses.sys), 0, "listening all day is not a meeting");
    update_feed(FIELD_MODE, b"REC 12m - Standup");
    assert_eq!(doing(&glasses.sys), HOLD_MEETING);
    update_feed(FIELD_MODE, b"");
    // It is 15:04. One from 15:00 to 15:30, one that lasts the day.
    update_feed(FIELD_AGENDA, b"900 930 - Budget\n540 1020 - Offsite");
    assert_eq!(doing(&glasses.sys), HOLD_MEETING);
    (glasses.sys.hour, glasses.sys.minute) = (15, 30);
    assert_eq!(doing(&glasses.sys), 0);
    update_feed(FIELD_NAV, b"670 ft\x1fTurn left\x1f2.7 mi\x1f\x1fto Costco\x1fleft\x1f90");
    assert_eq!(doing(&glasses.sys), HOLD_NAVIGATION);
}

fn phone(uid: u32, app: &str, category: u8, message: &str) -> io_local_bt::ancs::PhoneNotification {
    io_local_bt::ancs::PhoneNotification {
        uid,
        category,
        app: app.try_into().unwrap(),
        title: "Jo".try_into().unwrap(),
        message: message.try_into().unwrap(),
        ..Default::default()
    }
}

#[test]
fn only_the_apps_chosen_are_kept_and_each_banner_says_what_it_is() {
    use io_local_bt::ancs::PhoneAlert;
    use io_local_protocol::alerts::{AlertKind, banner_kind, same_banner};
    use io_local_protocol::notify::{NotifyAppKind, NotifyMessage};
    let _glasses = Glasses::new();
    rows(FIELD_NOTIFY_APP, 1, &["com.apple.MobileSMS\x1fMessages", "com.apple.mobilephone\x1fPhone", "com.apple.mobiletimer\x1fClock"]);
    assert_eq!(phone_alert(&PhoneAlert::New(phone(1, "com.example.game", 0, "Come back"))), None);
    assert!(board().notices().is_empty());
    let mut ids = List::new();
    for (uid, app, category, kind, icon) in [
        (2, "com.apple.mobilesms", 4, AlertKind::Other, NotifyAppKind::Sms),
        (3, "com.apple.mobilephone", 1, AlertKind::Call, NotifyAppKind::PhoneCall),
        // A call that was missed is no longer one that is ringing.
        (4, "com.apple.mobilephone", 2, AlertKind::Other, NotifyAppKind::PhoneCall),
        (5, "com.apple.mobiletimer", 0, AlertKind::Alarm, NotifyAppKind::Generic),
    ] {
        let Some(NotifyMessage::Toast(toast)) = phone_alert(&PhoneAlert::New(phone(uid, app, category, &std::format!("Hello {uid}")))) else { panic!("no banner for {uid}") };
        assert_eq!((banner_kind(toast.id), toast.app), (Some(kind), icon), "{uid}");
        ids.push(toast.id);
    }
    assert_eq!(kept().len(), 4);
    // Answered on the phone: the entry goes, and so does its banner.
    let Some(NotifyMessage::Dismiss(gone)) = phone_alert(&PhoneAlert::Removed(3)) else { panic!() };
    assert_eq!(ids.iter().map(|id| same_banner(*id, gone.id)).collect::<List<_>>(), [false, true, false, false]);
    assert_eq!(kept().len(), 3);
    assert_eq!(phone_alert(&PhoneAlert::Changed(phone(2, "com.apple.MobileSMS", 4, "Hello again"))), None);
    assert_eq!(kept()[0], "Hello again");
}
