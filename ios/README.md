# Lens

Lens is the iPhone app for the glasses. It holds the Bluetooth link to the glasses, records
meetings, and sends the dashboard. It sends what it hears to your own relay and to no other server.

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
| Background mode `audio` | Lens records a meeting, or listens all day, in the background. |
| Background mode `location` | Lens gives directions while the phone is locked. |
| Bluetooth | The link to the glasses. |
| Microphone | Meetings, all-day listening, Ask and Translate. The audio goes to your relay. |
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

In Lens, open Settings and check the relay address. Then open Glasses and turn on "Connect from
this phone". The phone asks for Bluetooth permission at that point. The glasses must run the Orange
firmware for the dashboard.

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
| `ios/Lens/Link/GlassesSession.swift` | One signed-in conversation with the glasses: sign-in, requests and answers, settings, clock, log, audio, storage, link speed, firmware update. Defines `LinkTransport`, the protocol a transport must meet. |
| `ios/Lens/Link/GlassesWire.swift` | Names and size limits of the dashboard fields and lists Lens sends, and the actions the glasses send back. |
| `ios/Lens/Link/GlassesBridge.swift` | Keeps the dashboard on the glasses up to date and does what the wearer asks from it (refresh, tick a to-do, open or answer an agent, listen, translate, pause). |
| `ios/Lens/Link/GlassesAudio.swift` | The glasses' microphone stream: blocks, acknowledgement, ADPCM and Opus decoding, the on-phone store of blocks. |
| `ios/Lens/Link/GlassesStorage.swift` | Sound kept on the glasses' own storage: the storage test, the keep switch, forgetting, fetching kept blocks. |
| `ios/Lens/Link/GlassesBackup.swift` | Carries the read-only backup of the glasses' storage chips to the relay. |
| `ios/Lens/Link/GlassesMicTest.swift` | Fetches a microphone test clip from the glasses and hands it to the relay. |
| `ios/Lens/Link/GlassesLinkSpeed.swift` | The link speed test. |
| `ios/Lens/Link/FirmwareInstall.swift` | The phone's side of an install onto glasses that run the stock firmware. |
| `ios/Lens/Link/NavMap.swift`, `SharedPlace.swift`, `NotifyApps.swift`, `LinkJournal.swift` | The driving map frame; a place shared from a maps app; the list of apps whose notifications the glasses show; the phone's own journal of the link. |
| `ios/Lens/Model/` | App state and services. |
| `ios/Lens/Model/BluetoothLink.swift` | The CoreBluetooth transport (`BluetoothCentral`, `BluetoothLink`). |
| `ios/Lens/Model/GlassesLink.swift` | Keeps Lens connected to the glasses, reconnects, restores saved settings, and offers the actions the screens call. |
| `ios/Lens/Model/GlassesEars.swift` | Listening through the glasses' microphone, and the Maintenance trial switches. |
| `ios/Lens/Model/Relay.swift` | The HTTPS client for the relay. |
| `ios/Lens/Model/MeetingRecorder.swift`, `PhoneMicrophone.swift`, `LiveMicrophone.swift`, `ProactiveCards.swift`, `ListeningPause.swift` | Meeting recording, the phone's microphone, sentence cutting, cards, and the pause. |
| `ios/Lens/Model/DashboardFeed.swift`, `Ahead.swift`, `Reminders.swift`, `Timers.swift` | The calendar, weather and battery feed; the morning briefing, nudges and pre-meeting card; Apple Reminders; timers. |
| `ios/Lens/Model/Navigator.swift`, `PlaceSearch.swift` | Driving directions (Apple Maps) and place search. |
| `ios/Lens/Model/FirmwareUpdater.swift`, `BackupRun.swift`, `MicTest.swift`, `LinkSpeedTest.swift`, `VoiceBook.swift` | State behind the Maintenance and Voices screens. |
| `ios/Lens/Model/Intents.swift` | Shortcuts and Siri actions. |
| `ios/Lens/Views/` | The screens: `Views.swift` (Record, Ask, Meetings, Settings), `NavigateView.swift` (Drive), `MemoryView.swift`, `GlassesView.swift`, `NotificationsView.swift`, `MaintenanceView.swift`, `FirmwareUpdateView.swift`, `VoicesView.swift`. `Fold.swift` shows two panes on a wide screen and one on a narrow one. `Theme.swift` holds colours and shared controls. |
| `ios/Lens/Resources/Assets.xcassets` | The app icon and accent colour. |
| `ios/Lens/Lens-Bridging-Header.h` | Exposes the C Opus decoder to Swift. |
| `ios/Vendor/opus-celt/` | The CELT layer of libopus, in C, with its licence and authors files. Used to decode sound from the glasses. |
| `ios/LensShare/ShareViewController.swift` | The "Drive with Lens" share extension. It reads a shared place, opens Lens with a `lens://drive` link and closes. It keeps and sends nothing itself. |
| `ios/LinkHarness/main.swift` and `ios/Package.swift` | A Mac command-line tool built from `Lens/Link` plus the harness. It runs the app's link code against the firmware's own responder over stdin and stdout, so the protocol can be tested without a phone or glasses. |
| `ios/upload.sh` | Builds on a Mac from a Linux machine and uploads to TestFlight. See "TestFlight" above. |

`Lens/Info.plist` and `Lens/Lens.entitlements` are not in the repository. `project.yml` names them and XcodeGen writes them.

### How the app talks to the glasses

Lens talks to the glasses over Bluetooth LE. It needs the Orange firmware on the glasses for the dashboard; the stock firmware answers only the sign-in, status and install messages.

`Model/BluetoothLink.swift` connects to GATT service `0xB81D`. It writes to one characteristic, takes notifications from a second, and reads a 20-byte pairing descriptor from a third. The firmware side is `orange-bt/src/gatt.rs` (the attribute table) and `orange-bt/src/ble.rs`. The central is created with a restore identifier, so iOS can start Lens again in the background when the glasses answer.

`Link/RNLink.swift` and `orange-bt/src/rnlink.rs` agree on the frame: magic `AA 55`, a big-endian length, a body (sequence number, a flags byte, a business id, the payload) and a CRC-16/XMODEM over the body. Frames that start `55 AA` are acknowledgements; the app drops them. Most payloads are an "envelope": a kind number, a little JSON and optional bytes.

`GlassesSession.signIn()` reads the pairing descriptor (its first six bytes are the glasses' address), then sends two messages on business `0x10`. The first is a hello with a six-byte phone id that Lens makes up once. The second is a challenge: each side proves itself with a SHA-256 over the other's random bytes, both addresses and a fixed salt. The salt is public, so the handshake identifies the glasses and keeps nothing secret. Lens signs in as a guest and refuses glasses that say they are tied to an account. The firmware side is the guest authentication in `orange-bt/src/link_service.rs`.

Phone notifications need a bonded, encrypted link. That is ordinary Bluetooth pairing, done by iOS and by `orange-bt/src/smp.rs`. The glasses then read notifications from the phone themselves (`orange-bt/src/ancs.rs`). Lens only tells the glasses which apps to let through.

The channels. The firmware calls them business ids.

| Business | Carries | Swift | Firmware |
|---|---|---|---|
| `0x10` pairing | The sign-in handshake. | `RNLink.swift`, `GlassesSession.swift` | `link_service.rs` |
| `0x0F` system | Clock, phone battery and presence, and the settings record (12 or 13 bytes: picture distance, brightness, look-up angle, captions, translation, screen height). | `GlassesSession.swift`, `Model/GlassesLink.swift` | `rnlink.rs` names the business. I did not trace the handler. |
| `0x09` update service | Firmware name and battery level. Also the stock firmware's own install: the glasses ask for the file list and file ranges, and the phone answers. | `GlassesSession.swift`, `FirmwareInstall.swift` | `link_service.rs` (read-only answers on Orange) |
| `0xF2` dashboard | Kind 5: one ready-made text field, or one row of a list (calendar, weather, reminders, to-dos, meetings, agents, navigation, notification apps, live lines, pause, timers). Kind 7: one thing the wearer did on the glasses. | `GlassesWire.swift`, `GlassesBridge.swift`, `NavMap.swift` | `dashboard_wire.rs` |
| `0xF3` diagnostics | Everything else, by kind. See below. | `GlassesSession.swift` and the files named below | `link_service.rs` |
| `0xF4` bulk | Pieces of recorded sound the glasses send without being asked. | `GlassesAudio.swift` | `bulk.rs` |

The kinds on the diagnostics channel, `0xF3`.

| Kind | What | Swift | Firmware |
|---|---|---|---|
| 1 | Link report. | `GlassesSession.storageWindow()` | `link_service.rs` |
| 4 | A piece of the glasses' log. | `GlassesSession.log()` | `link_service.rs` |
| 10, 11, 12 | Update of Orange from the phone: begin (size, CRC-32, SHA-256), data pieces, commit. | `GlassesSession.install()` | `link_service.rs` |
| 20 to 23 | Read-only backup of the storage chips. | `GlassesBackup.swift` | `orange-storage/src/backup.rs`, re-exported by `orange-bt` as `store_backup` |
| 24 to 27 | Storage for kept sound: test, status, forget, keep switch. | `GlassesStorage.swift` | Dispatched in `link_service.rs` (kinds 20 to 28 go to the storage provider) |
| 30, 31 | Microphone test: fetch a clip, start a test. | `GlassesMicTest.swift` | `link_service.rs` |
| 32, 33, 34 | Microphone stream: control and status, read a block, "blocks are waiting". Kind 32 also carries the codec choice and the Maintenance trial switches. | `GlassesAudio.swift`, `Model/GlassesEars.swift` | `link_service.rs` |
| 40 | Link speed test. | `GlassesLinkSpeed.swift` | `link_speed.rs` |

The glasses record into blocks and keep each one until the phone says it has it. The phone writes a block to its own disk before it acknowledges it. Sound is ADPCM by default, or Opus when asked.

Orange starts with its own defaults each time. Lens saves the last settings record it wrote and writes it back on the next connection (`GlassesLink.ready`).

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
- Dashboard feed: the phone's calendar, weather, battery and reminders go up (`/api/dashboard`, `/api/reminders`). The glance feed, agents, recent meetings and to-dos come down (`/api/glance`, `/api/agents...`, `/api/recent`, `/api/todos/done`).
- Navigation: street lines around a position (`/api/roads`).
- Glasses maintenance: the Orange update and its payload, the stock install package and its files, firmware and dashboard-app status when the desktop holds the link, glasses settings through the desktop, and "release the glasses" (`/api/glasses/...`).
- Backup and tests: `/api/glasses-backup/next` (from `GlassesBackup.swift`) and `/api/mic-test` (from `GlassesMicTest.swift`).
- Logs: `/api/glasses-log` and `/api/phone-log`.

The phone calls the Apple services itself: WeatherKit, MapKit and EventKit (calendar and reminders). These calls do not go through the relay.

## What can be controlled from the app

The defaults are the ones in the code. "Off" means the stored value is false until the user changes it. "Glasses connected" means the control is disabled until the phone holds the link.

The risk notes repeat the text that the app shows and the comments in the source. I did not test each risk on the glasses.

### Record tab (`Views/Views.swift`, `RecordView`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Record | Round button: Start meeting / Stop and write up | Phone and relay. `MeetingRecorder.start()` opens a meeting on the relay and uploads audio pieces. `stop()` asks the relay to finish and write it up. | Not recording. |
| Record | Listen all day | Phone and relay. `ProactiveCards.on`. Each finished sentence goes to the relay. A card may come back and is shown on the glasses. The day's transcript is kept on the relay. Off also stops the all-day session. | Off. |
| Record | Only people I've named | Relay. `ProactiveCards.namedOnly`. Uploads carry `known=1`, and the relay leaves out voices that have no name. | Off. Disabled until the relay knows your voice. |
| Record | Only with the glasses | Phone. `ProactiveCards.withGlassesOnly`. Nothing heard leaves the phone while the glasses are not connected (a drop of under two minutes does not count). | Off. |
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
| Glasses | Translate from | Phone. `PhoneMicrophone.spokenLanguage`. The language sent to the relay with Translate. "English" shows captions. Applies the next time Translate starts. | Any language. |
| Glasses | Keep the microphone ready | Phone. `PhoneMicrophone.keepReady`. Lens holds the phone's microphone so Ask and Translate can start from the glasses with the phone locked. | On. Costs phone battery; iOS shows the microphone dot. Switched off by Lens if it closed unexpectedly while taking the microphone. |
| Glasses | Brightness | Glasses. Written to the settings record. | Read from the glasses. Setting it turns off automatic brightness (app text). |
| Glasses | Screen height | Glasses. Where the picture sits on the panel. | Shown only if the firmware has the setting. |
| Glasses | Picture distance: Near / Middle / Far | Glasses. | Read from the glasses. |
| Glasses | Look up to wake | Glasses. The head-up angle, 0 to 60 degrees. | 20 in the app's model until read from the glasses. |
| Glasses | Save | Relay. Sends the settings to the desktop, which passes them on. | Only when Connect from this phone is off. |
| Glasses | Phone notifications, Maintenance, Controls | Open those pages. | |
| Glasses | Pull to refresh; Retry on an error | Reads settings again. | |
| Notifications | Show phone notifications | Glasses. Lens sends the list of allowed apps. iOS asks to pair on first use. The notifications go from the phone to the glasses directly. | Off. |
| Notifications | One switch per app | Glasses. Adds or removes that app. | Messages, Phone, Teams and Outlook on; the rest off. |
| Notifications | All other apps | Glasses. Lets through every app not in the list. | Off. |

### Maintenance (`Views/MaintenanceView.swift`)

The screen calls these "the things done rarely and with care".

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Maintenance | Update the glasses | **Firmware write.** Fetches the Orange build from the relay, checks its size and SHA-256, and sends it over the link (`GlassesSession.install`). The glasses check it whole, write it and restart. | Shown when the relay's build differs from the one on the glasses. Glasses connected. App text: the stock firmware beside it is not touched; if the update was not written whole the glasses fall back to the stock firmware. The glasses refuse below 20% battery. |
| Maintenance | Install from the stock firmware | Opens Install firmware (below). | For a first install or after a roll back. |
| Maintenance | Read the glasses' log | Reads the last part of the glasses' log, shows the Bluetooth lines and sends a copy to the relay. Share and Done in the sheet. | Read-only. |
| Maintenance | Back up the glasses / Stop | Copies the glasses' storage chips to the relay. The relay decides what to ask; the phone only carries. Stop keeps what was copied and a later run carries on. | **Read-only**: nothing on the glasses is changed. Takes half an hour to an hour. The copy holds the glasses' pairing keys, so keep it private. |
| Maintenance | Listen only through the glasses | **Experimental.** `GlassesEars.allowed`. The glasses' microphone becomes the only one listened to. The phone's is let go and not taken up again. The first minute heard is sent to the relay for inspection. | Off. Source comment: "new and unproven on the device". |
| Maintenance | Send a microphone test | The glasses record a few seconds. The clip goes to the relay, which keeps it and says whether it found speech. | Test only. |
| Maintenance | Test the other microphones | A guided test of pairs of the glasses' pickups. Clips go to the relay. | Test only. |
| Maintenance | Send a minute of what the glasses hear | Keeps the next minute of the glasses' stream and sends it to the relay. | Needs Listen only through the glasses. |
| Maintenance | Smaller sound from the glasses | Asks the glasses for Opus in place of ADPCM. | Off. Uses more glasses battery (app text). |
| Maintenance | Finer sound (32 kbit/s) | Opus at 32 kbit/s in place of 24. | Off. Shown only with Smaller sound on. |
| Maintenance | Slower processor while the display is off | **Battery trial.** Allows half clock speed while the display is off. | Off, and off at every start of the glasses. Risk (app text): listening may stutter or lose a little sound; the glasses go back to full speed by themselves. |
| Maintenance | Radio asleep between its events | **Battery trial.** Lets the radio's controller sleep. | Off, and off at every start. Risk: the link may drop and not come back until the glasses are restarted. |
| Maintenance | Deeper rest while folded | **Battery trial.** After twenty seconds folded: radio sleep, half clock speed, and a slower connection. | Off, and off at every start. Risk: the link may drop while folded; opening the glasses puts everything back. |
| Maintenance | Deep sleep after 10 minutes folded | **Battery trial.** The glasses end the link and stop advertising until opened or put on a charger. Nothing reaches them meanwhile. | Off, and off at every start. |
| Maintenance | Stop the processor's clock as well | **Battery trial, risky.** Deep sleep at the deeper level. | Off. Shown only with Deep sleep on. App text: "Untried on these glasses." They may restart by themselves while folded; opening may take up to eight seconds to be noticed; a fault would start the stock firmware until Orange is installed again. |
| Maintenance | Try the extra memory | **Trial, risky.** Asks the glasses to bring up and test memory their software does not use. Nothing is kept in it. | Off, and off at every start. Risk (app text): the glasses may restart once and may then start the stock firmware. They do not try again after that. |
| Maintenance | Test ship mode (on the charger) | **Trial.** Asks each battery to cut itself off, once. | A button, not a switch. The glasses refuse it without a charger. If they keep running a minute after leaving the charger they take the setting back out. |
| Maintenance | Test the link speed | Sends made-up bytes each way for a few seconds and shows the rates. The figures go to the phone's journal, which is sent to the relay. | Test only. |
| Maintenance | Test the glasses' storage | **Writes to the glasses.** Erases, writes and reads back one unused block. Must pass before any sound is kept. | App text: back up the glasses first. |
| Maintenance | Keep hours of audio on the glasses | **Destructive, cannot be undone.** On: runs the storage test if needed, then takes the stock firmware's data area for kept sound. Off: erases what is held. | Read from the glasses. Asks to confirm both ways. On erases the stock firmware's saved data (its pairing, settings and recordings). |
| Maintenance | Forget what the glasses are holding | **Destructive.** Erases the sound held on the glasses. | Asks to confirm. What the phone has not fetched is lost. |
| Maintenance | Look at the Bluetooth chip's storage | **Risky.** A read the firmware has not done before. | Asks to confirm. App text: if the chip does not answer, the glasses restart into the stock firmware and Orange has to be installed again. A backup does not need this. |
| Maintenance | Check glasses firmware / Install firmware | Relay. The desktop checks, or installs, over its own Bluetooth link. | Shown only when Connect from this phone is off. Install asks to confirm and is enabled only when the relay says its checks pass. |
| Maintenance | Check dashboard app / Update dashboard app | Relay. The desktop checks, or installs, the dashboard app package. | Shown only when Connect from this phone is off. Update asks to confirm. |

How the trials behave, from `Model/GlassesEars.swift` and `orange-bt/src/link_service.rs`:

- The trial switches ride on the audio control message (diagnostics kind 32).
- The firmware starts with every trial off.
- If the glasses restart while a trial is on, Lens switches all the trial switches off and says so.
- The app's text says a switch is taken up within ten seconds while listening through the glasses is on.

### Install firmware (`Views/FirmwareUpdateView.swift`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Install firmware | Download and check | Fetches the install package from the relay, checks every file's size and SHA-256, opens a fresh link and asks the glasses whether they would take it. | Writes nothing. |
| Install firmware | Confirmation field and Install on the glasses | **Firmware write.** Sends the package. The glasses pull the files and install by themselves. | Enabled only after a passing check and after typing the first eight characters of the package hash. Keep the glasses awake, charging and next to the phone, with Lens open, until they restart. |

### Settings tab (`Views/Views.swift`, `SettingsView`)

| Screen | Control | What it does | Default / notes |
|---|---|---|---|
| Settings | Relay address | Phone. The HTTPS address of your relay. | `RELAY_HOST` from `Local.xcconfig`, or empty. |
| Settings | Check connection | Relay. Calls the health endpoint and says whether speech-to-text is running. | |
| Settings | Live notes during meetings | Relay. Audio uploads ask for notes as the meeting goes. | On. |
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
| Sample sheet | Name, Start recording, Stop, Record another, Try again, Done, Cancel | Phone and relay. Records 10 to 30 seconds from the phone's microphone and sends it to the relay to learn. | Stop is enabled after 10 seconds. Recording stops by itself at 30. |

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
