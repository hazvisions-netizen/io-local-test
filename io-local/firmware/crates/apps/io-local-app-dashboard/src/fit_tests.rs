//! Fitting text to the page: the same words as when every letter had the whole line measured
//! again, for far less work.

use super::*;
use std::cell::Cell;

/// Widths as a font has them: unequal, and no round numbers.
fn wide(text: &str) -> f32 {
    text.chars().fold(0.0, |sum, letter| sum + (200 + letter as u32 * 7919 % 700) as f32 * 0.018_5)
}

/// As it was written first, and plainly right.
mod plain {
    use super::*;

    fn end_with_dots<const N: usize>(out: &mut String<N>, width: f32, measure: &dyn Fn(&str) -> f32) {
        while !out.is_empty() && (out.len() + 3 > N || measure(out) + measure("...") > width) {
            out.pop();
        }
        while out.ends_with(' ') {
            out.pop();
        }
        let _ = out.push_str("...");
    }

    pub fn fit<const N: usize>(out: &mut String<N>, text: &str, measure: &dyn Fn(&str) -> f32) {
        out.clear();
        for character in text.chars() {
            if character == '\n' {
                break;
            }
            if out.push(character).is_err() || measure(out) > TEXT_WIDTH {
                end_with_dots(out, TEXT_WIDTH, measure);
                break;
            }
        }
    }

    pub fn wrap(lines: &mut Vec<Line, BODY_LINES>, text: &str, tone: Tone, limit: usize, measure: &dyn Fn(&str) -> f32) {
        let limit = limit.min(BODY_LINES);
        let mut current = String::<96>::new();
        for word in text.split([' ', '\n']).filter(|word| !word.is_empty()) {
            if lines.len() >= limit {
                return;
            }
            if current.is_empty() {
                fit(&mut current, word, measure);
                continue;
            }
            let mut candidate = current.clone();
            let _ = candidate.push(' ');
            let whole = candidate.len() + word.len() <= 92;
            push_clipped(&mut candidate, word);
            if whole && measure(&candidate) <= TEXT_WIDTH {
                current = candidate;
                continue;
            }
            if lines.len() + 1 >= limit {
                end_with_dots(&mut current, TEXT_WIDTH, measure);
                let _ = lines.push(Line { text: current, tone });
                return;
            }
            let _ = lines.push(Line { text: current.clone(), tone });
            fit(&mut current, word, measure);
        }
        if !current.is_empty() && lines.len() < limit {
            let _ = lines.push(Line { text: current, tone });
        }
    }

    pub fn wrapped(text: &str, width: f32, measure: &dyn Fn(&str) -> f32) -> std::vec::Vec<std::string::String> {
        let mut out = std::vec::Vec::new();
        let mut current = String::<96>::new();
        for word in text.split(' ').filter(|word| !word.is_empty()) {
            let mut longer = current.clone();
            if !longer.is_empty() {
                let _ = longer.push(' ');
            }
            let whole = longer.len() + word.len() <= 92;
            push_clipped(&mut longer, word);
            if !current.is_empty() && whole && measure(&longer) <= width {
                current = longer;
                continue;
            }
            if !current.is_empty() {
                if out.len() + 1 == live::MAX_ROWS {
                    end_with_dots(&mut current, width, measure);
                    break;
                }
                out.push(current.as_str().into());
                current.clear();
            }
            push_clipped(&mut current, word);
            while measure(&current) > width && current.pop().is_some() {}
        }
        if !current.is_empty() {
            out.push(current.as_str().into());
        }
        out
    }
}

/// Texts of every shape: short and long words, letters of one to three bytes, line breaks.
fn texts() -> impl Iterator<Item = std::string::String> {
    let mut seed = 7u32;
    let mut next = move |below: u32| {
        seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        (seed >> 8) % below
    };
    (0..4_000).map(move |round| {
        let longest = [4, 12, 40, 130][round % 4];
        (0..next(300))
            .map(|_| match next(longest) {
                0 => ' ',
                1 if next(8) == 0 => '\n',
                2 => '\u{e9}',
                3 if next(4) == 0 => '\u{4e2d}',
                _ => char::from(b'!' + next(90) as u8),
            })
            .collect()
    })
}

#[test]
fn the_words_that_fit_are_the_same_as_ever() {
    for text in texts() {
        let (mut new, mut old) = (String::<96>::new(), String::<96>::new());
        fit(&mut new, &text, &wide);
        plain::fit(&mut old, &text, &wide);
        assert_eq!(new, old, "{text:?}");
        let (mut new, mut old) = (String::<24>::new(), String::<24>::new());
        fit(&mut new, &text, &wide);
        plain::fit(&mut old, &text, &wide);
        assert_eq!(new, old, "{text:?}");
        for limit in [1, 3, BODY_LINES] {
            let (mut new, mut old) = (Vec::new(), Vec::new());
            wrap(&mut new, &text, Tone::Normal, limit, &wide);
            plain::wrap(&mut old, &text, Tone::Normal, limit, &wide);
            assert_eq!(new, old, "{text:?}");
        }
        let new: std::vec::Vec<std::string::String> = live::wrapped(&text, 300.0, &wide).iter().map(|row| row.as_str().into()).collect();
        assert_eq!(new, plain::wrapped(&text, 300.0, &wide), "{text:?}");
    }
}

#[test]
fn a_letter_is_measured_a_few_times_and_not_once_for_each_after_it() {
    let text = "Compare the three quotes for the kitchen window frames and write back to all of them ".repeat(3);
    let measured = Cell::new(0);
    let counting = |text: &str| {
        measured.set(measured.get() + text.chars().count());
        wide(text)
    };
    let mut row = String::<96>::new();
    plain::fit(&mut row, &text, &counting);
    let (before, letters) = (measured.take(), row.len());
    fit(&mut row, &text, &counting);
    assert!(measured.get() < letters * 5 && measured.get() * 5 < before, "{} letters measured for {letters}, {before} before", measured.get());
    measured.set(0);
    let mut lines = Vec::new();
    wrap(&mut lines, &text, Tone::Normal, BODY_LINES, &counting);
    assert!(measured.get() < text.len() * 6, "{} letters measured for {}", measured.get(), text.len());
}

#[test]
fn only_the_rows_there_is_room_for_are_made_and_the_rest_are_counted() {
    let glasses = super::tests::Glasses::new();
    let todos: std::vec::Vec<std::string::String> = (0..12).map(|at| std::format!("Thing {at}\x1f{}", if at == 5 { "overdue 2h" } else { "" })).collect();
    super::tests::rows(FIELD_TODO, 1, &todos.iter().map(|todo| todo.as_str()).collect::<std::vec::Vec<_>>());
    update(FIELD_NEXT_REMINDER, 0, 1, 1, "Call the school \u{b7} 5:00 PM".as_bytes());
    let seen = |ticked| {
        let home = focus::focus(board(), &glasses.sys, ticked);
        let rows: std::vec::Vec<_> = home.rows.iter().map(|row| (std::string::String::from(row.title.as_str()), row.todo, row.late, row.done)).collect();
        (rows, home.more)
    };
    let row = |title: &str, todo, late, done| (title.into(), todo, late, done);
    let (late, call) = (row("Thing 5", Some(5), true, false), row("Call the school", None, false, false));
    let (first, second) = (row("Thing 0", Some(0), false, false), row("Thing 1", Some(1), false, false));
    assert_eq!(seen(focus::Ticked::None), (std::vec![late.clone(), call.clone(), first.clone(), second.clone()], 9));
    // Struck through in the fourth row it keeps it; in another, or gone, the fourth stays free.
    assert_eq!(seen(focus::Ticked::Struck("Thing 1")), (std::vec![late.clone(), call.clone(), first.clone(), row("Thing 1", Some(1), false, true)], 9));
    assert_eq!(seen(focus::Ticked::Struck("Thing 0")), (std::vec![late.clone(), call.clone(), row("Thing 0", Some(0), false, true)], 10));
    assert_eq!(seen(focus::Ticked::Gone("Thing 0")), (std::vec![late, call.clone(), second.clone()], 9));
    assert_eq!(seen(focus::Ticked::Gone("Thing 5")), (std::vec![call, first, second], 9));
}

#[test]
fn the_live_page_without_its_lines_is_the_same_otherwise() {
    let mut glasses = super::tests::Glasses::new();
    update_feed(FIELD_LIVE, "1\x1fheard\x1f54000\x1fShall we move the review to Thursday then?".as_bytes());
    glasses.sys.launch_view = Some(DashboardView::Live);
    glasses.app.on_enter(&glasses.sys);
    let (whole, drawn) = (glasses.app.compose(&glasses.sys, &wide), glasses.app.words(&glasses.sys, &wide, false));
    assert!(!whole.lines.is_empty() && drawn.lines.is_empty());
    assert_eq!((&whole.header, &whole.footer, &whole.timer, whole.home), (&drawn.header, &drawn.footer, &drawn.timer, drawn.home));
}
