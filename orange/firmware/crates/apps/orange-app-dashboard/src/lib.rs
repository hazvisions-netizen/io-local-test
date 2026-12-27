#![cfg_attr(not(test), no_std)]
//! The dashboard: what the phone knows, on the glasses, and a way to act on it with the crown.
//!
//! Turn the crown to move, press to choose, turn back past the first row of anything to go up a
//! level, tap the temple to leave. The phone (Lens) sends every word shown here and does every
//! lookup; the glasses keep what they were last told and report what the wearer did.
//!
//! There is no microphone to use here, so speaking a question or a prompt happens on the phone:
//! the glasses ask it to listen, show what it heard, and send or discard that on the next press.

mod board;
pub mod home;
mod live;

pub use board::*;

use heapless::{String, Vec};
use orange_anim::DefaultAnimBank;
use orange_app_sdk::{
    AppCapabilities, AppId, AppInput, DashboardAction, DashboardActionKind, OrangeApp, ShellCmd,
    ShellCmdQueue, SystemSnapshot,
};
use orange_ui::{HitTable, RectF, RenderBackend, StateHasher, StereoPainter, TextAlign, luma};

// The firmware's single-core executor and the desktop simulator both access this cooperatively.
// Raw pointers avoid creating multiple `static mut` references under Rust 2024's lint rules.
static mut BOARD: Board = Board::new();

pub fn board() -> &'static Board {
    unsafe { &*core::ptr::addr_of!(BOARD) }
}

fn board_mut() -> &'static mut Board {
    unsafe { &mut *core::ptr::addr_of_mut!(BOARD) }
}

/// Take one value from the phone (see `orange_bt::dashboard_wire`).
pub fn update(field: u8, index: u8, count: u8, rev: u8, value: &[u8]) {
    board_mut().apply(field, index, count, rev, value);
}

/// Take one plain field from the phone.
pub fn update_feed(field: u8, value: &[u8]) {
    update(field, 0, 0, 0, value);
}

/// Read one plain field (host tools and tests; the firmware only renders it).
pub fn feed_value(field: u8) -> Option<&'static str> {
    board().text(field)
}

/// Forget everything the phone said (host tools and tests).
/// Keep a phone notification that was just shown, for the history screen.
pub fn notified(app: &str, from: &str, body: &str, minute: u16) {
    board_mut().notified(app, from, body, minute);
}

/// The time of day last given by `clock`, in minutes after midnight.
static CLOCK_MINUTE: core::sync::atomic::AtomicU32 = core::sync::atomic::AtomicU32::new(0);

/// Tell the dashboard the time, for the part of the firmware that has no clock of its own.
pub fn clock(hour: u8, minute: u8) {
    CLOCK_MINUTE.store(hour as u32 * 60 + minute as u32, core::sync::atomic::Ordering::Relaxed);
}

/// `notified`, stamped with the time last given by `clock`.
pub fn notified_now(app: &str, from: &str, body: &str) {
    let minute = CLOCK_MINUTE.load(core::sync::atomic::Ordering::Relaxed) as u16;
    notified(app, from, body, minute);
}

pub fn reset() {
    *board_mut() = Board::new();
    uptime(0);
}

/// A timer that has run out by the time last given to `uptime`: what it was for. It is then
/// forgotten, so each is told of once. The firmware asks this even while the display is off,
/// and puts up the banner that wakes it.
pub fn timer_rings() -> Option<String<TIMER_LABEL>> {
    board_mut().timer_rings(uptime_ms())
}

/// How long the firmware may leave it before giving `uptime` and asking `timer_rings` again, in
/// milliseconds: until the countdown next shows a new second while the display is `showing`
/// it, else until the soonest timer ends. `u32::MAX` when no timer is running.
pub fn timer_wait_ms(showing: bool) -> u32 {
    let Some(left_ms) = board().timer_left_ms(uptime_ms()) else {
        return u32::MAX;
    };
    if showing { (left_ms + 999) % 1000 + 1 } else { left_ms }.max(20)
}

/// "TIMER 9:58", "TIMER 1:04:09", and " +1" after it for each further timer; nothing when no
/// timer is running.
fn timer_words() -> String<24> {
    use core::fmt::Write;
    let mut words = String::new();
    if let Some((left, _, count)) = board().timer(uptime_ms()) {
        let _ = match (left / 3600, left / 60 % 60, left % 60) {
            (0, minutes, seconds) => write!(words, "TIMER {}:{:02}", minutes, seconds),
            (hours, minutes, seconds) => write!(words, "TIMER {}:{:02}:{:02}", hours, minutes, seconds),
        };
        if count > 1 {
            let _ = write!(words, " +{}", count - 1);
        }
    }
    words
}

const MENU: [&str; 9] = ["Dashboard", "Live", "To-dos", "Meetings", "Agents", "Translate", "Ask", "Notifications", "Pause 30 min"];
const MENU_LIVE: u8 = 1;
const MENU_TODOS: u8 = 2;
const MENU_MEETINGS: u8 = 3;
const MENU_AGENTS: u8 = 4;
const MENU_TRANSLATE: u8 = 5;
const MENU_ASK: u8 = 6;
const MENU_NOTICES: u8 = 7;
/// Not a page: a press asks the phone to keep and send nothing it hears for a while, or while
/// it is doing that, to listen again.
const MENU_PAUSE: u8 = 8;
/// Minutes the menu's pause lasts.
pub const PAUSE_MINUTES: u8 = 30;
/// Seconds after an agent says what it is waiting on before a press can answer it, so a press
/// meant for what was on the screen a moment before answers nothing.
pub const NEEDS_SETTLE_S: f32 = 1.0;

/// `Listen` argument: a question for the assistant, or a prompt for an agent.
const LISTEN_ASK: u8 = 0;
const LISTEN_AGENT: u8 = 1;
/// Lines the crown moves an agent's output by.
const OUTPUT_STEP: u8 = 3;
/// Seconds one click of the crown goes back through what was heard on the Live page.
pub const REWIND_STEP_S: u32 = 15;
/// Seconds a rewound Live page waits for the crown before it follows what is said again.
pub const REWIND_IDLE_S: f32 = 20.0;
/// Seconds after a line arrives that the Live page keeps the display on.
pub const LIVE_AWAKE_S: f32 = 30.0;

const BODY_LINES: usize = 5;
const TEXT_X: f32 = 24.0;
const TEXT_WIDTH: f32 = 492.0;
const HEADER_Y: f32 = 14.0;
const RULE_TOP_Y: f32 = 27.0;
const BODY_Y: f32 = 48.0;
const LINE_HEIGHT: f32 = 27.0;
const RULE_BOTTOM_Y: f32 = 176.0;
const FOOTER_Y: f32 = 192.0;
const BODY_SIZE: u8 = 15;
const SMALL_SIZE: u8 = 13;
/// The newest notifications at the foot of the home screen.
const FOOT_SIZE: u8 = 19;
/// What an agent is waiting on, when it is too long for four lines of the usual size: five
/// smaller ones, which hold the most the phone sends.
const NEEDS_SMALL_SIZE: u8 = SMALL_SIZE;
const NEEDS_SMALL_STEP: f32 = 20.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum View {
    #[default]
    Glance,
    Menu,
    Todos,
    Meetings,
    Agents,
    /// One agent: what it last said, and the ways to answer it.
    Agent,
    /// The open agent's terminal output, scrolled with the crown.
    Output,
    Translate,
    Ask,
    /// Phone notifications that came in lately, newest first.
    Notices,
    /// What is being said and the cards that come up by themselves, as they arrive. The crown
    /// goes back through the last few minutes.
    Live,
}

/// Where a spoken question or prompt has got to. The phone drives this; the glasses show it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stage {
    Idle,
    Listening,
    Thinking,
    Draft,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Tone {
    #[default]
    Normal,
    Bright,
    Dim,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Line {
    pub text: String<96>,
    pub tone: Tone,
}

/// The words on the lens: one top line, up to five body lines, one bottom line.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Screen {
    /// True for the resting dashboard, which is drawn as a clock, a weather card and one card of
    /// what is next, not as plain lines.
    pub home: bool,
    pub header: String<64>,
    /// The soonest timer counting down, "TIMER 9:58", or empty. Bright, beside the top line.
    pub timer: String<24>,
    pub lines: Vec<Line, BODY_LINES>,
    pub footer: String<64>,
}

#[derive(Debug, Clone, Default)]
pub struct DashboardApp {
    view: View,
    /// Selected row in the menu.
    menu_at: u8,
    /// Selected row in the list on screen (to-dos, meetings or agents).
    at: u8,
    /// The agent that is open.
    agent: u8,
    /// Selected answer for the open agent: 0 is "Speak", then the one-press answers.
    option: u8,
    /// First line shown of the open agent's output.
    scroll: u8,
    show_actions: bool,
    /// A short message from the glasses themselves, shown on the bottom line for a moment.
    flash: String<64>,
    flash_left_s: f32,
    /// Ask the phone for everything the next time there is a chance to.
    refresh_due: bool,
    /// The clock and link state last seen, so the screen redraws when they change.
    seen: (u8, u8, bool),
    /// Clicks of the crown the Live page is rewound by; 0 follows what is said.
    rewind: u8,
    /// The time of the newest line when rewinding began, which the clicks count back from.
    rewind_from: u32,
    rewind_idle_s: f32,
    /// How many Live lines had arrived at the last look, and how long ago the last one came.
    live_seen: u32,
    live_quiet_s: f32,
    /// What the open agent was last known to be waiting on (see `Agent::needs_serial`), whether
    /// the page was showing that, and for how long it has.
    needs_seen: u8,
    needs_shown: bool,
    needs_age_s: f32,
    /// The answer sent to what the open agent is waiting on, until the phone says more.
    sent: Option<u8>,
}

/// "PAUSED 29m" while the phone keeps and sends nothing it hears, else nothing.
fn pause_words(sys: &SystemSnapshot) -> String<16> {
    use core::fmt::Write;
    let mut words = String::new();
    if let Some((left, _)) = board().paused(sys.hour as u16 * 60 + sys.minute as u16) {
        let _ = write!(words, "PAUSED {}m", left);
    }
    words
}

/// The answers that can be given to what an agent is waiting on, by their numbers.
fn answers(needs: &Needs<'_>) -> Vec<u8, 4> {
    (0..ANSWERS.len() as u8).filter(|answer| needs.answers & (1 << answer) != 0).collect()
}

impl DashboardApp {
    pub const fn new() -> Self {
        Self {
            view: View::Glance,
            menu_at: 0,
            at: 0,
            agent: 0,
            option: 0,
            scroll: 0,
            show_actions: false,
            flash: String::new(),
            flash_left_s: 0.0,
            refresh_due: false,
            seen: (0, 0, false),
            rewind: 0,
            rewind_from: 0,
            rewind_idle_s: 0.0,
            live_seen: 0,
            live_quiet_s: LIVE_AWAKE_S,
            needs_seen: 0,
            needs_shown: false,
            needs_age_s: 0.0,
            sent: None,
        }
    }

    /// What the open agent is waiting on the wearer for, if anything.
    fn open_needs(&self) -> Option<Needs<'static>> {
        board().agents().get(self.agent as usize).and_then(|agent| agent.needs())
    }

    /// Where the selection rests on the open agent's page. When the agent is waiting on an
    /// answer that is No, or failing that Stop, or its output: never an answer that lets it go on.
    fn resting_option(&self) -> u8 {
        let Some(needs) = self.open_needs() else {
            return 0;
        };
        let answers = answers(&needs);
        let on = |wanted: u8| answers.iter().position(|answer| *answer == wanted);
        on(ANSWER_NO).or_else(|| on(ANSWER_STOP)).unwrap_or(answers.len()) as u8
    }

    /// Start the open agent's page afresh, as it now is.
    fn rest_agent(&mut self) {
        self.needs_seen = board().agents().get(self.agent as usize).map_or(0, |agent| agent.needs_serial());
        self.needs_shown = self.open_needs().is_some();
        self.needs_age_s = 0.0;
        self.sent = None;
        self.option = self.resting_option();
    }

    /// The phone said again what the open agent is waiting on: whatever was chosen or sent was
    /// about something else. A page that neither showed nor shows such a thing is left alone.
    fn sync_needs(&mut self) {
        if !matches!(self.view, View::Agent | View::Output) {
            return;
        }
        if self.needs_changed() {
            self.rest_agent();
        }
        self.needs_seen = board().agents().get(self.agent as usize).map_or(0, |agent| agent.needs_serial());
    }

    /// Whether the phone has said again what the open agent is waiting on since this page was
    /// last put in order, in a way that matters to it.
    fn needs_changed(&self) -> bool {
        let serial = board().agents().get(self.agent as usize).map_or(0, |agent| agent.needs_serial());
        serial != self.needs_seen && (self.needs_shown || self.open_needs().is_some())
    }

    /// The selection and the answer sent, as they are to be shown. What the phone said a moment
    /// ago may not have been taken in yet (that happens on the next tick or turn of the crown):
    /// the screen must not show the old selection against the new words even for one frame.
    fn chosen(&self) -> (u8, Option<u8>) {
        if self.needs_changed() { (self.resting_option(), None) } else { (self.option, self.sent) }
    }

    /// How far back the Live page is rewound, in seconds; 0 when it follows what is said.
    pub fn rewound_s(&self) -> u32 {
        if self.view == View::Live { self.rewind as u32 * REWIND_STEP_S } else { 0 }
    }

    /// The Live lines to show: all of them, or when rewound those up to that moment.
    fn live_lines(&self) -> &'static [LiveLine] {
        let lines = board().live();
        if self.rewind == 0 {
            return lines;
        }
        let until = self.rewind_from.saturating_sub(self.rewind as u32 * REWIND_STEP_S);
        // At least the oldest line: the furthest back there is to go.
        let shown = lines.iter().take_while(|line| line.at <= until).count().max(1);
        &lines[..shown.min(lines.len())]
    }

    /// One click of the crown on the Live page: back through what was heard, or towards now.
    fn rewind_by(&mut self, back: bool) {
        let lines = board().live();
        let (Some(first), Some(last)) = (lines.first(), lines.last()) else {
            return;
        };
        self.rewind_idle_s = 0.0;
        if self.rewind == 0 {
            if !back {
                return;
            }
            self.rewind_from = last.at;
        }
        if !back {
            self.rewind -= 1;
            return;
        }
        let most = self.rewind_from.saturating_sub(first.at).div_ceil(REWIND_STEP_S);
        if (self.rewind as u32) < most {
            self.rewind += 1;
        } else {
            self.say("That is as far back as it goes.");
        }
    }

    pub fn view(&self) -> View {
        self.view
    }

    fn stage(&self) -> Stage {
        if !matches!(self.view, View::Ask | View::Agent) {
            return Stage::Idle;
        }
        let board = board();
        match board.voice() {
            Voice::Listening => Stage::Listening,
            Voice::Thinking => Stage::Thinking,
            _ if !board.text(FIELD_DRAFT).unwrap_or("").is_empty() => Stage::Draft,
            _ => Stage::Idle,
        }
    }

    fn say(&mut self, text: &str) {
        self.flash.clear();
        push_clipped(&mut self.flash, text);
        self.flash_left_s = 3.0;
    }

    /// Report something the wearer did. Returns false, and says why, if it cannot be sent.
    fn act(
        &mut self,
        sys: &SystemSnapshot,
        cmds: &mut ShellCmdQueue,
        kind: DashboardActionKind,
        index: u8,
        rev: Option<u8>,
        arg: u8,
    ) -> bool {
        if !sys.ble_connected {
            self.say("Phone not connected.");
            return false;
        }
        let Some(rev) = rev else {
            self.say("Updating. Try again.");
            return false;
        };
        let action = DashboardAction {
            kind,
            index,
            rev,
            arg,
        };
        if cmds.push(ShellCmd::SendDashboardAction(action)).is_err() {
            self.say("Busy. Try again.");
            return false;
        }
        true
    }

    fn open_menu(&mut self, row: u8) {
        self.view = View::Menu;
        self.menu_at = row;
    }

    /// Stop anything the phone is doing for the view being left.
    fn leave(&mut self, sys: &SystemSnapshot, cmds: &mut ShellCmdQueue) {
        if self.stage() != Stage::Idle {
            self.act(sys, cmds, DashboardActionKind::DiscardDraft, 0, Some(0), 0);
        }
        if self.view == View::Translate && board().voice() == Voice::Translating {
            self.act(sys, cmds, DashboardActionKind::Translate, 0, Some(0), 0);
        }
    }

    fn turn(&mut self, step: i16, sys: &SystemSnapshot, cmds: &mut ShellCmdQueue) {
        let back = step < 0;
        if self.stage() != Stage::Idle {
            // Turning the crown throws a draft away, or stops listening, instead of sending it.
            if self.act(sys, cmds, DashboardActionKind::DiscardDraft, 0, Some(0), 0) {
                self.say("Discarded.");
            }
            return;
        }
        match self.view {
            View::Glance => self.open_menu(if back { 0 } else { MENU_TODOS }),
            View::Menu => {
                if back && self.menu_at == 0 {
                    self.view = View::Glance;
                } else {
                    self.menu_at = stepped(self.menu_at, back, MENU.len());
                }
            }
            View::Todos | View::Meetings | View::Agents => {
                let (count, row) = match self.view {
                    View::Todos => (board().todos().len(), MENU_TODOS),
                    View::Meetings => (board().meetings().len(), MENU_MEETINGS),
                    _ => (board().agents().len(), MENU_AGENTS),
                };
                self.show_actions = false;
                if back && self.at == 0 {
                    self.open_menu(row);
                } else {
                    self.at = stepped(self.at, back, count);
                }
            }
            View::Agent => {
                let count = match self.open_needs() {
                    Some(needs) => answers(&needs).len() + 1,
                    None => 2 + board().quick_replies().len(),
                };
                // Once an answer is sent there is nothing left to choose: turning up leaves.
                if back && (self.option == 0 || self.sent.is_some()) {
                    self.sent = None;
                    self.view = View::Agents;
                } else if self.sent.is_none() {
                    self.option = stepped(self.option, back, count);
                }
            }
            View::Output => {
                let last = board().output().len().saturating_sub(BODY_LINES) as u8;
                let now = self.scroll.min(last);
                self.scroll = if back { now.saturating_sub(OUTPUT_STEP) } else { now.saturating_add(OUTPUT_STEP).min(last) };
            }
            View::Translate => {
                self.leave(sys, cmds);
                self.open_menu(MENU_TRANSLATE);
            }
            View::Ask => self.open_menu(MENU_ASK),
            View::Notices => {
                if back && self.at == 0 {
                    self.open_menu(MENU_NOTICES);
                } else {
                    self.at = stepped(self.at, back, board().notices().len());
                }
            }
            View::Live => self.rewind_by(back),
        }
    }

    fn press(&mut self, sys: &SystemSnapshot, cmds: &mut ShellCmdQueue) {
        match self.stage() {
            Stage::Listening => {
                self.act(sys, cmds, DashboardActionKind::StopListening, 0, Some(0), 0);
                return;
            }
            Stage::Thinking => return,
            Stage::Draft => {
                if self.act(sys, cmds, DashboardActionKind::SendDraft, 0, Some(0), 0) {
                    self.say("Sending...");
                }
                return;
            }
            Stage::Idle => {}
        }
        match self.view {
            // With something new from the phone, a press goes straight to it.
            View::Glance if board().unread() > 0 => {
                self.at = 0;
                self.view = View::Notices;
                board_mut().mark_read();
            }
            View::Glance => self.open_menu(0),
            View::Notices => self.view = View::Glance,
            View::Menu if self.menu_at == MENU_PAUSE => {
                let paused = !pause_words(sys).is_empty();
                let minutes = if paused { 0 } else { PAUSE_MINUTES };
                // The phone answers at once: the top line and this row change, and it says
                // "Listening again" itself. Nothing of the glasses' own is put in the way of that.
                self.act(sys, cmds, DashboardActionKind::Pause, 0, Some(0), minutes);
            }
            View::Menu => {
                self.at = 0;
                self.show_actions = false;
                self.view = match self.menu_at {
                    MENU_LIVE => {
                        self.rewind = 0;
                        View::Live
                    }
                    MENU_TODOS => View::Todos,
                    MENU_MEETINGS => View::Meetings,
                    MENU_AGENTS => View::Agents,
                    MENU_TRANSLATE => View::Translate,
                    MENU_ASK => View::Ask,
                    MENU_NOTICES => {
                        board_mut().mark_read();
                        View::Notices
                    }
                    _ => View::Glance,
                };
            }
            View::Todos => {
                let at = self.at as usize;
                let Some(todo) = board().todos().get(at) else {
                    return;
                };
                let mut done = String::<64>::new();
                push_clipped(&mut done, "Done: ");
                push_clipped(&mut done, &todo.title);
                let rev = board().todo_rev();
                if self.act(sys, cmds, DashboardActionKind::TodoDone, self.at, rev, 0) {
                    board_mut().drop_todo(at);
                    self.at = self.at.min(board().todos().len().saturating_sub(1) as u8);
                    self.say(&done);
                }
            }
            View::Meetings => self.show_actions = !self.show_actions,
            View::Agents => {
                if (self.at as usize) >= board().agents().len() {
                    return;
                }
                let rev = board().agent_rev();
                if self.act(sys, cmds, DashboardActionKind::AgentOpen, self.at, rev, 0) {
                    self.agent = self.at;
                    self.view = View::Agent;
                    self.rest_agent();
                }
            }
            View::Agent => {
                let rev = board().agent_rev();
                if let Some(needs) = self.open_needs() {
                    let answers = answers(&needs);
                    if self.sent.is_some() {
                        self.say("Sent. Waiting for the agent.");
                    } else if let Some(answer) = answers.get(self.option as usize).copied() {
                        if self.needs_age_s < NEEDS_SETTLE_S {
                            self.say("Read it, then press again.");
                        } else if self.act(sys, cmds, DashboardActionKind::AgentApprove, self.agent, rev, needs.tag << 2 | answer) {
                            self.sent = Some(answer);
                        }
                    } else {
                        self.scroll = u8::MAX;
                        self.view = View::Output;
                    }
                } else if self.option == 0 {
                    self.act(sys, cmds, DashboardActionKind::Listen, self.agent, rev, LISTEN_AGENT);
                } else if self.option as usize == 1 + board().quick_replies().len() {
                    // Start at the end: the newest output is what the wearer came for.
                    self.scroll = u8::MAX;
                    self.view = View::Output;
                } else {
                    let choice = self.option - 1;
                    let Some(reply) = board().quick_replies().get(choice as usize) else {
                        return;
                    };
                    let mut sent = String::<64>::new();
                    push_clipped(&mut sent, "Sent: ");
                    push_clipped(&mut sent, reply);
                    if self.act(sys, cmds, DashboardActionKind::AgentReply, self.agent, rev, choice) {
                        self.say(&sent);
                    }
                }
            }
            View::Output => {
                self.option = self.resting_option();
                self.view = View::Agent;
            }
            View::Translate => {
                let on = board().voice() == Voice::Translating;
                self.act(sys, cmds, DashboardActionKind::Translate, 0, Some(0), u8::from(!on));
            }
            View::Ask => {
                self.act(sys, cmds, DashboardActionKind::Listen, 0, Some(0), LISTEN_ASK);
            }
            // Rewound, a press comes back to now; following, it leaves.
            View::Live if self.rewind > 0 => self.rewind = 0,
            View::Live => self.open_menu(MENU_LIVE),
        }
    }

    /// The words to show, given a way to measure how wide text is.
    pub fn compose(&self, sys: &SystemSnapshot, measure: &dyn Fn(&str) -> f32) -> Screen {
        use core::fmt::Write;
        let board = board();
        let mut screen = Screen::default();
        let hint;
        let stage = self.stage();
        let text = |field| board.text(field).unwrap_or("");
        let paused = board.paused(sys.hour as u16 * 60 + sys.minute as u16);

        if stage != Stage::Idle {
            let target = if self.view == View::Ask {
                "ASK"
            } else {
                board.agents().get(self.agent as usize).map_or("AGENT", |a| a.title.as_str())
            };
            push_clipped(&mut screen.header, "SPEAK - ");
            push_clipped(&mut screen.header, target);
            match stage {
                Stage::Listening => {
                    wrap(&mut screen.lines, "Listening on your phone...", Tone::Bright, 1, measure);
                    wrap(&mut screen.lines, "Speak. It sends when you pause.", Tone::Dim, 2, measure);
                    hint = "Press: stop - turn: cancel";
                }
                Stage::Thinking => {
                    wrap(&mut screen.lines, "Writing down what you said...", Tone::Normal, 2, measure);
                    hint = "Turn: cancel";
                }
                _ => {
                    wrap(&mut screen.lines, text(FIELD_DRAFT), Tone::Bright, BODY_LINES, measure);
                    hint = "Press: send - turn: discard";
                }
            }
        } else {
            match self.view {
                View::Glance => {
                    screen.home = true;
                    let hour = if sys.hour % 12 == 0 { 12 } else { sys.hour % 12 };
                    let mode = text(FIELD_MODE);
                    let _ = write!(screen.header, "{}:{:02}", hour, sys.minute);
                    // Paused, the top line says so after this, in place of the usual word.
                    if !mode.is_empty() || paused.is_none() {
                        push_clipped(&mut screen.header, " - ");
                        push_clipped(&mut screen.header, if mode.is_empty() { "BEACON" } else { mode });
                    }
                    let highlight = text(FIELD_HIGHLIGHT);
                    if !highlight.is_empty() {
                        wrap(&mut screen.lines, highlight, Tone::Normal, 4, measure);
                        wrap(&mut screen.lines, text(FIELD_TALLY), Tone::Dim, BODY_LINES, measure);
                    } else if !board.todos().is_empty() {
                        wrap(&mut screen.lines, text(FIELD_TALLY), Tone::Dim, 1, measure);
                        let shown = screen.lines.len() + 3;
                        for todo in board.todos().iter().take(3) {
                            let mut row = String::<96>::new();
                            push_clipped(&mut row, "- ");
                            push_clipped(&mut row, &todo.title);
                            if !todo.due.is_empty() {
                                push_clipped(&mut row, " - ");
                                push_clipped(&mut row, &todo.due);
                            }
                            let rows = screen.lines.len() + 1;
                            wrap(&mut screen.lines, &row, Tone::Normal, rows.min(shown), measure);
                        }
                        wrap(&mut screen.lines, text(FIELD_NEXT_EVENT), Tone::Dim, BODY_LINES, measure);
                    } else {
                        for field in [FIELD_NEXT_EVENT, FIELD_WEATHER, FIELD_NEXT_REMINDER, FIELD_TALLY] {
                            let rows = screen.lines.len() + 1;
                            wrap(&mut screen.lines, text(field), Tone::Normal, rows, measure);
                        }
                        if screen.lines.is_empty() {
                            let waiting = if sys.ble_connected {
                                "Waiting for Lens on your phone."
                            } else {
                                "Phone not connected. Open Lens."
                            };
                            wrap(&mut screen.lines, waiting, Tone::Dim, 2, measure);
                        }
                    }
                    hint = text(FIELD_AGENTS);
                }
                View::Menu => {
                    push_clipped(&mut screen.header, "MENU");
                    let counts = [0, 0, board.todos().len(), board.meetings().len(), board.agents().len(), 0, 0, board.unread(), 0];
                    list(&mut screen.lines, MENU.len(), self.menu_at as usize, measure, |row, out| {
                        let resume = row == MENU_PAUSE as usize && paused.is_some();
                        push_clipped(out, if resume { "Resume listening" } else { MENU[row] });
                        if counts[row] > 0 {
                            let _ = write!(out, " ({})", counts[row]);
                        }
                    });
                    hint = match (self.menu_at == MENU_PAUSE, paused.is_some()) {
                        (false, _) => "Press: open - turn up: dashboard",
                        (true, false) => "Press: keep nothing heard for 30 min",
                        (true, true) => "Press: listen again now",
                    };
                }
                View::Todos => {
                    let todos = board.todos();
                    let _ = write!(screen.header, "TO-DOS - {}", todos.len());
                    if todos.is_empty() {
                        wrap(&mut screen.lines, "Nothing to do.", Tone::Dim, 1, measure);
                        hint = "Turn up: menu";
                    } else {
                        list(&mut screen.lines, todos.len(), self.at as usize, measure, |row, out| {
                            push_clipped(out, &todos[row].title);
                            if !todos[row].due.is_empty() {
                                push_clipped(out, " - ");
                                push_clipped(out, &todos[row].due);
                            }
                        });
                        hint = "Press: done - turn up: menu";
                    }
                }
                View::Meetings => {
                    let meetings = board.meetings();
                    match meetings.get(self.at as usize) {
                        None => {
                            push_clipped(&mut screen.header, "MEETINGS");
                            wrap(&mut screen.lines, "No meetings written up yet.", Tone::Dim, 1, measure);
                            hint = "Turn up: menu";
                        }
                        Some(meeting) => {
                            let _ = write!(screen.header, "MEETING {}/{} - ", self.at + 1, meetings.len());
                            push_clipped(&mut screen.header, &meeting.when);
                            wrap(&mut screen.lines, &meeting.title, Tone::Bright, 1, measure);
                            if self.show_actions {
                                let actions = if meeting.actions.is_empty() {
                                    "No action items."
                                } else {
                                    meeting.actions.as_str()
                                };
                                wrap(&mut screen.lines, actions, Tone::Normal, BODY_LINES, measure);
                                hint = "Press: summary - turn: next";
                            } else {
                                wrap(&mut screen.lines, &meeting.summary, Tone::Normal, BODY_LINES, measure);
                                hint = "Press: action items - turn: next";
                            }
                        }
                    }
                }
                View::Agents => {
                    let agents = board.agents();
                    let _ = write!(screen.header, "AGENTS - {}", agents.len());
                    if agents.is_empty() {
                        wrap(&mut screen.lines, "No agents running.", Tone::Dim, 1, measure);
                        hint = "Turn up: menu";
                    } else {
                        list(&mut screen.lines, agents.len(), self.at as usize, measure, |row, out| {
                            push_clipped(out, &agents[row].title);
                            push_clipped(out, " - ");
                            push_clipped(out, status_words(&agents[row].status));
                        });
                        hint = "Press: open - turn up: menu";
                    }
                }
                View::Agent => match board.agents().get(self.agent as usize) {
                    None => {
                        push_clipped(&mut screen.header, "AGENT");
                        wrap(&mut screen.lines, "That agent has gone.", Tone::Dim, 1, measure);
                        hint = "Turn up: agents";
                    }
                    Some(agent) if agent.needs().is_some() => {
                        let needs = agent.needs().unwrap_or(Needs { text: "", answers: 0, tag: 0 });
                        push_clipped(&mut screen.header, &agent.title);
                        push_clipped(&mut screen.header, " - Needs you:");
                        // The very thing being approved, as the agent put it. The words only:
                        // the lens draws a long one smaller, so that all of it shows (see `render`).
                        wrap(&mut screen.lines, needs.text, Tone::Bright, BODY_LINES, measure);
                        if screen.lines.len() == BODY_LINES {
                            let small = |text: &str| measure(text) * NEEDS_SMALL_SIZE as f32 / BODY_SIZE as f32;
                            screen.lines.clear();
                            wrap(&mut screen.lines, needs.text, Tone::Bright, BODY_LINES - 1, &small);
                        }
                        let mut options = String::<96>::new();
                        let (option, sent) = self.chosen();
                        if let Some(sent) = sent {
                            push_clipped(&mut options, "Sent: ");
                            for c in ANSWERS[sent as usize % ANSWERS.len()].chars() {
                                let _ = options.push(c.to_ascii_lowercase());
                            }
                            hint = "Waiting for the agent - turn up: agents";
                        } else {
                            let answers = answers(&needs);
                            for choice in 0..=answers.len() {
                                let label = answers.get(choice).map_or("Output", |answer| ANSWERS[*answer as usize]);
                                if choice > 0 {
                                    push_clipped(&mut options, "  ");
                                }
                                if choice == option as usize {
                                    push_clipped(&mut options, "[");
                                    push_clipped(&mut options, label);
                                    push_clipped(&mut options, "]");
                                } else {
                                    push_clipped(&mut options, label);
                                }
                            }
                            hint = if answers.is_empty() {
                                "Answer it on the desktop - turn up: agents"
                            } else {
                                "Turn: choose - press: send it"
                            };
                        }
                        let _ = screen.lines.push(Line {
                            text: options,
                            tone: Tone::Normal,
                        });
                    }
                    Some(agent) => {
                        push_clipped(&mut screen.header, &agent.title);
                        push_clipped(&mut screen.header, " - ");
                        push_clipped(&mut screen.header, status_words(&agent.status));
                        let reply = if agent.reply.is_empty() {
                            "Reading what it said..."
                        } else {
                            agent.reply.as_str()
                        };
                        wrap(&mut screen.lines, reply, Tone::Normal, BODY_LINES - 1, measure);
                        let mut options = String::<96>::new();
                        let (option, _) = self.chosen();
                        let replies = board.quick_replies();
                        for choice in 0..=replies.len() + 1 {
                            let label = match choice {
                                0 => "Speak",
                                more if more > replies.len() => "Output",
                                _ => replies[choice - 1].as_str(),
                            };
                            if choice > 0 {
                                push_clipped(&mut options, "  ");
                            }
                            if choice == option as usize {
                                push_clipped(&mut options, "[");
                                push_clipped(&mut options, label);
                                push_clipped(&mut options, "]");
                            } else {
                                push_clipped(&mut options, label);
                            }
                        }
                        let _ = screen.lines.push(Line {
                            text: options,
                            tone: Tone::Bright,
                        });
                        hint = "Press: choose - turn up: agents";
                    }
                },
                View::Output => {
                    let rows = board.output();
                    let title = board.agents().get(self.agent as usize).map_or("AGENT", |agent| agent.title.as_str());
                    push_clipped(&mut screen.header, title);
                    if rows.is_empty() {
                        wrap(&mut screen.lines, "Reading its window...", Tone::Dim, 1, measure);
                    } else {
                        let first = (self.scroll as usize).min(rows.len().saturating_sub(BODY_LINES));
                        let end = rows.len().min(first + BODY_LINES);
                        let _ = write!(screen.header, " - lines {}-{} of {}", first + 1, end, rows.len());
                        for row in &rows[first..end] {
                            let mut text = String::<96>::new();
                            fit(&mut text, row, measure);
                            let _ = screen.lines.push(Line { text, tone: Tone::Normal });
                        }
                    }
                    hint = "Turn: scroll - press: back";
                }
                View::Translate => {
                    let on = board.voice() == Voice::Translating;
                    push_clipped(
                        &mut screen.header,
                        if on { "TRANSLATE - listening on phone" } else { "TRANSLATE - off" },
                    );
                    let english = text(FIELD_TRANSLATION);
                    if english.is_empty() {
                        let idle = if on {
                            "Waiting for speech..."
                        } else {
                            "Turns speech near your phone into English."
                        };
                        wrap(&mut screen.lines, idle, Tone::Dim, 2, measure);
                    } else {
                        wrap(&mut screen.lines, english, Tone::Bright, 4, measure);
                        wrap(&mut screen.lines, text(FIELD_HEARD), Tone::Dim, BODY_LINES, measure);
                    }
                    hint = if on { "Press: stop - turn: menu" } else { "Press: start - turn: menu" };
                }
                View::Notices => {
                    let notices = board.notices();
                    let _ = write!(screen.header, "NOTIFICATIONS - {}", notices.len());
                    if notices.is_empty() {
                        wrap(&mut screen.lines, "Nothing from your phone yet.", Tone::Dim, 1, measure);
                        hint = "Turn up: menu";
                    } else {
                        // One line each, and under the selected one what it said.
                        let at = (self.at as usize).min(notices.len() - 1);
                        let now = sys.hour as u16 * 60 + sys.minute as u16;
                        for (row, notice) in notices.iter().enumerate().skip(at.saturating_sub(1)) {
                            if screen.lines.is_full() {
                                break;
                            }
                            let mut whole = String::<96>::new();
                            push_clipped(&mut whole, if row == at { "> " } else { "  " });
                            if !notice.app.is_empty() {
                                push_clipped(&mut whole, &notice.app);
                                push_clipped(&mut whole, " - ");
                            }
                            push_clipped(&mut whole, &notice.from);
                            let ago = (now + 1440 - notice.minute % 1440) % 1440;
                            push_clipped(&mut whole, " - ");
                            if ago == 0 {
                                push_clipped(&mut whole, "now");
                            } else {
                                home::span_words(ago, &mut whole);
                            }
                            let mut text = String::<96>::new();
                            fit(&mut text, &whole, measure);
                            let tone = if row == at { Tone::Bright } else { Tone::Normal };
                            let _ = screen.lines.push(Line { text, tone });
                            if row == at {
                                let rows = (screen.lines.len() + 2).min(BODY_LINES);
                                wrap(&mut screen.lines, &notice.body, Tone::Normal, rows, measure);
                            }
                        }
                        hint = "Turn: next - press: dashboard";
                    }
                }
                View::Live => {
                    push_clipped(&mut screen.header, "LIVE");
                    if self.rewind > 0 {
                        push_clipped(&mut screen.header, " - REWIND ");
                        live::span_words(self.rewound_s(), &mut screen.header);
                    }
                    if let (Some((_, until)), 0) = (paused, self.rewind) {
                        wrap(&mut screen.lines, "Listening is paused.", Tone::Bright, 1, measure);
                        let mut words = String::<96>::new();
                        push_clipped(&mut words, "Nothing heard is kept or sent until ");
                        home::clock_words(until, true, &mut words);
                        push_clipped(&mut words, ". Resume from the menu.");
                        wrap(&mut screen.lines, &words, Tone::Dim, 3, measure);
                        hint = if board.live().is_empty() { "Press: menu" } else { "Turn up: rewind 15 s - press: menu" };
                    } else if board.live().is_empty() {
                        wrap(&mut screen.lines, "Nothing heard yet.", Tone::Normal, 1, measure);
                        let idle = "What is said near your phone shows here, and cards as they come up.";
                        wrap(&mut screen.lines, idle, Tone::Dim, 3, measure);
                        hint = "Press: menu";
                    } else {
                        // The words only: the lens draws this page itself (see `live::draw`).
                        let rows = live::rows(self.live_lines(), measure, measure, TEXT_WIDTH, TEXT_WIDTH);
                        for row in rows.iter().skip(rows.len().saturating_sub(BODY_LINES)) {
                            let mut text = String::<96>::new();
                            if row.first {
                                push_clipped(&mut text, live::mark_words(row.kind));
                            }
                            push_clipped(&mut text, &row.text);
                            let tone = if row.kind == LiveKind::Heard { Tone::Dim } else { Tone::Bright };
                            let _ = screen.lines.push(Line { text, tone });
                        }
                        hint = if self.rewind > 0 {
                            "Turn: 15 s steps - press: back to live"
                        } else {
                            "Turn up: rewind 15 s - press: menu"
                        };
                    }
                }
                View::Ask => {
                    push_clipped(&mut screen.header, "ASK");
                    let answer = text(FIELD_LAST_ANSWER);
                    if answer.is_empty() {
                        let idle = "Ask a question out loud. Your phone listens.";
                        wrap(&mut screen.lines, idle, Tone::Dim, 2, measure);
                    } else {
                        wrap(&mut screen.lines, text(FIELD_LAST_QUESTION), Tone::Dim, 1, measure);
                        wrap(&mut screen.lines, answer, Tone::Normal, BODY_LINES, measure);
                    }
                    hint = "Press: speak - turn: menu";
                }
            }
        }

        // The bottom line: the glasses' own message first, then the phone's, then what a press does.
        let status = text(FIELD_STATUS);
        let footer = if !self.flash.is_empty() {
            self.flash.as_str()
        } else if !status.is_empty() {
            status
        } else {
            hint
        };
        fit(&mut screen.footer, footer, measure);
        screen.timer = timer_words();
        // Every page says so while the phone is keeping nothing it hears.
        if let Some((left, _)) = paused {
            let mut words = String::<24>::new();
            let _ = write!(words, "{}PAUSED {}m", if screen.header.is_empty() { "" } else { " - " }, left);
            while screen.header.len() + words.len() > screen.header.capacity() {
                screen.header.pop();
            }
            let _ = screen.header.push_str(&words);
        }
        screen
    }
}

fn stepped(at: u8, back: bool, count: usize) -> u8 {
    if back {
        at.saturating_sub(1)
    } else {
        (at as usize + 1).min(count.saturating_sub(1)) as u8
    }
}

fn status_words(status: &str) -> &str {
    match status {
        "blocked" => "needs you",
        "" => "idle",
        other => other,
    }
}

/// Append as much of `text` as fits, never splitting a character.
fn push_clipped<const N: usize>(out: &mut String<N>, text: &str) {
    for character in text.chars() {
        if out.push(character).is_err() {
            break;
        }
    }
}

/// Shorten `out` until it and "..." fit the screen and the buffer, then add the "...".
fn end_with_dots<const N: usize>(out: &mut String<N>, measure: &dyn Fn(&str) -> f32) {
    while !out.is_empty() && (out.len() + 3 > N || measure(out) + measure("...") > TEXT_WIDTH) {
        out.pop();
    }
    while out.ends_with(' ') {
        out.pop();
    }
    let _ = out.push_str("...");
}

/// Copy one line of `text` into `out`, ending with "..." if it is wider than the screen.
fn fit<const N: usize>(out: &mut String<N>, text: &str, measure: &dyn Fn(&str) -> f32) {
    out.clear();
    for character in text.chars() {
        if character == '\n' {
            break;
        }
        if out.push(character).is_err() || measure(out) > TEXT_WIDTH {
            end_with_dots(out, measure);
            break;
        }
    }
}

/// Add `text` to `lines`, broken at spaces to the width of the screen, until there are `limit`
/// lines in all. Text that does not fit ends with "...".
fn wrap(
    lines: &mut Vec<Line, BODY_LINES>,
    text: &str,
    tone: Tone,
    limit: usize,
    measure: &dyn Fn(&str) -> f32,
) {
    let limit = limit.min(BODY_LINES);
    let mut current = String::<96>::new();
    for word in text.split([' ', '\n']).filter(|word| !word.is_empty()) {
        if lines.len() >= limit {
            return;
        }
        if current.is_empty() {
            // A single word wider than the screen is cut to fit.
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
        // `word` belongs on the next line. If there is no next line, show that the text goes on.
        if lines.len() + 1 >= limit {
            end_with_dots(&mut current, measure);
            let _ = lines.push(Line { text: current, tone });
            return;
        }
        let _ = lines.push(Line {
            text: current.clone(),
            tone,
        });
        fit(&mut current, word, measure);
    }
    if !current.is_empty() && lines.len() < limit {
        let _ = lines.push(Line { text: current, tone });
    }
}

/// Add the rows of a list around the selected one, which is marked and bright.
fn list(
    lines: &mut Vec<Line, BODY_LINES>,
    count: usize,
    selected: usize,
    measure: &dyn Fn(&str) -> f32,
    row_text: impl Fn(usize, &mut String<96>),
) {
    let selected = selected.min(count.saturating_sub(1));
    let first = selected
        .saturating_sub(BODY_LINES / 2)
        .min(count.saturating_sub(BODY_LINES));
    for row in first..count.min(first + BODY_LINES) {
        let mut whole = String::<96>::new();
        push_clipped(&mut whole, if row == selected { "> " } else { "  " });
        row_text(row, &mut whole);
        let mut text = String::<96>::new();
        fit(&mut text, &whole, measure);
        let tone = if row == selected { Tone::Bright } else { Tone::Normal };
        let _ = lines.push(Line { text, tone });
    }
}

impl OrangeApp for DashboardApp {
    fn id(&self) -> AppId {
        AppId::Dashboard
    }

    fn capabilities(&self) -> AppCapabilities {
        AppCapabilities::default()
    }

    fn stays_awake(&self) -> bool {
        let board = board();
        // On the Live page the display stays on while people are talking, as for a translation.
        let following = self.view == View::Live && self.live_quiet_s < LIVE_AWAKE_S;
        !board.nav().is_empty() || board.voice() != Voice::Idle || self.stage() != Stage::Idle || following
    }

    fn go_home(&mut self, sys: &SystemSnapshot, cmds: &mut ShellCmdQueue) -> bool {
        if self.view == View::Glance && self.stage() == Stage::Idle {
            return false;
        }
        self.leave(sys, cmds);
        self.flash.clear();
        self.at = 0;
        self.show_actions = false;
        self.view = View::Glance;
        true
    }

    fn on_enter(&mut self, _sys: &SystemSnapshot) {
        // Always start on the dashboard, with whatever the phone last said, and ask for the rest.
        *self = Self::new();
        self.refresh_due = true;
        // Lines that came while the app was shut are not people talking now.
        self.live_seen = board().live_count();
    }

    fn on_input(
        &mut self,
        input: AppInput,
        sys: &SystemSnapshot,
        _anim: &mut DefaultAnimBank,
        cmds: &mut ShellCmdQueue,
    ) {
        if matches!(input, AppInput::CrownRotate(_) | AppInput::CrownPress) {
            // What the last press said is old news once the wearer does something else.
            self.flash.clear();
            self.sync_needs();
        }
        match input {
            AppInput::CrownRotate(steps) if steps != 0 => self.turn(steps, sys, cmds),
            AppInput::CrownPress => self.press(sys, cmds),
            // A tap on the temple is felt as a jolt, and pressing the crown jolts the glasses too:
            // it used to stop a translation a second after the press that started it. So while
            // the phone is listening, translating or holding something said, a tap does nothing.
            AppInput::TempleTap if board().voice() != Voice::Idle || self.stage() != Stage::Idle => {}
            AppInput::TempleTap => {
                self.leave(sys, cmds);
                self.flash.clear();
                let _ = cmds.push(ShellCmd::CloseApp);
            }
            _ => {}
        }
    }

    fn tick(
        &mut self,
        dt_s: f32,
        sys: &SystemSnapshot,
        _anim: &mut DefaultAnimBank,
        cmds: &mut ShellCmdQueue,
    ) {
        self.seen = (sys.hour, sys.minute, sys.ble_connected);
        if self.flash_left_s > 0.0 {
            self.flash_left_s -= dt_s;
            if self.flash_left_s <= 0.0 {
                self.flash.clear();
            }
        }
        let count = board().live_count();
        if count != self.live_seen {
            self.live_seen = count;
            self.live_quiet_s = 0.0;
        } else if self.live_quiet_s < LIVE_AWAKE_S {
            self.live_quiet_s += dt_s;
        }
        self.sync_needs();
        if self.needs_age_s < NEEDS_SETTLE_S {
            self.needs_age_s += dt_s;
        }
        if self.rewind > 0 {
            self.rewind_idle_s += dt_s;
            if self.rewind_idle_s >= REWIND_IDLE_S || self.view != View::Live {
                self.rewind = 0;
            }
        }
        if self.refresh_due && sys.ble_connected {
            let refresh = DashboardAction {
                kind: DashboardActionKind::Refresh,
                index: 0,
                rev: 0,
                arg: 0,
            };
            if cmds.push(ShellCmd::SendDashboardAction(refresh)).is_ok() {
                self.refresh_due = false;
            }
        }
    }

    fn state_hash(&self, hasher: &mut StateHasher) {
        hasher.write_u8(self.view as u8);
        hasher.write_u8(self.menu_at);
        hasher.write_u8(self.at);
        hasher.write_u8(self.agent);
        hasher.write_u8(self.option);
        hasher.write_u8(self.scroll);
        hasher.write_bool(self.show_actions);
        hasher.write_u8(self.rewind);
        hasher.write_u8(self.sent.map_or(u8::MAX, |answer| answer));
        hasher.write_str(&self.flash);
        hasher.write_u8(self.seen.0);
        hasher.write_u8(self.seen.1);
        hasher.write_bool(self.seen.2);
        hasher.write_u32(board().revision());
        // A timer counting down redraws the screen each second.
        hasher.write_u32(board().timer(uptime_ms()).map_or(u32::MAX, |(left, _, _)| left));
    }

    fn render<B: RenderBackend>(
        &mut self,
        painter: &mut StereoPainter<'_, B>,
        sys: &SystemSnapshot,
        _anim: &mut DefaultAnimBank,
        _hits: &mut HitTable<32>,
    ) {
        let screen = {
            let measure = |text: &str| painter.measure_text(text, BODY_SIZE).0;
            self.compose(sys, &measure)
        };
        if screen.home {
            if board().nav().is_empty() {
                draw_home(painter, sys, &screen);
            } else {
                draw_drive(painter, &screen);
            }
            return;
        }
        // Every other screen wears the same frame: a dim title with the time across from it, a
        // hairline, the words, another hairline and a dim line saying what the crown does.
        let mut clock = String::<8>::new();
        home::clock_words(sys.hour as u16 * 60 + sys.minute as u16, false, &mut clock);
        painter.draw_text(&clock, TEXT_X + TEXT_WIDTH, HEADER_Y, SMALL_SIZE, luma::DIM, 255, TextAlign::Right);
        painter.stroke_line(TEXT_X, RULE_TOP_Y, TEXT_X + TEXT_WIDTH, RULE_TOP_Y, 1.0, false, luma::SUBTLE, 255);
        painter.stroke_line(TEXT_X, RULE_BOTTOM_Y, TEXT_X + TEXT_WIDTH, RULE_BOTTOM_Y, 1.0, false, luma::SUBTLE, 255);
        painter.draw_text(&screen.footer, TEXT_X, FOOTER_Y, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
        // A timer counts down beside the clock, bright. The title makes room for it if it must.
        let mut room = TEXT_WIDTH;
        if !screen.timer.is_empty() {
            let x = TEXT_X + TEXT_WIDTH - painter.measure_text(&clock, SMALL_SIZE).0 - 14.0;
            painter.draw_text(&screen.timer, x, HEADER_Y, SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Right);
            room = x - painter.measure_text(&screen.timer, SMALL_SIZE).0 - 12.0 - TEXT_X;
        }
        // "PAUSED 29m" ends the top line of every page, and is the one bright thing on it.
        let paused = pause_words(sys);
        if self.view == View::Live && !board().live().is_empty() && (paused.is_empty() || self.rewind > 0) {
            live::draw(painter, self.live_lines(), self.rewound_s(), &paused);
            return;
        }
        let title = match screen.header.strip_suffix(paused.as_str()) {
            Some(title) if !paused.is_empty() => title.strip_suffix(" - ").unwrap_or(title),
            _ => screen.header.as_str(),
        };
        let paused_w = if paused.is_empty() { 0.0 } else { painter.measure_text(&paused, SMALL_SIZE).0 + 12.0 };
        let title = if screen.timer.is_empty() {
            let mut whole = String::<96>::new();
            push_clipped(&mut whole, title);
            whole
        } else {
            fitted(painter, title, SMALL_SIZE, room - paused_w)
        };
        let title = title.as_str();
        painter.draw_text(title, TEXT_X, HEADER_Y, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
        if !paused.is_empty() && title.len() < screen.header.len() {
            let x = if title.is_empty() { TEXT_X } else { TEXT_X + painter.measure_text(title, SMALL_SIZE).0 + 12.0 };
            painter.draw_text(&paused, x, HEADER_Y, SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Left);
        }
        if let (View::Agent, Stage::Idle, Some(needs)) = (self.view, self.stage(), self.open_needs()) {
            let mut rows: Vec<Line, BODY_LINES> = Vec::new();
            {
                let measure = |text: &str| painter.measure_text(text, BODY_SIZE).0;
                wrap(&mut rows, needs.text, Tone::Bright, BODY_LINES, &measure);
            }
            if rows.len() == BODY_LINES {
                rows.clear();
                {
                    let measure = |text: &str| painter.measure_text(text, NEEDS_SMALL_SIZE).0;
                    wrap(&mut rows, needs.text, Tone::Bright, BODY_LINES, &measure);
                }
                for (row, line) in rows.iter().enumerate() {
                    let y = BODY_Y - 4.0 + row as f32 * NEEDS_SMALL_STEP;
                    painter.draw_text(&line.text, TEXT_X, y, NEEDS_SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Left);
                }
                // The answers stay where they always are, on the last line.
                if let Some(options) = screen.lines.last() {
                    let y = BODY_Y + (BODY_LINES - 1) as f32 * LINE_HEIGHT;
                    painter.draw_text(&options.text, TEXT_X, y, BODY_SIZE, luma::TEXT, 255, TextAlign::Left);
                }
                return;
            }
        }
        for (row, line) in screen.lines.iter().enumerate() {
            let tone = match line.tone {
                Tone::Normal => luma::TEXT,
                Tone::Bright => luma::BRIGHT,
                Tone::Dim => luma::DIM,
            };
            let y = BODY_Y + row as f32 * LINE_HEIGHT;
            // The selected row of a list is boxed, not marked with an arrow.
            let (text, x) = match line.text.strip_prefix("> ") {
                Some(text) => {
                    let frame = RectF::from_min_max(TEXT_X - 8.0, y - 12.0, TEXT_X + TEXT_WIDTH + 8.0, y + 12.0);
                    painter.stroke_rect(frame, 6.0, 1.5, luma::BRIGHT, 255);
                    (text, TEXT_X + 4.0)
                }
                None => match line.text.strip_prefix("  ") {
                    Some(text) => (text, TEXT_X + 4.0),
                    None => (line.text.as_str(), TEXT_X),
                },
            };
            painter.draw_text(text, x, y, BODY_SIZE, tone, 255, TextAlign::Left);
        }
    }
}

/// What to draw beside the temperature, read from the words the phone's weather service uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Sky {
    Sun,
    Moon,
    PartCloud,
    Cloud,
    Rain,
    Snow,
    Storm,
    Fog,
}

impl Sky {
    pub fn of(words: &str, hour: u8) -> Self {
        let mut lower = String::<96>::new();
        for c in words.chars() {
            let _ = lower.push(c.to_ascii_lowercase());
        }
        // By bytes: the same answer as `str::contains` for these words, without core's
        // string searcher (2 KB) in the image.
        let has = |part: &str| lower.as_bytes().windows(part.len()).any(|at| at == part.as_bytes());
        if has("thunder") || has("storm") || has("hurricane") {
            Sky::Storm
        } else if has("snow") || has("sleet") || has("flurr") || has("blizzard") || has("hail") || has("wintry") {
            Sky::Snow
        } else if has("rain") || has("drizzle") || has("shower") {
            Sky::Rain
        } else if has("fog") || has("haze") || has("smok") || has("mist") || has("dust") {
            Sky::Fog
        } else if has("partly") || has("mostly clear") || has("mostly sunny") {
            Sky::PartCloud
        } else if has("cloud") || has("overcast") || has("breezy") || has("wind") {
            Sky::Cloud
        } else if !(6..19).contains(&hour) {
            Sky::Moon
        } else {
            Sky::Sun
        }
    }
}

fn draw_cloud<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, x: f32, y: f32) {
    let tone = luma::TEXT;
    painter.fill_circle(x - 9.0, y + 3.0, 7.0, tone, 255);
    painter.fill_circle(x, y - 3.0, 10.0, tone, 255);
    painter.fill_circle(x + 10.0, y + 2.0, 8.0, tone, 255);
    painter.fill_rect(RectF::from_min_max(x - 9.0, y + 2.0, x + 10.0, y + 10.0), 0.0, tone, 255);
}

fn draw_sun<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, x: f32, y: f32, r: f32) {
    painter.fill_circle(x, y, r, luma::BRIGHT, 255);
    // Eight rays: across, up and down, and the four diagonals.
    for (dx, dy) in [(1.0, 0.0), (0.0, 1.0), (-1.0, 0.0), (0.0, -1.0), (0.7, 0.7), (-0.7, 0.7), (0.7, -0.7), (-0.7, -0.7)] {
        let (near, far) = (r + 3.0, r + 8.0);
        painter.stroke_line(x + dx * near, y + dy * near, x + dx * far, y + dy * far, 1.5, true, luma::BRIGHT, 255);
    }
}

fn draw_sky<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, x: f32, y: f32, sky: Sky) {
    let drops = |painter: &mut StereoPainter<'_, B>, slant: f32, dotted: bool| {
        for dx in [-8.0, 0.0, 8.0] {
            if dotted {
                painter.fill_circle(x + dx, y + 17.0, 1.8, luma::BRIGHT, 255);
            } else {
                painter.stroke_line(x + dx, y + 13.0, x + dx - slant, y + 20.0, 1.5, true, luma::BRIGHT, 255);
            }
        }
    };
    match sky {
        Sky::Sun => draw_sun(painter, x, y, 9.0),
        Sky::Moon => {
            painter.fill_circle(x, y, 12.0, luma::BRIGHT, 255);
            // Black is see-through on the lens, so a black disc bites the crescent out.
            painter.fill_circle(x + 6.0, y - 4.0, 11.0, 0, 255);
        }
        Sky::PartCloud => {
            draw_sun(painter, x + 8.0, y - 8.0, 6.0);
            draw_cloud(painter, x - 2.0, y + 4.0);
        }
        Sky::Cloud => draw_cloud(painter, x, y),
        Sky::Rain => {
            draw_cloud(painter, x, y - 6.0);
            drops(painter, 3.0, false);
        }
        Sky::Snow => {
            draw_cloud(painter, x, y - 6.0);
            drops(painter, 0.0, true);
        }
        Sky::Storm => {
            draw_cloud(painter, x, y - 6.0);
            painter.stroke_line(x + 3.0, y + 8.0, x - 3.0, y + 15.0, 2.0, true, luma::BRIGHT, 255);
            painter.stroke_line(x - 3.0, y + 15.0, x + 3.0, y + 15.0, 2.0, true, luma::BRIGHT, 255);
            painter.stroke_line(x + 3.0, y + 15.0, x - 2.0, y + 22.0, 2.0, true, luma::BRIGHT, 255);
        }
        Sky::Fog => {
            for (row, half) in [(-8.0, 14.0), (0.0, 18.0), (8.0, 14.0), (16.0, 9.0)] {
                painter.stroke_line(x - half, y + row, x + half, y + row, 2.0, true, luma::TEXT, 255);
            }
        }
    }
}

/// `text`, cut short with dots if it is wider than `width` at this size.
fn fitted<B: RenderBackend>(painter: &StereoPainter<'_, B>, text: &str, size: u8, width: f32) -> String<96> {
    let mut out = String::<96>::new();
    push_clipped(&mut out, text);
    if painter.measure_text(&out, size).0 <= width {
        return out;
    }
    while out.pop().is_some() {
        let mut dotted = out.clone();
        let _ = dotted.push_str("...");
        if painter.measure_text(&dotted, size).0 <= width {
            return dotted;
        }
    }
    out
}

/// A thin bar, `part` of it lit.
fn draw_bar<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, x0: f32, x1: f32, y: f32, part: f32) {
    let split = x0 + (x1 - x0) * part.clamp(0.0, 1.0);
    painter.stroke_line(x0, y, x1, y, 2.0, false, luma::SUBTLE, 255);
    if split > x0 {
        painter.stroke_line(x0, y, split, y, 2.0, false, luma::BRIGHT, 255);
    }
}

/// Where the two columns of the resting dashboard meet.
const HOME_SPLIT: f32 = 208.0;
const HOME_RIGHT: f32 = 222.0;
const HOME_EDGE: f32 = 530.0;

/// The resting dashboard. Left: the clock, the date, how far through the working day it is, and
/// the weather. Right: the meeting that is on or next, two things to do, and at the bottom what
/// is new. Things that are as usual (a full battery, a dry hour) are left out.
fn draw_home<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, sys: &SystemSnapshot, screen: &Screen) {
    let home = home::home(board(), sys);
    let left = RectF::from_min_max(0.0, 0.0, HOME_SPLIT - 6.0, 220.0);
    let width = HOME_EDGE - HOME_RIGHT;

    // Left column.
    painter.draw_text(&home.clock, 10.0, 34.0, 56, luma::BRIGHT, 255, TextAlign::Left);
    painter.draw_text(home.half, 196.0, 50.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Right);
    painter.draw_text(&home.date, 12.0, 74.0, BODY_SIZE, luma::TEXT, 255, TextAlign::Left);
    if let Some(part) = home.day {
        let (x0, x1, y) = (14.0, 190.0, 93.0);
        draw_bar(painter, x0, x1, y, part);
        for tick in &home.ticks {
            let x = x0 + (x1 - x0) * tick;
            painter.stroke_line(x, y - 4.0, x, y + 4.0, 1.5, false, luma::TEXT, 255);
        }
        painter.fill_circle(x0 + (x1 - x0) * part, y, 3.0, luma::BRIGHT, 255);
    }
    if !home.degrees.is_empty() {
        let words = home.rain.as_ref().map_or(home.sky.as_str(), |rain| rain.words.as_str());
        let sky = if home.rain.is_some() { Sky::Rain } else { Sky::of(&home.sky, sys.hour) };
        draw_sky(painter, 32.0, 132.0, sky);
        painter.draw_text(&home.degrees, 60.0, 130.0, 30, luma::BRIGHT, 255, TextAlign::Left);
        let degrees_w = painter.measure_text(&home.degrees, 30).0;
        painter.stroke_circle(65.0 + degrees_w, 120.0, 3.0, 1.5, luma::BRIGHT, 255);
        let x = 76.0 + degrees_w;
        painter.with_clip(left, |painter| {
            if home.rain.is_some() || home.range.is_empty() {
                // Two short lines: "Rain in" over "20 min", or the sky alone.
                let (top, bottom) = match words.rsplitn(3, ' ').collect::<Vec<&str, 3>>().as_slice() {
                    [unit, count, lead] => (*lead, Some((*count, *unit))),
                    _ => (words, None),
                };
                let tone = if home.rain.is_some() { luma::BRIGHT } else { luma::TEXT };
                painter.draw_text(top, x, 122.0, SMALL_SIZE, tone, 255, TextAlign::Left);
                if let Some((count, unit)) = bottom {
                    let mut line = String::<24>::new();
                    let _ = write_parts(&mut line, &[count, " ", unit]);
                    painter.draw_text(&line, x, 139.0, SMALL_SIZE, tone, 255, TextAlign::Left);
                }
            } else {
                painter.draw_text(&home.sky, x, 122.0, SMALL_SIZE, luma::TEXT, 255, TextAlign::Left);
                painter.draw_text(&home.range, x, 139.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
            }
            painter.draw_text(&home.place, 12.0, 162.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
        });
    }
    match &home.rain {
        Some(rain) => {
            // The coming hour, a bar for each five minutes.
            let (x0, base) = (14.0, 190.0);
            for (slot, bar) in rain.bars.iter().enumerate() {
                let x = x0 + slot as f32 * 15.0;
                let top = base - 2.0 - *bar as f32 * 1.8;
                let tone = if *bar > 0 { luma::TEXT } else { luma::SUBTLE };
                painter.fill_rect(RectF::from_min_max(x, top, x + 10.0, base), 0.0, tone, 255);
            }
            painter.draw_text("now", x0, 204.0, 11, luma::DIM, 255, TextAlign::Left);
            painter.draw_text("1h", x0 + 175.0, 204.0, 11, luma::DIM, 255, TextAlign::Right);
        }
        None => painter.draw_text(&home.sunset, 12.0, 202.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left),
    }
    painter.stroke_line(HOME_SPLIT, 8.0, HOME_SPLIT, 212.0, 1.0, false, luma::SUBTLE, 255);

    // Right column.
    painter.draw_text(home.label, HOME_RIGHT, 12.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
    let corner = if home.corner_bright { luma::BRIGHT } else { luma::DIM };
    let label_w = painter.measure_text(home.label, SMALL_SIZE).0;
    // A timer counting down sits beside the corner's words, on their left, and is always bright.
    let timer_w = if screen.timer.is_empty() { 0.0 } else { painter.measure_text(&screen.timer, SMALL_SIZE).0 + 12.0 };
    let words = fitted(painter, &home.corner, SMALL_SIZE, width - label_w - 16.0 - timer_w);
    painter.draw_text(&words, HOME_EDGE, 12.0, SMALL_SIZE, corner, 255, TextAlign::Right);
    let corner_w = if words.is_empty() { 0.0 } else { painter.measure_text(&words, SMALL_SIZE).0 + 12.0 };
    painter.draw_text(&screen.timer, HOME_EDGE - corner_w, 12.0, SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Right);
    let words = fitted(painter, &home.title, 22, width);
    painter.draw_text(&words, HOME_RIGHT, 37.0, 22, luma::BRIGHT, 255, TextAlign::Left);
    let words = fitted(painter, &home.sub, BODY_SIZE, width);
    painter.draw_text(&words, HOME_RIGHT, 61.0, BODY_SIZE, luma::TEXT, 255, TextAlign::Left);
    if let Some(part) = home.progress {
        draw_bar(painter, HOME_RIGHT, HOME_EDGE, 76.0, part);
    }
    if !home.rows.is_empty() {
        painter.draw_text(home.section, HOME_RIGHT, 92.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
    }
    for (at, row) in home.rows.iter().enumerate() {
        let y = 111.0 + at as f32 * 21.0;
        if row.urgent {
            painter.stroke_line(HOME_RIGHT, y - 5.0, HOME_RIGHT + 7.0, y, 2.0, true, luma::BRIGHT, 255);
            painter.stroke_line(HOME_RIGHT + 7.0, y, HOME_RIGHT, y + 5.0, 2.0, true, luma::BRIGHT, 255);
        } else {
            painter.stroke_circle(HOME_RIGHT + 4.0, y, 3.5, 1.2, luma::TEXT, 255);
        }
        let when_w = if row.when.is_empty() { 0.0 } else { painter.measure_text(&row.when, SMALL_SIZE).0 + 10.0 };
        let words = fitted(painter, &row.text, BODY_SIZE, width - 16.0 - when_w);
        let tone = if row.urgent { luma::BRIGHT } else { luma::TEXT };
        painter.draw_text(&words, HOME_RIGHT + 16.0, y, BODY_SIZE, tone, 255, TextAlign::Left);
        let late = row.when.starts_with("overdue");
        painter.draw_text(&row.when, HOME_EDGE, y, SMALL_SIZE, if late { luma::BRIGHT } else { luma::DIM }, 255, TextAlign::Right);
    }
    if !home.foot.is_empty() {
        painter.stroke_line(HOME_RIGHT, 146.0, HOME_EDGE, 146.0, 1.0, false, luma::SUBTLE, 255);
        painter.draw_text(&home.foot_label, HOME_RIGHT, 158.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
        // Up to two lines, broken between words.
        let mut lines: Vec<String<96>, 2> = Vec::new();
        let mut current = String::<96>::new();
        let mut words = home.foot.split(' ').filter(|word| !word.is_empty()).peekable();
        while let Some(word) = words.next() {
            let mut longer = current.clone();
            let _ = write_parts(&mut longer, &[if current.is_empty() { "" } else { " " }, word]);
            if current.is_empty() || painter.measure_text(&longer, FOOT_SIZE).0 <= width {
                current = longer;
            } else if lines.len() == 1 {
                // No third line: say that it goes on.
                let _ = write_parts(&mut current, &[" ", word]);
                while words.peek().is_some() && current.len() < 90 {
                    let _ = write_parts(&mut current, &[" ", words.next().unwrap_or("")]);
                }
                break;
            } else {
                let _ = lines.push(core::mem::take(&mut current));
                push_clipped(&mut current, word);
            }
        }
        if !current.is_empty() {
            let _ = lines.push(fitted(painter, &current, FOOT_SIZE, width));
        }
        for (at, line) in lines.iter().enumerate() {
            painter.draw_text(line, HOME_RIGHT, 172.0 + at as f32 * 19.0, FOOT_SIZE, luma::TEXT, 255, TextAlign::Left);
        }
    }
    // The bottom line: the glasses' or the phone's message, else how the agents are doing.
    // The glasses' own battery sits at the end of it: the lower of the two sides, once it is known.
    let mut battery = String::<8>::new();
    let left = sys.battery_left_pct.min(sys.battery_right_pct);
    if left > 0 {
        use core::fmt::Write;
        let _ = write!(battery, "{left}%");
        painter.draw_text(&battery, HOME_EDGE, 208.0, SMALL_SIZE, if left <= 15 { luma::BRIGHT } else { luma::DIM }, 255, TextAlign::Right);
    }
    let taken = if battery.is_empty() { 0.0 } else { painter.measure_text(&battery, SMALL_SIZE).0 + 10.0 };
    let words = fitted(painter, &screen.footer, SMALL_SIZE, width - taken);
    painter.draw_text(&words, HOME_RIGHT, 208.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
}

fn write_parts<const N: usize>(out: &mut String<N>, parts: &[&str]) -> Result<(), ()> {
    for part in parts {
        for c in part.chars() {
            out.push(c).map_err(|_| ())?;
        }
    }
    Ok(())
}

/// Map pixels to a 5 m step: the panel shows about a kilometre across.
/// The most map points, roads and route together, drawn in one frame. The graphics chip takes a
/// fixed list of commands a frame (12288 words) and a line costs about 45 words a point; past
/// that the words, drawn last, would be the part left out. Roads arrive biggest first, so the ones
/// dropped are the smallest streets. A test draws the fullest frame through the real encoder.
const MAP_POINT_BUDGET: usize = 170;

const MAP_SCALE: f32 = 1.2;

/// Where a map point lands on the lens with the wearer at (`cx`, `cy`) facing up.
fn on_lens(point: board::MapPoint, pose: board::Pose, cx: f32, cy: f32) -> (f32, f32) {
    let east = (f32::from(point.0) - f32::from(pose.at.0)) * MAP_SCALE;
    let north = (f32::from(point.1) - f32::from(pose.at.1)) * MAP_SCALE;
    // The heading is a compass bearing, so "ahead" is (sin, cos) in east and north.
    let (cos, sin) = (f32::from(pose.cos) / 127.0, f32::from(pose.sin) / 127.0);
    let ahead = east * sin + north * cos;
    let right = east * cos - north * sin;
    (cx + right, cy - ahead)
}

fn draw_turn<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, x: f32, y: f32, turn: &str) {
    let tone = luma::BRIGHT;
    fn line<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, at: (f32, f32), a: (f32, f32), b: (f32, f32)) {
        painter.stroke_line(at.0 + a.0, at.1 + a.1, at.0 + b.0, at.1 + b.1, 3.0, true, luma::BRIGHT, 255);
    }
    match turn {
        "left" | "right" => {
            let side = if turn == "left" { -1.0 } else { 1.0 };
            line(painter, (x, y), (-6.0 * side, 12.0), (-6.0 * side, -4.0));
            line(painter, (x, y), (-6.0 * side, -4.0), (10.0 * side, -4.0));
            line(painter, (x, y), (10.0 * side, -4.0), (4.0 * side, -10.0));
            line(painter, (x, y), (10.0 * side, -4.0), (4.0 * side, 2.0));
        }
        "uturn" => {
            line(painter, (x, y), (6.0, 12.0), (6.0, -6.0));
            line(painter, (x, y), (6.0, -6.0), (-6.0, -6.0));
            line(painter, (x, y), (-6.0, -6.0), (-6.0, 8.0));
            line(painter, (x, y), (-6.0, 8.0), (-11.0, 2.0));
            line(painter, (x, y), (-6.0, 8.0), (-1.0, 2.0));
        }
        "arrive" => {
            painter.stroke_circle(x, y, 9.0, 3.0, tone, 255);
            painter.fill_circle(x, y, 3.5, tone, 255);
        }
        "roundabout" => {
            painter.stroke_circle(x, y + 2.0, 7.0, 3.0, tone, 255);
            line(painter, (x, y), (0.0, -5.0), (0.0, -13.0));
            line(painter, (x, y), (0.0, -13.0), (-5.0, -8.0));
            line(painter, (x, y), (0.0, -13.0), (5.0, -8.0));
        }
        _ => {
            line(painter, (x, y), (0.0, 12.0), (0.0, -11.0));
            line(painter, (x, y), (0.0, -11.0), (-6.0, -4.0));
            line(painter, (x, y), (0.0, -11.0), (6.0, -4.0));
        }
    }
}

/// The dashboard while a route is running: a heading-up map of the streets around the wearer
/// with the route on it, and beside it the next turn, how far it is and when they will arrive.
fn draw_drive<B: RenderBackend>(painter: &mut StereoPainter<'_, B>, screen: &Screen) {
    let board = board();
    let mut parts = board.nav().split('\u{1f}');
    let mut part = || parts.next().unwrap_or("");
    let (distance, instruction, totals, then, destination, turn) = (part(), part(), part(), part(), part(), part());

    painter.draw_text("Driving", 10.0, 14.0, SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Left);
    if let Some(paused) = screen.header.as_bytes().windows(7).rposition(|at| at == b"PAUSED ").map(|at| &screen.header[at..]) {
        let x = 22.0 + painter.measure_text("Driving", SMALL_SIZE).0;
        painter.draw_text(paused, x, 14.0, SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Left);
    }
    painter.draw_text(&screen.timer, 268.0, 14.0, SMALL_SIZE, luma::BRIGHT, 255, TextAlign::Right);
    painter.draw_text(destination, 530.0, 14.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Right);

    let panel = RectF::from_min_max(8.0, 28.0, 268.0, 156.0);
    painter.stroke_rect(panel, 8.0, 1.5, luma::DIM, 200);
    let (cx, cy) = (138.0, 124.0);
    let pose = board.pose().unwrap_or(board::Pose { at: (128, 128), cos: 127, sin: 0 });
    painter.with_clip(panel.inset_uniform(2.0), |painter| {
        let mut line = [(0.0f32, 0.0f32); board::MAX_ROUTE_POINTS];
        let mut drawn = board.route().len();
        for road in board.roads() {
            let count = road.points.len();
            let mut seen = false;
            for (slot, point) in line.iter_mut().zip(road.points.iter()) {
                *slot = on_lens(*point, pose, cx, cy);
                seen |= panel.contains(slot.0, slot.1);
            }
            // A road with no point on the panel is nearly always off it; skipping those keeps the
            // drawing list short.
            if seen && count >= 2 && drawn + count <= MAP_POINT_BUDGET {
                drawn += count;
                let width = if road.kind == 0 { 3.0 } else if road.kind == 1 { 2.2 } else { 1.4 };
                painter.stroke_polyline(&line[..count], width, false, luma::DIM, 255);
            }
        }
        let route = board.route();
        for (slot, point) in line.iter_mut().zip(route.iter()) {
            *slot = on_lens(*point, pose, cx, cy);
        }
        if route.len() >= 2 {
            painter.stroke_polyline(&line[..route.len()], 4.0, false, luma::BRIGHT, 255);
        }
        painter.fill_poly(&[(cx, cy - 10.0), (cx - 7.0, cy + 7.0), (cx + 7.0, cy + 7.0)], 0, 255);
        painter.fill_poly(&[(cx, cy - 8.0), (cx - 5.0, cy + 5.0), (cx + 5.0, cy + 5.0)], luma::BRIGHT, 255);
    });

    draw_turn(painter, 296.0, 52.0, turn);
    painter.draw_text(distance, 320.0, 50.0, 34, luma::BRIGHT, 255, TextAlign::Left);
    // The instruction on at most two lines, broken between words.
    let (mut first, mut second) = (String::<96>::new(), String::<96>::new());
    for word in instruction.split(' ') {
        let mut longer = first.clone();
        if !longer.is_empty() {
            let _ = longer.push(' ');
        }
        let _ = longer.push_str(word);
        if second.is_empty() && painter.measure_text(&longer, 17).0 <= 246.0 {
            first = longer;
        } else {
            if !second.is_empty() {
                let _ = second.push(' ');
            }
            let _ = second.push_str(word);
        }
    }
    painter.with_clip(RectF::from_min_max(280.0, 70.0, 534.0, 160.0), |painter| {
        painter.draw_text(&first, 284.0, 90.0, 17, luma::TEXT, 255, TextAlign::Left);
        painter.draw_text(&second, 284.0, 112.0, 17, luma::TEXT, 255, TextAlign::Left);
        painter.draw_text(totals, 284.0, 140.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
    });
    if !then.is_empty() {
        let mut next = String::<96>::new();
        let _ = next.push_str("Then: ");
        push_clipped(&mut next, then);
        painter.draw_text(&next, 10.0, 174.0, SMALL_SIZE, luma::TEXT, 255, TextAlign::Left);
    }
    painter.draw_text(&screen.footer, 10.0, 204.0, SMALL_SIZE, luma::DIM, 255, TextAlign::Left);
}

#[cfg(test)]
mod tests;
