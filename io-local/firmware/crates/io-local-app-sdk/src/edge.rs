//! Leaving a screen by turning the crown past the end of it, so that it cannot happen by going
//! a little too far. Every list or page that is left that way asks [`EdgeGuard`].
//!
//! At the end the list stops, and the rest of that turn does nothing. Only a new turn, begun
//! after the crown has rested for [`REST_MS`], shows [`HINT`]; and only another new turn the
//! same way, within [`ASK_MS`] of it, leaves. A turn the other way, a press or time ends it.
//!
//! The second of the two may follow the first as fast as the finger can: that it is a turn of
//! its own is told by the crown's sensor, which saw the crown stand still between them
//! (`SystemSnapshot::crown_new_turn`), and not by the time between two clicks, which is as long
//! within one slow turn as between two quick ones. Turns that come fast after going up a list
//! are not all swallowed either: the first past the end is, the next asks.

/// The crown has stopped when it has not moved for this long: the next click is a new turn,
/// whatever the sensor says.
pub const REST_MS: u32 = 400;
/// How long after the last click of the turn that brought the hint up it can be answered.
pub const ASK_MS: u32 = 2_000;
/// The words, for the line at the bottom that says what the crown does.
pub const HINT: &str = "Turn again to go back";

/// What a click of the crown past the end comes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Edge {
    /// Nothing: the list has stopped.
    Stop,
    /// The hint is to be shown (or still is).
    Ask,
    /// Leave.
    Leave,
}

/// Times are in milliseconds of `SystemSnapshot::now_ms`, which may come round again.
#[derive(Debug, Clone, Copy, Default)]
pub struct EdgeGuard {
    /// When the crown last moved, as far as is known.
    moved: Option<u32>,
    /// The hint is up: for a turn back (true) or on, and since when it has been waiting.
    asked: Option<(bool, u32)>,
    /// The sensor says that this click begins a turn.
    begins: bool,
    /// A whole turn of its own past the end has been swallowed: the next one asks.
    swallowed: bool,
}

impl EdgeGuard {
    pub const fn new() -> Self {
        Self { moved: None, asked: None, begins: false, swallowed: false }
    }

    /// A screen has just come up. The crown may still be on its way from the one before, or
    /// from waking the display: it has to rest first here too.
    pub fn entered(&mut self, now_ms: u32) {
        *self = Self { moved: Some(now_ms), ..Self::new() };
    }

    /// Before a click is told: when the crown is known to have moved last, though not on this
    /// screen, and whether its sensor says that this click begins a turn.
    pub fn seen(&mut self, moved_ms: Option<u32>, begins: bool) {
        self.moved = moved_ms.or(self.moved);
        self.begins = begins;
    }

    /// Whether a click now begins a new turn.
    pub fn rested(&self, now_ms: u32) -> bool {
        self.moved.is_none_or(|moved| now_ms.wrapping_sub(moved) >= REST_MS)
    }

    /// The crown was turned and stayed on the screen: up or down the list.
    pub fn moved(&mut self, now_ms: u32) {
        *self = Self { moved: Some(now_ms), ..Self::new() };
    }

    /// The crown was turned past the end, `back` or on.
    pub fn past(&mut self, back: bool, now_ms: u32) -> Edge {
        self.tick(now_ms);
        let begins = core::mem::take(&mut self.begins);
        let rested = self.rested(now_ms);
        let swallowed = core::mem::replace(&mut self.swallowed, false);
        self.moved = Some(now_ms);
        match self.asked {
            Some((way, _)) if way != back => {
                self.asked = None;
                Edge::Stop
            }
            Some(_) if rested || begins => {
                self.asked = None;
                Edge::Leave
            }
            None if !rested && !(begins && swallowed) => {
                self.swallowed = swallowed || begins;
                Edge::Stop
            }
            // The first click of the turn that asks, and the rest of that same turn.
            _ => {
                self.asked = Some((back, now_ms));
                Edge::Ask
            }
        }
    }

    /// Something else was done, a press for one: the hint goes.
    pub fn cancel(&mut self) {
        self.asked = None;
    }

    /// Time has passed. True when the hint has just run out.
    pub fn tick(&mut self, now_ms: u32) -> bool {
        let over = self.asked.is_some_and(|(_, since)| now_ms.wrapping_sub(since) >= ASK_MS);
        if over {
            self.asked = None;
        }
        over
    }

    /// The hint, while it is up.
    pub const fn hint(&self) -> Option<&'static str> {
        if self.asked.is_some() { Some(HINT) } else { None }
    }

    /// How soon to look again so that the hint goes in time; `None` while there is none.
    pub fn look_in_ms(&self, now_ms: u32) -> Option<u32> {
        self.asked.map(|(_, since)| ASK_MS.saturating_sub(now_ms.wrapping_sub(since)).max(1))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_long_turn_never_leaves() {
        for start in [0, 5_000, u32::MAX - 300] {
            let mut guard = EdgeGuard::new();
            guard.moved(start);
            for click in 1..200u32 {
                assert_eq!(guard.past(true, start.wrapping_add(click * (REST_MS - 1))), Edge::Stop);
                assert_eq!(guard.hint(), None);
            }
        }
    }

    #[test]
    fn a_rest_and_a_turn_ask_and_a_second_turn_leaves() {
        let mut guard = EdgeGuard::new();
        guard.moved(1_000);
        assert_eq!(guard.past(true, 1_000 + REST_MS), Edge::Ask);
        assert_eq!(guard.hint(), Some(HINT));
        // The rest of that turn, however long, only keeps the hint up.
        let mut now = 1_000 + REST_MS;
        for _ in 0..20 {
            now += 150;
            assert_eq!(guard.past(true, now), Edge::Ask);
        }
        assert_eq!(guard.past(true, now + REST_MS), Edge::Leave);
        assert_eq!(guard.hint(), None);
        // Left: the same turn does not ask again in the screen that follows.
        assert_eq!(guard.past(true, now + REST_MS + 50), Edge::Stop);
    }

    #[test]
    fn the_other_way_a_press_and_time_each_end_it() {
        let asked = || {
            let mut guard = EdgeGuard::new();
            assert_eq!(guard.past(true, 0), Edge::Ask);
            guard
        };
        let mut guard = asked();
        guard.moved(500);
        assert_eq!(guard.hint(), None);
        assert_eq!(guard.past(true, 1_000), Edge::Ask, "it begins again");
        // A page that is left both ways: the other way cancels, and does not leave.
        let mut guard = asked();
        assert_eq!(guard.past(false, 500), Edge::Stop);
        assert_eq!(guard.hint(), None);
        let mut guard = asked();
        guard.cancel();
        assert_eq!(guard.past(true, 500), Edge::Ask);
        let mut guard = asked();
        assert!(!guard.tick(ASK_MS - 1));
        assert_eq!(guard.look_in_ms(ASK_MS - 1), Some(1));
        assert!(guard.tick(ASK_MS));
        assert_eq!((guard.hint(), guard.look_in_ms(ASK_MS)), (None, None));
        // Late, with no tick between: it asks again instead of leaving.
        let mut guard = asked();
        assert_eq!(guard.past(true, ASK_MS), Edge::Ask);
        assert_eq!(guard.past(true, 2 * ASK_MS - 1), Edge::Leave);
    }

    #[test]
    fn a_screen_that_has_just_come_up_waits_for_a_rest() {
        let mut guard = EdgeGuard::new();
        guard.entered(9_000);
        assert_eq!(guard.past(true, 9_100), Edge::Stop);
        assert_eq!(guard.past(true, 9_100 + REST_MS), Edge::Ask);
    }

    /// Clicks up at the top of a page that has been left alone: `(ms since the last, whether the
    /// sensor says it begins a turn)`. What the last of them came to.
    fn clicks(guard: &mut EdgeGuard, now: &mut u32, clicks: &[(u32, bool)]) -> Edge {
        let mut last = Edge::Stop;
        for &(after, begins) in clicks {
            *now += after;
            guard.seen(None, begins);
            last = guard.past(true, *now);
            if last == Edge::Leave {
                break;
            }
        }
        last
    }

    #[test]
    fn a_double_turn_leaves_however_quick_and_one_turn_never_does_however_slow() {
        for gap in [0, 50, 170, 250, 399, 600, 1_500] {
            let (mut guard, mut now) = (EdgeGuard::new(), 1_000);
            guard.entered(0);
            assert_eq!(clicks(&mut guard, &mut now, &[(0, true), (60, false), (gap, true)]), Edge::Leave, "{gap}");
        }
        // Up to the 400 ms that count as a rest without being told.
        for apart in [25, 120, 250, REST_MS - 1] {
            let (mut guard, mut now) = (EdgeGuard::new(), 1_000);
            guard.entered(0);
            assert_eq!(clicks(&mut guard, &mut now, &[(0, true)]), Edge::Ask);
            for _ in 0..30 {
                assert_eq!(clicks(&mut guard, &mut now, &[(apart, false)]), Edge::Ask, "{apart}");
            }
        }
    }

    #[test]
    fn going_up_a_list_in_quick_turns_does_not_leave_it_but_turning_on_asks() {
        let (mut guard, mut now) = (EdgeGuard::new(), 1_000);
        guard.moved(now);
        // The turn that reached the top goes on, then one more after a short pause: nothing.
        assert_eq!(clicks(&mut guard, &mut now, &[(80, false), (80, false), (250, true), (80, false)]), Edge::Stop);
        // Before, every turn that came inside 400 ms of the last was swallowed, without end.
        assert_eq!(clicks(&mut guard, &mut now, &[(250, true), (80, false)]), Edge::Ask);
        assert_eq!(clicks(&mut guard, &mut now, &[(250, true)]), Edge::Leave);
        // Going back down forgets it.
        guard.moved(now);
        assert_eq!(clicks(&mut guard, &mut now, &[(200, true)]), Edge::Stop);
        guard.moved(now + 50);
        assert_eq!(clicks(&mut guard, &mut now, &[(200, true)]), Edge::Stop);
    }
}
