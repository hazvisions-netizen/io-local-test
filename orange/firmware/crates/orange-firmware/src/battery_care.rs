//! Battery care: what the stock firmware does for the two batteries beyond telling them to
//! carry on charging. The rules and their stock evidence are in `orange_sensors::care`; here
//! they are applied, a step at a time, from the sensors task.
//!
//! - At start each MAX17335 is read and what it holds is logged (`[CHG] L found ...`): its
//!   charge voltage and current, its Config, and its stored protection settings. That is what
//!   the chip enforces by itself, and charging is never made stronger than it.
//! - Hot (45 to 60 degrees, on a charger): stock's gentler voltage and current. Hotter than
//!   that, or under freezing: charging is switched off where the chip allows it. Back in the
//!   ordinary range: what was found is put back.
//! - Empty (a cell at or under 2850 mV, three readings running, no charger): the microphone is
//!   closed, and after a few seconds both batteries are put into ship mode, as stock does.

use core::sync::atomic::{AtomicBool, Ordering::Relaxed};

use orange_hal::log_println;
use orange_sensors::care::{self, CareError, EmptyWatch, Found, Heat, SIDES};
use orange_sensors::{DualBatteryStatus, SensorHub};

/// What to do once the batteries are empty.
///
/// `true`, stock's behaviour: both batteries are put into ship mode (`max17335_enter_ship_mode`
/// in stock: Config 0x0B |= 0x80 with write protection lifted). Each chip then disconnects its
/// battery and the glasses are without power: nothing lights, no button does anything. They
/// come back only when power is connected (the charging cable or the case), and then start
/// as from cold.
///
/// `false`: nothing is written. The glasses stay in their lowest idle (display off, microphone
/// closed) until the chips' own protection cuts the batteries off.
pub const SHIP_MODE_AT_EMPTY: bool = false;

/// How long after "empty" before ship mode, for the microphone to close and the store to settle.
const SETTLE_MS: u64 = 5_000;
/// How many times running a change is tried before it is given up until things change.
const TRIES: u8 = 3;

static EMPTY: AtomicBool = AtomicBool::new(false);

/// Whether the batteries are empty: nothing may be recorded, and nothing started.
#[inline]
pub fn empty() -> bool {
    EMPTY.load(Relaxed)
}

pub struct Care {
    found: [Option<Found>; 2],
    heat: [Heat; 2],
    /// Stock's hot voltage and current are in the chip.
    gentle: [bool; 2],
    /// Charging is switched off in the chip.
    off: [bool; 2],
    /// Changes that failed, running.
    failed: [u8; 2],
    watch: EmptyWatch,
    empty_since_ms: u64,
    shipped: bool,
    said_imbalance: bool,
    /// The ship mode test (Lens, Maintenance): when the batteries were asked, and since when
    /// the charger has been away with the glasses still running.
    ship_test_ms: Option<u64>,
    ship_unplugged_ms: Option<u64>,
}

impl Care {
    /// Read and log what each chip holds. Nothing is written.
    pub fn start(hub: &mut SensorHub) -> Self {
        let mut found = [None, None];
        for side in 0..2 {
            found[side] = hub.with_gauge(side, |g| care::read_found(g));
            match &found[side] {
                Some(f) => {
                    log_println!(
                        "[CHG] {} found: config={:04X} (manual charge {}) charge {} mA to {} mV (raw {:04X} {:04X}) comm={:04X} host may switch charging off: {}",
                        SIDES[side],
                        f.config,
                        if f.manual_charge() { "on" } else { "off" },
                        care::charge_raw_to_ma(f.charging_current),
                        care::charge_raw_to_mv(f.charging_voltage),
                        f.charging_current,
                        f.charging_voltage,
                        f.comm,
                        if f.host_override() { "yes" } else { "no" }
                    );
                    let p = &f.protection;
                    log_println!(
                        "[CHG] {} stored protection 1D0: {:04X} {:04X} {:04X} {:04X} {:04X} {:04X} {:04X} {:04X}",
                        SIDES[side], p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7]
                    );
                    log_println!(
                        "[CHG] {} stored protection 1D8: {:04X} {:04X} {:04X} {:04X} {:04X} {:04X} {:04X} {:04X}",
                        SIDES[side], p[8], p[9], p[10], p[11], p[12], p[13], p[14], p[15]
                    );
                }
                None => log_println!("[CHG] {} found: the chip did not answer; it will be left alone", SIDES[side]),
            }
        }
        Self {
            found,
            heat: [Heat::Normal; 2],
            gentle: [false; 2],
            off: [false; 2],
            failed: [0; 2],
            watch: EmptyWatch::new(),
            empty_since_ms: 0,
            shipped: false,
            said_imbalance: false,
            ship_test_ms: None,
            ship_unplugged_ms: None,
        }
    }

    /// The ship mode test, asked for from Lens: what `SHIP_MODE_AT_EMPTY` would do, done once
    /// by hand and only with a charger connected, so that the glasses cannot be left dead.
    ///
    /// Ship mode is the battery chip disconnecting its battery (stock's
    /// `max17335_enter_ship_mode`, which stock follows with a power-off). Only power on the
    /// charging contacts brings the chip back, and the glasses then start from cold; the boot
    /// switcher starts Orange, as after any restart once Orange has run a minute. On a charger
    /// the glasses run from the charger, so the test shows three things: whether each chip
    /// takes the bit (Config read back), whether the glasses go off when the charger is then
    /// taken away, and whether putting it back starts them. If they are still running a
    /// minute after the charger went, or ten minutes after the asking with the charger never
    /// taken away, the bit is taken back out so that it cannot act later.
    fn ship_test(&mut self, hub: &mut SensorHub, power: bool, now_ms: u64) {
        if crate::deep::take_ship_test() {
            if !power {
                log_println!("[PWR] ship mode test REFUSED: no charger is connected; nothing was written");
                crate::deep::ship_test_went(2);
                return;
            }
            log_println!("[PWR] ship mode test: asking both batteries for ship mode with the charger connected; take the charger away to see whether the glasses go off, and put it back to start them");
            for side in 0..2 {
                match hub.with_gauge(side, |g| care::enter_ship(g)) {
                    Ok(config) => log_println!("[PWR] ship mode test: {} asked, config reads {:04X}", SIDES[side], config),
                    Err(error) => log_println!("[PWR] ship mode test: {} not taken ({:?})", SIDES[side], error),
                }
            }
            self.ship_test_ms = Some(now_ms);
            self.ship_unplugged_ms = None;
            crate::deep::ship_test_went(3);
            return;
        }
        let Some(asked_ms) = self.ship_test_ms else {
            return;
        };
        if power {
            self.ship_unplugged_ms = None;
        }
        let unplugged_ms = if power { 0 } else { now_ms.saturating_sub(*self.ship_unplugged_ms.get_or_insert(now_ms)) };
        if unplugged_ms >= 60_000 || (power && now_ms.saturating_sub(asked_ms) >= 600_000) {
            self.ship_test_ms = None;
            log_println!(
                "[PWR] ship mode test over: the glasses are still running {}; taking the bit back out",
                if power { "ten minutes after the asking, on the charger" } else { "a minute after the charger was taken away, so ship mode was NOT entered" }
            );
            for side in 0..2 {
                match hub.with_gauge(side, |g| care::leave_ship(g)) {
                    Ok(config) => log_println!("[PWR] ship mode test: {} config reads {:04X}", SIDES[side], config),
                    Err(error) => log_println!("[PWR] ship mode test: {} bit NOT taken back out ({:?})", SIDES[side], error),
                }
            }
            crate::deep::ship_test_went(4);
        }
    }

    /// The sides whose charging is switched off, which the feeding must not switch back on.
    pub fn keep_off(&self) -> [bool; 2] {
        self.off
    }

    /// One look at the batteries, with `power` saying whether a charger is connected.
    pub fn step(&mut self, hub: &mut SensorHub, power: bool, batteries: &DualBatteryStatus, now_ms: u64) {
        for (side, battery) in [batteries.left, batteries.right].iter().enumerate() {
            if battery.present {
                self.heat_step(hub, side, power, battery.temp_c);
            }
        }
        self.empty_step(hub, power, batteries, now_ms);
        self.ship_test(hub, power, now_ms);
        if !self.said_imbalance
            && !power
            && let Some(diff) = care::imbalance_mv(batteries)
        {
            self.said_imbalance = true;
            log_println!(
                "[CHG] the batteries differ by {} mV (L {} mV, R {} mV): logged only, nothing is changed",
                diff,
                batteries.left.voltage_mv,
                batteries.right.voltage_mv
            );
        }
    }

    fn heat_step(&mut self, hub: &mut SensorHub, side: usize, power: bool, temp_c: i8) {
        let Some(found) = self.found[side] else { return };
        // Off the charger there is nothing to be careful with: the chip goes back as found.
        let heat = if power { care::next_heat(self.heat[side], temp_c) } else { Heat::Normal };
        if heat != self.heat[side] {
            log_println!("[CHG] {} battery at {} C: {:?} -> {:?}", SIDES[side], temp_c, self.heat[side], heat);
            self.heat[side] = heat;
            self.failed[side] = 0;
        }
        if self.failed[side] >= TRIES {
            return;
        }
        // Gentle while hot, and left gentle while stopped if it already was.
        let want_gentle = heat == Heat::Hot || (heat == Heat::Stopped && self.gentle[side]);
        let want_off = heat == Heat::Stopped;
        let mut result: Result<(), CareError> = Ok(());
        if want_gentle && !self.gentle[side] {
            result = hub.with_gauge(side, |g| care::enter_hot(g, &found)).map(|(v, i)| {
                self.gentle[side] = true;
                log_println!(
                    "[CHG] {} hot: charging at {} mA to {} mV (found {} mA to {} mV), read back",
                    SIDES[side],
                    care::charge_raw_to_ma(i),
                    care::charge_raw_to_mv(v),
                    care::charge_raw_to_ma(found.charging_current),
                    care::charge_raw_to_mv(found.charging_voltage)
                );
            });
        } else if !want_gentle && self.gentle[side] {
            result = hub.with_gauge(side, |g| care::leave_hot(g, &found)).map(|()| {
                self.gentle[side] = false;
                log_println!("[CHG] {} charging put back as found, read back", SIDES[side]);
            });
        }
        if result.is_ok() && want_off && !self.off[side] {
            result = hub.with_gauge(side, |g| care::stop_charging(g, &found)).map(|()| {
                self.off[side] = true;
                log_println!("[CHG] {} charging switched off at {} C, read back", SIDES[side], temp_c);
            });
            if result == Err(CareError::NotAllowed) {
                // The chip's own protection is what stops it; nothing more is tried.
                self.failed[side] = TRIES;
                log_println!(
                    "[CHG] {} at {} C: this chip does not let the host switch charging off; left to its own protection",
                    SIDES[side],
                    temp_c
                );
                return;
            }
        } else if result.is_ok() && !want_off && self.off[side] {
            // The feeding clears the bit again, as it always has.
            self.off[side] = false;
            log_println!("[CHG] {} charging allowed again at {} C", SIDES[side], temp_c);
        }
        match result {
            Ok(()) => self.failed[side] = 0,
            Err(error) => {
                self.failed[side] += 1;
                log_println!(
                    "[CHG] {} change not made ({:?}, try {} of {}): the chip is left as it is",
                    SIDES[side],
                    error,
                    self.failed[side],
                    TRIES
                );
            }
        }
    }

    fn empty_step(&mut self, hub: &mut SensorHub, power: bool, batteries: &DualBatteryStatus, now_ms: u64) {
        if empty() {
            if power {
                EMPTY.store(false, Relaxed);
                self.shipped = false;
                self.watch = EmptyWatch::new();
                log_println!("[PWR] power is back: no longer empty");
            } else if !self.shipped && now_ms.saturating_sub(self.empty_since_ms) >= SETTLE_MS {
                self.shipped = true;
                if !SHIP_MODE_AT_EMPTY {
                    log_println!("[PWR] empty: ship mode is switched off in this build; staying idle");
                    return;
                }
                log_println!("[PWR] empty: putting both batteries into ship mode; power on a charger brings them back");
                for side in 0..2 {
                    match hub.with_gauge(side, |g| care::enter_ship(g)) {
                        Ok(config) => log_println!("[PWR] {} ship mode asked for, config reads {:04X}", SIDES[side], config),
                        Err(error) => log_println!("[PWR] {} ship mode not taken ({:?})", SIDES[side], error),
                    }
                }
            }
        } else if self.watch.step(batteries, power) {
            EMPTY.store(true, Relaxed);
            self.empty_since_ms = now_ms;
            log_println!(
                "[PWR] empty: L {} mV, R {} mV, at or under {} mV with no charger; the microphone is closed",
                batteries.left.voltage_mv,
                batteries.right.voltage_mv,
                care::EMPTY_MV
            );
        }
    }
}
