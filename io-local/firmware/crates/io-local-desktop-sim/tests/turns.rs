//! Going back from a page by turning the crown twice at its top, through the whole shell.
//!
//! One test in its own process: the dashboard's board is one for the whole program.

use io_local_app_dashboard::{self as dashboard, View};
use io_local_app_hub::MenuTarget;
use io_local_app_sdk::{AppId, DashboardView};
use io_local_desktop_sim::IoLocalAppSet;
use io_local_shell::{IoLocalShell, ShellInput};

fn rest(shell: &mut IoLocalShell, apps: &mut IoLocalAppSet, now: &mut u32, ms: u32) {
    for _ in 0..ms / 20 {
        *now += 20;
        shell.set_now_ms(*now);
        shell.tick(0.02, apps);
    }
}

/// Clicks up at the top of the to-dos, each as `(ms after the last click, whether the crown's
/// sensor saw it stand still before)`. The page that is then in front.
fn at_the_top(clicks: &[(u32, bool)]) -> View {
    dashboard::reset();
    let mut apps = IoLocalAppSet::new();
    let mut shell = IoLocalShell::new_active(&mut apps);
    let mut now = 10_000;
    shell.set_now_ms(now);
    shell.set_home(AppId::Dashboard, &mut apps);
    for (index, todo) in ["Send the drawing\x1f", "Book flights\x1fFri"].iter().enumerate() {
        dashboard::update(dashboard::FIELD_TODO, index as u8, 2, 1, todo.as_bytes());
    }
    shell.open_menu(&mut apps);
    rest(&mut shell, &mut apps, &mut now, 1_000);
    assert!(apps.hub.focus(MenuTarget::View(DashboardView::Todos)));
    shell.handle_input(ShellInput::CrownShortPress, &mut apps);
    rest(&mut shell, &mut apps, &mut now, 1_000);
    assert_eq!(apps.dashboard().view(), View::Todos);
    for &(after, begins) in clicks {
        rest(&mut shell, &mut apps, &mut now, after);
        if begins {
            shell.handle_input(ShellInput::CrownTurnBegins, &mut apps);
        }
        shell.handle_input(ShellInput::CrownRotate(-1), &mut apps);
    }
    rest(&mut shell, &mut apps, &mut now, 100);
    apps.dashboard().view()
}

#[test]
fn a_quick_double_turn_goes_back_and_one_slow_turn_does_not() {
    // Two flicks of three clicks, 160 ms and 300 ms apart: both were one turn by time alone.
    for gap in [160, 300, 700] {
        assert_eq!(at_the_top(&[(0, true), (60, false), (60, false), (gap, true), (60, false)]), View::Glance, "{gap}");
    }
    // One turn that goes on, quick or slow, only asks.
    for apart in [40, 200, 380] {
        assert_eq!(at_the_top(&[(0, true), (apart, false), (apart, false), (apart, false), (apart, false)]), View::Todos, "{apart}");
    }
}
