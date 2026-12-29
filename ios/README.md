# Lens

Lens is the iPhone app for the glasses. It holds the Bluetooth link to the glasses, records
meetings, and sends the dashboard. It also updates the firmware of the glasses and runs small apps
for them. It sends what it hears to your own relay and to no other server. A hosted app can reach a
host on the internet only if you allow that host.

## Build

You need a Mac with Xcode 16 or later and XcodeGen (`brew install xcodegen`). The app is for
iOS 17 or later. The Xcode project is not in the tree. XcodeGen makes it from `project.yml`.

Copy `Local.example.xcconfig` to `Local.xcconfig` and put your values in it. Git ignores
`Local.xcconfig`.

| Setting | What to put there |
|---|---|
| `DEVELOPMENT_TEAM` | Your Apple team ID. It has 10 characters. |
| `BUNDLE_ID_PREFIX` | A domain that you own, in reverse. The app is `<prefix>.glasses` and the share extension is `<prefix>.glasses.share`. Apple lets only one team use a bundle identifier, so you cannot sign with mine. |
| `RELAY_HOST` | The host and port of your relay, for example `relay.example.ts.net:8460`. Do not write `https://`: two slashes start a comment in an xcconfig file. |

Then make the project and open it.

```bash
cd ios
xcodegen generate
open Lens.xcodeproj
```

Run `xcodegen generate` again after you add a file or change `project.yml`.

## What the app asks for

All of this is in `project.yml`. XcodeGen writes `Lens/Info.plist` and `Lens/Lens.entitlements`
from it.

| Item | Why |
|---|---|
| Background mode `bluetooth-central` | Lens keeps the link to the glasses while the phone is locked. |
| Background mode `location` | Lens gives directions while the phone is locked. |
| Bluetooth | The link to the glasses. |
| File type `.rpk` | You can open a hosted app from Files or the share sheet. |
| Calendar | The next entries on the glasses. This is off until you turn it on in Settings. |
| Location when in use | The weather, drive times and directions from Apple, and the streets near you from your relay. |
| Reminders | Lens adds reminders for things you say you will do, and shows the next one on the glasses. |
| WeatherKit entitlement | Apple Weather for the dashboard. |
| URL scheme `lens` | The share extension gives a place to the app with `lens://drive?...`. |

WeatherKit needs a paid Apple Developer Program membership. Turn on the WeatherKit capability for
your app identifier on developer.apple.com. I did not try a free Apple account. If you use one,
remove the `com.apple.developer.weatherkit` line from `project.yml` first, and the weather will not
work.

## Run on a phone

Connect the phone, select it in Xcode, and run the `Lens` scheme. Xcode signs the app with your
team. The first time, the phone asks you to trust the developer.

In Lens, open Settings and check the relay address. Then open Glasses and turn on "Connect from this
phone". The phone asks for Bluetooth permission at that point. The glasses must run the io-local
firmware for the dashboard. To install it, read all of [io-local/README.md](../io-local/README.md)
first. The install writes to the flash of the glasses.

When Lens connects, it switches on sound-keeping. The glasses then take over the area where the
stock firmware keeps its data. You cannot undo that. The switch for it is in Maintenance, and it
works only while the glasses are connected. So you cannot turn it off before the first connection.

## TestFlight

TestFlight needs a paid Apple Developer Program membership and an app record in App Store Connect
with your bundle identifier.

The plain way is Xcode: Product > Archive, then Distribute App > TestFlight.

`upload.sh` does the same from a Linux machine that can reach a Mac with ssh. I use it because I
edit on Linux. It does these steps:

1. It copies `ios/` to `~/Developer/lens/` on the Mac with `rsync --delete`. An edit made only on
   the Mac is lost, so edit on the Linux machine.
2. It runs `xcodegen generate` and makes an archive without a signature. The build number is the
   date and time.
3. It puts the entitlements into the archive. An archive without a signature has none.
4. It exports and uploads with `xcodebuild -exportArchive`. Apple signs the app at this step. Xcode
   on the Mac must be signed in to your Apple account.
5. It keeps the symbols of the last eight builds in `~/Developer/lens-symbols/` on the Mac.

Before the first run, copy `ExportOptions.example.plist` to `ExportOptions.plist` and put your team
ID in it. Put the ssh name of the Mac in `local.env` at the top of the tree:

```
LENS_MAC_HOST=my-mac
```

The script prints `build YYYYMMDDHHMM` and then `Upload succeeded`. If it prints `error:` lines,
the Swift build failed, and the full log is `/tmp/tf-lens-archive.log` on the Mac. If there is no
`Upload succeeded`, read `/tmp/tf-lens-upload.log` on the Mac. Apple can ask for a sign-in or a new
agreement there.

Apple processes a build for 5 to 15 minutes. Then the build is in the TestFlight app on the phone.

To change the version, set `MARKETING_VERSION` in `project.yml`.

## How the app is structured

Lens is a SwiftUI app for iPhone. The Xcode project is generated from `ios/project.yml` with XcodeGen. There are two targets: the app (`Lens`) and a share extension (`LensShare`). A Swift package (`ios/Package.swift`) builds the link code as a Mac command-line tool for testing.

### Folders and files

| Path | What it holds |
|---|---|
| `ios/project.yml` | The XcodeGen spec: targets, background modes, the permission texts, the `lens://` URL scheme. |
| `ios/Config.xcconfig`, `ios/Local.example.xcconfig` | The build settings that are different for each person. See "Build" above. |
| `ios/Lens/App/LensApp.swift` | The app's entry point. Starts everything that keeps running (reminders sync, dashboard feed, glasses link, pause, timers, briefing and nudges, the microphone, all-day listening). Also `RootView`: the five tabs (Record, Drive, Memory, Glasses, Settings) and the bar shown while a route runs. |
| `ios/Lens/App/Crumbs.swift` | A trail of what Lens did as it opened, written to a file. If the last opening ended early, the next one shows that trail (`OpeningTroubleView`) instead of starting everything again. |
| `ios/Lens/Link/` | The glasses link, with no UIKit or CoreBluetooth in it, so it also builds on a Mac. |
| `ios/Lens/Link/RNLink.swift` | The byte-level protocol: frames, CRC, the sign-in fields, envelopes. |
| `ios/Lens/Link/GlassesSession.swift` | One signed-in conversation with the glasses: sign-in, requests and answers, settings, clock, log, audio, storage, firmware update. Defines `LinkTransport`, the protocol a transport must meet. |
| `ios/Lens/Link/GlassesWire.swift` | Names and size limits of the dashboard fields and lists Lens sends, and the actions the glasses send back. |
| `ios/Lens/Link/GlassesBridge.swift` | Keeps the dashboard on the glasses up to date and does what the wearer asks from it (refresh, tick a to-do, open or answer an agent, listen, translate, pause). |
| `ios/Lens/Link/GlassesAudio.swift` | The glasses' microphone stream: blocks, acknowledgement, decoding (ADPCM, and Opus from glasses with an older build), the on-phone store of blocks. |
| `ios/Lens/Link/GlassesStorage.swift` | Sound kept on the glasses' own storage: the storage test, the keep switch, forgetting, fetching kept blocks. |
| `ios/Lens/Link/LensDefaults.swift` | The switches kept on the phone and what each is before anyone has touched it: listening and "Only with the glasses" on, every trial off. |
| `ios/Lens/Link/BoneMicCompare.swift` | The ten-second test that sets the bone-conduction microphone beside the left one: starting it, following it, the instructions with their countdown, and the table of seconds. |
| `ios/Lens/Link/BoneMicTest.swift` | The ten-second test of the glasses' bone-conduction microphone: starting it, following it, and saying the result in plain words. |
| `ios/Lens/Link/CompassSetup.swift` | The set-up of the glasses' compass: asking for each step, reading how it went, and saying the result in plain words. |
| `ios/Lens/Link/CompassKeep.swift` | What Lens keeps for the glasses' compass and the sums around it: the copy of the calibration (`CompassKept`, and the `lens://compass-restore` link that puts one in), what to send when the glasses and Lens differ (`CompassSync.plan`), and the check against the way the wearer walks (`WalkCheck`). No Apple frameworks, so the link harness tests it. |
| `ios/Lens/Model/CompassKeeper.swift` | The compass once it is set up: keeps Lens's copy in this phone's settings and gives it back to glasses that lost theirs, sends the declination (the phone's own true heading minus magnetic heading, asked at most once a day) and the trim, and feeds `WalkCheck` from the phone's course while walking. |
| `ios/Lens/Link/OwnSettings.swift` | The settings that the glasses save themselves: the message, and what Lens shows while it waits for the answer. |
| `ios/Lens/Link/RadioCheck.swift`, `ExtraMemory.swift` | The reading of radio and battery values with the two radio trials, and the five steps of the extra memory trial. |
| `ios/Lens/Link/GlassesBackup.swift` | Carries the read-only backup of the glasses' storage chips to the relay. |
| `ios/Lens/Link/FirmwareInstall.swift` | The phone's side of an install onto glasses that run the stock firmware. |
| `ios/Lens/Link/Hosted*.swift` | Apps whose script runs in Lens while the glasses draw: the messages and drawing (`HostedWire`), reading an `.rpk` (`HostedPackage`), the hosts one may reach (`HostedNet`), the script engine and its limits (`HostedSandbox`, `HostedPrelude`), and the running of one (`HostedRunner`). How to write one: `examples/hosted/README.md`. |
| `ios/Lens/Link/NavMap.swift`, `SharedPlace.swift`, `NotifyApps.swift`, `LinkJournal.swift` | The driving map frame; a place shared from a maps app; the list of apps whose notifications the glasses show; the phone's own journal of the link. |
| `ios/Lens/Model/` | App state and services. |
| `ios/Lens/Model/BluetoothLink.swift` | The CoreBluetooth transport (`BluetoothCentral`, `BluetoothLink`). |
| `ios/Lens/Model/GlassesLink.swift` | Keeps Lens connected to the glasses, reconnects, restores saved settings, and offers the actions the screens call. |
| `ios/Lens/Model/GlassesEars.swift` | Listening through the glasses' microphone, which is the only one listened to, and the Maintenance trial switches. |
| `ios/Lens/Model/TranslateSaid.swift`, `WakePhrase.swift` | What Translate last gave to say aloud; the wake phrase, kept on the phone and on the relay. |
| `ios/Lens/Model/HostedApps.swift` | The hosted apps kept on the phone and what each is allowed. |
| `ios/Lens/Model/Relay.swift` | The HTTPS client for the relay. |
| `ios/Lens/Model/MeetingRecorder.swift`, `PhoneMicrophone.swift`, `LiveMicrophone.swift`, `ProactiveCards.swift`, `ListeningPause.swift` | Meeting recording, what is done with what the glasses hear (Ask, Translate, voice samples, cards), sentence cutting, cards, and the pause. All of it is from the glasses' microphone. Lens never uses the phone's. |
| `ios/Lens/Model/DashboardFeed.swift`, `Ahead.swift`, `Reminders.swift`, `Timers.swift` | The calendar, weather and battery feed; the morning briefing, nudges and pre-meeting card; Apple Reminders; timers. |
| `ios/Lens/Model/Navigator.swift`, `PlaceSearch.swift` | Driving directions (Apple Maps) and place search. |
| `ios/Lens/Model/FirmwareUpdater.swift`, `BackupRun.swift`, `VoiceBook.swift` | State behind the Maintenance and Voices screens. |
| `ios/Lens/Model/Intents.swift` | Shortcuts and Siri actions. |
| `ios/Lens/Views/` | The screens: `Views.swift` (Record, Ask, Meetings, Settings), `NavigateView.swift` (Drive), `MemoryView.swift`, `GlassesView.swift`, `OwnSettingsSection.swift`, `NotificationsView.swift`, `MaintenanceView.swift`, `FirmwareUpdateView.swift`, `VoicesView.swift`, `HostedAppsView.swift`, `CompassSetupView.swift`, `TranslateSaidView.swift`, `WakePhraseSection.swift`. `Fold.swift` shows two panes on a wide screen and one on a narrow one. `Theme.swift` holds colours and shared controls. |
| `ios/Lens/Resources/Assets.xcassets` | The app icon and accent colour. |
| `ios/Lens/Lens-Bridging-Header.h` | Exposes the C Opus decoder to Swift. |
| `ios/Vendor/opus-celt/` | The CELT layer of libopus, in C, with its licence and authors files. Used to decode sound from the glasses. |
| `ios/LensShare/ShareViewController.swift` | The "Drive with Lens" share extension. It reads a shared place, opens Lens with a `lens://drive` link and closes. It keeps and sends nothing itself. |
| `ios/LinkHarness/main.swift`, `Hosted.swift` and `ios/Package.swift` | A Mac command-line tool built from `Lens/Link` plus the harness. It runs the app's link code against the firmware's own responder over stdin and stdout, so the protocol can be tested without a phone or glasses. |
| `ios/upload.sh` | Builds on a Mac from a Linux machine and uploads to TestFlight. See "TestFlight" above. |

`Lens/Info.plist` and `Lens/Lens.entitlements` are not in the repository. `project.yml` names them and XcodeGen writes them.

### How the app talks to the glasses

Lens talks to the glasses over Bluetooth LE. It needs the io-local firmware on the glasses for the dashboard; the stock firmware answers only the sign-in, status and install messages.

`Model/BluetoothLink.swift` connects to GATT service `0xB81D`. It writes to one characteristic, takes notifications from a second, and reads a 20-byte pairing descriptor from a third. The firmware side is `io-local-bt/src/gatt.rs` (the attribute table) and `io-local-bt/src/ble.rs`. The central is created with a restore identifier, so iOS can start Lens again in the background when the glasses answer.

`Link/RNLink.swift` and `io-local-bt/src/rnlink.rs` agree on the frame: magic `AA 55`, a big-endian length, a body (sequence number, a flags byte, a business id, the payload) and a CRC-16/XMODEM over the body. Frames that start `55 AA` are acknowledgements; the app drops them. Most payloads are an "envelope": a kind number, a little JSON and optional bytes.

`GlassesSession.signIn()` reads the pairing descriptor (its first six bytes are the glasses' address), then sends two messages on business `0x10`. The first is a hello with a six-byte phone id that Lens makes up once. The second is a challenge: each side proves itself with a SHA-256 over the other's random bytes, both addresses and a fixed salt. The salt is public, so the handshake identifies the glasses and keeps nothing secret. Lens signs in as a guest and refuses glasses that say they are tied to an account. The firmware side is the guest authentication in `io-local-bt/src/link_service.rs`.

Phone notifications need a bonded, encrypted link. That is ordinary Bluetooth pairing, done by iOS and by `io-local-bt/src/smp.rs`. The glasses then read notifications from the phone themselves (`io-local-bt/src/ancs.rs`). Lens only tells the glasses which apps to let through.

The channels. The firmware calls them business ids.

| Business | Carries | Swift | Firmware |
|---|---|---|---|
| `0x10` pairing | The sign-in handshake. | `RNLink.swift`, `GlassesSession.swift` | `link_service.rs` |
| `0x0F` system | Clock, phone battery and presence, and the settings record (12 or 13 bytes: picture distance, brightness, look-up angle, captions, translation, screen height). Tag 7 is a separate message for the settings that the glasses save themselves: Look Around, Motion, Crown, Hold to open and Extra memory. A value of 255 means "do not change". The glasses answer with all five values and a byte that says how the extra memory stands. | `GlassesSession.swift`, `OwnSettings.swift`, `Model/GlassesLink.swift` | `rnlink.rs` names the business, `io-local-protocol/src/system.rs` the messages. |
| `0x09` update service | Firmware name and battery level. Also the stock firmware's own install: the glasses ask for the file list and file ranges, and the phone answers. | `GlassesSession.swift`, `FirmwareInstall.swift` | `link_service.rs` (read-only answers on io-local) |
| `0xF2` dashboard | Kind 5: one ready-made text field, or one row of a list (calendar, weather, reminders, to-dos, meetings, agents, navigation, notification apps, live lines, pause, timers). Kind 7: one thing the wearer did on the glasses. | `GlassesWire.swift`, `GlassesBridge.swift`, `NavMap.swift` | `dashboard_wire.rs` |
| `0xF3` diagnostics | Everything else, by kind. See below. | `GlassesSession.swift` and the files named below | `link_service.rs` |
| `0xF1` apps | Hosted apps: the list, the screens they send, and the turns and presses that come back. | `HostedWire.swift`, `GlassesSession.swift` | `io-local-protocol/src/hosted.rs` |
| `0xF4` bulk | Pieces of recorded sound the glasses send without being asked. | `GlassesAudio.swift` | `bulk.rs` |

The kinds on the diagnostics channel, `0xF3`.

| Kind | What | Swift | Firmware |
|---|---|---|---|
| 1 | Link report. | `GlassesSession.storageWindow()` | `link_service.rs` |
| 4 | A piece of the glasses' log. | `GlassesSession.log()` | `link_service.rs` |
| 10, 11, 12 | Update of io-local from the phone: begin (size, CRC-32, SHA-256), data pieces, commit. | `GlassesSession.install()` | `link_service.rs` |
| 20 to 23 | Read-only backup of the storage chips. | `GlassesBackup.swift` | `io-local-storage/src/backup.rs`, re-exported by `io-local-bt` as `store_backup` |
| 24 to 28 | Storage for kept sound: test, status, forget, keep switch, reading the kept sound. | `GlassesStorage.swift` | Dispatched in `link_service.rs` (kinds 20 to 28 go to the storage provider) |
| 32, 33, 34 | Microphone stream: control and status, read a block, "blocks are waiting". Kind 32 also carries the Maintenance trial switches. | `GlassesAudio.swift`, `Model/GlassesEars.swift` | `link_service.rs` |
| 36 | The ten-second test of the bone-conduction and left microphones together: `{"go":1}` starts it, `{}` asks how it stands. The answer carries the trial rule's numbers (`thr`, `fl`), the seconds measured so far (eighteen bytes each), then the fifths of a second (five bytes each), then with `"g":1` the nine gain words (before, during, after). | `BoneMicCompare.swift` | `link_service.rs`, `io-local-hal/src/mic_vpu2.rs`, `io-local-firmware/src/vpu2_test.rs` |
| 35 | The bone-conduction microphone's ten-second test: `{"go":1}` starts it, `{}` asks how it stands. The answer carries the rows measured so far, twelve bytes each. | `BoneMicTest.swift` | `link_service.rs`, `io-local-hal/src/mic_vpu.rs`, `io-local-firmware/src/vpu_test.rs` |
| 37 | The reading of radio and battery values, and the two radio trials: `{"probe":1}`, `{"fc":0 or 1}`, `{"rx":0 or 1}`, `{"restart":1}`, or `{}` to ask how they stand. | `RadioCheck.swift` | `link_service.rs`, `radio_try.rs` |
| 38 | The trial of the extra memory, a step at a time: `{"step":1}` to `{"step":4}`, step 5 with its time as `{"step":5}` (30 s), 6 (10 min), 7 (1 h) or 8 (until asked), `{"step":9}` to read the pattern of step 5 back now, `{"release":1}` to let its clock go, or `{}` to ask how it stands. The answer has how each step stands (`st`: 0 not made, 1 going, 2 passed, 3 failed, 4 stopped), whether step 2 holds the clock (`hold`), step 5 by itself (`r5`, `off` and `want` in seconds, `lies` while it waits, `chg` words and `flip` bits changed, `w5` the reason), and `no` with the reason when a step is refused. | `ExtraMemory.swift` | `link_service.rs`, `io-local-hal/src/psram_trial.rs`, `extra_memory.rs` |
| 50 | The compass. `{"mark":N}` asks for a step of the set-up (1 to 6 a pose: north, east, south, west, looking down, leaning right; 7 and 8 start and end turning the glasses in the hand; 9 forgets the poses and the saved direction); `{"cx":..,"cy":..,"cz":..,"cr":..,"fx":..,"fy":..,"fz":..}` hands the glasses a calibration to take up and save (tenths of a microtesla, thousandths; out of range is refused); `{"decl":D}` the declination and `{"trim":T}` the walking correction, tenths of a degree (at most 40 and 15 either way), both saved; `{"live":1}` asks for the heading and keeps the compass read for five seconds more with the display asleep; `{}` only asks how it stands. Keys may go together. The answer is two pieces of JSON: the first with the state, the heading (`hd`, -1 for none), whether it counts from true north (`tn`), the declination (`dc`, 9999 for none) and the trim (`tr`); the second, in the bytes, with the last pose's readings, the fit, the mount angles, the mapping found, and what is kept and from where (`cal`: 1 the saved settings, 2 the phone, 3 a set-up). | `CompassSetup.swift`, `CompassKeep.swift` | `link_service.rs`, `io-local-imu/src/mag_setup.rs`, `io-local-firmware/src/compass.rs` |

The glasses record into blocks and keep each one until the phone says it has it. The phone writes a block to its own disk before it acknowledges it. Sound is ADPCM. Glasses with an older build could be asked for Opus, so Lens can still decode it.

io-local starts with its own defaults for the settings record: brightness, picture distance and the like. Lens saves the last record it wrote and writes it back on the next connection (`GlassesLink.ready`). The settings made on the glasses, such as Look Around, Motion, Crown and Extra memory, and the compass calibration are saved on the glasses' own storage chip. Lens reads these settings from the glasses and changes one at a time. It does not keep them and does not send them at a connection.

### How the app talks to the relay

`Model/Relay.swift` is the client. The relay is your own (`relay/server.mjs`). The app reaches it over HTTPS at the address set in Settings > Desktop > Relay address. The address must be an `https://` URL.

There is no API key in the app. The relay binds to localhost. `tailscale serve` publishes it and tells it which account calls. The relay answers only its owner.

Until an address is typed there, the app uses `RELAY_HOST` from `Local.xcconfig`. If that is empty too, the app opens and Settings asks for the address.

The app calls these kinds of endpoint:

- Health: `/api/health`.
- Meetings and listening: start, upload audio pieces, finish, list, read and delete meetings (`/api/meetings...`). `/api/proactive` takes one sentence and may return a card. `/api/transcribe` and `/api/translate` serve Ask and Translate on the glasses.
- Ask: `/api/ask`.
- Memory: `/api/memory/...`, `/api/briefing/...`, `/api/nudges`, `/api/prep`.
- Voices: list, enrol, rename, merge and delete (`/api/voices...`).
- Names and terms: `/api/vocabulary`.
- Wake phrase: `/api/wake-phrase`.
- Dashboard feed: the phone's calendar, weather, battery and reminders go up (`/api/dashboard`, `/api/reminders`). The glance feed, agents, recent meetings and to-dos come down (`/api/glance`, `/api/agents...`, `/api/recent`, `/api/todos/done`).
- Navigation: street lines around a position (`/api/roads`).
- Glasses maintenance: the io-local update and its payload, the stock install package and its files, firmware and dashboard-app status when the desktop holds the link, glasses settings through the desktop, and "release the glasses" (`/api/glasses/...`).
- Hosted apps: `/api/hosted-apps` and `/api/hosted-apps/<name>.rpk`.
- Backup: `/api/glasses-backup/next` (from `GlassesBackup.swift`).
- Logs: `/api/glasses-log` and `/api/phone-log`.

The phone calls the Apple services itself: WeatherKit, MapKit and EventKit (calendar and reminders). These calls do not go through the relay. A hosted app that you allowed to reach a host also calls it from the phone.

## What can be controlled from the app

The defaults are the ones in the code. "Off" means the stored value is false until the user changes it. "Glasses connected" means the control is disabled until the phone holds the link.

The risk notes repeat the text that the app shows and the comments in the source. I did not test each risk on the glasses.

### Record tab (`Views/Views.swift`, `RecordView`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Record | Round button: Start meeting / Stop and write up | Phone and relay. `MeetingRecorder.start()` opens a meeting on the relay and uploads pieces of what the glasses' microphone hears, as WAV files. `stop()` asks the relay to finish and write it up. | Not recording. The glasses must be connected. If they are not, Lens says so and records nothing. If they go away during a meeting, it waits for them. |
| Record | Listen all day | Phone and relay. `ProactiveCards.on`. Each finished sentence goes to the relay. A card may come back and is shown on the glasses. The day's transcript is kept on the relay. Off also stops the all-day session. | On, for a new install too (`LensDefaults.listenAllDay`). A value switched by hand is kept. |
| Record | Only people I've named | Relay. `ProactiveCards.namedOnly`. Uploads carry `known=1`, and the relay leaves out voices that have no name. | Off. Disabled until the relay knows your voice. |
| Record | Only with the glasses | Phone. `ProactiveCards.withGlassesOnly`. Nothing heard leaves the phone while the glasses are not connected (a drop of under two minutes does not count). | On, for a new install too (`LensDefaults.onlyWithGlasses`). A value switched by hand is kept. |
| Record | Pause for 30 minutes / Resume now | Phone and glasses. `ListeningPause`. Nothing heard is kept or sent until the pause ends. The glasses are told the end time. A meeting you record yourself carries on. | Not paused. |
| Record | Timers: Cancel | Phone and glasses. `Timers.cancel`. Removes the timer and tells the glasses. | Shown only while a timer runs. |
| Record | Write-up link | Opens the meeting that just ended. | Shown after a meeting. |
| Record | Ask (toolbar) | Opens the Ask screen. | |
| Ask | Text field and Ask | Relay. `Relay.ask`. Shows the answer. A reminder or timer in the answer is added on the phone. | |

### Drive tab (`Views/NavigateView.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Drive | Where to? field, suggestions, Search | Phone and glasses. `Navigator.start`. Apple Maps finds the place and the route. The next turn and a small map go to the glasses. Street lines come from the relay. | Asks for location permission. |
| Drive | Clear (x) | Empties the field. | |
| Drive | From your calendar | Starts a route to the place of a coming calendar entry. | Shown only if calendar access was already given. |
| Drive | Recent | Starts a route to a recent place. Long-press, Remove: forgets it. | Kept on the phone. |
| Drive | End route | `Navigator.stop()`. Takes the driving screen off the glasses. | |
| Any tab | Driving bar: tap, or End | Tap shows the Drive tab. End stops the route. | Shown while a route runs and another tab is open. |
| Share sheet | Drive with Lens | The share extension hands a place to Lens, which starts the route. | |

### Memory tab (`Views/MemoryView.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Memory | Day / Week / Month | Picks the span. The relay writes it up on first asking (`Relay.memory`). | Day. |
| Memory | Earlier, Later, and a day on the calendar | Picks the date. | Today. Days ahead are disabled. |
| Memory | Still open: Done / Later / Drop | Relay. `Ahead.answer` posts the answer for that item. | Shown when nudges are on and there are any. |
| Memory | Day by day row | Opens that day. | In a week or month write-up. |
| Memory | Share this report | Shares the write-up as plain text through the iOS share sheet. | |
| Memory | Recordings (toolbar) | Opens the list of meetings. | |
| Memory | Voices | Opens Voices. | In the People panel. |
| Memory | Pull to refresh | Reloads from the relay. | |
| Meetings | A row | Opens the meeting: write-up, and a Transcript disclosure. | |
| Meetings | Swipe to delete | Relay. Deletes the meeting there. | No confirmation. |
| Meeting | Share (toolbar) | Shares the write-up. | |

### Glasses tab (`Views/GlassesView.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Glasses | Connect from this phone | Phone. `GlassesLink.enabled`. On: Lens asks the relay to let go of the glasses and holds the Bluetooth link itself. Off: the desktop keeps the link and Lens changes settings through the relay. | Off. Turning it on is what asks for Bluetooth permission. |
| Glasses | Press to send what I say | Phone. `confirmBeforeSending`. On: a dictated draft waits for a press on the glasses. Off: it is sent after three seconds. | Off. |
| Glasses | Always translate | Phone. `PhoneMicrophone.spokenLanguage`. The language sent to the relay with Translate. "Any language, both ways" learns the other person's language from what they say, or from you when you say "in German". Then your English comes back in it. "English" shows captions. Applies the next time Translate starts. | Any language, both ways. |
| Glasses | Show how to say it | Phone and relay. `TranslateSaid.wanted`. What you say in English comes back with a say-it line to read aloud, such as "GOO-ten MOR-gen". A language that the glasses cannot draw always comes that way. Lens shows it as written. | On. |
| Glasses | Brightness | Glasses. Written to the settings record. | Read from the glasses. Setting it turns off automatic brightness (app text). |
| Glasses | Screen height | Glasses. Where the picture sits on the panel. | Shown only if the firmware has the setting. |
| Glasses | Picture distance: Near / Middle / Far | Glasses. | Read from the glasses. |
| Glasses | Look up to wake | Glasses. The head-up angle, 0 to 60 degrees. | 20 in the app's model until read from the glasses. |
| Glasses | On the glasses: Look Around, Motion (Full / Reduced), Crown (Light / Medium / Firm), Hold to open, Extra memory | Glasses. The same settings as in the Settings list on the glasses, saved there. A change on the phone applies at once. Extra memory keeps the clock of 64 MB of memory on while the glasses are open, at about 2 mA. Nothing uses the memory yet. A line under the switch says if it is ready, and why not. | Read from the glasses. Disabled when the glasses are not connected. Not shown if the firmware does not have the message. |
| Glasses | Save | Relay. Sends the settings to the desktop, which passes them on. | Only when Connect from this phone is off. |
| Glasses | Phone notifications, Apps, Maintenance, Controls | Open those pages. | |
| Glasses | Pull to refresh; Retry on an error | Reads settings again. | |
| Notifications | Show phone notifications | Glasses. Lens sends the list of allowed apps. iOS asks to pair on first use. The notifications go from the phone to the glasses directly. | Off. |
| Notifications | One switch per app | Glasses. Adds or removes that app. | Messages, Phone, Teams and Outlook on; the rest off. |
| Notifications | All other apps | Glasses. Lets through every app not in the list. | Off. |
| Apps | Choose a file on this phone, Look on my desktop, Add | Phone and relay. Adds a hosted app from an `.rpk` file. | At most 8 apps. |
| Apps | See my next calendar entries | Phone. Lets the app read the next timed entries. | Off. Shown only if the app asks. It also needs the calendar switch in Settings. |
| Apps | Reach (a host) | Phone. Lets the app reach that host over https. | Off. One switch for each host that the app names. Hosts on the refused list have no switch. |
| Apps | Remove | Phone. Deletes the app and what you allowed it. | |

### Maintenance (`Views/MaintenanceView.swift`)

The screen calls these "the things done rarely and with care".

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Maintenance | Update the glasses | **Firmware write.** Fetches the io-local build from the relay, checks its size and SHA-256, and sends it over the link (`GlassesSession.install`). The glasses check it whole, write it and restart. | Shown when the relay's build differs from the one on the glasses. Glasses connected. App text: the stock firmware beside it is not touched; if the update was not written whole the glasses fall back to the stock firmware. The glasses refuse below 20% battery. |
| Maintenance | Install from the stock firmware | Opens Install firmware (below). | For a first install or after a roll back. |
| Maintenance | Read the glasses' log | Reads the last part of the glasses' log, shows the Bluetooth lines and sends a copy to the relay. Share and Done in the sheet. | Read-only. |
| Maintenance | Back up the glasses / Stop | Copies the glasses' storage chips to the relay. The relay decides what to ask; the phone only carries. Stop keeps what was copied and a later run carries on. | **Read-only**: nothing on the glasses is changed. Takes half an hour to an hour. The copy holds the glasses' pairing keys, so keep it private. |
| Maintenance | Listening through | A line that says how the glasses' microphone stream is going. Lens listens only through the glasses' microphone, never the phone's. | Read-only. Not a switch. |
| Maintenance | Compare the bone-conduction and left microphones (10 s) | **Trial.** `BoneMicCompare.run`. The glasses close the usual microphone, open it again with two channels (the left microphone and the bone-conduction pickup, as stock opens them together), measure ten seconds of both over the same moments, and close again. Lens says what to do, counting down from the moment the glasses say both are open: keep the glasses on and do not touch them, speak normally for five seconds, then stay silent while a TV, music or another person makes sound for five. The first second is measured as the microphones come; for the other nine the glasses put stock's 12 dB digital gain on both (only in this test), and put the codec's words back as they found them when it ends. It then shows the gain words before, during and after, and a row for each second: both levels, how far apart they are, how much of the pickup's sound is voice-like (100 to 1000 Hz), how closely the two rise and fall together, and how many frames the loudness rule used today and a trial rule marked as your own voice. The same, and a series for every fifth of a second, goes into the glasses' log as `[VPU2]` lines. | A button, not a switch, under the first test; neither runs while the other does. Normal listening stops for about twelve seconds and starts again by itself; nothing heard is kept or sent. Refused, with the reason, if the glasses are not listening, folded, lying still or being updated. Glasses whose firmware has no such test do not answer, and Lens says so after four seconds. Nothing is remembered: after any restart the glasses use the left microphone alone. |
| Maintenance | Test the bone-conduction microphone (10 s) | **Trial.** `BoneMicTest.run`. The glasses measure one more second of the usual microphone, close it, open the bone-conduction pickup in the frame for ten seconds, and close that again. Lens shows what to do (speak for five seconds, then stay silent while others talk), then a level for each second and a short verdict. The numbers also go into the glasses' log as `[VPU]` lines. | A button, not a switch. Normal listening stops for about twelve seconds and starts again by itself; nothing heard in the ten seconds is kept or sent. Refused, with the reason, if the glasses are not listening, folded, lying still or being updated. Glasses whose firmware has no such test do not answer, and Lens says so after four seconds. Nothing is remembered: after any restart the glasses use the usual microphone. |
| Maintenance | Compass | A status line: "Compass: set up · error about N° · facing D° true" (`CompassKeeper.statusWords`), and under it "Checked while walking: off by about N° (M walks)". Each time the glasses connect and each time this screen opens Lens asks how the compass stands (`CompassKeeper.sync`): a calibration of the glasses' that Lens does not hold is copied into this phone's settings; glasses that report none are sent Lens's copy; the declination goes when it differs by more than a degree, and the trim when it differs. "Check while I walk, for 15 minutes" turns the phone's location on for that long so walks can be taken without a route; walks are taken during any route on foot as well. Twenty walks of eight steady seconds are taken after a set-up, then it stops; if they agree (scatter of 6° or less) one correction of at most 15° is sent and saved on the glasses. "Set up again" asks first, then forgets the direction on the glasses and in Lens and opens the guided screen (`Views/CompassSetupView.swift`). A link `lens://compass-restore?c=X,Y,Z&r=R&f=X,Y,Z[&e=E]` (tenths of a microtesla, thousandths, tenths of a degree, as the glasses' log gives them) puts a known calibration into Lens, which sends it to the glasses in place of what they hold. | Glasses connected. The glasses write only their compass chip's four usual registers. The glasses save the calibration, the declination and the trim in their saved settings and keep them through a restart. The phone's location is used only on the phone: the declination and the bearing to walk go to the glasses, sums of angles go to the journal, never a place. |
| Maintenance | Slower processor while the display is off | **Battery trial.** Allows half clock speed while the display is off. | Off, and off at every start of the glasses. Risk (app text): listening may stutter or lose a little sound; the glasses go back to full speed by themselves. |
| Maintenance | Radio asleep between its events | **Battery trial.** Lets the radio's controller sleep while the glasses rest folded. | Off, and off at every start. Leave it off: it has dropped the link in every test so far, and once needed a ten-second hold of the crown. One failure ends it until the glasses restart. |
| Maintenance | Deeper rest while folded | **Battery trial.** After twenty seconds folded: radio sleep, half clock speed, and a slower connection. | Off, and off at every start. Risk: the link may drop while folded; opening the glasses puts everything back. |
| Maintenance | Deep sleep after 10 minutes folded | **Battery trial.** The glasses end the link and stop advertising until opened or put on a charger. Nothing reaches them meanwhile. | Off, and off at every start. |
| Maintenance | Stop the processor's clock as well | **Battery trial, risky.** Deep sleep at the deeper level. | Off. Shown only with Deep sleep on. App text: "Untried on these glasses." They may restart by themselves while folded; opening may take up to eight seconds to be noticed; a fault would start the stock firmware until io-local is installed again. |
| Maintenance | Read radio and battery values | `RadioCheck.read`. The glasses read the crystal trims (only whether they agree), the receive-gain tables, the scheduler's lead and both battery chips' stored words, and write them into their log as `[PROBE]` lines; Lens then sends the log to the relay. | **Read-only**: nothing on the glasses is changed. |
| Maintenance | Maker's radio timing, next restart only | **Radio trial.** Stock's bytes 6-7 (`03 02`) in controller command FC71, at the next start of the glasses only. | Off; not kept by Lens or in the glasses' storage. The glasses hold the choice in memory and wipe it before using it. Risk: a slower or lost link until the restart after. |
| Maintenance | Maker's receive gain, next restart only | **Radio trial.** Stock's three receive-gain tables and its gain-recovery block, at the next start only. | As above. Risk: the glasses may hear the phone badly until the restart after. |
| Maintenance | Restart the glasses now | Restarts the glasses to use the radio trial chosen. | Shown only when one is chosen. Asks to confirm. The glasses refuse in their first minute, when a restart would start the stock firmware. |
| Maintenance | Extra memory: 1 Read the clock and memory values | Trial. `ExtraMemory.make`. Reads the values of the clock and the memory while the display draws and while it is still. | Read-only. A button. The glasses refuse in their first 75 seconds, when folded, during an update, with a battery under 20%, or when the batteries are warm. The same rules hold for all steps. |
| Maintenance | Extra memory: 2 Keep the memory's clock on, Let the clock go again | Trial. Keeps the clock of the memory on until you let it go or the glasses restart. | Needs step 1. Costs battery. |
| Maintenance | Extra memory: 3 Try six words | Trial, risky. Writes six words, reads them and puts the old words back. This is the first touch of the memory. | Needs step 2. Passed on one pair on 29 December 2026. An earlier trial of this memory hung them. If they stop, hold the crown for 10 seconds. |
| Maintenance | Extra memory: 4 Test all 64 MB | Trial, risky. Writes and reads all of the memory. Takes a few minutes. | Needs step 3. Passed on one pair on 29 December 2026. |
| Maintenance | Extra memory: 5 Does the memory keep its contents with the clock off?, Clock off for, Check the pattern now | Trial, risky. Writes a pattern to 1 MB, lets the clock go for 30 s, 10 min, 1 h or until you ask, and reads it back. The glasses do this alone and keep the result until they restart. The extra memory is not ready meanwhile. | Needs step 3, or the Extra memory switch on and ready. Not proven on the glasses. |
| Maintenance | Test ship mode (on the charger) | **Trial.** Asks each battery to cut itself off, once. | A button, not a switch. The glasses refuse it without a charger. If they keep running a minute after leaving the charger they take the setting back out. |
| Maintenance | Keep sound on the glasses while the phone is away | **On as it comes.** `GlassesStorage.keepByDefault`, each time the glasses connect: unless it was switched off here, Lens switches it on by itself (the storage test if needed, where the glasses erase, write and read back one unused block, then the takeover of the stock firmware's data area, which cannot be undone). The glasses remember it as a mark on their storage chip, so after a restart they keep sound before the phone is back. Sound heard away from the phone is then kept for hours and fetched later, and the glasses' saved settings and compass are written to the last four blocks of the same area. | On. Off asks to confirm: sound heard while the phone is away is then lost after a few minutes, and what the glasses hold is erased. An off made here is noted (`glassesKeepSound` = "off") and Lens does not switch it back on. The glasses refuse in their first 75 seconds and during an update; Lens tries again. Settings already saved on the glasses go on being saved while this is off. |
| Maintenance | Forget what the glasses are holding | **Destructive.** Erases the sound held on the glasses. | Asks to confirm. What the phone has not fetched is lost. |
| Maintenance | Check glasses firmware / Install firmware | Relay. The desktop checks, or installs, over its own Bluetooth link. | Shown only when Connect from this phone is off. Install asks to confirm and is enabled only when the relay says its checks pass. |
| Maintenance | Check dashboard app / Update dashboard app | Relay. The desktop checks, or installs, the dashboard app package. | Shown only when Connect from this phone is off. Update asks to confirm. |

How the trials behave, from `Model/GlassesEars.swift` and `io-local-bt/src/link_service.rs`:

- The trial switches ride on the audio control message (diagnostics kind 32).
- The firmware starts with every trial off.
- If the glasses restart while a trial is on, Lens switches all the trial switches off and says so.
- The app's text says a switch is taken up within ten seconds while Lens is listening.

### Install firmware (`Views/FirmwareUpdateView.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Install firmware | Download and check | Fetches the install package from the relay, checks every file's size and SHA-256, opens a fresh link and asks the glasses whether they would take it. | Writes nothing. If the glasses already run the custom firmware, the page says so in one message and has a Go back button. |
| Install firmware | Confirmation field and Install on the glasses | **Firmware write.** Sends the package. The glasses pull the files and install by themselves. | Enabled only after a passing check and after typing the first eight characters of the package hash. Keep the glasses awake, charging and next to the phone, with Lens open, until they restart. |

### Settings tab (`Views/Views.swift`, `SettingsView`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Settings | Relay address | Phone. The HTTPS address of your relay. | `RELAY_HOST` from `Local.xcconfig`, or empty. |
| Settings | Check connection | Relay. Calls the health endpoint and says whether speech-to-text is running. | |
| Settings | Live notes during meetings | Relay. Audio uploads ask for notes as the meeting goes. | On. |
| Settings | Wake phrase, Save wake phrase, Use Hey Claude | Phone and relay. What you say to ask something while Lens listens all day. 2 to 4 words, letters only, at least 3 syllables, at most 32 characters, and not only everyday words. The relay refuses a phrase that breaks these rules and says why. | Hey Claude. Not measured with real speech for other phrases. |
| Settings | Send notes as notifications | Phone. Each note is posted as a phone notification, which the glasses can mirror. | On. |
| Settings | Show my calendar on the glasses | Phone and relay. Adds coming calendar entries to the dashboard feed. | Off. Asks for calendar access. |
| Settings | Show the weather on the glasses | Phone and relay. Adds Apple Weather to the feed. | Off. Uses location. |
| Settings | Show when to leave for the next event | Phone and relay. Adds a drive time from Apple Maps. | Off. Uses location. |
| Settings | Send now | Relay. Sends the feed at once. | |
| Settings | Weather data link | Opens Apple's weather attribution page. | |
| Settings | Morning briefing | Relay and glasses. A few lines shown once when the glasses first connect after 5 in the morning. | On. |
| Settings | A nudge about what is still open | Relay and glasses. One open item a day. | On. |
| Settings | A card before a meeting | Relay and glasses. A card ten minutes before a calendar entry the relay knows something about. | On. Needs the calendar switch. |
| Settings | Voices | Opens Voices. | |
| Settings | Names and terms, Save names and terms | Relay. Saves the list used to spell names in transcripts and write-ups. | Loaded from the relay. |

### Voices (`Views/VoicesView.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Voices | Teach my voice / Add more | Opens the sample sheet for your own voice. | Disabled until the relay has its voice models. |
| Voices | A person or an unnamed voice | Opens that voice. | |
| Voices | Only people I've named | The same switch as on the Record tab. | Off. |
| Voice | Name field, Save name / Name this voice | Relay. Names or renames the voice. | |
| Voice | This is (a named person) | Relay. Merges an unnamed voice into that person. | Asks to confirm. |
| Voice | This is me | Relay. Marks the voice as the wearer's. | |
| Voice | Add a sample | Opens the sample sheet for this voice. | |
| Voice | Merge into another person | Relay. Merges two entries for one person. | Asks to confirm. |
| Voice | Delete voiceprint / Forget this voice | Relay. Deletes the voiceprint. Old transcripts keep the name. | Asks to confirm. |
| Sample sheet | Name, Start recording, Stop, Record another, Try again, Done, Cancel | Phone and relay. Records 10 to 30 seconds from the glasses' microphone and sends it to the relay to learn. | Stop is enabled after 10 seconds. Recording stops by itself at 30. |

### Opening trouble (`App/Crumbs.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Lens closed while opening | Send this to the desktop | Relay. Sends the opening trail to the glasses-log endpoint. | Shown only if the last opening ended early. |
| Lens closed while opening | Open Lens normally | Starts the app as usual. | |

### Shortcuts (`Model/Intents.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Shortcuts app / Siri | Start Meeting Notes, Stop Meeting Notes | Start or stop a meeting recording. | Start opens the app. |
| Shortcuts app / Siri | Start Listening | Starts all-day listening. | Opens the app. |
| Shortcuts app / Siri | Pause Listening, Resume Listening | Pause for a number of minutes, or end the pause. | 30 minutes; 1 to 720 allowed. |
| Shortcuts app / Siri | Drive To | Starts directions to a place. | Opens the app. |
| Shortcuts app / Siri | Ask Lens | Asks the relay a question and returns the answer. | |

### Debug-only launch arguments

Debug builds read `-openVoices`, `-voicesShow` and `-memoryShow` for simulator screenshots. `-startTab` picks the first tab in any build. None of them is a user-facing control.
