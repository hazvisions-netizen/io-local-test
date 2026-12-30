//! To-dos ticked off while the phone is away, and what the phone can no longer vouch for.

use super::*;
use crate::tests::{Glasses, rows};
use io_local_app_sdk::DashboardActionKind as Kind;

const LIST: [&str; 3] = ["Send the deck\x1f\x1f0a0b0c", "Call Sam\x1fWed\x1f000102", "Book flights\x1f\x1fffffff"];

fn late(index: u8, rev: u8, arg: u8) -> Option<DashboardAction> {
    Some(DashboardAction { kind: Kind::TodoLate, index, rev, arg })
}

fn titles() -> std::vec::Vec<&'static str> {
    board().todos().iter().map(|todo| todo.title.as_str()).collect()
}

fn todos(glasses: &mut Glasses) {
    glasses.sys.launch_view = Some(DashboardView::Todos);
    glasses.app.on_enter(&glasses.sys);
    glasses.sys.launch_view = None;
}

fn lose(glasses: &mut Glasses) {
    glasses.sys.ble_connected = false;
    link_lost();
}

#[test]
fn ticks_made_without_the_phone_are_told_one_by_one_when_it_is_back() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &LIST);
    todos(&mut glasses);
    lose(&mut glasses);
    glasses.down();
    assert_eq!(glasses.press(), []);
    assert_eq!(titles(), ["Send the deck", "Book flights"]);
    assert_eq!(glasses.app.compose(&glasses.sys, &|text: &str| text.len() as f32 * 8.0).footer, "Done, phone told later: Call Sam");
    // The rest can be ticked off too: no list has to come first.
    assert_eq!(glasses.press(), []);
    assert_eq!(titles(), ["Send the deck"]);
    assert_eq!(late_tick(), None);

    // The link alone is not enough: the phone must have sent its list.
    glasses.sys.ble_connected = true;
    assert_eq!(late_tick(), None);
    rows(FIELD_TODO, 1, &["Water the plants\x1f\x1f000009", "Book flights\x1f\x1fffffff", "Call Sam\x1fWed\x1f000102", "Send the deck\x1f\x1f0a0b0c"]);
    assert_eq!(titles(), ["Water the plants", "Send the deck"], "what waits to be told stays off");
    assert_eq!(late_tick(), late(0, 1, 2));
    assert_eq!(late_tick(), None, "one for each list");
    rows(FIELD_TODO, 2, &["Water the plants\x1f\x1f000009", "Book flights\x1f\x1fffffff", "Send the deck\x1f\x1f0a0b0c"]);
    assert_eq!(late_tick(), late(255, 255, 255));
    // The phone could not do that one: it is on its list still, and so here.
    rows(FIELD_TODO, 3, &["Water the plants\x1f\x1f000009", "Book flights\x1f\x1fffffff"]);
    assert_eq!(late_tick(), None);
    assert_eq!(titles(), ["Water the plants", "Book flights"]);
    assert_eq!(board().todo_rev(), Some(3));
}

#[test]
fn a_tick_that_may_be_lost_with_the_link_is_told_again() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &LIST);
    todos(&mut glasses);
    assert_eq!(glasses.press().len(), 1);
    lose(&mut glasses);
    glasses.sys.ble_connected = true;
    // An empty list is a list too.
    rows(FIELD_TODO, 1, &[]);
    assert_eq!(late_tick(), late(10, 11, 12));
    // And once more when the link goes before the answer; not after it.
    link_lost();
    rows(FIELD_TODO, 1, &LIST);
    assert_eq!(late_tick(), late(10, 11, 12));
    rows(FIELD_TODO, 2, &LIST[1..]);
    link_lost();
    rows(FIELD_TODO, 1, &LIST[1..]);
    assert_eq!(late_tick(), None);
}

#[test]
fn the_old_list_is_not_acted_on_over_a_new_link() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &LIST);
    todos(&mut glasses);
    link_lost();
    assert_eq!(glasses.press(), [], "its number may be the new list's too");
    assert_eq!(titles().len(), 3);
    rows(FIELD_TODO, 1, &["Call Sam\x1fWed\x1f000102", "Send the deck\x1f\x1f0a0b0c", "Book flights\x1f\x1fffffff"]);
    assert_eq!(glasses.press(), [DashboardAction { kind: Kind::TodoDone, index: 0, rev: 1, arg: 0 }]);
}

#[test]
fn a_tick_on_the_resting_dashboard_is_kept_too_and_one_without_a_tag_is_not() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &["Plain\x1f", "Call Sam\x1fWed\x1f000102"]);
    lose(&mut glasses);
    glasses.down();
    glasses.down();
    glasses.press();
    for _ in 0..4 {
        glasses.app.tick(1.0, &glasses.sys, &mut glasses.anim, &mut ShellCmdQueue::new());
    }
    assert_eq!(titles(), ["Plain"]);
    // From a Lens that gives no tags it cannot be told later: it stays.
    glasses.down();
    glasses.press();
    for _ in 0..9 {
        glasses.app.tick(1.0, &glasses.sys, &mut glasses.anim, &mut ShellCmdQueue::new());
    }
    assert_eq!(titles(), ["Plain"]);
    rows(FIELD_TODO, 1, &["Plain\x1f"]);
    assert_eq!(late_tick(), late(0, 1, 2));
}

#[test]
fn what_cannot_be_relied_on_is_said_and_never_passed_off_as_an_empty_day() {
    let glasses = Glasses::new();
    let home = || focus::focus(board(), &glasses.sys, focus::Ticked::None);
    let said = |home: &focus::Focus| home.rows.iter().map(|row| row.title.as_str().to_string()).collect::<std::vec::Vec<_>>();
    assert_eq!((home().title.as_str(), home().all_done), ("No events today", true));
    update(FIELD_STALE, 0, 0, 0, "Calendar: no access\u{1f}Reminders: no access".as_bytes());
    assert_eq!((home().title.as_str(), home().all_done), ("Calendar: no access", false));
    assert_eq!(said(&home()), ["Reminders: no access"]);
    assert!(home().choosable().is_empty());
    // Old entries still shown: the mark goes with them.
    update(FIELD_AGENDA, 0, 0, 0, b"1000 1060 - Standup");
    update(FIELD_STALE, 0, 0, 0, "Calendar: not up to date\u{1f}".as_bytes());
    assert_eq!((home().title.as_str(), said(&home())), ("Standup", std::vec!["Calendar: not up to date".to_string()]));
    update(FIELD_STALE, 0, 0, 0, b"");
    assert!(home().rows.is_empty());
}

#[test]
fn the_next_event_says_where_and_a_reminder_that_is_a_to_do_has_one_row() {
    let glasses = Glasses::new();
    let home = || focus::focus(board(), &glasses.sys, focus::Ticked::None);
    update(FIELD_AGENDA, 0, 0, 0, b"1000 1060 - Standup");
    update(FIELD_EVENT_PLACE, 0, 0, 0, b"1000 Room 4");
    assert!(home().detail.ends_with(" \u{b7} Room 4"), "{}", home().detail);
    update(FIELD_EVENT_PLACE, 0, 0, 0, b"990 Room 5");
    assert!(!home().detail.contains("Room"), "{}", home().detail);
    rows(FIELD_TODO, 1, &["Call Ann\x1f5:00 PM\x1f000001"]);
    update(FIELD_NEXT_REMINDER, 0, 0, 0, "Next: Call Ann \u{b7} 5:00 PM".as_bytes());
    assert_eq!((home().rows.len(), home().rows[0].todo), (1, Some(0)));
    update(FIELD_NEXT_REMINDER, 0, 0, 0, "Next: Call Ben \u{b7} 5:00 PM".as_bytes());
    assert_eq!(home().rows.len(), 2);
}
