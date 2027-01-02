<img src="docs/icon.png" width="128" alt="Scale Log icon" align="right">

# Scale Log

A small macOS background app for the **Xiaomi Mi Body Composition Scale 2** (model XMTZC05HM,
Bluetooth name `MIBFS`) and the **Mi Smart Scale 2** (model XMTZC04HM, Bluetooth name
`MI SCALE2`, weight only). It picks up each weigh-in straight from the scale over Bluetooth, keeps
everything on your Mac, and shows a dashboard built on published, citable formulas instead of
the vendor app's scores.

No account, no cloud, no pairing: the scale broadcasts every measurement, and Scale Log listens.

This is a fork of [timu/scale-log](https://github.com/timu/scale-log), the original app by timu.

## What this fork changes

- Supports the Mi Smart Scale 2. Its clock is never set, so its weigh-ins get the Mac's time.
- There is no menu bar icon. Open the app again to see a small window with the last weigh-in, the
  Bluetooth state and everything the menu had. The Dock icon is there only while a window is open.
- Every saved weigh-in gives a notification.
- It remembers your scale: the first one whose weigh-in is saved. A weigh-in from any other scale is
  not saved. You get a notification, and the small window asks if that scale is yours. Answer before you
  quit the app: if you say yes, the weigh-ins it heard so far are saved too.
- A weigh-in never opens a window, and neither does starting at login.
- The "Last:" line always shows the date and local time.
- People without any impedance reading don't get empty charts or impedance advice.
- With no people added the dashboard shows the weight history instead of an empty form.

## Features

- **Live weigh-in screen.** Step on the scale and the open dashboard shows the weight settling, the
  impedance measurement, then your results.
- **Standard formulas.** BMI (WHO), body fat % (CUN-BAE, Gómez-Ambrosi 2012), basal metabolism
  (Mifflin–St Jeor), fat and fat-free mass index with body-type classes (Kelly 2009, ESPEN 2015),
  skeletal muscle (Janssen 2000) and body water (Sun 2003) from impedance, and a healthy weight
  range. Bone mass, protein, body age, visceral fat and a body score use Xiaomi's own
  reverse-engineered formulas and are marked as Xiaomi estimates; all but the body score line up with Zepp. Every formula and source is listed in the app.
- **Healthy ranges at a glance.** The dashboard opens with your body score and latest weight, then
  sorts each measure into needs attention, fair or optimal, with a coloured bar showing where it
  falls in its healthy range (WHO for BMI, Janssen 2004 for skeletal muscle, Xiaomi's tables for
  the rest).
- **Several people.** Each weigh-in goes to the person whose last weight is closest. This needs a
  scale that measures impedance: the **People** form appears only then.
- **Trends.** 7-reading averages, this week's average next to last week's, weekly rate of change,
  a goal weight with projected date, and daily calorie needs from an activity level (FAO/WHO/UNU
  2004).
- **Weekly pattern.** How far each day of the week usually sits above or below your trend, so a
  heavier Monday reads as your usual rhythm rather than a setback.
- **Waist tracking** (typed in about once a month): waist-to-height and waist-to-hip ratios,
  relative fat mass and US Navy body fat.
- **Notes.** Tag a weigh-in ("after food", "with clothes"…), leave it out of trends, or delete it with the bin on its row.
- **Compare** any two weigh-ins, filter to mornings only, and get **reminders** after a few days
  without a weigh-in.
- **PDF export** sized for a phone screen.
- **Zepp history import**, if you used the Zepp Life / Zepp app before.

## Requirements

- macOS 14 (Sonoma) or later, on Apple silicon or Intel, with Bluetooth.
- The Xcode Command Line Tools to build it: `xcode-select --install`.

## Install

If you already have the original app, quit and remove it first (`brew uninstall scale-log` if it came
from Homebrew). If you built it yourself, also delete or rename its `scale-log` source folder. Both apps use the same data folder, so your history stays, but don't run them together.

```bash
git clone https://github.com/zrk/scale-log.git
cd scale-log
./app/build.sh
open ~/Applications/"Scale Log.app"
```

`build.sh` compiles one app for both Apple silicon and Intel, signs it for your Mac only (ad hoc),
and installs it to `~/Applications`.

To update, open Scale Log again, click **Quit Scale Log** in its small window, then run this in the
`scale-log` folder:

```bash
git pull
./app/build.sh
open ~/Applications/"Scale Log.app"
```

macOS may ask once more to allow Bluetooth after the first update to this version. After later updates it
should not ask, because every build now identifies itself to macOS in the same way.

On first launch macOS asks to allow **Bluetooth** (needed to hear the scale) and
**notifications** (for saved weigh-ins and reminders). If you missed the Bluetooth prompt, allow Scale Log
in System Settings → Privacy & Security → Bluetooth.

### The original app

Homebrew has only the original app, without the changes of this fork. It does not support the Mi Smart
Scale 2. To install it, follow the [original README](https://github.com/timu/scale-log#install).

## First use

1. Open Scale Log. In its small window click **Open Dashboard**.
2. Set the scale to **kg**: weigh-ins in pounds or jin are ignored.
3. Step on the scale and stand still until the number stops blinking. On the Mi Body Composition
   Scale 2 stand **barefoot**, so it can measure impedance; on the Mi Smart Scale 2 socks are fine.
4. With the Mi Smart Scale 2 that's all: there is nothing to fill in, and the dashboard shows your
   weight history.
5. With the Mi Body Composition Scale 2 a **People** form appears at the bottom of the dashboard after
   the first weigh-in with impedance. Add everyone who uses the scale: name, height, birth month, sex
   and a rough current weight. Weigh-ins are matched to people by weight, within 6 kg. Name yourself
   `me` and the app talks to you as "you" ("Your results", "Time to weigh in").

Adding people is optional: without them the dashboard shows weight only, and every weigh-in is saved
with the person `other`. Once people are added, it leaves those weigh-ins out.

You can close the window: Scale Log keeps listening. To see it again, open Scale Log again from
Finder or Spotlight. To stop the app, click **Quit Scale Log** in that window.

To start at login, tick **Launch at Login** in the small window. At login the app starts without a
window.

## Importing Zepp history

Request a copy of your data from Zepp (look for exporting your data in the Zepp Life / Zepp app's
account or privacy settings, or on the Zepp website). Unzip it, then in Scale Log click **Import Zepp Export…** in
the small window and select the unzipped folder (the one containing `BODY`).

Zepp labels each weigh-in with the height of the family member it belongs to. Scale Log assigns
rows to the person with that height (rounded to the centimetre), so add your people first.
Importing again replaces the earlier import; weigh-ins Scale Log logged itself are kept.

## Your data

Everything stays in `~/Library/Application Support/ScaleLog/` (small window → **Open Data Folder**):

| File | Contents |
|---|---|
| `weighins.csv` | Weigh-ins logged by Scale Log: time, person, weight, impedance, raw packet |
| `history.csv` | Weigh-ins imported from Zepp |
| `profiles.json` | People and settings |
| `measurements.csv` | Waist, hip and neck measurements |
| `notes.json` | Tags and notes per weigh-in |
| `scales.json` | Which scales are yours and which to ignore. To be asked again, quit Scale Log and delete this file: the next scale that saves a weigh-in becomes yours |
| `dashboard.html` | The latest dashboard, viewable in any browser |

Only raw measurements are stored; every metric is calculated when the dashboard opens, so a
formula change applies to your whole history. Weigh-in times (`scale_time`) are stored in UTC and
shown in local time.

### Settings in `profiles.json`

Most settings are changed in the dashboard. A few are only in the file (quit Scale Log first):

| Key | Default | Meaning |
|---|---|---|
| `time_zone` | your Mac's | Time zone for display and "mornings", for example `"Europe/Berlin"` |
| `match_kg` | `6` | How far (kg) a weigh-in may be from a person's last weight to count as theirs |
| `remind_days` | `3` | Days without a weigh-in before a reminder; `0` turns reminders off |

## Languages

The app is in English. You can add a language with a translation file in the data folder,
without rebuilding: see [docs/translations.md](docs/translations.md).

## How it works

The Mi Body Composition Scale 2 sends a Bluetooth advertisement with service data under UUID `0x181B` (13 bytes):
control flags (unit, impedance present, stabilised, stepped off), the date and time, impedance and
weight. The Mi Smart Scale 2 sends 10 bytes under `0x181D`: control flags, weight and a clock nobody
sets, so its weigh-ins get the Mac's time, and the same weight within an hour counts as one weigh-in.
Scale Log scans for these with CoreBluetooth, saves one row per weigh-in, and drops the
repeats the scale sends while you stand on it and when you step off.

`tools/miscale_listen.py` prints the decoded broadcasts in a terminal, useful to check a Mi Body Composition Scale 2
works before installing (`pip install -r tools/requirements.txt`, then
`python3 tools/miscale_listen.py`).

`tools/make_icon.swift` draws the app icon and rewrites `app/AppIcon.icns` (`swift tools/make_icon.swift`
from the repo root).

For development the app binary also takes `--replay FILE`, `--apply JSON`, `--pdf OUT PERSON LANG`
and `--import-zepp FOLDER`; set `SCALELOG_DIR` to work on a separate data folder.

## Limitations

- Only the Mi Body Composition Scale 2 and the Mi Smart Scale 2 are supported. The older Mi Smart Scale uses a different
  format.
- Only weigh-ins in kilograms are saved. With the scale set to pounds or jin the app shows nothing.
- Body fat is estimated from BMI, age and sex (CUN-BAE) because no validated public equation exists
  for this scale's foot-to-foot impedance. It tracks weight; it can't show fat turning into muscle.
- The scale's own internal memory isn't read; weigh-ins made while Scale Log isn't running are
  missed (import them from Zepp if you also use that app).

## Disclaimer

Scale Log is not a medical device and its numbers are estimates, not medical advice. It is an
independent project, not affiliated with or endorsed by Xiaomi or Zepp Health.

## License

[MIT](LICENSE)
