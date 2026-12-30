use super::*;

/// Taps at these times, then time going on: when a pair was given, and the pair.
fn pairs(taps: &[u32]) -> Vec<(u32, u32), 8> {
    let mut pair = TapPair::new();
    let mut found = Vec::new();
    for now in (0..taps[taps.len() - 1] + 3_000).step_by(10) {
        if taps.contains(&now) {
            pair.tap(now, true, false, 0.0);
        }
        if let Some(made) = pair.take(now) {
            let _ = found.push((now, made.at_ms));
        }
    }
    found
}

#[test]
fn two_quick_taps_are_a_pair_and_nothing_else_is() {
    // Known once no third follows, and it is the first tap's moment.
    assert_eq!(pairs(&[1_000, 1_250]), [(1_250 + QUIET_AFTER_MS, 1_000)]);
    assert_eq!(pairs(&[1_000, 1_500]).len(), 1);
    // One tap; one knock felt twice; two taps that have nothing to do with each other.
    for taps in [&[1_000][..], &[1_000, 1_100], &[1_000, 1_170], &[1_000, 1_510], &[1_000, 2_500, 4_000]] {
        assert!(pairs(taps).is_empty(), "{taps:?}");
    }
    // A row of jolts, as from steps, at any pace.
    for every in [200, 250, 300, 400, 450, 500, 550, 700, 900] {
        for count in 3..12 {
            let taps: std::vec::Vec<u32> = (0..count).map(|n| 1_000 + n * every).collect();
            assert!(pairs(&taps).is_empty(), "{count} jolts {every} ms apart");
        }
    }
    // Two marks one after the other.
    assert_eq!(pairs(&[1_000, 1_250, 3_000, 3_300]).len(), 2);
}

#[test]
fn nothing_counts_while_the_glasses_are_jolted_and_the_clock_may_come_round() {
    let mut pair = TapPair::new();
    pair.disturb(5_000, 3_000);
    // A shorter wait does not end a longer one.
    pair.disturb(5_100, 500);
    pair.tap(6_900, true, false, 0.0);
    pair.tap(7_200, true, false, 0.0);
    assert_eq!(pair.take(8_000), None);
    // Between the two taps, too.
    let mut pair = TapPair::new();
    pair.tap(10_000, true, false, 0.0);
    pair.disturb(10_100, 500);
    pair.tap(10_300, true, false, 0.0);
    assert_eq!(pair.take(11_000), None);
    // After 49 days the milliseconds begin again.
    let mut pair = TapPair::new();
    let at = u32::MAX - 100;
    pair.tap(at, true, true, 4.0);
    pair.tap(at.wrapping_add(300), true, false, 0.0);
    assert_eq!(pair.due_in(at.wrapping_add(300)), Some(QUIET_AFTER_MS));
    assert_eq!(pair.take(at.wrapping_add(1_000)), Some(Pair { at_ms: at, woke: true, idle_s: 4.0 }));
}

fn at(hour: u8, minute: u8, second: u8, now_ms: u32) -> SystemSnapshot {
    SystemSnapshot { year: 2026, month: 12, day: 29, hour, minute, second, now_ms, ..Default::default() }
}

#[test]
fn a_marks_name_is_its_time_of_day_counted_from_2020() {
    // date -u -d "2026-12-29 14:32:05" +%s, less that of 2020-01-01.
    assert_eq!(clock_seconds(&at(14, 32, 5, 0)), 1_798_554_725 - 1_577_836_800);
    let leap = SystemSnapshot { year: 2028, month: 3, day: 1, hour: 0, minute: 0, second: 0, ..Default::default() };
    assert_eq!(clock_seconds(&leap), 1_835_481_600 - 1_577_836_800);
}

#[test]
fn marks_wait_in_order_until_the_phone_has_each() {
    let mut list = MarkList::new();
    list.clock_was_set(&at(14, 0, 0, 0));
    assert!(list.add(&at(14, 32, 5, 100_000), 99_000));
    assert!(list.add(&at(14, 40, 0, 575_000), 574_500));
    let first = clock_seconds(&at(14, 32, 4, 0));
    // How long ago is counted by the glasses' own clock, not by the time of day.
    assert_eq!(list.next(&at(9, 0, 0, 699_000)), Some(Mark { at: first, age_s: Some(600) }));
    assert!(!list.taken(first + 1));
    assert!(list.taken(first));
    assert!(!list.taken(first));
    assert_eq!(list.len(), 1);
    assert_eq!(list.next(&at(14, 45, 0, 875_000)).unwrap().age_s, Some(300));
}

#[test]
fn a_full_list_keeps_what_it_has() {
    let mut list = MarkList::new();
    for n in 0..MAX_MARKS as u32 {
        assert!(list.add(&at(14, 0, 0, n * 10), n * 10), "in the same second, but each has its own name");
    }
    assert!(!list.add(&at(15, 0, 0, 3_600_000), 3_600_000));
    let first = list.next(&at(15, 0, 0, 3_600_000)).unwrap().at;
    for n in 0..MAX_MARKS as u32 {
        assert!(list.taken(first + n));
    }
    assert!(list.is_empty());
}

#[test]
fn marks_come_back_after_a_restart() {
    let mut list = MarkList::new();
    list.clock_was_set(&at(14, 0, 0, 0));
    list.add(&at(14, 32, 0, 50_000), 50_000);
    let (bytes, len) = list.save();
    assert_eq!(len, 6);

    let mut list = MarkList::new();
    // One made before the saved ones could be read: it goes after them.
    list.add(&at(18, 47, 0, 2_000), 2_000);
    list.load(&bytes[..len]);
    assert_eq!(list.len(), 2);
    // Until the phone has set the clock there is no telling how long ago the first was.
    let name = clock_seconds(&at(14, 32, 0, 0));
    assert_eq!(list.next(&at(18, 47, 1, 3_000)), Some(Mark { at: name, age_s: None }));
    // Then there is; and the one made since the start gets its right time.
    assert!(list.clock_was_set(&at(15, 2, 0, 12_000)));
    assert_eq!(list.next(&at(15, 2, 0, 12_000)), Some(Mark { at: name, age_s: Some(1_800) }));
    assert!(list.taken(name));
    assert_eq!(list.next(&at(15, 2, 0, 12_000)), Some(Mark { at: clock_seconds(&at(15, 1, 50, 0)), age_s: Some(10) }));
    assert!(!list.clock_was_set(&at(15, 2, 0, 12_000)), "put right once");

    // One whose clock was never set stays marked as such, and rubbish is nothing.
    let mut unsure = MarkList::new();
    unsure.add(&at(18, 47, 0, 2_000), 2_000);
    let (bytes, len) = unsure.save();
    let mut list = MarkList::new();
    list.clock_was_set(&at(15, 0, 0, 0));
    list.load(&bytes[..len]);
    assert_eq!(list.next(&at(19, 0, 0, 0)).unwrap().age_s, None);
    for bad in [&[][..], &[1], &[9, 1, 0, 0, 0, 0], &[1, 200, 1, 2, 3]] {
        let mut list = MarkList::new();
        list.load(bad);
        assert!(list.is_empty());
    }
    let full = [&[1, 15][..], &[7; 60]].concat();
    let mut list = MarkList::new();
    list.load(&full);
    assert_eq!(list.len(), 1, "the same mark is one mark");
}
