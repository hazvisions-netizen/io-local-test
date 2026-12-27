use std::sync::{Mutex, MutexGuard};

use super::*;
use orange_app_sdk::DashboardActionKind as Kind;

// The board is one static, as on the glasses, so these tests take turns.
static TURN: Mutex<()> = Mutex::new(());

struct Glasses {
    app: DashboardApp,
    sys: SystemSnapshot,
    anim: DefaultAnimBank,
    _turn: MutexGuard<'static, ()>,
}

/// Eight pixels a character: 61 characters to a line.
fn measure(text: &str) -> f32 {
    text.chars().count() as f32 * 8.0
}

impl Glasses {
    fn new() -> Self {
        let turn = TURN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        reset();
        let mut sys = SystemSnapshot::default();
        sys.ble_connected = true;
        sys.hour = 15;
        sys.minute = 4;
        Self {
            app: DashboardApp::new(),
            sys,
            anim: DefaultAnimBank::new(),
            _turn: turn,
        }
    }

    fn input(&mut self, input: AppInput) -> std::vec::Vec<DashboardAction> {
        let mut cmds = ShellCmdQueue::new();
        self.app.on_input(input, &self.sys, &mut self.anim, &mut cmds);
        cmds.iter()
            .filter_map(|cmd| match cmd {
                ShellCmd::SendDashboardAction(action) => Some(*action),
                _ => None,
            })
            .collect()
    }

    fn press(&mut self) -> std::vec::Vec<DashboardAction> {
        self.input(AppInput::CrownPress)
    }

    fn down(&mut self) -> std::vec::Vec<DashboardAction> {
        self.input(AppInput::CrownRotate(1))
    }

    fn up(&mut self) -> std::vec::Vec<DashboardAction> {
        self.input(AppInput::CrownRotate(-1))
    }

    /// From the dashboard, open the menu entry on row `row`.
    fn open(&mut self, row: u8) {
        assert_eq!(self.app.view(), View::Glance);
        self.press();
        for _ in 0..row {
            self.down();
        }
        self.press();
    }

    fn screen(&self) -> Screen {
        self.app.compose(&self.sys, &measure)
    }

    fn body(&self) -> std::vec::Vec<std::string::String> {
        self.screen().lines.iter().map(|line| line.text.as_str().into()).collect()
    }

    fn footer(&self) -> std::string::String {
        self.screen().footer.as_str().into()
    }
}

fn rows(field: u8, rev: u8, rows: &[&str]) {
    if rows.is_empty() {
        update(field, 0, 0, rev, b"");
    }
    for (index, row) in rows.iter().enumerate() {
        update(field, index as u8, rows.len() as u8, rev, row.as_bytes());
    }
}

fn action(kind: Kind, index: u8, rev: u8, arg: u8) -> DashboardAction {
    DashboardAction { kind, index, rev, arg }
}

#[test]
fn the_dashboard_shows_the_clock_what_lens_is_doing_and_the_top_todos() {
    let glasses = Glasses::new();
    update_feed(FIELD_MODE, b"REC 12m - Standup");
    update_feed(FIELD_TALLY, b"4 to-dos - 1 meeting written up today");
    update_feed(FIELD_AGENTS, b"Needs you: relay - 2 working");
    update_feed(FIELD_NEXT_EVENT, b"Roadmap review at 4:00 PM");
    rows(FIELD_TODO, 1, &["Send the deck\x1fTue 3:00 PM", "Call Sam\x1f", "Book flights\x1f", "Renew passport\x1f"]);
    let screen = glasses.screen();
    assert_eq!(screen.header, "3:04 - REC 12m - Standup");
    assert_eq!(
        glasses.body(),
        [
            "4 to-dos - 1 meeting written up today",
            "- Send the deck - Tue 3:00 PM",
            "- Call Sam",
            "- Book flights",
            "Roadmap review at 4:00 PM",
        ]
    );
    assert_eq!(screen.footer, "Needs you: relay - 2 working");
}

#[test]
fn something_fresh_takes_over_the_dashboard_and_midnight_reads_twelve() {
    let mut glasses = Glasses::new();
    glasses.sys.hour = 0;
    rows(FIELD_TODO, 1, &["Send the deck\x1f"]);
    update_feed(FIELD_HIGHLIGHT, b"Written up: Roadmap. We agreed to ship the relay first.");
    update_feed(FIELD_TALLY, b"1 to-do");
    assert_eq!(glasses.screen().header, "12:04 - BEACON");
    assert_eq!(
        glasses.body(),
        ["Written up: Roadmap. We agreed to ship the relay first.", "1 to-do"]
    );
}

#[test]
fn an_empty_dashboard_says_whether_the_phone_is_there() {
    let mut glasses = Glasses::new();
    assert_eq!(glasses.body(), ["Waiting for Lens on your phone."]);
    glasses.sys.ble_connected = false;
    assert_eq!(glasses.body(), ["Phone not connected. Open Lens."]);
}

#[test]
fn the_crown_reaches_every_view_and_turning_up_past_the_top_goes_back() {
    let mut glasses = Glasses::new();
    glasses.press();
    assert_eq!(glasses.app.view(), View::Menu);
    assert_eq!(glasses.body()[0], "> Dashboard");
    // The menu has nine entries and the screen five rows: the list follows the selection.
    for _ in 0..7 {
        glasses.down();
    }
    assert_eq!(glasses.body()[3..], ["> Notifications", "  Pause 30 min"]);
    glasses.press();
    assert_eq!(glasses.app.view(), View::Notices);
    assert_eq!(glasses.body(), ["Nothing from your phone yet."]);
    glasses.up();
    assert_eq!(glasses.app.view(), View::Menu);
    glasses.up();
    assert!(glasses.body().iter().any(|row| row == "> Ask"));
    for _ in 0..6 {
        glasses.up();
    }
    assert_eq!(glasses.app.view(), View::Menu);
    glasses.up();
    assert_eq!(glasses.app.view(), View::Glance);

    for (row, view) in [
        (2, View::Todos),
        (3, View::Meetings),
        (4, View::Agents),
        (5, View::Translate),
        (6, View::Ask),
    ] {
        glasses.open(row);
        assert_eq!(glasses.app.view(), view);
        glasses.up();
        assert_eq!(glasses.app.view(), View::Menu, "{view:?}");
        for _ in 0..=row {
            glasses.up();
        }
        assert_eq!(glasses.app.view(), View::Glance);
    }
}

#[test]
fn pressing_a_todo_reports_it_done_and_takes_it_off_the_list() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 7, &["Send the deck\x1f", "Call Sam\x1fWed", "Book flights\x1f"]);
    glasses.open(2);
    assert_eq!(glasses.screen().header, "TO-DOS - 3");
    assert_eq!(glasses.body(), ["> Send the deck", "  Call Sam - Wed", "  Book flights"]);
    glasses.down();
    assert_eq!(glasses.press(), [action(Kind::TodoDone, 1, 7, 0)]);
    assert_eq!(glasses.body(), ["  Send the deck", "> Book flights"]);
    assert_eq!(glasses.footer(), "Done: Call Sam");

    // The rows no longer match what the phone has, so a second press waits for its next list.
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.footer(), "Updating. Try again.");
    rows(FIELD_TODO, 8, &["Send the deck\x1f", "Book flights\x1f"]);
    assert_eq!(glasses.press(), [action(Kind::TodoDone, 1, 8, 0)]);
    assert_eq!(glasses.body(), ["> Send the deck"]);
}

#[test]
fn nothing_is_reported_while_a_new_list_is_still_arriving() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &["a\x1f", "b\x1f"]);
    glasses.open(2);
    update(FIELD_TODO, 0, 2, 2, b"c\x1f");
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.body(), ["> c", "  b"]);
    update(FIELD_TODO, 1, 2, 2, b"d\x1f");
    assert_eq!(glasses.press(), [action(Kind::TodoDone, 0, 2, 0)]);
}

#[test]
fn without_the_phone_nothing_is_reported_or_changed() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &["Send the deck\x1f"]);
    glasses.open(2);
    glasses.sys.ble_connected = false;
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.body(), ["> Send the deck"]);
    assert_eq!(glasses.footer(), "Phone not connected.");
}

#[test]
fn a_meeting_shows_its_summary_and_a_press_swaps_to_its_action_items() {
    let mut glasses = Glasses::new();
    rows(
        FIELD_MEETING,
        3,
        &["Tue 3:00 PM\x1fRoadmap\x1fWe agreed the plan.", "Mon 9:30 AM\x1fStandup\x1fNothing blocked."],
    );
    update(FIELD_MEETING_ACTIONS, 0, 2, 3, b"Send the deck. Book the room.");
    glasses.open(3);
    assert_eq!(glasses.screen().header, "MEETING 1/2 - Tue 3:00 PM");
    assert_eq!(glasses.body(), ["Roadmap", "We agreed the plan."]);
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.body(), ["Roadmap", "Send the deck. Book the room."]);
    glasses.down();
    assert_eq!(glasses.screen().header, "MEETING 2/2 - Mon 9:30 AM");
    assert_eq!(glasses.body(), ["Standup", "Nothing blocked."]);
    glasses.press();
    assert_eq!(glasses.body(), ["Standup", "No action items."]);
}

fn with_agents(glasses: &mut Glasses) {
    rows(FIELD_AGENT, 5, &["blocked\x1frelay", "working\x1fglasses firmware"]);
    update_feed(FIELD_QUICK_REPLIES, b"Yes\x1fContinue\x1fNo\x1fStop");
    glasses.open(4);
}

#[test]
fn opening_an_agent_asks_for_what_it_said_and_offers_ways_to_answer() {
    let mut glasses = Glasses::new();
    with_agents(&mut glasses);
    assert_eq!(glasses.body(), ["> relay - needs you", "  glasses firmware - working"]);
    glasses.down();
    assert_eq!(glasses.press(), [action(Kind::AgentOpen, 1, 5, 0)]);
    assert_eq!(glasses.screen().header, "glasses firmware - working");
    assert_eq!(glasses.body(), ["Reading what it said...", "[Speak]  Yes  Continue  No  Stop  Output"]);
    update(FIELD_AGENT_REPLY, 1, 2, 5, b"All 14 emulator tests pass.");
    assert_eq!(glasses.body()[0], "All 14 emulator tests pass.");

    glasses.down();
    glasses.down();
    assert_eq!(glasses.body()[1], "Speak  Yes  [Continue]  No  Stop  Output");
    assert_eq!(glasses.press(), [action(Kind::AgentReply, 1, 5, 1)]);
    assert_eq!(glasses.footer(), "Sent: Continue");
    for _ in 0..9 {
        glasses.down();
    }
    assert_eq!(glasses.body()[1], "Speak  Yes  Continue  No  Stop  [Output]");
    for _ in 0..5 {
        glasses.up();
    }
    assert_eq!(glasses.app.view(), View::Agent);
    glasses.up();
    assert_eq!(glasses.app.view(), View::Agents);
}

#[test]
fn speaking_to_an_agent_goes_listen_draft_send() {
    let mut glasses = Glasses::new();
    with_agents(&mut glasses);
    glasses.press();
    assert_eq!(glasses.press(), [action(Kind::Listen, 0, 5, 1)]);

    update_feed(FIELD_VOICE, b"listening");
    assert_eq!(glasses.screen().header, "SPEAK - relay");
    assert_eq!(glasses.body()[0], "Listening on your phone...");
    assert_eq!(glasses.press(), [action(Kind::StopListening, 0, 0, 0)]);

    update_feed(FIELD_VOICE, b"thinking");
    assert_eq!(glasses.press(), []);

    update_feed(FIELD_VOICE, b"idle");
    update_feed(FIELD_DRAFT, b"Yes, go ahead and merge it.");
    assert_eq!(glasses.body(), ["Yes, go ahead and merge it."]);
    assert_eq!(glasses.footer(), "Press: send - turn: discard");
    assert_eq!(glasses.press(), [action(Kind::SendDraft, 0, 0, 0)]);
    assert_eq!(glasses.footer(), "Sending...");

    update_feed(FIELD_DRAFT, b"");
    assert_eq!(glasses.screen().header, "relay - needs you");
}

#[test]
fn turning_the_crown_throws_a_draft_away_and_a_tap_on_the_temple_does_not() {
    let mut glasses = Glasses::new();
    glasses.open(6);
    assert_eq!(glasses.press(), [action(Kind::Listen, 0, 0, 0)]);
    update_feed(FIELD_DRAFT, b"What is on my calendar tomorrow?");
    assert_eq!(glasses.screen().header, "SPEAK - ASK");
    assert_eq!(glasses.down(), [action(Kind::DiscardDraft, 0, 0, 0)]);
    assert_eq!(glasses.app.view(), View::Ask);

    update_feed(FIELD_DRAFT, b"");
    update_feed(FIELD_VOICE, b"listening");
    let mut cmds = ShellCmdQueue::new();
    glasses.app.on_input(AppInput::TempleTap, &glasses.sys, &mut glasses.anim, &mut cmds);
    // A jolt taken for a tap on the temple (pressing the crown causes one) changes nothing.
    assert!(cmds.is_empty());
    assert_eq!(glasses.app.view(), View::Ask);

    // Nor does it stop a translation.
    update_feed(FIELD_VOICE, b"translating");
    glasses.app.on_input(AppInput::TempleTap, &glasses.sys, &mut glasses.anim, &mut cmds);
    assert!(cmds.is_empty());
}

#[test]
fn ask_shows_the_last_question_and_answer() {
    let mut glasses = Glasses::new();
    glasses.open(6);
    assert_eq!(glasses.body(), ["Ask a question out loud. Your phone listens."]);
    update_feed(FIELD_LAST_QUESTION, b"What is on my calendar tomorrow?");
    update_feed(FIELD_LAST_ANSWER, b"Two things: standup at 10 and the roadmap review at 4.");
    assert_eq!(
        glasses.body(),
        ["What is on my calendar tomorrow?", "Two things: standup at 10 and the roadmap review at 4."]
    );
}

#[test]
fn translate_is_switched_on_and_off_by_a_press_and_off_by_leaving() {
    let mut glasses = Glasses::new();
    glasses.open(5);
    assert_eq!(glasses.screen().header, "TRANSLATE - off");
    assert_eq!(glasses.press(), [action(Kind::Translate, 0, 0, 1)]);
    update_feed(FIELD_VOICE, b"translating");
    update_feed(FIELD_TRANSLATION, b"Where is the station?");
    update_feed(FIELD_HEARD, b"Wo ist der Bahnhof?");
    assert_eq!(glasses.screen().header, "TRANSLATE - listening on phone");
    assert_eq!(glasses.body(), ["Where is the station?", "Wo ist der Bahnhof?"]);
    assert_eq!(glasses.press(), [action(Kind::Translate, 0, 0, 0)]);
    assert_eq!(glasses.up(), [action(Kind::Translate, 0, 0, 0)]);
    assert_eq!(glasses.app.view(), View::Menu);
}

#[test]
fn the_phone_status_line_shows_until_the_glasses_have_something_to_say() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &["a\x1f"]);
    glasses.open(2);
    update_feed(FIELD_STATUS, b"Can't reach the desktop.");
    assert_eq!(glasses.footer(), "Can't reach the desktop.");
    glasses.press();
    assert_eq!(glasses.footer(), "Done: a");
    let mut cmds = ShellCmdQueue::new();
    glasses.app.tick(3.5, &glasses.sys, &mut glasses.anim, &mut cmds);
    assert_eq!(glasses.footer(), "Can't reach the desktop.");
}

#[test]
fn opening_the_app_asks_the_phone_for_everything_once_it_is_connected() {
    let mut glasses = Glasses::new();
    glasses.sys.ble_connected = false;
    glasses.app.on_enter(&glasses.sys);
    let mut cmds = ShellCmdQueue::new();
    glasses.app.tick(0.1, &glasses.sys, &mut glasses.anim, &mut cmds);
    assert!(cmds.is_empty());
    glasses.sys.ble_connected = true;
    glasses.app.tick(0.1, &glasses.sys, &mut glasses.anim, &mut cmds);
    glasses.app.tick(0.1, &glasses.sys, &mut glasses.anim, &mut cmds);
    assert!(matches!(
        cmds.as_slice(),
        [ShellCmd::SendDashboardAction(DashboardAction { kind: Kind::Refresh, .. })]
    ));
}

#[test]
fn long_text_wraps_at_words_and_ends_with_dots_when_it_runs_out_of_room() {
    let mut glasses = Glasses::new();
    with_agents(&mut glasses);
    glasses.press();
    update(FIELD_AGENT_REPLY, 0, 2, 5, "word ".repeat(60).as_bytes());
    let body = glasses.body();
    assert_eq!(body.len(), 5);
    for line in &body {
        assert!(measure(line) <= TEXT_WIDTH, "{line:?}");
        assert!(!line.starts_with(' ') && !line.ends_with(' '));
    }
    assert_eq!(body[0], "word ".repeat(12).trim_end());
    assert!(body[3].starts_with("word word") && body[3].ends_with("..."));
    assert!(body[4].starts_with("[Speak]"));

    // One unbroken run wider than the screen is cut, not dropped.
    update(FIELD_AGENT_REPLY, 0, 2, 5, "x".repeat(200).as_bytes());
    let body = glasses.body();
    assert!(body[0].ends_with("...") && measure(&body[0]) <= TEXT_WIDTH);
    assert_eq!(body.len(), 2);
}

#[test]
fn rows_wider_than_the_screen_are_cut_with_dots_and_multibyte_text_is_safe() {
    let mut glasses = Glasses::new();
    let long = "é".repeat(40) + "\x1fTue";
    rows(FIELD_TODO, 1, &[&long, "ok\x1f"]);
    glasses.open(2);
    let body = glasses.body();
    assert!(body[0].starts_with("> ééé"));
    assert!(measure(&body[0]) <= TEXT_WIDTH);
    update_feed(FIELD_STATUS, "status ".repeat(20).as_bytes());
    assert!(glasses.footer().ends_with("..."));
    assert!(measure(&glasses.footer()) <= TEXT_WIDTH);
}

#[test]
fn the_weather_icon_follows_the_words_and_the_time_of_day() {
    use super::Sky;
    for (words, hour, sky) in [
        ("Clear", 12, Sky::Sun),
        ("Clear", 23, Sky::Moon),
        ("Mostly Clear", 5, Sky::PartCloud),
        ("Partly Cloudy", 12, Sky::PartCloud),
        ("Mostly Cloudy", 12, Sky::Cloud),
        ("Heavy Rain", 12, Sky::Rain),
        ("Rain in 12 min", 12, Sky::Rain),
        ("Thunderstorms", 12, Sky::Storm),
        ("Snow", 12, Sky::Snow),
        ("Foggy", 12, Sky::Fog),
        ("", 12, Sky::Sun),
    ] {
        assert_eq!(Sky::of(words, hour), sky, "{words} at {hour}");
    }
}

#[test]
fn an_agents_output_opens_at_its_newest_lines_and_the_crown_scrolls_it() {
    let mut glasses = Glasses::new();
    with_agents(&mut glasses);
    glasses.press();
    for _ in 0..5 {
        glasses.down();
    }
    assert!(glasses.press().is_empty(), "the output is already on its way; opening it asks for nothing");
    assert_eq!(glasses.app.view(), View::Output);
    assert_eq!(glasses.body(), ["Reading its window..."]);

    let lines: std::vec::Vec<std::string::String> = (1..=12).map(|n| format!("line {n}")).collect();
    let borrowed: std::vec::Vec<&str> = lines.iter().map(|line| line.as_str()).collect();
    rows(FIELD_AGENT_OUTPUT, 1, &borrowed);
    assert_eq!(glasses.screen().header, "relay - lines 8-12 of 12");
    assert_eq!(glasses.body(), ["line 8", "line 9", "line 10", "line 11", "line 12"]);
    glasses.up();
    assert_eq!(glasses.body()[0], "line 5");
    for _ in 0..5 {
        glasses.up();
    }
    assert_eq!(glasses.body()[0], "line 1");
    assert_eq!(glasses.app.view(), View::Output, "turning up past the top stays put");
    for _ in 0..9 {
        glasses.down();
    }
    assert_eq!(glasses.body()[4], "line 12");

    // A newer, shorter window replaces the old one whole.
    rows(FIELD_AGENT_OUTPUT, 2, &["only line"]);
    assert_eq!(glasses.body(), ["only line"]);
    glasses.press();
    assert_eq!(glasses.app.view(), View::Agent);
}

#[test]
fn a_route_puts_the_map_data_on_the_board_and_bad_data_is_dropped() {
    let _glasses = Glasses::new();
    assert_eq!(board().nav(), "");
    update_feed(FIELD_NAV, b"670 ft\x1fTurn left\x1f2.7 mi\x1f\x1fto Costco\x1fleft");
    update_feed(FIELD_NAV_POSE, b"8090007f");
    assert_eq!(board().pose(), Some(Pose { at: (0x80, 0x90), cos: 0, sin: 127 }));
    update_feed(FIELD_NAV_POSE, b"80zz007f");
    assert_eq!(board().pose(), None, "a pose that is not hex is no pose");
    update_feed(FIELD_NAV_ROUTE, b"80808090ff00zzzz1234");
    assert_eq!(board().route(), [(0x80, 0x80), (0x80, 0x90), (0xff, 0x00)], "stops at the first bad point");
    rows(FIELD_NAV_ROAD, 1, &["080809080", "3101020", "9"]);
    let roads = board().roads();
    assert_eq!(roads.len(), 3);
    assert_eq!((roads[0].kind, roads[0].points.as_slice()), (0, &[(0x80, 0x80), (0x90, 0x80)][..]));
    assert_eq!((roads[1].kind, roads[1].points.len()), (3, 1));
    assert_eq!((roads[2].kind, roads[2].points.len()), (3, 0), "an unknown size counts as the smallest");
    update(FIELD_NAV_ROAD, 0, 0, 2, b"");
    assert!(board().roads().is_empty());
}

#[test]
fn the_map_turns_so_the_way_the_wearer_faces_is_up() {
    let here = (128, 128);
    let near = |a: (f32, f32), b: (f32, f32)| (a.0 - b.0).abs() < 0.2 && (a.1 - b.1).abs() < 0.2;
    // Facing north: a point 50 m north is straight up, one 50 m east is to the right.
    let north = Pose { at: here, cos: 127, sin: 0 };
    assert!(near(on_lens((128, 138), north, 100.0, 100.0), (100.0, 88.0)));
    assert!(near(on_lens((138, 128), north, 100.0, 100.0), (112.0, 100.0)));
    // Facing east: the point to the east is now straight up, and north is to the left.
    let east = Pose { at: here, cos: 0, sin: 127 };
    assert!(near(on_lens((138, 128), east, 100.0, 100.0), (100.0, 88.0)));
    assert!(near(on_lens((128, 138), east, 100.0, 100.0), (88.0, 100.0)));
}

/// Draw the current view through the glasses' own command encoder and report how many of the
/// command buffer's words one eye takes, and whether it ran out.
fn encoded(glasses: &mut Glasses, font: &[u8]) -> (usize, bool) {
    use orange_font::{GlyphAtlas, TtfFont};
    use orange_gpu::cmdbuf::{CommandBuffer, StereoTrack, TessConfig};
    use orange_gpu::{GPU_CMD_WORDS, GPU_GRAD_SLOTS, GPU_L8_STRIDE, GPU_VIEWPORT_H, GPU_VIEWPORT_W, Gpu25DRecorder, SurfaceDesc, TargetFormat};
    use orange_gpu_backend::{Gc265Backend, GpuMaskTextures};
    let ttf = TtfFont::parse(font).unwrap();
    let mut cmd_buf = Box::new(CommandBuffer::<GPU_CMD_WORDS>::new());
    let mut ramps = [[0u8; 256]; GPU_GRAD_SLOTS];
    let mut atlas = Box::new(GlyphAtlas::<512, 512, 512>::new());
    let masks = Box::new(GpuMaskTextures::new_populated());
    let mut stereo = StereoTrack::new();
    stereo.reset(true);
    let tess = TessConfig::for_dimensions(GPU_VIEWPORT_W as u16, GPU_VIEWPORT_H as u16);
    let target = SurfaceDesc {
        bus_addr: 0x2110_0000,
        width: GPU_VIEWPORT_W as u16,
        height: GPU_VIEWPORT_H as u16,
        stride: GPU_L8_STRIDE as u32,
        format: TargetFormat::L8,
    };
    let addrs: [u32; GPU_GRAD_SLOTS] = core::array::from_fn(|i| 0x2113_0000 + (i as u32) * 0x100);
    let mut rec = Gpu25DRecorder::new(&mut cmd_buf, &mut ramps, addrs, target, tess).with_stereo_track(&mut stereo);
    rec.begin_frame(0.0, 0.0);
    let overflow = {
        let mut backend = Gc265Backend::new(
            &mut rec,
            &mut atlas,
            0x2114_0000,
            masks.radial.source_desc(0x2118_0000),
            masks.edge_fade.source_desc(0x2118_1000),
        )
        .with_font(&ttf, font);
        backend.clear(0);
        {
            let mut painter = StereoPainter::new(&mut backend);
            let mut hits = HitTable::<32>::new();
            glasses.app.render(&mut painter, &glasses.sys, &mut glasses.anim, &mut hits);
        }
        backend.had_overflow()
    };
    let _ = rec.finish_commands();
    (rec.cmd_buf().len_words(), overflow)
}

#[test]
fn every_view_at_its_fullest_fits_the_glasses_command_buffer() {
    let Some(font) = std::env::var_os("ORANGE_TEST_FONT").and_then(|path| std::fs::read(path).ok()) else {
        eprintln!("skipped: set ORANGE_TEST_FONT to a .ttf file");
        return;
    };
    let wide = "The quick brown fox jumps over the lazy dog and keeps going for a while longer";
    let mut glasses = Glasses::new();
    update_feed(FIELD_MODE, b"All-day listening on");
    update_feed(FIELD_WEATHER, b"Thunderstorms 58 - high 61 low 49");
    update_feed(FIELD_NEXT_EVENT, wide.as_bytes());
    update_feed(FIELD_AGENTS, b"3 agents need you - 4 done - 2 working");
    let many: std::vec::Vec<std::string::String> = (0..12).map(|n| format!("{wide} {n}")).collect();
    let many: std::vec::Vec<&str> = many.iter().map(|row| &row[..60]).collect();
    rows(FIELD_TODO, 1, &many[..8]);
    let long_note = format!("{wide} {wide} {wide}");
    let mut worst = (0usize, "");
    let mut check = |glasses: &mut Glasses, name: &'static str| {
        let (words, overflow) = encoded(glasses, &font);
        eprintln!("{name}: {words} of {} words", orange_gpu::GPU_CMD_WORDS);
        assert!(!overflow, "{name} overflowed the command buffer");
        if words > worst.0 {
            worst = (words, name);
        }
    };
    // The resting dashboard with everything on it at once: a meeting on, six more on the day
    // bar, rain in every slot of the hour, two long rows, a long note and a low battery.
    glasses.sys.hour = 15;
    glasses.sys.battery_left_pct = 9;
    let agenda: std::vec::Vec<std::string::String> = (0..6).map(|n| format!("{} {} 899 {}", 890 + n * 40, 929 + n * 40, &wide[..40])).collect();
    update_feed(FIELD_AGENDA, agenda.join("\n").as_bytes());
    update_feed(FIELD_RAIN, b"900 999999999999");
    update_feed(FIELD_SUN, b"1200");
    update_feed(FIELD_PLACE, b"A Town With A Very Long Name Here");
    update_feed(FIELD_HIGHLIGHT, long_note.as_bytes());
    check(&mut glasses, "home");
    for n in 0..8 {
        notified("Outlook", "Somebody With A Long Name", wide, 890 + n);
    }
    check(&mut glasses, "home with notifications");
    glasses.press();
    assert_eq!(glasses.app.view(), View::Notices);
    check(&mut glasses, "notifications");
    drop(glasses);
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &many[..8]);
    glasses.press();
    check(&mut glasses, "menu");
    drop(glasses);
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &many[..8]);
    glasses.open(2);
    assert_eq!(glasses.app.view(), View::Todos);
    check(&mut glasses, "todos");
    drop(glasses);
    let mut glasses = Glasses::new();
    let agents: std::vec::Vec<std::string::String> = (0..11).map(|n| format!("working\x1fAgent number {n} with a long name")).collect();
    let agents: std::vec::Vec<&str> = agents.iter().map(|row| row.as_str()).collect();
    rows(FIELD_AGENT, 5, &agents);
    update_feed(FIELD_QUICK_REPLIES, b"Yes\x1fContinue\x1fNo\x1fStop");
    glasses.open(4);
    check(&mut glasses, "agents");
    glasses.press();
    let long: std::string::String = core::iter::repeat(wide).take(4).collect::<std::vec::Vec<_>>().join(" ");
    update_feed(FIELD_AGENT_REPLY, &long.as_bytes()[..230]);
    check(&mut glasses, "agent");
    let command: std::string::String = core::iter::repeat("cargo build --release && ./deploy.sh --force").take(6).collect::<std::vec::Vec<_>>().join(" ");
    update(FIELD_AGENT, 0, 11, 5, b"blocked\x1fAgent number 0 with a long name");
    update(FIELD_AGENT_NEEDS, 0, 11, 5, format!("9\x1fyes,continue,no,stop\x1f{}", &command[..240]).as_bytes());
    update_feed(FIELD_PAUSE, b"1000");
    glasses.tick(0.5);
    assert_eq!(glasses.body().len(), 5);
    check(&mut glasses, "agent waiting on an answer, paused");
    update(FIELD_AGENT_NEEDS, 0, 11, 5, b"");
    update_feed(FIELD_PAUSE, b"");
    glasses.tick(0.5);
    for _ in 0..5 {
        glasses.down();
    }
    glasses.press();
    let output: std::vec::Vec<&str> = (0..60).map(|_| &wide[..64]).collect();
    rows(FIELD_AGENT_OUTPUT, 1, &output);
    assert_eq!(glasses.app.view(), View::Output);
    check(&mut glasses, "output");

    drop(glasses);
    let mut glasses = Glasses::new();
    update_feed(FIELD_NAV, b"670 ft\x1fTurn left onto Northwest Something Boulevard\x1f2.7 mi - 8 min - ETA 10:53 PM\x1fright onto Oak Ave\x1fto City Library\x1fleft");
    update_feed(FIELD_NAV_POSE, b"80807f00");
    let zigzag = |kind: char, row: usize, points: usize| -> std::string::String {
        let mut text = std::string::String::from(kind);
        for point in 0..points {
            text.push_str(&format!("{:02x}{:02x}", 96 + point * 2, 100 + row + (point % 2) * 3));
        }
        text
    };
    let roads: std::vec::Vec<std::string::String> = (0..60).map(|row| zigzag('3', row, 32)).collect();
    let roads: std::vec::Vec<&str> = roads.iter().map(|row| row.as_str()).collect();
    rows(FIELD_NAV_ROAD, 1, &roads);
    let route = zigzag(' ', 20, 64);
    update_feed(FIELD_NAV_ROUTE, route.trim().as_bytes());
    check(&mut glasses, "driving, 60 roads of 32 points");
    eprintln!("fullest: {} at {} words", worst.1, worst.0);
}

fn at(glasses: &mut Glasses, hour: u8, minute: u8) -> home::Home {
    glasses.sys.hour = hour;
    glasses.sys.minute = minute;
    home::home(board(), &glasses.sys)
}

#[test]
fn the_home_screen_counts_down_to_the_next_meeting_from_its_own_clock() {
    let mut glasses = Glasses::new();
    glasses.sys.battery_left_pct = 80;
    glasses.sys.battery_right_pct = 80;
    update_feed(FIELD_AGENDA, b"870 900 - Standup\n960 1020 935 Roadmap review\nnot an entry\n1100 1130 - Late one");
    update_feed(FIELD_MODE, b"REC 12m");

    let home = at(&mut glasses, 15, 4);
    assert_eq!((home.clock.as_str(), home.half), ("3:04", "PM"));
    assert_eq!((home.label, home.title.as_str()), ("NEXT", "Roadmap review"));
    assert_eq!(home.sub, "in 56 min - leave by 3:35");
    assert!((home.progress.unwrap() - 4.0 / 60.0).abs() < 0.001);
    assert_eq!(home.corner, "REC 12m");
    // The working day runs 8 to 6: 3:04 is 424 of its 600 minutes, and the meetings are marked.
    assert!((home.day.unwrap() - 424.0 / 600.0).abs() < 0.001);
    assert_eq!(home.ticks.len(), 2);

    assert_eq!(at(&mut glasses, 15, 40).sub, "in 20 min - leave now");
    assert_eq!(at(&mut glasses, 14, 40).label, "NOW");
    let home = at(&mut glasses, 14, 52);
    assert_eq!((home.label, home.title.as_str(), home.sub.as_str()), ("NOW", "Standup", "ends in 8 min - then Roadmap review"));
    assert!((home.progress.unwrap() - 22.0 / 30.0).abs() < 0.001);
    let home = at(&mut glasses, 17, 10);
    assert_eq!((home.title.as_str(), home.sub.as_str(), home.progress), ("Late one", "in 1h 10m - at 6:20 PM", None));

    // After the last one, the phone's own line (which may be about tomorrow), then nothing.
    update_feed(FIELD_NEXT_EVENT, "Next: Dentist \u{b7} Wed 9:00 AM".as_bytes());
    let home = at(&mut glasses, 19, 0);
    assert_eq!((home.label, home.title.as_str(), home.sub.as_str(), home.day), ("NEXT", "Dentist", "Wed 9:00 AM", None));
    update_feed(FIELD_NEXT_EVENT, b"");
    assert_eq!(at(&mut glasses, 19, 0).title, "Nothing scheduled");
    glasses.sys.ble_connected = false;
    assert_eq!(at(&mut glasses, 19, 0).title, "Not connected");
}

#[test]
fn the_home_screen_leaves_out_what_is_as_usual() {
    let mut glasses = Glasses::new();
    glasses.sys.battery_left_pct = 80;
    glasses.sys.battery_right_pct = 15;
    update_feed(FIELD_MODE, b"REC 12m");
    update_feed(FIELD_WEATHER, "64\u{b0}F Clear \u{b7} H 68\u{b0} L 54\u{b0}".as_bytes());
    update_feed(FIELD_SUN, b"991");
    update_feed(FIELD_PLACE, "Z\u{fc}rich".as_bytes());
    let home = at(&mut glasses, 15, 4);
    assert_eq!(home.place, "Zrich");
    // A low battery takes the corner from what the phone is doing.
    assert_eq!((home.corner.as_str(), home.corner_bright), ("Battery 15%", true));
    assert_eq!((home.degrees.as_str(), home.sky.as_str(), home.range.as_str()), ("64", "Clear", "H 68 L 54"));
    assert_eq!((home.rain.clone(), home.sunset.as_str()), (None, "Sunset 4:31 PM"));
    assert_eq!(at(&mut glasses, 17, 0).sunset, "");
    assert!(home.rows.is_empty() && home.foot.is_empty());

    // Rain: forecast at 2:50 for the hour after. By 3:04 two slots of it have gone by.
    update_feed(FIELD_WEATHER, "Rain in 20 min \u{b7} 58\u{b0}F".as_bytes());
    update_feed(FIELD_RAIN, b"890 000000257986");
    let home = at(&mut glasses, 15, 4);
    let rain = home.rain.unwrap();
    assert_eq!((home.degrees.as_str(), rain.words.as_str()), ("58", "Rain in 20 min"));
    // The same line with the mark turned into a dash, as an older Lens sends it.
    update_feed(FIELD_WEATHER, "Rain in 20 min - 58\u{b0}F".as_bytes());
    assert_eq!(at(&mut glasses, 15, 4).degrees.as_str(), "58");
    assert_eq!(rain.bars, [0, 0, 0, 0, 2, 5, 7, 9, 8, 6, 0, 0]);
    assert_eq!(at(&mut glasses, 15, 31).rain.unwrap().words, "Rain for 20 min");
    assert_eq!(at(&mut glasses, 16, 0).rain, None);
}

#[test]
fn an_agent_that_is_waiting_comes_before_the_todos_and_new_notifications_before_notes() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &["Send the deck\x1foverdue 2h", "Call Sam\x1ftmrw", "Book flights\x1f"]);
    update_feed(FIELD_HIGHLIGHT, b"Written up: Standup.");
    let home = at(&mut glasses, 15, 4);
    assert_eq!(home.section, "REMINDERS");
    assert_eq!(home.rows.iter().map(|row| (row.text.as_str(), row.when.as_str())).collect::<std::vec::Vec<_>>(), [("Send the deck", "overdue 2h"), ("Call Sam", "tmrw")]);
    assert_eq!((home.foot_label.as_str(), home.foot.as_str()), ("JUST NOW", "Written up: Standup."));

    update_feed(FIELD_AGENTS, b"Needs you: relay - 2 working");
    notified("Outlook", "Dana Wu", "Re: budget", 890);
    notified("Teams", "Priya", "Can you join the 4pm early?", 902);
    let home = at(&mut glasses, 15, 4);
    assert_eq!(home.section, "NEEDS YOU");
    assert_eq!((home.rows[0].urgent, home.rows[0].text.as_str(), home.rows[1].text.as_str()), (true, "relay is waiting for you", "Send the deck"));
    assert_eq!((home.foot_label.as_str(), home.foot.as_str()), ("2 NEW", "Teams: Priya, Outlook: Dana Wu"));

    // A press with something new goes straight to the history, newest first, and counts it read.
    glasses.press();
    assert_eq!(glasses.screen().header, "NOTIFICATIONS - 2");
    assert_eq!(glasses.body(), ["> Teams - Priya - 2 min", "Can you join the 4pm early?", "  Outlook - Dana Wu - 14 min"]);
    glasses.down();
    assert_eq!(glasses.body(), ["  Teams - Priya - 2 min", "> Outlook - Dana Wu - 14 min", "Re: budget"]);
    glasses.press();
    assert_eq!(glasses.app.view(), View::Glance);
    assert_eq!(at(&mut glasses, 15, 4).foot_label, "JUST NOW");
    glasses.press();
    assert_eq!(glasses.app.view(), View::Menu);
}

#[test]
fn only_the_newest_eight_notifications_are_kept() {
    let _glasses = Glasses::new();
    for n in 0..11u16 {
        notified("Mail", &format!("Sender {n}"), "", n);
    }
    assert_eq!(board().notices().len(), 8);
    assert_eq!((board().notices()[0].from.as_str(), board().notices()[7].from.as_str()), ("Sender 10", "Sender 3"));
    assert_eq!(board().unread(), 8);
}

#[test]
fn a_long_press_goes_back_to_the_dashboard_and_only_there_lets_the_display_sleep() {
    let mut glasses = Glasses::new();
    let mut cmds = ShellCmdQueue::new();
    // Already on the dashboard: nothing to go back to.
    assert!(!glasses.app.go_home(&glasses.sys.clone(), &mut cmds));

    glasses.open(5);
    glasses.press();
    update_feed(FIELD_VOICE, b"translating");
    let sys = glasses.sys.clone();
    assert!(glasses.app.go_home(&sys, &mut cmds));
    assert_eq!(glasses.app.view(), View::Glance);
    // Leaving Translate this way stops the phone listening, as leaving it any other way does.
    assert_eq!(cmds.len(), 1);
    assert!(!glasses.app.go_home(&sys, &mut cmds));
}

fn hear(seq: u8, kind: &str, time: u32, words: &str) {
    update_feed(FIELD_LIVE, format!("{seq}\x1f{kind}\x1f{time}\x1f{words}").as_bytes());
}

/// Forty seconds of talk, a line every five, with a card in the middle of it.
fn talk() {
    for n in 0..9u32 {
        hear(n as u8, "h", 54_000 + n * 5, &format!("heard at {}", n * 5));
        if n == 4 {
            hear(100, "c", 54_021, "A card at 21");
        }
    }
}

impl Glasses {
    fn tick(&mut self, seconds: f32) {
        let mut cmds = ShellCmdQueue::new();
        let mut left = seconds;
        while left > 0.0 {
            self.app.tick(left.min(0.5), &self.sys, &mut self.anim, &mut cmds);
            left -= 0.5;
        }
    }
}

#[test]
fn an_empty_live_page_says_what_will_show_there_and_how_to_leave() {
    let mut glasses = Glasses::new();
    glasses.press();
    glasses.down();
    assert_eq!(glasses.body()[1], "> Live");
    glasses.press();
    assert_eq!(glasses.app.view(), View::Live);
    let screen = glasses.screen();
    assert_eq!(screen.header, "LIVE");
    assert_eq!(
        glasses.body(),
        ["Nothing heard yet.", "What is said near your phone shows here, and cards as they", "come up."]
    );
    assert_eq!(screen.footer, "Press: menu");
    // Nothing to go back through: the crown does nothing, and a press leaves.
    glasses.up();
    glasses.down();
    assert_eq!((glasses.app.view(), glasses.app.rewound_s()), (View::Live, 0));
    glasses.press();
    assert_eq!(glasses.app.view(), View::Menu);
    assert_eq!(glasses.body()[1], "> Live");
}

#[test]
fn the_live_page_shows_the_newest_lines_and_marks_the_cards() {
    let mut glasses = Glasses::new();
    glasses.open(1);
    hear(0, "h", 54_000, "so the plan is to ship the relay first");
    hear(1, "c", 54_002, "Idempotent: doing it twice is the same as doing it once.");
    hear(2, "t", 54_003, "Sam: send the deck by Thursday");
    hear(3, "r", 54_004, "Dentist at 4");
    assert_eq!(
        glasses.body(),
        [
            "so the plan is to ship the relay first",
            "* Idempotent: doing it twice is the same as doing it once.",
            "[ ] Sam: send the deck by Thursday",
            "(!) Dentist at 4",
        ]
    );
    let tones: std::vec::Vec<Tone> = glasses.screen().lines.iter().map(|line| line.tone).collect();
    assert_eq!(tones, [Tone::Dim, Tone::Bright, Tone::Bright, Tone::Bright]);
    assert_eq!(glasses.footer(), "Turn up: rewind 15 s - press: menu");
    // More than the page holds: the oldest go off the top, whole lines at a time.
    talk();
    assert_eq!(glasses.body().last().unwrap(), "heard at 40");
    assert!(!glasses.body().iter().any(|row| row.contains("Dentist")));
}

#[test]
fn the_crown_rewinds_the_live_page_fifteen_seconds_a_click_and_comes_back() {
    let mut glasses = Glasses::new();
    talk();
    glasses.open(1);
    let last = |glasses: &Glasses| glasses.body().last().unwrap().clone();
    assert_eq!((last(&glasses), glasses.app.rewound_s()), ("heard at 40".into(), 0));
    // Forward from now is nowhere to go.
    glasses.down();
    assert_eq!(glasses.app.rewound_s(), 0);

    assert!(glasses.up().is_empty(), "rewinding asks the phone for nothing");
    assert_eq!((last(&glasses), glasses.app.rewound_s()), ("heard at 25".into(), 15));
    assert_eq!(glasses.screen().header, "LIVE - REWIND -15s");
    assert_eq!(glasses.footer(), "Turn: 15 s steps - press: back to live");
    glasses.up();
    assert_eq!((last(&glasses), glasses.app.rewound_s()), ("heard at 10".into(), 30));
    // What arrives meanwhile does not move the page.
    hear(50, "h", 54_047, "said while looking back");
    assert_eq!(last(&glasses), "heard at 10");
    glasses.down();
    assert_eq!((last(&glasses), glasses.app.rewound_s()), ("heard at 25".into(), 15));
    glasses.down();
    assert_eq!((last(&glasses), glasses.app.rewound_s()), ("said while looking back".into(), 0));
    assert_eq!(glasses.screen().header, "LIVE");

    // No further back than the oldest line kept: 47 seconds is four clicks, the last a short one.
    for _ in 0..5 {
        glasses.up();
    }
    assert_eq!(glasses.app.rewound_s(), 60);
    assert_eq!(glasses.body(), ["heard at 0"]);
    assert_eq!(glasses.screen().header, "LIVE - REWIND -1m");
    assert_eq!(glasses.footer(), "That is as far back as it goes.");
    assert_eq!(glasses.app.view(), View::Live);
}

#[test]
fn a_rewound_live_page_goes_back_to_now_by_a_press_or_by_itself() {
    let mut glasses = Glasses::new();
    talk();
    glasses.open(1);
    glasses.up();
    glasses.up();
    assert_eq!(glasses.app.rewound_s(), 30);
    glasses.press();
    assert_eq!((glasses.app.view(), glasses.app.rewound_s()), (View::Live, 0));
    assert_eq!(glasses.body().last().unwrap(), "heard at 40");

    glasses.up();
    glasses.tick(19.0);
    assert_eq!(glasses.app.rewound_s(), 15);
    // A click starts the wait again.
    glasses.up();
    glasses.tick(19.0);
    assert_eq!(glasses.app.rewound_s(), 30);
    glasses.tick(1.5);
    assert_eq!(glasses.app.rewound_s(), 0);
    assert_eq!(glasses.body().last().unwrap(), "heard at 40");
    // Following, a press leaves for the menu, on the row it came from.
    glasses.press();
    assert_eq!(glasses.app.view(), View::Menu);
    assert_eq!(glasses.body()[1], "> Live");
    // Opened again it follows, whatever it was left at.
    glasses.press();
    glasses.up();
    let sys = glasses.sys.clone();
    assert!(glasses.app.go_home(&sys, &mut ShellCmdQueue::new()));
    glasses.open(1);
    assert_eq!(glasses.app.rewound_s(), 0);
}

#[test]
fn a_card_that_arrives_on_another_page_leaves_the_wearer_where_they_are() {
    let mut glasses = Glasses::new();
    rows(FIELD_TODO, 1, &["Send the deck\x1f"]);
    glasses.open(2);
    let before = glasses.body();
    hear(0, "c", 54_000, "A card nobody asked for");
    glasses.tick(1.0);
    assert_eq!(glasses.app.view(), View::Todos);
    assert_eq!(glasses.body(), before);
    assert!(!glasses.app.stays_awake());
}

#[test]
fn the_live_page_keeps_the_display_on_while_lines_arrive_and_lets_it_sleep_after() {
    let mut glasses = Glasses::new();
    talk();
    glasses.open(1);
    // What was said before the page was opened is not people talking now.
    glasses.app.on_enter(&glasses.sys.clone());
    glasses.open(1);
    glasses.tick(1.0);
    assert!(!glasses.app.stays_awake());
    hear(60, "h", 54_050, "and another thing");
    glasses.tick(1.0);
    assert!(glasses.app.stays_awake());
    glasses.tick(LIVE_AWAKE_S - 2.0);
    assert!(glasses.app.stays_awake());
    glasses.tick(2.0);
    assert!(!glasses.app.stays_awake());
}

#[test]
fn the_live_page_draws_empty_full_and_rewound_within_the_command_buffer() {
    let Some(font) = std::env::var_os("ORANGE_TEST_FONT").and_then(|path| std::fs::read(path).ok()) else {
        eprintln!("skipped: set ORANGE_TEST_FONT to a .ttf file");
        return;
    };
    let mut glasses = Glasses::new();
    glasses.open(1);
    let (empty, overflow) = encoded(&mut glasses, &font);
    assert!(empty > 0 && !overflow, "empty: {empty} words");
    // Every line as long as a line can be, cards and heard by turns.
    let wide = "The quick brown fox jumps over the lazy dog and keeps going for a while longer than anyone would say in one breath, truly";
    for n in 0..MAX_LIVE as u32 {
        hear(n as u8, ["h", "c", "t", "r"][n as usize % 4], 54_000 + n * 6, &wide[..120]);
    }
    let (full, overflow) = encoded(&mut glasses, &font);
    eprintln!("live: {empty} words empty, {full} full, of {}", orange_gpu::GPU_CMD_WORDS);
    assert!(full > empty && !overflow, "full: {full} words");
    for _ in 0..4 {
        glasses.up();
    }
    assert_eq!(glasses.app.rewound_s(), 60);
    let (rewound, overflow) = encoded(&mut glasses, &font);
    assert!(rewound > empty && !overflow, "rewound: {rewound} words");
}

#[test]
fn the_menu_pauses_listening_for_half_an_hour_and_resumes_it() {
    let mut glasses = Glasses::new();
    glasses.press();
    for _ in 0..8 {
        glasses.down();
    }
    assert_eq!(glasses.body().last().unwrap(), "> Pause 30 min");
    assert_eq!(glasses.footer(), "Press: keep nothing heard for 30 min");
    // Turning further does nothing and sends nothing: only a press does.
    assert_eq!(glasses.down(), []);
    assert_eq!(glasses.press(), [action(Kind::Pause, 0, 0, PAUSE_MINUTES)]);
    assert_eq!((glasses.app.view(), glasses.footer().as_str()), (View::Menu, "Press: keep nothing heard for 30 min"));
    // Nothing says "paused" until the phone does: it is the phone that stops keeping what it hears.
    assert_eq!(glasses.screen().header, "MENU");
    update_feed(FIELD_PAUSE, b"934");
    assert_eq!(glasses.screen().header, "MENU - PAUSED 30m");
    assert_eq!(glasses.body().last().unwrap(), "> Resume listening");
    glasses.down();
    assert_eq!(glasses.footer(), "Press: listen again now");
    assert_eq!(glasses.press(), [action(Kind::Pause, 0, 0, 0)]);
    // What the phone says next ("Listening again") is not hidden behind words of the glasses' own.
    update_feed(FIELD_STATUS, b"Listening again");
    assert_eq!(glasses.footer(), "Listening again");
    update_feed(FIELD_STATUS, b"");
    update_feed(FIELD_PAUSE, b"");
    assert_eq!(glasses.screen().header, "MENU");
    assert_eq!(glasses.body().last().unwrap(), "> Pause 30 min");

    // Without the phone there is nobody to tell.
    glasses.sys.ble_connected = false;
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.footer(), "Phone not connected.");
}

#[test]
fn every_page_counts_a_pause_down_by_the_glasses_own_clock() {
    let mut glasses = Glasses::new();
    update_feed(FIELD_PAUSE, b"934");
    assert_eq!(glasses.screen().header, "3:04 - PAUSED 30m");
    glasses.sys.minute = 5;
    assert_eq!(glasses.screen().header, "3:05 - PAUSED 29m");
    // A meeting recorded by hand goes on through a pause, and both are said.
    update_feed(FIELD_MODE, b"REC 12m - Standup");
    assert_eq!(glasses.screen().header, "3:05 - REC 12m - Standup - PAUSED 29m");
    let home = home::home(board(), &glasses.sys);
    assert_eq!((home.corner.as_str(), home.corner_bright), ("PAUSED 29m - REC 12m - Standup", true));
    update_feed(FIELD_MODE, b"");
    for (row, header) in [(2, "TO-DOS - 0 - PAUSED 29m"), (3, "MEETINGS - PAUSED 29m"), (4, "AGENTS - 0 - PAUSED 29m"), (6, "ASK - PAUSED 29m")] {
        glasses.open(row);
        assert_eq!(glasses.screen().header, header);
        glasses.up();
        for _ in 0..=row {
            glasses.up();
        }
    }
    // The last minute, then the end: over by the glasses' clock even if the phone never says so.
    glasses.sys.minute = 33;
    assert_eq!(glasses.screen().header, "3:33 - PAUSED 1m");
    glasses.sys.minute = 34;
    assert_eq!(glasses.screen().header, "3:34 - BEACON");
    glasses.sys.hour = 22;
    assert_eq!(glasses.screen().header, "10:34 - BEACON");
    assert_eq!(home::home(board(), &glasses.sys).corner_bright && home::home(board(), &glasses.sys).corner.starts_with("PAUSED"), false);

    // A pause that ends after midnight.
    update_feed(FIELD_PAUSE, b"10");
    (glasses.sys.hour, glasses.sys.minute) = (23, 50);
    assert_eq!(glasses.screen().header, "11:50 - PAUSED 20m");
    (glasses.sys.hour, glasses.sys.minute) = (0, 5);
    assert_eq!(glasses.screen().header, "12:05 - PAUSED 5m");
    glasses.sys.minute = 10;
    assert_eq!(glasses.screen().header, "12:10 - BEACON");
    glasses.sys.minute = 11;
    assert_eq!(glasses.screen().header, "12:11 - BEACON");

    // The phone ends it, or says something that is not a time of day.
    (glasses.sys.hour, glasses.sys.minute) = (23, 50);
    assert_eq!(glasses.screen().header, "11:50 - PAUSED 20m");
    update_feed(FIELD_PAUSE, b"");
    assert_eq!(glasses.screen().header, "11:50 - BEACON");
    for bad in ["soon", "1440", "-5", "12:30"] {
        update_feed(FIELD_PAUSE, b"10");
        update_feed(FIELD_PAUSE, bad.as_bytes());
        assert_eq!(glasses.screen().header, "11:50 - BEACON", "{bad}");
    }
    // The longest pause is twelve hours: an end further off than that is one already gone by.
    update_feed(FIELD_PAUSE, b"710");
    assert_eq!(glasses.screen().header, "11:50 - PAUSED 720m");
    update_feed(FIELD_PAUSE, b"711");
    assert_eq!(glasses.screen().header, "11:50 - BEACON");
}

#[test]
fn the_live_page_says_listening_is_paused_and_still_rewinds() {
    let mut glasses = Glasses::new();
    glasses.open(1);
    update_feed(FIELD_PAUSE, b"934");
    assert_eq!(glasses.screen().header, "LIVE - PAUSED 30m");
    assert_eq!(
        glasses.body(),
        ["Listening is paused.", "Nothing heard is kept or sent until 3:34 PM. Resume from the", "menu."]
    );
    assert_eq!(glasses.footer(), "Press: menu");
    // What was heard before the pause can still be gone back through.
    talk();
    assert_eq!(glasses.body()[0], "Listening is paused.");
    assert_eq!(glasses.footer(), "Turn up: rewind 15 s - press: menu");
    glasses.up();
    assert_eq!(glasses.screen().header, "LIVE - REWIND -15s - PAUSED 30m");
    assert!(glasses.body().iter().any(|row| row == "heard at 25"), "{:?}", glasses.body());
    glasses.press();
    assert_eq!(glasses.body()[0], "Listening is paused.");
    update_feed(FIELD_PAUSE, b"");
    assert_eq!(glasses.screen().header, "LIVE");
    assert_eq!(glasses.body().last().unwrap(), "heard at 40");
}

/// The relay agent, open, and waiting on this.
fn waiting_on(glasses: &mut Glasses, needs: &str) {
    with_agents(glasses);
    assert_eq!(glasses.press(), [action(Kind::AgentOpen, 0, 5, 0)]);
    update(FIELD_AGENT_NEEDS, 0, 2, 5, needs.as_bytes());
    glasses.tick(NEEDS_SETTLE_S + 0.5);
}

#[test]
fn an_agent_that_needs_an_answer_shows_what_it_asks_and_rests_on_no() {
    let mut glasses = Glasses::new();
    with_agents(&mut glasses);
    assert_eq!(glasses.press(), [action(Kind::AgentOpen, 0, 5, 0)]);
    update(FIELD_AGENT_REPLY, 0, 2, 5, b"Wants to rebuild.");
    assert_eq!(glasses.body(), ["Wants to rebuild.", "[Speak]  Yes  Continue  No  Stop  Output"]);
    glasses.down();
    assert_eq!(glasses.body()[1], "Speak  [Yes]  Continue  No  Stop  Output");
    update(FIELD_AGENT_NEEDS, 0, 2, 5, b"7\x1fyes,no,stop\x1fBash: rm -rf build/ && cargo build --release");
    // At once, before the app has had a tick: the selection is never left where it was, on Yes.
    assert_eq!(glasses.screen().header, "relay - Needs you:");
    assert_eq!(glasses.body(), ["Bash: rm -rf build/ && cargo build --release", "Yes  [No]  Stop  Output"]);
    glasses.tick(0.1);
    assert_eq!(glasses.body()[1], "Yes  [No]  Stop  Output");
    assert_eq!(glasses.footer(), "Turn: choose - press: send it");
    // A press that lands as it comes up was meant for what was there before: nothing is sent.
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.footer(), "Read it, then press again.");
    glasses.tick(NEEDS_SETTLE_S);

    // Turning chooses and never sends.
    assert_eq!(glasses.up(), []);
    assert_eq!(glasses.body()[1], "[Yes]  No  Stop  Output");
    assert_eq!(glasses.down(), []);
    assert_eq!(glasses.down(), []);
    assert_eq!(glasses.body()[1], "Yes  No  [Stop]  Output");
    assert_eq!(glasses.up(), []);
    // A tap on the temple shuts the app, as on any page; it answers nothing.
    assert_eq!(glasses.input(AppInput::TempleTap), []);
    assert_eq!(glasses.body()[1], "Yes  [No]  Stop  Output");
    // The press sends the answer with the number the phone gave what was asked: 7, and 2 for no.
    assert_eq!(glasses.press(), [action(Kind::AgentApprove, 0, 5, 7 << 2 | 2)]);
    assert_eq!(glasses.body()[1], "Sent: no");
    assert_eq!(glasses.footer(), "Waiting for the agent - turn up: agents");
    // Once only, whatever the crown does next.
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.down(), []);
    assert_eq!(glasses.press(), []);
    assert_eq!(glasses.body()[1], "Sent: no");

    // The phone says again what it is waiting on (the answer did not go through): back to No.
    update(FIELD_AGENT_NEEDS, 0, 2, 5, b"8\x1fyes,no,stop\x1fBash: rm -rf build/ && cargo build --release");
    glasses.tick(NEEDS_SETTLE_S + 0.5);
    assert_eq!(glasses.body()[1], "Yes  [No]  Stop  Output");
    glasses.up();
    assert_eq!(glasses.press(), [action(Kind::AgentApprove, 0, 5, 8 << 2)]);
    assert_eq!(glasses.body()[1], "Sent: yes");
    // Answered: the agent is working again and its page is as it always was.
    rows(FIELD_AGENT, 5, &["working\x1frelay", "working\x1fglasses firmware"]);
    glasses.tick(0.1);
    assert_eq!(glasses.screen().header, "relay - working");
    assert_eq!(glasses.body(), ["Wants to rebuild.", "[Speak]  Yes  Continue  No  Stop  Output"]);
}

#[test]
fn only_the_answers_the_agent_can_take_are_offered() {
    for (answers, row, sent) in [
        ("yes,no", "Yes  [No]  Output", Some(2)),
        ("no,yes,maybe,YES", "Yes  [No]  Output", Some(2)),
        ("yes,continue,no,stop", "Yes  Continue  [No]  Stop  Output", Some(2)),
        // With no No to rest on: Stop, and failing that nothing that answers at all.
        ("yes,stop", "Yes  [Stop]  Output", Some(3)),
        ("yes,continue", "Yes  Continue  [Output]", None),
        ("", "[Output]", None),
    ] {
        let mut glasses = Glasses::new();
        waiting_on(&mut glasses, &format!("63\x1f{answers}\x1fAllow fetching example.com?"));
        assert_eq!(glasses.body(), ["Allow fetching example.com?", row], "{answers}");
        let pressed = glasses.press();
        match sent {
            Some(answer) => assert_eq!(pressed, [action(Kind::AgentApprove, 0, 5, 63 << 2 | answer)], "{answers}"),
            None => assert_eq!((pressed.len(), glasses.app.view()), (0, View::Output), "{answers}"),
        }
    }
    let mut glasses = Glasses::new();
    waiting_on(&mut glasses, "1\x1f\x1fPick a plan in the terminal");
    assert_eq!(glasses.footer(), "Answer it on the desktop - turn up: agents");
}

#[test]
fn what_an_agent_asks_is_shown_whole_and_bad_or_stale_rows_ask_nothing() {
    let mut glasses = Glasses::new();
    let command = "Bash: find . -name '*.log' -mtime +30 -delete && rsync -a --delete build/ deploy@prod.example.com:/srv/app/ && ssh deploy@prod.example.com 'systemctl restart app && systemctl status app --no-pager'";
    assert!((180..=NEEDS_BYTES).contains(&command.len()), "{}", command.len());
    waiting_on(&mut glasses, &format!("3\x1fyes,no\x1f{command}"));
    let body = glasses.body();
    assert_eq!(body.len(), 5);
    assert_eq!(body[..4].join(" "), command);
    assert_eq!(body[4], "Yes  [No]  Output");

    let plain = ["Reading what it said...", "[Speak]  Yes  Continue  No  Stop  Output"];
    // Emptied by the phone.
    update(FIELD_AGENT_NEEDS, 0, 2, 5, b"");
    glasses.tick(0.1);
    assert_eq!(glasses.body(), plain);
    // For a list the glasses no longer hold, a row that is not there, a number that is none, no words.
    for (index, rev, value) in [(0, 4, "3\x1fyes,no\x1fold list"), (2, 5, "3\x1fyes,no\x1fno such row"), (0, 5, "x\x1fyes\x1fbad number"), (0, 5, "64\x1fyes\x1ftoo big"), (0, 5, "3\x1fyes,no\x1f"), (0, 5, "3")] {
        update(FIELD_AGENT_NEEDS, index, 2, rev, value.as_bytes());
        glasses.tick(0.1);
        assert_eq!(glasses.body(), plain, "{value}");
    }
    // Another agent takes the row: what the first was waiting on is not asked of it.
    update(FIELD_AGENT_NEEDS, 0, 2, 5, b"3\x1fyes,no\x1fDelete the branch?");
    glasses.tick(0.1);
    assert_eq!(glasses.body()[0], "Delete the branch?");
    rows(FIELD_AGENT, 6, &["blocked\x1fother", "working\x1fglasses firmware"]);
    glasses.tick(0.1);
    assert_eq!(glasses.body(), plain);
}

#[test]
fn an_agent_that_needs_nothing_keeps_the_choice_the_wearer_made() {
    let mut glasses = Glasses::new();
    with_agents(&mut glasses);
    glasses.down();
    assert_eq!(glasses.press(), [action(Kind::AgentOpen, 1, 5, 0)]);
    glasses.down();
    glasses.down();
    // The phone saying "nothing is asked", as it does with every summary, moves nothing.
    update(FIELD_AGENT_NEEDS, 1, 2, 5, b"");
    glasses.tick(0.1);
    assert_eq!(glasses.body()[1], "Speak  Yes  [Continue]  No  Stop  Output");
    assert_eq!(glasses.press(), [action(Kind::AgentReply, 1, 5, 1)]);
    assert_eq!(glasses.footer(), "Sent: Continue");
    // And something asked of an agent that is not waiting is not shown.
    update(FIELD_AGENT_NEEDS, 1, 2, 5, b"3\x1fyes,no\x1fDelete the branch?");
    glasses.tick(0.1);
    assert_eq!(glasses.screen().header, "glasses firmware - working");
}

#[test]
fn a_live_line_as_long_as_the_phone_sends_is_shown_whole() {
    let _glasses = Glasses::new();
    let said = "Professor Flitwick taught charms and hexes and a good deal more besides to anyone who would sit still for an hour, truly";
    assert_eq!(said.len(), 120);
    // Wider letters than the lens ever draws: 12 px each at the size of what is heard, 14 px for a card.
    let heard = |text: &str| text.chars().count() as f32 * 12.0;
    let card = |text: &str| text.chars().count() as f32 * 14.0;
    for kind in ["h", "c"] {
        reset();
        hear(0, "h", 54_000, "an older line");
        hear(1, kind, 54_005, said);
        let rows = live::rows(board().live(), &heard, &card, TEXT_WIDTH, TEXT_WIDTH - 18.0);
        let shown: std::vec::Vec<&str> = rows.iter().filter(|row| row.text != "an older line").map(|row| row.text.as_str()).collect();
        assert_eq!(shown.join(" "), said, "{kind}: {shown:?}");
        let width = if kind == "h" { heard(shown[0]) } else { card(shown[0]) + 18.0 };
        assert!(shown.len() > 3 && width <= TEXT_WIDTH, "{kind}: {shown:?}");
    }
    // Only a single word wider than the page is cut.
    reset();
    hear(0, "h", 54_000, &"x".repeat(100));
    let rows = live::rows(board().live(), &heard, &card, TEXT_WIDTH, TEXT_WIDTH - 18.0);
    assert_eq!((rows.len(), rows[0].text.len()), (1, 41));
}

#[test]
fn a_timer_counts_down_beside_the_top_line_of_every_page() {
    let mut glasses = Glasses::new();
    assert_eq!(glasses.screen().timer, "");
    assert_eq!(timer_wait_ms(true), u32::MAX);
    uptime(5_000);
    // Ten minutes, of which two seconds had gone by the phone's clock when it said so.
    update_feed(FIELD_TIMERS, b"54002\x1f54600 pasta");
    assert_eq!(glasses.screen().timer, "TIMER 9:58");
    assert_eq!(glasses.screen().header, "3:04 - BEACON");
    uptime(5_400);
    assert_eq!(glasses.screen().timer, "TIMER 9:58");
    // The firmware is to come back as the next second shows, or asleep, when the timer ends.
    assert_eq!((timer_wait_ms(true), timer_wait_ms(false)), (600, 597_600));
    uptime(6_001);
    assert_eq!(glasses.screen().timer, "TIMER 9:57");
    // A pause keeps the corner; the timer is beside it, and both are on every other page.
    update_feed(FIELD_PAUSE, b"934");
    let home = home::home(board(), &glasses.sys);
    assert_eq!((home.corner.as_str(), glasses.screen().timer.as_str()), ("PAUSED 30m", "TIMER 9:57"));
    glasses.press();
    let screen = glasses.screen();
    assert_eq!((screen.header.as_str(), screen.timer.as_str()), ("MENU - PAUSED 30m", "TIMER 9:57"));
    // A second and a third: the soonest is the one counted, the others are said to be there.
    update_feed(FIELD_TIMERS, b"54003\x1f54600 pasta\x1f54063 tea\x1f58203 1h 10 min");
    assert_eq!(glasses.screen().timer, "TIMER 1:00 +2");
    update_feed(FIELD_TIMERS, b"54003\x1f58203 1h 10 min");
    assert_eq!(glasses.screen().timer, "TIMER 1:10:00");
    // None left, or words that are no timers: nothing shown.
    for none in ["", "54003", "noon\x1f54600 pasta", "54003\x1f90000 pasta", "54003\x1fsoon pasta"] {
        update_feed(FIELD_TIMERS, b"54003\x1f54600 pasta");
        update_feed(FIELD_TIMERS, none.as_bytes());
        assert_eq!(glasses.screen().timer, "", "{none:?}");
    }
}

#[test]
fn a_timer_that_runs_out_is_told_of_once_and_not_started_again() {
    let glasses = Glasses::new();
    uptime(1_000);
    update_feed(FIELD_TIMERS, b"86390\x1f5 10 min\x1f86395 tea");
    // Past midnight on the phone's clock: fifteen seconds, and five for the tea.
    assert_eq!(glasses.screen().timer, "TIMER 0:05 +1");
    assert_eq!(timer_rings(), None);
    uptime(5_999);
    assert_eq!((timer_rings(), timer_wait_ms(false)), (None, 20));
    uptime(6_000);
    assert_eq!(timer_rings().as_deref(), Some("tea"));
    assert_eq!(timer_rings(), None);
    assert_eq!(glasses.screen().timer, "TIMER 0:10");
    // The phone, a moment behind, names the tea once more: it is not started again.
    update_feed(FIELD_TIMERS, b"86394\x1f5 10 min\x1f86395 tea");
    assert_eq!(glasses.screen().timer, "TIMER 0:10");
    // Told again of one already counting, later than it really is, the earlier end stands.
    uptime(9_000);
    update_feed(FIELD_TIMERS, b"86397\x1f5 10 min");
    assert_eq!(timer_wait_ms(false), 7_000);
    uptime(16_000);
    assert_eq!(timer_rings().as_deref(), Some("10 min"));
    assert_eq!((glasses.screen().timer.as_str(), timer_wait_ms(false)), ("", u32::MAX));
    // The phone's clock got there first and it names the timer no more: it still rings here. One
    // dropped with longer to go was cancelled, and does not.
    uptime(20_000);
    update_feed(FIELD_TIMERS, b"200\x1f210 rice\x1f260 bread");
    uptime(28_500);
    update_feed(FIELD_TIMERS, b"210");
    assert_eq!((glasses.screen().timer.as_str(), timer_rings()), ("TIMER 0:02", None));
    uptime(30_000);
    assert_eq!(timer_rings().as_deref(), Some("rice"));
    assert_eq!((timer_rings(), glasses.screen().timer.as_str()), (None, ""));
    // The clock the glasses count by may wrap round.
    uptime(u32::MAX - 500);
    update_feed(FIELD_TIMERS, b"100\x1f102 egg");
    assert_eq!(glasses.screen().timer, "TIMER 0:02");
    uptime(1_499);
    assert_eq!(timer_rings().as_deref(), Some("egg"));
}
