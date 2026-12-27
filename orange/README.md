# Orange firmware for the glasses

Custom firmware for the RayNeo iO, installed beside stock Strix OS 1.0.8.22 with a boot switcher
that falls back to stock. **It has never run on the glasses.** Everything below is host-side.

`firmware/` is [RayNeoOrange](https://github.com/std-microblock/RayNeoOrange) (MIT, see `LICENSE`)
imported at upstream commit `b6f5b93`, plus our changes: the port from stock 1.0.8.13 to 1.0.8.22,
the dashboard app and its package store, and settings readback. Compare `firmware/` with upstream at
that commit to see exactly what differs.

## Build and audit a candidate

```bash
./orange/build-candidate.sh
```

Needs the original stock OTA zip (RayNeo's firmware, never committed; `STOCK_ZIP` overrides the
default path). Builds the boot switcher and firmware for the 1.0.8.22 layout, packs them behind the
untouched stock image, repacks the OTA zip and audits it. Output and its audit report land in
`firmware/target/candidate/`. The same source gives the same zip, byte for byte.

The audit (`tools/make_candidate.py`) fails unless: only `nuttx_ap.bin` and its manifest row differ
from stock; exactly the entry pointer and two call sites changed inside the stock image; the Orange
payload, radio blob and footer check out; and the trial latch is armed. Passing it says the package
is built as intended. It says nothing about whether the glasses accept or boot it.

## Tests

```bash
cd orange/firmware
cargo test --target x86_64-unknown-linux-gnu -p orange-protocol -p orange-shell -p orange-desktop-sim \
  -p orange-bt -p orange-app-dashboard -p orange-app-hub -p orange-app-sdk

# The relay's real transport against the real firmware responder (only the radio is replaced):
cargo build --target x86_64-unknown-linux-gnu -p orange-desktop-sim --bin rnlink_stdio
cd ../.. && python3 -m unittest relay.test.rnlink_firmware_test

# The boot switcher's own machine code from the built candidate, on an emulated Cortex-M (about a minute):
python3 -m venv /tmp/uc && /tmp/uc/bin/pip install unicorn
/tmp/uc/bin/python orange/tools/test_mux_10822.py
```

```bash
# Lens's own glasses link code (Swift, built on the Mac) against the same responder:
./orange/tools/test_lens_link.sh
```

`test_lens_link.sh` runs the code Lens uses to sign in, fill the dashboard and act on what the
wearer picks (`ios/Lens/Link/`) against the firmware's link code, shell and dashboard app, with a
fake desktop and a fake microphone. Bluetooth itself and the phone's microphone are not covered.

`cargo run --target x86_64-unknown-linux-gnu -p orange-desktop-sim --bin dashboard_png -- <dir>`
draws the dashboard's views to PNG files with the simulator's renderer.

`test_mux_10822.py` checks every boot decision (pending install, confirmed install, spent latch,
crash marker, missing or damaged payload, latch that does not stick, stuck flash controller) and
both hooks in the stock image. Its flash controller is modelled on how the switcher itself drives
it, so it shows the switcher is consistent with itself, not that the real chip agrees.

## The dashboard and Lens

The dashboard app (`firmware/crates/apps/orange-app-dashboard`) is the glasses' side of Lens: the
day at a glance, to-dos (press to mark done), written-up meetings, agents (read, answer with one
press, or speak a prompt), translation and questions. Lens sends every word it shows and does every
lookup through the relay; the glasses report what the wearer did. The wire format is in
`firmware/crates/orange-bt/src/dashboard_wire.rs` and, for Lens, `ios/Lens/Link/GlassesWire.swift`.
The glasses have no usable microphone under this firmware, so speaking happens on the phone.

## Trial install

`tools/install_trial.py` is the only way to put the candidate on the glasses, and a person runs it.

```bash
PY=python3   # a Python that has bleak
curl -X POST http://127.0.0.1:8460/api/glasses/release   # the relay lets go of the glasses
$PY orange/tools/install_trial.py                        # checks only, writes nothing
$PY orange/tools/install_trial.py --install              # writes firmware after you type the hash
```

Before `--install`: glasses awake, on the charger and next to the desktop; "Connect from this
phone" off in Lens; the RayNeo app closed on the phone, but still installed for recovery. The
checks refuse unless the glasses run stock 1.0.8.22, are idle with their firmware confirmed, have
room, and are at 50% battery or more.

What follows (the install and first start were seen on hardware on 2026-12-22, with the earlier
one-run build): the glasses restart into stock and confirm the update, then start Orange. Stock
stays installed beside it.

Which one starts next time:

- After Orange has run for a minute it re-arms the boot switcher (erases the latch sector), so
  every later start is Orange again. `tools/test_latch_10822.py` runs those flash routines against
  the real switcher in emulation; the erase has not run on the real chip yet.
- A crash, a hang in the first minute, or "Roll Back" in Settings spends the latch first, and the
  glasses start stock from then on until the next install. Stock's version reply carries the record.
- A flat battery no longer goes back to stock: Orange turns the display off and restarts itself
  when the battery has recovered.
- Not covered: a hang with interrupts masked after the first minute restarts into Orange again.

If the glasses refuse the package, nothing was written.

## Not covered

- Anything on real hardware beyond what the install above showed.
  Upstream's full-boot tests (`firmware/tools/test_mux_10813.py` and friends) need a Renode model
  of the chip that upstream keeps out of its repository, so they cannot be run here.
- Whether the glasses accept a modified OTA, and restoring stock over the same version.
