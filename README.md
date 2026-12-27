# Glasses

Software for the RayNeo iO glasses. The glasses show a dashboard, listen, and answer questions. All
the data stays on machines that you own, and on your own Claude and Apple accounts.

There are three parts.

| Part | Folder | Runs on | What it does |
|---|---|---|---|
| Lens | `ios/` | iPhone | Holds the Bluetooth link to the glasses. Records meetings. Sends the dashboard. See [ios/README.md](ios/README.md). |
| Relay | `relay/` | A Linux desktop | Transcribes with a local Whisper server. Asks Claude. Keeps meetings, to-dos and voices. See [relay/README.md](relay/README.md). |
| Orange | `orange/` | The glasses | Custom firmware, installed beside the stock firmware. See [orange/README.md](orange/README.md). |

Two older parts are still in the tree. `src/`, `res/` and `manifest.json` are Beacon, an app for
the stock firmware. `control/` is an earlier study of the glasses in Rust. The relay
uses `control/` to keep the settings of the glasses.

The phone reaches the relay through Tailscale. The relay listens on `127.0.0.1:8460` only, and
`tailscale serve` puts it on your tailnet. The relay answers only the owner of the tailnet node.
There is no key in the phone app.

## Local values

Some values are different for each person. They are in files that git ignores. For each file there
is an example in the tree. Copy the example and put your values in the copy.

| File | Example | What it holds |
|---|---|---|
| `ios/Local.xcconfig` | `ios/Local.example.xcconfig` | Your Apple team ID, the start of the bundle identifiers, the host and port of your relay. |
| `ios/ExportOptions.plist` | `ios/ExportOptions.example.plist` | Your Apple team ID, for the upload to TestFlight. |
| `relay/local.json` | `relay/local.example.json` | The Bluetooth address and name of your glasses, and six bytes that name the desktop to them. Only the old Bluetooth path from the desktop needs this file. |
| `local.env` | none | `LENS_MAC_HOST`, the ssh name of your Mac. `LENS_EXPORT_OPTIONS`, if the export options file is not in the usual place. `ios/upload.sh` and `orange/tools/test_lens_link.sh` read this file. |

The Claude API key is not in a file in this tree. The relay reads `ANTHROPIC_API_KEY` from its
environment. Put the key in `~/.config/glasses-relay/env` with mode 600, or sign in with
`ant auth login`.

Beacon and `control/` have the placeholder host `relay.example.ts.net`. For Beacon, put your host
in `src/GlanceScene.ts`, `src/BeaconWidget.ts` and `manifest.json` before you build. For
`control/`, set `GLASSES_RELAY_URL`.

## Start the relay

You need Node 22.18 or later, Tailscale, and a Whisper server on `127.0.0.1:8178`.

```bash
cd relay && npm ci
mkdir -p ~/.config/systemd/user && cp glasses-relay.service ~/.config/systemd/user/
systemctl --user enable --now glasses-relay
sudo tailscale serve --bg --https=8460 http://127.0.0.1:8460
curl -s http://127.0.0.1:8460/api/health
```

The unit file expects this tree in `~/Projects/glasses`. Change `ExecStart` if your tree is in a
different folder.

After a change to `relay/server.mjs`:

```bash
node --check relay/server.mjs
systemctl --user restart glasses-relay
journalctl --user -u glasses-relay -n 20 --no-pager
```

A restart stops a recording for a few seconds. Lens continues with its next piece of audio. Do not
restart during a meeting.

Meetings and transcripts are in `~/.local/share/glasses-relay/`. They are private. Do not paste
them into logs or bug reports.

## Tests

```bash
# Relay. Some tests run the settings core, so build it first.
(cd control && cargo build)
cd relay && npm ci && npm test

# The relay's Bluetooth transport, with the firmware's own responder
cd orange/firmware && cargo build --target x86_64-unknown-linux-gnu -p orange-desktop-sim --bin rnlink_stdio
cd ../.. && python3 -m unittest relay.test.rnlink_transport_test relay.test.rnlink_firmware_test

# Firmware, on the host
cd orange/firmware
cargo test --target x86_64-unknown-linux-gnu -p orange-protocol -p orange-shell -p orange-desktop-sim \
  -p orange-bt -p orange-app-dashboard -p orange-app-hub -p orange-app-sdk

# The settings core
cd control && cargo test

# The link code of Lens with the firmware's responder. This needs a Mac that you can reach with ssh.
./orange/tools/test_lens_link.sh
```

Some of the Python tests need the stock firmware package from RayNeo. That package is not in this
tree. Those tests are skipped when the package is not there.

To build a firmware package that you can install, you need the original stock update file from
RayNeo. `orange/README.md` tells you how. Read it to the end before you install: the firmware
writes to the flash of the glasses.

## Before you make the tree public

`tools/export-public.sh <folder>` copies the tree into an empty folder and looks for private values
in the copy. It stops with an error if it finds one. Put your own private strings, one on each
line, in `local/private-strings.txt`. Git ignores that file.

## Licence

MIT. See [LICENSE](LICENSE). Some parts come from other people and keep their own licence. See
[NOTICE](NOTICE).
