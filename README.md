<div align="center">

<img src="assets/screenshots/overview.png" width="900" alt="Trackpad Pulse showing two live contacts, today’s activity, a contact map, touch history, finger speed and gesture totals">

<small>All panel screenshots use simulated activity.</small>

# Trackpad Pulse

**Your trackpad, in motion.**

Watch your fingers move on the Omarchy bar. Open the dashboard to see live touches, today’s totals, and a week of history. Choose **Tune pointer** to compare your finger speeds with the acceleration curve in one click.

## [nixfred.com](https://nixfred.com)

[![nixfred.com](https://img.shields.io/badge/nixfred.com-4fc9d6?style=for-the-badge&logoColor=white)](https://nixfred.com)
[![More Omarchy plugins](https://img.shields.io/badge/more%20Omarchy%20plugins-0d1a26?style=for-the-badge)](https://omarchy.nixfred.com)

[![Version](https://img.shields.io/github/manifest-json/v/nixfred/trackpad.pulse?style=flat-square&label=version)](CHANGELOG.md)
[![Omarchy](https://img.shields.io/badge/Omarchy-plugin-00d3f2?style=flat-square)](https://omarchy.org)
[![Quickshell](https://img.shields.io/badge/Quickshell-QML-5e81ac?style=flat-square)](https://quickshell.org)
[![License](https://img.shields.io/badge/license-MIT-a3be8c?style=flat-square)](LICENSE)

</div>

---

## The idea

Every trackpad settings panel asks you to guess. How fast do your fingers actually move? Is the acceleration curve's *Start* somewhere your hand ever goes? Did the palm rejection fire, or did the cursor jump on its own?

Trackpad Pulse stops guessing. A small recorder reads the pad's own event stream and keeps seven days of what your fingers did. The bar icon is the pad itself: it lights where your fingers are, ripples on a tap, dims when you switch the pad off. The dashboard puts the numbers beside the controls, and the pointer-feel editor draws the distribution of your finger speed under the curve it edits.

The controls and the curve editor are **Trackpad Plus** by David Fano, kept whole. Trackpad Pulse is the instrument built around them.

---

## The icon

The bar entry is one glyph, no number. It is the trackpad: a glowing outline with a sensor grid, a scan line while it is idle, and a bright dot for every finger on the pad, trailing as it moves and rippling when it taps. Right-click for the power switch, icon animation, and six page shortcuts.

<img src="assets/screenshots/chooser.png" width="480" alt="Right-click shortcuts with trackpad and animation switches">

---

## Overview

The top row pairs live speed and touch positions with today’s totals and contact map.

- **Touches, taps, clicks, pointer moves, two-finger scrolls, pinches, three- and four-finger swipes, and palms the firmware rejected.**
- **Distance** your fingers travelled, in millimetres and metres, and how much of it was under two fingers.
- **Peak speed** and when it happened, beside the median.
- **Active time** and how much of it was actually moving.
- **Continuous history**: touches per minute as bars, peak speed as a line, over one hour, a day or a week. Recorded while the panel is closed.
- **Finger speed** shows time spent in each 5 mm/s range. Lines mark the median and 90th percentile. Shading marks the active curve’s acceleration range.

---

## Pointer feel, with the data under the curve

<div align="center">
<img src="assets/screenshots/pointer-feel.png" width="900" alt="Pointer feel: the acceleration curve editor with the recorded finger-speed histogram drawn under the curve, and a card explaining what share of movement sits in the precision zone, the transition and full gain">
</div>

libinput's custom acceleration profile takes device speed in units per millisecond on its x axis. Touchpad motion is normalized to 1000 dpi, so one unit per millisecond is 25.4 mm/s and the editor's graph spans roughly 0 to 100 mm/s of finger speed. That is a physical axis, and Trackpad Pulse has your finger speeds on it.

The bars under the curve show where you spend time. Drag a handle to see how much of your movement falls in the precision, transition and full gain ranges. Choose **Apply & try** to test the change.

One default does not fit every pad, so **Mac-inspired** is sized per pad: its gains scale with how many screen pixels one millimetre of that pad has to cover, measured by the recorder from the pad's own resolution and the widest monitor. The shipped gains are the anchor at a 124 mm pad on a 1920-pixel screen; a big Magic Trackpad starts gentler, a small pad driving a wide desktop starts quicker, within 0.5–2×. Optimize then fits each pad to its own week of movement, never an average of two.

Everything else on this page is David Fano's editor as he built it: System, Mac-inspired, Flat and Custom profiles, four draggable handles with spinners, keyboard steps, target practice, Apply & try, and Restore previous.

### Optimize for my hand

<div align="center">
<img src="assets/screenshots/optimize.png" width="900" alt="Pointer feel with the Optimize for my hand card, its button and the Auto switch, beside the finger-speed histogram under the curve">
</div>

A wrong curve leaves fingerprints, and the recorder reads them. A long move answered at once by a short move back the other way is an **overshoot correction**: the cursor went too far at that speed. A long move continued at once in the same direction is a **re-stroke**: the pad ran out before the cursor arrived. Two-finger scrolls have the same two tells.

Press **Optimize for my hand** and the recorder reads the week since your last applied pass and proposes:

- **Start** at the speed below which 45% of your movement happens, **End** at the 90th percentile. The shape of the curve fitted to the shape of your hand.
- **Fast swipes** down 8% when more than a fifth of your fast moves end in an overshoot, or up 10% when more than an eighth of your long moves are re-strokes. **Precision** down 8% when slow moves keep overshooting. **Scroll speed** the same way from reversals and repeats.

**One change a pass.** The proposal is a single change: the bigger miss of Start and End first, then Fast swipes, Precision, Scroll speed. Everything else the data would change is listed as *seen, waiting its turn*. The only exception is the first fit of a System or Flat profile, which sets the profile, Start and End together, because a custom curve cannot exist with only one of them.

**The next pass decides whether to keep it.** Every applied change is logged with what the next pass will watch. A nudge must earn its keep: the rate it targeted has to fall. A shape change is kept unless overshoot corrections or re-strokes rise. Either is undone when the opposite fingerprint appears. The pass waits for 150 moves and three minutes of movement before judging, proposes nothing new while it waits, and writes the verdict and its reason into the log once. When the verdict is undo, the proposal is the undo itself, carrying that reason, behind **Undo it**; **Keep it anyway** logs your disagreement and the loop moves on. An undone change is held until as many moves ask for it again, and a value you changed by hand in the meantime is left alone.

Every change comes with its reason and the numbers behind it. Nothing changes until you press **Apply this**, which goes through Trackpad Plus's journalled path, so **Restore previous** still undoes it. Thin data fits the shape and withholds the gains, and says so.

It cannot tune taps, natural scrolling or the right-click switch; those are preferences with no signal in the touch stream.

### Stray touches

A touch you did not mean still moves the cursor. libinput already drops what the firmware flags as a palm (the pad here reports no pressure or contact size, so that is all it has to go on), and Hyprland's **Disable while typing** covers the keystroke itself. What gets through is the brush after you stop typing and the thumb that rests on the bottom strip while you think. The recorder names both: a **brush** is shorter than 0.25 s and 4 mm on a pad that had sat idle for 2 s; a **rest** is a slow drift under 10 mm that began in the bottom thumb strip or a side edge. Only touches that actually moved the cursor count, and a click or a second finger means it was meant. They are counted on the Overview, kept per day, and mapped on the Touch lab so you can see where they start.

**Put back** is the opt-in neutralizer. 0.3 s after a stray touch lifts, if no finger is back on the pad and no mouse has moved the cursor since, the recorder warps the cursor to where it was before the finger landed, through Hyprland's own cursor dispatcher. The motion already happened, so this is a put-back, not a block; what it removes is the cursor sitting somewhere you did not put it. A real move within a second of a put-back is counted as a regret, the card shows regrets against put-backs, and it tells you when the guard is fighting you. Never on by default.

**It keeps watching.** Every ten minutes the recorder re-runs the same optimizer against the settings you actually have. When a proposal with real changes and at least medium confidence turns up that you have not seen, the Optimize button and the Pointer feel tab light up and the Overview carries a one-line banner with **Review** and **Later**. Nothing is applied for you unless you ask for that:

**Auto mode**, the switch on the Optimize card, off by default. On, the standing check applies its own single change every ten minutes when the proposal has medium or high confidence, through the same journalled path Apply uses, logged exactly like a pressed Apply so the next pass keeps it or undoes it the same way. A first fit from System or Flat is never applied on its own. Each auto change lands on the Overview with what changed and why, **Undo** and **OK**, plus a desktop notification; Undo puts it back through the same path and holds that change until as many moves ask for it again.

---

## Gestures

<div align="center">
<img src="assets/screenshots/gestures.png" width="900" alt="Gestures: three- and four-finger swipes and pinches, each with a searchable action dropdown, a suggested set and a live-in-Hyprland banner">
</div>

Every three- and four-finger swipe and pinch Hyprland offers, each with a searchable dropdown of 56 actions grouped by what they do:

| Group | Actions |
|---|---|
| **Workspaces** | slide between workspaces (1:1, animated), next, previous, last used, scratchpad, layout toggle, scroll the tape |
| **Windows** | fullscreen, maximize, close, float, move, resize, focus left/right/up/down, gaps, transparency |
| **Themes & backgrounds** | next, previous, random and picked theme; next and picked background; night light |
| **Omarchy** | menu, emoji, clipboard, keybindings, screenshot region or screen, recording, lock, screensaver, bar, do not disturb, terminal, browser, files |
| **Media & audio** | volume up, down, mute, mic mute, switch output, brightness, play/pause and tracks where `playerctl` is installed |
| **Fullscreen apps** | the default terminal, or any installed app, opened as a fullscreen window |
| **Zoom** | cursor zoom ×2, or live with the pinch |
| **Trackpad Pulse** | open the dashboard, Optimize for my hand, trackpad off |

On the first visit, edit the suggested bindings in preview. Choose **Apply suggested** or **Apply changes** to activate the set. Once a set is active, each edit takes effect immediately. Trackpad Pulse writes one Lua file under `~/.local/state/omarchy/toggles/hypr/` and asks Hyprland to reload. If the reload fails, the previous file is restored. Sliding, moving, resizing and scrolling use both directions of an axis.

---

## Activity by period

Overview compares distance, touches, taps, clicks and active time for the last minute, last hour, today, trailing 7, 30 and 365 days, and all time. Touch lab adds touches per hour of active use. Minute records expire after seven days. Daily totals remain on the device indefinitely.

## Report

<img src="assets/screenshots/report.png" width="900" alt="A seven-day report with activity by app, mouse use and tuning history">

The report compares the last seven days with the previous seven. Review your busiest day, palm rejections, recent tuning adjustments, and how often you switch to a mouse.

- **Your hand.** A right hand parks its thumb bottom-left and drops its heel bottom-right; a left hand mirrors it. The heatmap and the rejected palms vote, and the verdict comes with its reasons and a confidence.
- **Mouse vs trackpad.** Cursor motion with no finger on the pad is a mouse. The share of your active time on each, and an opt-in **auto-off**: after 15 seconds of mouse use the pad is switched off through Trackpad Plus's own per-device setting, and a tap or a real move on the pad switches it straight back on. The kernel keeps reporting the pad while Hyprland ignores it, which is what makes the way back possible.
- **Where you use it.** Every touch is stamped with the focused window, so the week's top windows by touches and distance are on the page.

## Where you touch

Overview maps all finger contacts at the pad’s physical proportions. Touch lab maps the starting points of stray touches alongside a chart of touches by hour.

---

## Controls

<div align="center">
<img src="assets/screenshots/controls.png" width="900" alt="Controls: device selector, the pad's on/off switch, scroll speed, device scale, pointer feel, natural scrolling, tap to click, disable while typing and two-finger right click, all on one screen">
</div>

Trackpad Plus's per-device controls, laid out in two columns so nothing scrolls: enable or disable the selected pad, scroll speed (0.01–1.00) with a per-device scale, pointer speed for the System and Flat profiles, and the natural scrolling, tap to click, disable-while-typing and two-finger right-click switches. Every change is scoped to one device, debounced, journalled, and rolled back if the compositor refuses it. See [Trackpad Plus](https://github.com/davefano/omarchy-trackpad-plus) for the full account of device scale, Apple and Dell groups, and migration from the original widget. Here the Apple group covers every MacBook's own pad (Apple silicon `apple-mtp-multi-touch` and `apple-spi-trackpad`, Intel `bcm5974` and `apple-spi-touchpad`, T2 `apple-inc.-apple-internal-keyboard-/-trackpad` with or without a suffix), and a Magic Trackpad gets a group of its own. A pad an older version saved under its raw name keeps every setting and Restore previous entry when it joins the Apple group; if Apple preferences already exist it stays separate rather than overwriting them. Synaptics touchpads are matched by their `TM` part number, so `synaptics-tm3512-010` and `synaptics-tm3381-002` are both found while a suffixed TrackPoint name is not.

---

## Touch lab

<div align="center">
<img src="assets/screenshots/touch-lab.png" width="900" alt="Touch lab: every finger's slot, position, speed, pressure and tool live, the pad's size, resolution, slots, report rate, pressure support and bus, the access card with recorder and udev controls, and this week's totals">
</div>

- **Every finger**: slot, position in millimetres, speed, pressure where the pad reports it, and whether the firmware called it a palm, live.
- **The pad**: physical size, units per millimetre and dpi, finger slots, report rate in frames per second, pressure and touch-size support, bus and node.
- **Access**: what the recorder can read and why, with buttons to start or stop it and to grant or revoke touchpad access.
- **This week**: totals and the peak.

---

## Access: how the recorder reads the pad

Omarchy deliberately removes users from the `input` group, because membership lets any process read every keyboard. Trackpad Pulse respects that. The recorder opens the touchpad's event node only if your user already may; otherwise it falls back to **cursor-only** telemetry from the compositor (distance and speed in pixels, no fingers) and says so.

To read fingers on a stock Omarchy install, the Overview and the Touch lab offer **Grant touchpad access**. It installs, through one polkit prompt, a two-line udev rule:

```
# Trackpad Pulse: let the active seat read its own touchpad. Keyboards stay root:input.
SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHPAD}=="1", TAG+="uaccess"
```

`uaccess` is the same mechanism that lets your session use its own sound card and webcam: logind grants the logged-in seat an ACL on that node and takes it back when the seat changes. It applies to touchpads only. **Remove the udev rule** takes it out again and strips the ACL. The rule text is a constant in [collectors/trackpad_pulse.py](collectors/trackpad_pulse.py); print it with `python3 collectors/trackpad_pulse.py udev-rule`.

Nothing leaves the machine. History lives in `~/.local/state/trackpad-pulse/`, the live finger file in `$XDG_RUNTIME_DIR/trackpad-pulse/` on tmpfs, written only while something touches the pad. The recorder never writes input, never touches settings, never runs as root.

---

## Install

```sh
omarchy plugin add https://github.com/nixfred/trackpad.pulse.git --enable
```

The widget appears on the right of the bar as soon as a trackpad is detected. The first time it loads it installs and starts `trackpad-pulse.service` in your user scope, so the counts begin on their own. In Touch lab, **Stop recorder** keeps it stopped until you choose **Start recorder**. Or install everything in one go from a checkout:

```sh
git clone https://github.com/nixfred/trackpad.pulse.git
cd trackpad.pulse
python3 install.py
```

`install.py` backs up the old files, publishes the plugin and starts the recorder. On first install it places the widget and disables the older Trackpad Plus and touchpad widgets. An upgrade preserves an existing bar position and inline settings. All three read and write the same settings files, so your per-device values carry over untouched.

Requires Omarchy's Quickshell shell and Lua-based Hyprland configuration (tested with Hyprland 0.56.2), Python 3, libinput with custom acceleration support (`libinput.so.10`), and GNU `timeout`. The recorder is Python 3 standard library only.

To update a git-managed install:

```sh
omarchy plugin update nixfred.trackpad-pulse
omarchy restart shell
```

---

## IPC

```sh
omarchy-shell nixfred.trackpad-pulse open        # the dashboard
omarchy-shell nixfred.trackpad-pulse close
omarchy-shell nixfred.trackpad-pulse toggle
omarchy-shell nixfred.trackpad-pulse chooser     # what right-click opens
omarchy-shell nixfred.trackpad-pulse page feel   # overview · controls · feel · gestures · lab · report · about
omarchy-shell nixfred.trackpad-pulse gestures    # the Gestures page
omarchy-shell nixfred.trackpad-pulse report      # the weekly report
omarchy-shell nixfred.trackpad-pulse optimize    # review a proposal
omarchy-shell nixfred.trackpad-pulse enable false  # the pad off; true puts it back
omarchy-shell nixfred.trackpad-pulse status      # JSON: device, access, today's counts, panel size
```

After an upgrade, check `status` for matching `version` and `recorderVersion`, a current `recorderPid`, and `stale: false`. The recorder reads its version once at startup. `frameFresh` normally becomes false when the trackpad is idle.

`enable` is the one to bind to a key if you type on an external keyboard with the laptop open.

---

## Files

| Path | What |
|---|---|
| `Panel.qml` | The bar entry and the five pages. Trackpad Plus's action queue and state logic, unchanged, host the telemetry pages. |
| `TrackpadChip.qml` | The glowing pad: fingers, trails, ripples, scan line. |
| `TouchHistoryGraph.qml`, `SpeedHistogram.qml` | The history and the speed distribution. |
| `CurveEditor.qml`, `Curve.js` | David Fano's acceleration editor, plus the histogram drawn under the curve. |
| `trackpads.py`, `Model.js`, `touchpad-state`, `touchpad-sensitivity` | Trackpad Plus's backend and helpers, unchanged. |
| `collectors/trackpad_pulse.py` | The recorder and its actions. `collectors/trackpad-pulse.service` is its unit. |
| `Pulse.js` | Formatting and readouts for the dashboard. |
| `install.py` | The one-shot installer. |

Settings stay where Trackpad Plus keeps them: `~/.local/state/omarchy/local-touchpads/settings.json` and the generated `toggles/hypr/zz-local-touchpads.lua`. Removing the plugin (`omarchy plugin remove nixfred.trackpad-pulse`) keeps them, and keeps the recorder's history; `python3 collectors/trackpad_pulse.py uninstall-service` stops the recorder.

---

## Development and testing

See [DEVELOPMENT.md](DEVELOPMENT.md) for the suite: the recorder's classifier is tested against synthetic evdev frames, the panel's queue logic under node, the curve editor under qmltestrunner, the IPC handler in an isolated offscreen shell, and the backend against a fake compositor. Trackpad Plus's [release safety review](docs/safety-review.md) still applies to everything it covers.

---

## Lineage

Trackpad Pulse is built on [Trackpad Plus](https://github.com/davefano/omarchy-trackpad-plus) by David Fano, which began as [omarchy-touchpad-widget](https://github.com/awkent01/omarchy-touchpad-widget) by Andrew Kent. Their commit history and copyright notices are preserved. [MIT](LICENSE).
