# Dashboards for the glasses: the format

Version 1, 29 December 2026. A dashboard is a home page and, if wanted, a left and a right page. A person makes it with
`creator.html`, in Lens or in a browser. The glasses draw it from a few hundred bytes.

**State: the firmware does not read this format yet.** The packer, the check, the page and the Lens side exist and are
tested. What the firmware must do and decide is in section 9.

`layout.mjs` is the reference. If this text and that file disagree, the file is right and this text has a mistake.

| Path | What |
|---|---|
| `layout.mjs` | Limits, check, packer, unpacker, `fit`. Used by the page and by the tests. No dependencies |
| `src/` | The page: `page.html`, `style.css`, `glass.js` (the picture), `editor.js`, `font.mjs` (made, see section 5) |
| `templates/` | The nine templates, as files a person could open |
| `build.mjs` | Puts `creator.html` together, and the same file into `ios/Lens/Resources/`. Never edit those two |
| `test/` | `node --test creator/test/`. `golden.json` has the bytes and checksum of each template |
| `tools/browser.mjs` | Uses the page in a headless Chromium and takes pictures |
| `tools/glyphs/` | Makes `src/font.mjs` from the glasses' font with the firmware's own rasteriser |

## 1. The screen

- 540 x 220 pixels. One colour, 16 levels.
- **Clear part:** x 56 to 484, y 12 to 212. Every widget lies wholly inside it.
- **Signs' corner:** x 406 to 484, y 12 to 44. No widget may touch it. The glasses draw the microphone or pause sign, a
  battery sign under 20% and a sign for a lost link there, on every page, last, over cleared pixels. A layout cannot
  remove, move or cover them.
- All places and sizes are whole numbers of pixels. There are no fractions in the file, in the bytes or in the preview.

## 2. The file (`.iodash`)

JSON, UTF-8, at most 32,768 bytes.

```json
{
 "format": 1,
 "name": "Clock and next",
 "pages": {
  "home": [
   {"kind":"clock","box":[56,12,176,64]},
   {"kind":"text","box":[56,100,428,28],"text":"{next.start} {next.title}","size":22,"when":"soon"}]
 },
 "when": {"soon":"next.in_min <= 10"}
}
```

- `name`: 1 to 20 characters from space to `~`.
- `pages`: `home` is needed and is not empty. `left` and `right` may be missing: the glasses then keep their own page there.
- `box`: `[x, y, width, height]`.
- `when` on a widget names a condition in `when` of the file. No `when` means always.
- **The order of the widgets matters.** It is the order the crown goes in, and the first urgent widget is the bright one.
  The creator writes them top to bottom, then left to right.
- A property at its default is left out. A key that is not known is an error in the check. `openFile` leaves it out.
- The file holds places, field names and the words the person typed. It never holds calendar entries, to-dos,
  notifications or any other data shown.

### Limits

| | Most |
|---|---|
| Bytes for the glasses | 1,984 |
| Widgets, all pages / one page | 48 / 32 |
| Conditions | 16 |
| Different texts | 48, each at most 64 bytes packed |

## 3. Widgets

`size` is 16, 19 or 22. `tier` is `quiet`, `text` (default) or `peak`. `align` is `left` (default), `center` or `right`.
Every widget is clipped to its box. "Line" is 20, 24 or 28 pixels for size 16, 19 or 22.

| Kind | Id | Least width | Height | Own properties | Draws |
|---|---|---|---|---|---|
| `text` | 1 | 24 | line x `lines` | `text` (needed), `size` 19, `lines` 1-8, `tier`, `align`, `icon`, `press` open:* | Words and fields. Wraps, then `...` |
| `clock` | 2 | 40 | 20-120 | `date`, `tier`, `align` | Stroke numerals; date beside it, size 19, 10 px away, Quiet |
| `number` | 3 | 40 | 20-120 | `field` number or time (needed), `tier`, `align` | Stroke numerals; a degree ring after `temp` |
| `countdown` | 4 | 40 | 20-120 | `field` number (needed), `far` time, `tier`, `align` | Minutes and "min". Over 10 minutes: the time in `far`, if given |
| `icon` | 5 | 16 | 16-64, square | `icon` (needed), `tier` | One icon |
| `line` | 6 | 16 | 2 | `tier`: `trace` (default) or `quiet` | A level line |
| `bar` | 7 | 40 | 8 | `field` number (needed), `max` 1-255 (100), `tier` | A bar |
| `ring` | 8 | 32 | 32-120, square | `field` number (needed), `max` 1-255 (100), `tier` | A ring; the number inside from 44 px |
| `list` | 9 | 120 | line x `rows` | `from` (needed), `rows` 1-8 (3), `size` 19, `style` plain/times, `skip_next`, `tier`, `press` tick/item | Events, to-dos, both, or agents |
| `live` | 10 | 90 | 20 x `rows` | `from` (needed), `rows` 1-3 (3), `tier`, `press` item | What runs now: agents, timers, notifications |
| `dayline` | 11 | 200 | 44 | `tier` | The day from 7 to 21 with its events |
| `rain` | 12 | 96 | 24-64 | `tier` | 12 bars, five minutes each |
| `turn` | 13 | 200 | 88 | `tier` | Arrow, distance, road (size 22, or 19 if 22 does not fit) |
| `focus` | 14 | 160 | 52 | `words`, `tier` | The next event, large. `words`: its time as words, not numerals |
| `weather` | 15 | 64 | 24 | `words`, `tier`, `align` | Icon and temperature; words if there is room for all of them |
| `notes` | 16 | 160 | line x (`rows` + 1 with `show_text`) | `rows` 1-5 (3), `size` 19, `show_text`, `skip_next`, `within` 0-255 (0), `tier`, `press` item | Notifications, a row each |
| `note` | 17 | 160 | 52 | `show_text`, `within` 0-255 (0), `tier`, `press` item | The newest notification, large |

- Size 16 and `live` cannot be `quiet`: small quiet words vanish in daylight.
- `style: times`, `skip_next` on a `list`: only for `today` and `agenda`. `press: tick`: only for `today` and `todos`.
- Icons: sun 1, moon 2, partly 3, cloud 4, rain 5, snow 6, calendar 7, timer 8, bell 9, mic 10, pause 11, battery 12,
  linklost 13, todo 14, spark 15, left 16, right 17, sky 64 (the weather now). The ids are in `ICONS`; the shapes are `Glyph::ALL` in
  `io-local-ui/src/stroke.rs`.
- Presses: tick 1, item 2, open:agents 3, open:cards 4, open:reminders 5, open:agenda 6, open:navigation 7,
  open:notifications 8 (`PRESSES`). A press with nothing chosen always opens the app menu.

### Notifications

- The glasses get these from the phone directly and keep the newest eight themselves
  (`io-local-app-dashboard/src/board.rs`, `Notice`: app 16 bytes, from 40, body 128, minute). Lens has no part in it.
  So Lens cannot show the owner's real ones in "My day right now".
- A row is `app - from` and the age at the right. An empty app is left out. A filled mark is new, an open ring is seen.
- **What a notification says is hidden unless `show_text` is on.** It is off by default. No text field has it, so no other
  widget can show it. With `show_text`, `notes` gives the newest one a second line, and `note` shows it under the sender.
- `within`: only those at most this many minutes old. 0 is any age. `skip_next` on `notes`: leave out the newest.
- Never a hole: "No notifications" when there are none, "Nothing new" when all are older than `within`, "Nothing earlier"
  when only the newest is left out.
- `press: item` opens the Notifications page at that item.

## 4. Fields and conditions

Text may mix words and `{field}`. **If one field in a text is not known, the whole text is not drawn.** Times are written
as `9:41`.

| Field (id) | Type | Meaning |
|---|---|---|
| time 1, date 2, weekday 3 | time, text, text | `Tue 14 Oct`, `Tue` |
| next.title 10, next.start 11, next.in_min 12, next.in 13, next.due 14, next.leave 15 | text, time, number, text, text, time | The next event today that has not begun. `next.in`: "in 1 h 5 min". `next.due`: "11:30", or "6 min" from 10 minutes on |
| then.title 16, then.start 17, events.left 18 | text, time, number | The event after it; how many are left |
| todos.count 20, todos.line 21, reminder 22, reminder.late 23 | number, text, text, flag | `todos.line`: "3 to-dos", missing at none |
| temp 30, sky 31, sky.icon 32, rain.in_min 33, sunset 34, place 35 | number, text, icon, number, time, text | |
| agents.waiting 40, agents.line 41, agent.needs 42, agent.what 43 | number, text, text, text | `agents.waiting` is 0, not missing, when none waits and the phone is connected |
| battery 50, phone.battery 51, linked 52 | number, number, flag | |
| card 60 | text | The last card |
| nav.distance 70, nav.road 71, nav.trip 72 | text | Missing without a route |
| timer.in_min 80, timer.name 81 | number, text | The timer that ends first |
| notifications.count 90, notifications.new 91, notifications.line 92 | number, number, text | Kept (`notices().len()`); not looked at yet (`unread()`); "3 new", missing at none |
| notification.app 93, notification.from 94, notification.age 95, notification.age_min 96 | text, text, text, number | The newest one. Age: "now", "2 min" |
| today 100, agenda 101, todos 102, agents 103 | list | Only for `list` |
| live.all 110, live.agents 111 | live | Only for `live` |

A condition is one test, or two joined by `and`: `field <= n`, `> n`, `>= n`, `== n`, `field missing`, `field present`.
`n` is 0 to 65535. A time is in minutes after midnight. A comparison with a value that is not known is false. Examples:
`notifications.count > 0`, and `notification.age_min <= 30` for "the newest is at most 30 minutes old".

## 5. Sharp text

Small letters on the glasses were soft once. The cause is known and is in the firmware's source
(`io-local/firmware/crates/`; line numbers of 29 December):

- Letters are copied with a smoothing filter. A letter between two pixels is spread over both
  (`io-local-gpu/src/canvas.rs:958`). The cure is in `io-local-gpu-backend/src/backend.rs:699-717` and `:747`: text at its
  own size starts on a whole pixel, stands on a whole row, and each letter is a whole number of pixels from the start.
- That cure works only at scale 1. Scaled text is resampled and soft (`select_raster_bucket`, `backend.rs:1279`).
- Lines and numerals are **not** moved to whole pixels, and the offset for depth can be half a pixel (`sync_offset`,
  `backend.rs:264`).

So the format does this:

1. Text is 16, 19 or 22 px and nothing else. It is never scaled or turned.
2. The letters stand on row `y + 15`, `+ 18` or `+ 21` for size 16, 19 or 22. `draw_text` takes the middle of the line:
   pass `baseline - 0.3615 x size`.
3. A line is a box with whole edges and is 2 px thick at least. Its middle passes between two rows, so it covers two rows exactly.
4. Numerals of height `h`: stroke `s = max(2, floor((190 h + 9000) / 4000))`. The shape is `h - s` tall and starts `s / 2`
   inside the box, so all light is in the box. Each digit starts on a whole pixel.
5. **A created dashboard is drawn at depth 0, or at a depth that moves it by whole pixels.** The firmware must see to it.

The display driver itself widens an update to even rows (`io-local-display/src/driver.rs:928`), and grey is rounded to 16
levels without dithering (`DitherMode::Round`, `io-local-firmware/src/main.rs:2458`). A layout need not care about either.

The preview follows the same rules. It draws the font's own letters, made by the firmware's rasteriser, at a whole-number
zoom of the screen's own pixels, without smoothing. The widths it measures with are the font's (`SourceHanSansCN_Regular.ttf`
from the glasses, 1,000 units an em).

`src/font.mjs` holds pictures of 95 letters of that font in three sizes. The font is Adobe's Source Han Sans, under the SIL
Open Font License 1.1.

## 6. The bytes

Little-endian. In this order: header, pages, widgets, conditions, strings. The length must fit exactly.

**Header, 32 bytes:** `44 4C` ("DL"); version 1; 0; number of pages, widgets, conditions, strings (1 byte each); bytes of
all strings (u16); 0 (u16); name, 20 bytes, filled with 0.

**Page, 4 bytes:** which (home 0, left 1, right 2), first widget, number of widgets (not 0), 0. Pages come in that order and
cover all widgets without gaps.

**Widget, 16 bytes:**

| Byte | Content |
|---|---|
| 0 | Kind |
| 1 | Bits 0-1 size (16, 19, 22 = 0, 1, 2); 2-3 tier (trace, quiet, text, peak); 4-5 align (left, center, right); 6-7 zero |
| 2-3, 4, 5, 6-7 | x (u16), y, height, width (u16) |
| 8 | String, 255 for none |
| 9 | Field (`field` or `from`), 0 for none |
| 10 | Condition, 255 for always |
| 11 | Press, 0 for none |
| 12 | Icon, 0 for none |
| 13 | Flags: 1 `date`, 2 `words`, 4 `skip_next`, 8 `show_text` |
| 14 | `rows` or `lines`, else 0 |
| 15 | `max`; or `within`; or the field id of `far`; or 1 for `style: times`; else 0 |

**Condition, 8 bytes:** two tests of field, comparison, value (u16). Comparisons: `<=` 1, `>` 2, `>=` 3, `==` 4, missing 5,
present 6. A second test of four zeros is none.

**String:** length (1 to 64), then the bytes 0x20 to 0x7E, without braces. `01 id` stands for a field.

Every byte a kind does not use has the value above for "none". Anything else is refused. A CRC-32 (as in ZIP) goes with the
bytes over the link and into storage; it is not part of the layout.

**Versions.** An id is never used again for something else. A new id, or a new meaning, is a new version. The glasses refuse
a version they do not know. A packer writes the lowest version that can hold the layout.

## 7. The check

`validate` returns all that is wrong, each with page, widget and words for the person. It runs on every change, before
saving, before sharing and before sending. A layout that fails goes nowhere. Lens checks the header and the length once more.
The glasses must check all of it again: `unpack` does what they should. `fit` gives the nearest box a widget may have;
every drag, resize and typed number goes through it, so a widget stops at the edge and beside the signs.

**Only warned about,** on seven sample days and today's: things that overlap, words cut short, more than one bright thing,
more than 7% light, more than 6 rows or 20 pieces of text on a page, a home page that is empty on some day, and too much to draw.

### Too much to draw

The command buffer has 12,288 words for an eye (`GPU_CMD_WORDS`, `io-local-gpu/src/lib.rs:39`). Measured through the real
encoder: empty frame 30; a text 22 and about 24 a letter; a line 54; a circle 106; a dot 74; numerals 80 to 364 a digit;
icons 160 to 808. The creator adds up what is drawn and warns from 9,216, which leaves a quarter for banners. This is not in
the check, because the worst case by limits alone would refuse a copy of today's home. Of the templates, "Focus + list" is the
fullest: 8,474 on the busy day, 11,638 with long titles. **The firmware must survive an overflow.**

## 8. Brightness

One thing is at Peak. If a widget shows something urgent, the first such widget in the file is drawn at Peak: an event in
10 minutes or less, an agent that waits, a late reminder or to-do, a turn within 99 ft. A notification alone is not urgent.
Everything else keeps its tier.

## 9. For the firmware

### Must do

- Keep today's home as layout 0. It does not go through this format, cannot be deleted, and is used if a layout fails.
- Check every byte as in section 6, then draw as in sections 3, 5 and 8. Test against `test/golden.json`.
- Draw the signs last, on every page.
- Have something for an overflow (`had_overflow`): flush part of the frame, or leave out widgets from the end, or go to layout 0.

### To the glasses

Proposed; Lens sends nothing yet. App tag `0x05`, parts of at most 440 bytes as for hosted apps: list, put a part, preview
(shown, not kept), use, delete. The answer is accepted, or refused with a reason and the widget's number. The checksum goes
with the last part. All nine templates fit one part. In Lens, make a type that follows `DashboardGlasses`
(`ios/Lens/Link/DashboardFiles.swift`) and give it to `DashboardLibrary.shared.glasses`. Nothing else in Lens changes.

### To decide

1. Storage: the study proposes blocks 996-999, eight layouts, and settings key 11 for the one in use.
2. Which view each `open:` press leads to, and whether each exists. `item` on a notification needs the page to open at an item.
3. The age of a notification. `Notice.minute` has no day, so after 24 hours it starts again at 0. It needs a day or a running count.
4. When notifications stop being new: only when their page is opened, as now, or also after some time on a created home.
5. A 12-hour or 24-hour clock. The preview has the hour from 1 to 12.
6. `focus` during an event and for all-day events. The preview shows only the next event to begin.
7. Letters outside ASCII in data. The preview folds them to plain ones.
8. Which part of a frame has to be drawn again when one field changes, and what happens if a page is too slow.
9. How a preview is marked on the glasses, and when it ends by itself.

## 10. Lens and the page

The page is a file in the app, in a web view that can reach nothing (`ios/Lens/Link/CreatorPage.swift`). It talks to Lens only
through the message `lens`, and each message has an answer:

| `do` | With | Answer |
|---|---|---|
| ready | | `{preview}`: whether the glasses can show a preview |
| list / load | - / id | `[{id, name, text}]` / text |
| save | id or null, text | id |
| rename / delete | id, name / id | |
| draft / getDraft | text / - | - / text |
| share / import | name, text / - | - / text, or null |
| send / preview | name, bytes / bytes (base64) | `{shown, message}` |
| tap | | A small tap in the hand |

Lens calls `lensOpen(text)` for a file opened from outside, and `lensDay(day)` with today's data. The day stays in the page's
memory and is checked there like any other input.

## 11. What changed from the three studies

- **Format study.** Kept: the header, 16 bytes a widget, the limits, conditions, strings. Dropped: `box`, `chips`, `battery`
  (text, bar and ring do it), row templates in lists, motion in the file (the renderer decides), stroke width (follows from the height), the hosted icons
  (only the glasses' own), and the cap on cost, for the reason in section 7.
- **Editor study.** Added: `weather`, `live`, `focus`, the clock's date, `far`, icon and lines in a text, `skip_next`. Changed:
  no grid of 8 pixels. Dragging is free, on whole pixels, and snaps to edges, corners, middles, widgets and baselines.
- **Widget study.** Its shelves and budgets are warnings. Its rules on tiers, small quiet words and boxes are in the check.
  It had left out what notifications say; that is in now, off by default.
