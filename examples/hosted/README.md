# Apps for the glasses

A hosted app is a script that runs on the iPhone, inside Lens. The glasses only draw what it sends, and send back the crown. Nothing of the app is stored on the glasses, and it needs Lens to be connected.

This is the first version. The sample apps run in the tests. I have not yet used them for long on real glasses. See "What is not proven".

| Folder | What it shows |
|---|---|
| `stopwatch/` | Crown and press, a timer, drawing only when something changes |
| `next-events/` | The next three calendar entries, handed over by Lens |
| `rapp-counter/` | A file in the form RayNeo's tools give an app, using the few parts of `rapp` that Lens has |

## Make one and run it

1. Make a folder here with `manifest.json` and `main.js`.
2. Run `node examples/hosted/pack.mjs`. It writes an `.rpk` for each folder to `build/hosted/`.
3. In Lens open Glasses, Apps. Choose "Look on my desktop", or open the `.rpk` from Files or the share sheet.
4. On the glasses open Apps in the menu.

"Look on my desktop" asks the relay, which offers the files in `build/hosted/`. What you allow in Lens belongs to that one file. After you change an app and add it again, allow its hosts and the calendar again.

```json
{ "package": "local.example.hello", "version": "1.0.0", "name": "Hello", "iolocalIcon": "day",
  "permissions": ["iolocal.calendar"], "networkHosts": ["api.weather.gov"] }
```

```js
let n = 0;
const draw = () => iolocal.draw((c) => c.text(`Count ${n}`, 270, 110, { size: 22, align: 'center' }));
iolocal.on('turn', (steps) => { n += steps; draw(); });
draw();
```

## `iolocal`

The screen is 540 by 220, from the top left. Every `draw` replaces the whole screen.

| Call | What it does |
|---|---|
| `draw((c) => ...)` | Draws one screen with the commands below. Throws, in words, when it is over a limit |
| `on(event, work)` | `turn` (steps, below zero for up), `press`, `pause`, `resume`, `stop` |
| `measure(text, size)` | Width in pixels, close to what the glasses draw |
| `wrap(text, width, { size, lines })` | The text as lines that fit |
| `calendar.next(count)` | `[{ title, start, end }]`, timed entries through tomorrow. There only when allowed in Lens |
| `fetch(url, { method, headers, body })` | `ok`, `status`, `headers.get()`, `text()`, `json()`. There only when a host is allowed in Lens |
| `close()` | Ends the app |
| `version`, `width`, `height`, `app` | 1, 540, 220, and the app's `id`, `name` and `version` |

`setTimeout`, `setInterval`, their `clear` calls and `console` (to Lens's log, 20 lines a minute) are there too.

| Command | Options |
|---|---|
| `text(text, x, y)`: `y` is the middle of the line | `size` 16, 19 or 22; `align` left, center, right; `tone` |
| `number(text, x, y)`: digits `: . -`, `y` is the top | `height` 16 to 120, `align`, `tone` |
| `line(x0, y0, x1, y1)`, `rect(x, y, w, h)`, `circle(cx, cy, r)` | `width` 2 to 6, `tone`; `radius` for `rect` |
| `arc(cx, cy, r, start, sweep)`: degrees clockwise from the right | `width`, `tone` |
| `dot(cx, cy, r)`: `r` 1 to 12 | `tone` |
| `icon(name, cx, cy)` | `size` 16 to 96, `tone` |
| `bitmap(pixels, x, y, w, h)`: at most 64 by 64 | `bits` 1 or 2, `tone` |
| `clip(x, y, w, h)`, `unclip()`, `brackets(x, y, w, h)` | `tone` for `brackets` |

Tones: `trace`, `quiet`, `text`, `peak`. The display is one colour, and black is clear.
Icons: `apps dashboard todos live agents day navigation reader settings brightness focus look-around tap wake hold quiet parallax debug about roll-back motion left right`.

## Limits

- The system keeps the double press (quick panel), the long press (home) and the shake (sleep). An app never hears of them. The temple tap is a press.
- At most 10 screens a second, 2 when the glasses save power. In between, only the newest is sent, and the same screen again is not sent at all.
- One screen: 2,048 bytes, 96 commands, 160 bytes a text, and a drawing cost of 900 (a letter 1 and a text 3 more, a large digit 37, an icon 92, brackets 100, a line 8, a box or arc 14, a picture 2 for each run of pixels).
- Timers: 100 ms at the shortest, 16 at once. They stand still while the app is off the display. After ten minutes off it, or when the link ends, the app ends.
- Work: 0.25 s at a time (0.5 s at the start), 2 s in any 30 s, about 64 MB at a time. Over that the app is stopped.
- Files: 4 MB, 8 MB unpacked, `main.js` 2 MB, 256 entries, 8 apps in all.

## What an app may reach

- No network, unless the manifest names the host and it is switched on in Lens. Then only `https` on the usual port, to that exact host. Every redirect is checked in the same way.
- Always refused, whatever was switched on: `.cn` and other endings run from China (also `.hk` and `.mo`), RayNeo, TCL and FFalcon names, and the large Chinese clouds. The list is in `ios/Lens/Link/HostedNet.swift`. Lens judges names. It cannot tell that an approved host sends data on, or that its machine stands in China.
- Every request is in Lens's log by host only.
- Never the microphone, contacts, photos, location or files. No `eval`, `Function`, `import` or WebAssembly.

## Signatures

None is needed. If `META-INF/rpk-signature.json` is there, it must fit the files, and Lens shows the key's number. It does not say whose key that is.

## `rapp`

Lens has these 10 of the 166 exports: `appContext` (`runScene`), `UIScene` (`onCreate`, `onResize`, `onInputEvent`, `buildContent`), `Column`, `Text`, `Space`, `state`, `InputEvent`, `KeyEvent`, `timers` (`setInterval`, `clearInterval`) and `fetch` (when a host is allowed). Also there are `withUIConfigure` and `reportCrash`, which built apps call. Their shapes were read from an app built with RayNeo's tools.

Styles used: `width`, `height`, `padding`, `fontSize` (the nearest of 16, 19, 22) and `textColor` (its lightness becomes a tone). Images, lists, rows, stacks, sound, storage and everything else are missing. An app that needs them stops, and Lens says which parts it looked for.

## What is not proven

- The time limit that stops an app comes from a call that is not in Apple's public headers. If the call is not there, Lens runs no apps. Apple can refuse an app that uses it in the App Store.
- With the phone locked, iOS can put Lens to sleep. A timer can then be late. The glasses ask for a sign of life after 3 seconds, which also wakes Lens. After 10 seconds without an answer they close the app.
- I have not measured the battery with an app that draws every second, or 10 screens a second over Bluetooth.
- An app cannot keep data between runs, use the tilt of the head, or show pictures from `res/`.

## Test

`./io-local/tools/test_lens_link.sh` packs these apps, runs them in Lens's own code on the Mac and draws them with the firmware's code. With `IO_LOCAL_SIM_SHOTS=<folder>` and `IO_LOCAL_TEST_FONT=<ttf>` it saves pictures.
