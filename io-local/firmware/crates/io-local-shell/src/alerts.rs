//! The wearer's rules for alerts, applied to the banners of the phone's notifications, and how
//! long a look keeps the dashboard up.

use super::*;
use io_local_protocol::alerts::{self, AlertRulesMessage};

impl IoLocalShell {
    /// The banner as it is to be shown, or none while the rules hold it: it is in the history
    /// all the same. A banner of the glasses' own is not the phone's, and is left alone.
    pub(crate) fn by_the_rules(&self, mut toast: NotificationToast) -> Option<NotificationToast> {
        if let Some(kind) = alerts::banner_kind(toast.id) {
            let minute = self.sys.hour as u16 * 60 + self.sys.minute as u16;
            let mirror = if self.sys.mirroring { alerts::HOLD_MIRROR } else { 0 };
            let prompter = if self.power_state == PowerState::Active && self.active_app == AppId::Prompter { alerts::HOLD_TELEPROMPTER } else { 0 };
            // While the time is not known, no hour of it is a quiet one.
            let rules = alerts::AlertRules { quiet: self.sys.alerts.quiet && self.sys.clock_known, ..self.sys.alerts };
            if rules.holds(kind, minute, self.sys.doing | mirror | prompter) {
                return None;
            }
            toast.ttl_ms = self.sys.alerts.show_s as u16 * 1000;
        }
        Some(toast)
    }

    pub(crate) fn on_alert_rules(&mut self, message: AlertRulesMessage) {
        match message {
            AlertRulesMessage::Set(rules) => self.sys.alerts = rules,
            AlertRulesMessage::Ask => {}
            AlertRulesMessage::Told { .. } => return,
        }
        self.push_outbound(ShellOutbound::TellAlertRules(self.sys.alerts));
    }

    /// How far the time nothing was touched is run on when a look opens the dashboard, so that
    /// it stays for as long as the wearer chose.
    pub(crate) fn idle_after_look_s(&self) -> f32 {
        ACTIVE_IDLE_SLEEP_S
            - match self.sys.alerts.look_s {
                alerts::LOOK_AS_IT_COMES => LOOK_SLEEP_S,
                alerts::LOOK_UNTIL_DISMISSED => alerts::LOOK_LONGEST_S,
                seconds => seconds as f32,
            }
    }
}
