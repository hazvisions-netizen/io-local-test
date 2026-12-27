//! Draw the dashboard's views with the simulator's software renderer, to look at the layout.
//!
//!     cargo run --target x86_64-unknown-linux-gnu -p orange-desktop-sim --bin dashboard_png -- <out-dir>

use std::path::PathBuf;

use orange_app_dashboard as dashboard;
use orange_desktop_sim::OrangeAppSet;
use orange_desktop_sim::png_out::{WAVEGUIDE_H, WAVEGUIDE_W, write_waveguide_png};
use orange_desktop_sim::scenes::render_mono;
use orange_desktop_sim::soft_backend::SoftBackend;
use orange_shell::{OrangeShell, ShellInput};

fn rows(field: u8, rev: u8, rows: &[&str]) {
    for (index, row) in rows.iter().enumerate() {
        dashboard::update(field, index as u8, rows.len() as u8, rev, row.as_bytes());
    }
}

fn main() {
    let out: PathBuf = std::env::args().nth(1).unwrap_or_else(|| "dashboard_frames".into()).into();
    std::fs::create_dir_all(&out).unwrap();
    let mut apps = OrangeAppSet::new();
    let mut shell = OrangeShell::new_active(&mut apps);
    let mut backend = SoftBackend::new();
    shell.system_mut().ble_connected = true;
    shell.system_mut().hour = 15;
    shell.system_mut().minute = 4;

    dashboard::update_feed(dashboard::FIELD_MODE, b"REC 12m - Standup");
    dashboard::update_feed(dashboard::FIELD_WEATHER, "64\u{b0}F Clear \u{b7} H 68\u{b0} L 54\u{b0}".as_bytes());
    shell.system_mut().month = 12;
    shell.system_mut().day = 22;
    shell.system_mut().weekday = 2;
    dashboard::update_feed(dashboard::FIELD_TALLY, b"4 to-dos - 1 meeting written up today");
    dashboard::update_feed(dashboard::FIELD_AGENTS, b"2 working - 1 done");
    dashboard::update_feed(dashboard::FIELD_AGENDA, b"600 630 - Standup\n960 1020 935 Roadmap review");
    dashboard::update_feed(dashboard::FIELD_SUN, b"991");
    dashboard::update_feed(dashboard::FIELD_PLACE, b"Portland");
    dashboard::update_feed(dashboard::FIELD_HIGHLIGHT, b"Idempotent: doing it twice has the same effect as doing it once.");
    dashboard::update_feed(dashboard::FIELD_NEXT_EVENT, b"Roadmap review at 4:00 PM - leave by 3:35");
    dashboard::update_feed(dashboard::FIELD_QUICK_REPLIES, b"Yes\x1fContinue\x1fNo\x1fStop");
    rows(
        dashboard::FIELD_TODO,
        1,
        &[
            "Send the roadmap deck to the leadership group before the review\x1ftoday",
            "Call Sam about the relay outage\x1ftmrw",
            "Book flights\x1fFri 9:00 AM",
            "Renew passport\x1f",
        ],
    );
    rows(
        dashboard::FIELD_MEETING,
        1,
        &["Tue 3:00 PM\x1fRoadmap review\x1fWe agreed to ship the relay first and hold the firmware until it has booted on real glasses. Sam owns the rollout plan and will share it on Thursday."],
    );
    rows(dashboard::FIELD_AGENT, 1, &["blocked\x1frelay", "working\x1fglasses firmware"]);
    dashboard::update(
        dashboard::FIELD_AGENT_REPLY,
        0,
        2,
        1,
        b"Needs you: wants to restart the relay service to pick up the new route. Nothing is recording right now.",
    );

    let mut step = |name: &str, inputs: &[ShellInput], shell: &mut OrangeShell, apps: &mut OrangeAppSet| {
        for input in inputs {
            shell.handle_input(*input, apps);
        }
        for _ in 0..90 {
            shell.tick(1.0 / 60.0, apps);
        }
        render_mono(shell, apps, &mut backend);
        let path = out.join(format!("{name}.png"));
        write_waveguide_png(&path, backend.pixels(), WAVEGUIDE_W, WAVEGUIDE_H, 2).unwrap();
        println!("{}", path.display());
    };
    use ShellInput::{CrownRotate as Turn, CrownShortPress as Press};
    step("1_glance", &[Turn(2), Press], &mut shell, &mut apps);
    step("2_menu", &[Press, Turn(1), Turn(1)], &mut shell, &mut apps);
    step("3_todos", &[Press, Turn(1)], &mut shell, &mut apps);
    step("4_meeting", &[Turn(-1), Turn(-1), Turn(1), Press], &mut shell, &mut apps);
    step("5_agent", &[Turn(-1), Turn(1), Press, Press, Turn(1)], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_DRAFT, b"Yes, restart it now, nothing is recording.");
    step("6_draft", &[], &mut shell, &mut apps);
    // Back to the resting dashboard, with a route running. The built-in example is a made-up grid;
    // DRIVE_DEMO names a file with real data: the words (parts separated by " | "), the pose, the
    // route, then one road a line.
    dashboard::update_feed(dashboard::FIELD_DRAFT, b"");
    if let Some(demo) = std::env::var_os("DRIVE_DEMO").and_then(|path| std::fs::read_to_string(path).ok()) {
        let mut lines = demo.lines();
        dashboard::update_feed(dashboard::FIELD_NAV, lines.next().unwrap_or("").replace(" | ", "\x1f").as_bytes());
        dashboard::update_feed(dashboard::FIELD_NAV_POSE, lines.next().unwrap_or("").as_bytes());
        dashboard::update_feed(dashboard::FIELD_NAV_ROUTE, lines.next().unwrap_or("").as_bytes());
        let roads: Vec<&str> = lines.filter(|line| !line.is_empty()).take(60).collect();
        rows(dashboard::FIELD_NAV_ROAD, 1, &roads);
    } else {
        dashboard::update_feed(
            dashboard::FIELD_NAV,
            b"670 ft\x1fTurn left onto Main St\x1f2.7 mi - 8 min - ETA 3:12 PM\x1fright onto Oak Ave\x1fto City Library\x1fleft",
        );
        dashboard::update_feed(dashboard::FIELD_NAV_POSE, b"80687f00");
        dashboard::update_feed(dashboard::FIELD_NAV_ROUTE, b"80688080508050b0");
        rows(
            dashboard::FIELD_NAV_ROAD,
            1,
            &[
            "32014208020ec",
            "314208020ec20",
            "33814388038ec",
            "314388038ec38",
            "35014508050ec",
            "314508050ec50",
            "36814688068ec",
            "314688068ec68",
            "38014808080ec",
            "114808080ec80",
            "39814988098ec",
            "314988098ec98",
            "3b014b080b0ec",
            "314b080b0ecb0",
            "3c814c880c8ec",
            "314c880c8ecc8",
            "3e014e080e0ec",
            "314e080e0ece0",
            ],
        );
    }
    step("7_menu", &[Turn(-1); 13], &mut shell, &mut apps);
    step("7_drive", &[Press], &mut shell, &mut apps);
    // The resting dashboard on a busy afternoon: in a meeting, rain due, an agent waiting, new
    // notifications and a low battery.
    dashboard::update_feed(dashboard::FIELD_NAV, b"");
    dashboard::update_feed(dashboard::FIELD_MODE, b"");
    dashboard::update_feed(dashboard::FIELD_HIGHLIGHT, b"");
    dashboard::update_feed(dashboard::FIELD_AGENTS, b"Needs you: relay - 2 working");
    dashboard::update_feed(dashboard::FIELD_AGENDA, b"870 912 - Standup\n960 1020 935 Roadmap review");
    dashboard::update_feed(dashboard::FIELD_WEATHER, "Rain in 20 min \u{b7} 58\u{b0}F".as_bytes());
    dashboard::update_feed(dashboard::FIELD_RAIN, b"900 000025798632");
    rows(dashboard::FIELD_TODO, 2, &["Send the roadmap deck\x1foverdue 2h", "Call Sam about the relay outage\x1ftmrw"]);
    shell.system_mut().battery_left_pct = 14;
    dashboard::notified("Phone", "Missed call: Front desk", "", 780);
    dashboard::notified("Messages", "Sam", "running late, start without me", 840);
    dashboard::notified("Outlook", "IT Service Desk", "Your ticket was closed", 873);
    dashboard::notified("Outlook", "Dana Wu", "Re: Q1 budget - numbers attached, have a look before Thursday if you can", 890);
    dashboard::notified("Teams", "Priya", "Can you join the 4pm early?", 902);
    step("8_busy", &[], &mut shell, &mut apps);
    step("9_notices", &[Press, Turn(1)], &mut shell, &mut apps);
    // The Live page: empty, then a conversation with cards coming up in it, then rewound.
    step("10_live_empty", &[Press, Press, Turn(1), Press], &mut shell, &mut apps);
    let said: [(&str, u32, &str); 12] = [
        ("h", 0, "Morning. Did everyone see the numbers from the weekend?"),
        ("h", 6, "I did, the relay dropped twice on Saturday night and nobody was paged."),
        ("h", 14, "Right, so before we ship the firmware I want the relay fixed and running for a week."),
        ("c", 17, "Relay outage Sat 23:10-23:42: the route cache filled up."),
        ("h", 22, "Sam, can you own the rollout plan and send it round by Thursday?"),
        ("t", 25, "Sam: send the rollout plan by Thursday"),
        ("h", 31, "Sure. Is the change idempotent though, if we have to run it twice?"),
        ("c", 34, "Idempotent: doing it twice has the same effect as doing it once."),
        ("h", 40, "It is. And remind me to call the front desk about the badge before four."),
        ("r", 43, "Call the front desk about the badge before 4:00 PM"),
        ("h", 49, "Okay. Anything else before we wrap up?"),
        ("h", 54, "Just that Dana is out on Friday, so the review moves to Monday morning."),
    ];
    for (seq, (kind, time, words)) in said.iter().enumerate() {
        dashboard::update_feed(dashboard::FIELD_LIVE, format!("{seq}\x1f{kind}\x1f{}\x1f{words}", 54_000 + time).as_bytes());
        if seq == 2 {
            step("11_live_heard", &[], &mut shell, &mut apps);
        }
    }
    step("12_live", &[], &mut shell, &mut apps);
    step("13_live_rewound_15s", &[Turn(-1)], &mut shell, &mut apps);
    step("14_live_rewound_30s", &[Turn(-1)], &mut shell, &mut apps);
    step("15_live_rewound_end", &[Turn(-1), Turn(-1), Turn(-1)], &mut shell, &mut apps);
    // A pause asked for from the menu, then every page saying so: the menu, the resting dashboard,
    // the Live page, and the Live page rewound.
    step("16_menu_pause", &[Press, Press, Turn(1), Turn(1), Turn(1), Turn(1), Turn(1), Turn(1), Turn(1)], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_PAUSE, b"934");
    step("17_menu_paused", &[], &mut shell, &mut apps);
    step("18_home_paused", &[Turn(-1); 9], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_MODE, b"REC 12m - Standup");
    step("19_home_paused_recording", &[], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_MODE, b"");
    step("20_live_paused", &[Press, Turn(1), Press], &mut shell, &mut apps);
    step("21_live_paused_rewound", &[Turn(-1), Turn(-1)], &mut shell, &mut apps);
    // An agent waiting on an answer to a long command: the command itself, and the selection on No.
    step("22_agents_paused", &[Press, Press, Turn(1), Turn(1), Turn(1), Press], &mut shell, &mut apps);
    let command = "Bash: find . -name '*.log' -mtime +30 -delete && rsync -a --delete build/ deploy@prod.example.com:/srv/app/ \
                   && ssh deploy@prod.example.com 'systemctl restart app && systemctl status app --no-pager' && curl -fsS https://prod.example.com/ok";
    assert!(command.len() <= dashboard::NEEDS_BYTES && command.len() >= 236, "{}", command.len());
    step("23_agent_reading", &[Press], &mut shell, &mut apps);
    dashboard::update(dashboard::FIELD_AGENT_NEEDS, 0, 2, 1, format!("5\x1fyes,no,stop\x1f{command}").as_bytes());
    step("24_agent_needs_paused", &[], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_PAUSE, b"");
    step("25_agent_needs", &[], &mut shell, &mut apps);
    step("26_agent_needs_yes_chosen", &[Turn(-1)], &mut shell, &mut apps);
    step("27_agent_sent", &[Turn(1), Press], &mut shell, &mut apps);
    dashboard::update(dashboard::FIELD_AGENT_NEEDS, 0, 2, 1, b"6\x1fyes,no\x1fAllow fetching https://example.com/releases/latest.json?");
    step("28_agent_needs_short", &[], &mut shell, &mut apps);
    // A timer the phone started, counting down on every page: an agent's, the menu, the resting
    // dashboard alone and with a pause and a recording beside it, and the Live page.
    dashboard::uptime(0);
    dashboard::update_feed(dashboard::FIELD_TIMERS, b"54000\x1f54598 pasta");
    step("29_agent_timer", &[], &mut shell, &mut apps);
    step("30_menu_timer", &[Turn(-1); 7], &mut shell, &mut apps);
    step("31_home_timer", &[Turn(-1)], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_TIMERS, b"54000\x1f54598 pasta\x1f57845 1h 5 min");
    dashboard::update_feed(dashboard::FIELD_PAUSE, b"934");
    step("32_home_timers_paused", &[], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_MODE, b"REC 12m - Standup");
    step("33_home_timers_paused_recording", &[], &mut shell, &mut apps);
    step("34_menu_timers_paused", &[Press], &mut shell, &mut apps);
    dashboard::update_feed(dashboard::FIELD_MODE, b"");
    dashboard::update_feed(dashboard::FIELD_PAUSE, b"");
    step("35_live_timers", &[Turn(1), Press], &mut shell, &mut apps);
    // The first runs out: the banner the firmware puts up, over the page and then put away.
    dashboard::uptime(598_400);
    let done = |shell: &mut OrangeShell| {
        let label = dashboard::timer_rings().expect("a timer that is over");
        shell.on_notify_message(orange_protocol::notify::NotifyMessage::Toast(orange_protocol::notify::NotificationToast {
            id: orange_app_sdk::OWN_TOAST_ID,
            app: orange_protocol::notify::NotifyAppKind::Calendar,
            ttl_ms: 10_000,
            sender: "Timer done".try_into().unwrap(),
            preview: label.as_str().try_into().unwrap(),
            icon_16x16: None,
        }));
    };
    done(&mut shell);
    step("36_timer_done", &[], &mut shell, &mut apps);
    step("37_timer_done_pressed", &[Press], &mut shell, &mut apps);
    // And the same on the resting dashboard, when it was the only one.
    dashboard::update_feed(dashboard::FIELD_TIMERS, b"54000\x1f54001 10 min");
    dashboard::uptime(600_000);
    step("38_home", &[Press, Turn(-1), Turn(-1)], &mut shell, &mut apps);
    done(&mut shell);
    step("39_home_timer_done", &[], &mut shell, &mut apps);
    // The Live page with lines as long as the phone sends them: each is shown whole.
    step("40_home", &[Press], &mut shell, &mut apps);
    let long = "Professor Flitwick taught charms and hexes and a good deal more besides to anyone who would sit still for an hour, truly";
    assert_eq!(long.len(), 120);
    dashboard::update_feed(dashboard::FIELD_LIVE, format!("200\x1fh\x1f54100\x1f{long}").as_bytes());
    dashboard::update_feed(dashboard::FIELD_LIVE, format!("201\x1fc\x1f54103\x1f{long}").as_bytes());
    dashboard::update_feed(dashboard::FIELD_LIVE, format!("202\x1fh\x1f54106\x1f{long}").as_bytes());
    step("41_live_long_lines", &[Press, Turn(1), Press], &mut shell, &mut apps);
}
