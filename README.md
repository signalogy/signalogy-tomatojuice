# TomatoJuice

Per-application audio routing for macOS, from the menu bar. Send one app to AirPlay,
another to your headset, adjust each app's volume independently, and save the whole
arrangement as a profile.

Built for personal use: macOS 26+, ad-hoc signed, no notarization.

## Icon

`Resources/AppIcon.icns` is generated, not hand-drawn — a glass of tomato juice rendered
with Core Graphics at every required size. The menu bar glyph is drawn at runtime in
`UI/BrandIcon.swift` as a *template* image, so macOS tints it for light and dark menu bars,
and the glass is empty when nothing is routed and filled when something is.

## Build and run

```sh
./build.sh          # release build -> build/TomatoJuice.app
open build/TomatoJuice.app
```

The `swift` on your `PATH` is a standalone toolchain without the macOS SDK, so `build.sh`
pins the compiler to Xcode's (`xcrun -f swift`).

## The popover

Three sections:

- **Playing** — apps currently making sound. Always visible; says so when empty.
- **Applications** — everything else that can play audio. Collapsible, collapsed by
  default.
- **Outputs** — every output device with its own hardware volume. Collapsible, expanded by
  default. The current system output is highlighted and marked *System Default*; any other
  row has a **Use** button to switch to it. Devices with no software volume (HDMI displays,
  most virtual devices) say so instead of showing a dead slider. Devices seen before but
  not currently present are listed as *Not connected* and remain selectable.

Both collapsible sections remember their state across launches, and each header shows a
count.

Each app row has a mute button and a device menu listing System Default plus every output.

### Profiles

The **Profiles** menu in the header saves and restores whole routing setups. Saved
profiles are listed under *Load Profile*; picking one replaces the current rules and the
routes rebuild immediately. *Manage* holds save, update-in-place and delete. The header
button shows the loaded profile's name, or a count when none is loaded, so saved profiles
are visible without opening the menu.

Saving is always available — a profile with no rules is the useful "put everything back to
normal" preset. Profiles capture per-app rules only, not the system default output device.

Verify the load path without clicking:

```sh
open -n build/TomatoJuice.app --args --dump "--apply-profile=Movie Night"
```

## Permission

On first launch macOS shows a **Microphone** prompt. That is the TCC service gating Core
Audio process taps — click Allow. Denied or unanswered, macOS hands back a tap that
produces nothing but silence, so no routing works. To change it later:

System Settings → Privacy & Security → Microphone → TomatoJuice

## How it works

macOS 14.4+ exposes process taps as public API, so this needs no kernel extension, no
virtual audio driver, and no SIP changes.

For each app you route:

1. `AudioHardwareCreateProcessTap` with `muteBehavior = .muted` captures the app's output
   and silences it on whatever device it would normally have used.
2. A **private** aggregate device pairs that tap (input) with your chosen output device.
3. An IOProc copies tap input to device output, applying gain. Drift compensation keeps
   the two clocks aligned.

Muting alone skips steps 2 and 3 — a muted tap with no aggregate is all it takes.

An app is identified by bundle ID so rules survive restarts. Chrome needs care: the
browser process and every helper get their own Core Audio process object, and the browser
process runs from a `code_sign_clone` path that defeats path-walking. `AudioProcessCatalog`
combines three signals — `NSRunningApplication`, the outermost enclosing `.app`, and
`.helper` bundle-ID suffix stripping — so they collapse into one entry.

### Threading

Nothing that talks to Core Audio runs on the main thread. Creating a tap can raise the
Microphone prompt, and `coreaudiod` does not reply until it is answered — doing that on
the main thread deadlocks the app before it can draw the prompt. `RoutingEngine`
(main actor) computes a plan; `RouteController` executes it on its own serial queue.

## Self-test

Proves the pipeline end to end without you having to listen for anything. It generates a
440 Hz tone at amplitude 0.5, plays it through `afplay`, routes that process at gain 0.25,
and measures what the realtime callback actually received — so a correct result is peak
`0.1250` exactly.

```sh
open -n build/TomatoJuice.app --args --selftest
cat ~/Library/Application\ Support/TomatoJuice/selftest.log
```

Options, useful for attributing a failure to a specific Core Audio call:

| Flag | Effect |
| --- | --- |
| `--mode=muted` | Per-process muted tap (what the app ships). Default. |
| `--mode=unmuted` | Per-process tap, app stays audible. |
| `--mode=global` | System-wide tap. |
| `--mode=idle` | Taps a process that is not playing; no tone. |
| `--mode=dual` | Two players to two devices at once, at different gains. Verifies the headline feature and rules out cross-talk. |
| `--stage=tap` | Stop after tap creation; prints the tap's format. |
| `--stage=agg` | Stop after aggregate creation; prints its channel counts. |
| `--target=<name>` | Route to a device other than the system default. |
| `--ioqueue=serial` | Run the IOProc on a serial queue instead of a realtime thread. |

Two more flags help with the UI rather than the audio:

```sh
open -n build/TomatoJuice.app --args --dump              # what the popover would list
build/TomatoJuice.app/Contents/MacOS/TomatoJuice --preview=/tmp/popover.png
```

`--preview` renders the popover offscreen to a PNG. The menu bar popover cannot be opened
from a script, and the app list once collapsed to zero height inside `MenuBarExtra` with
nothing in the build to catch it.

## Known limits

**Per-tab routing is not possible this way.** Taps are keyed to a PID, and Chrome mixes
every tab into a single `Google Chrome Helper (Audio)` process before the audio reaches
Core Audio, so the OS cannot tell tabs apart. Two workarounds:

- Run the second set of tabs in a separate Chrome instance
  (`open -na "Google Chrome" --args --user-data-dir=/tmp/chrome-alt`). Each instance gets
  its own audio helper process and becomes independently routable.
- Build a companion extension using `chrome.tabCapture` that streams tab audio to the app.

**AirPlay devices come and go.** An AirPlay receiver is a network endpoint, not a
persistent Core Audio device. macOS publishes a HAL device for one only while it holds a
live AirPlay link: selecting the receiver opens that link, and macOS tears it down some
time after you stop using it. So an AirPlay device *can* be present without being the
default output, but it disappears once the link drops, and there is no public API to
enumerate receivers that are not connected. (Bluetooth is different: a connected device
stays enumerated whether or not it is the default.)

Remembered devices cover the gap. Every output device seen is recorded by UID, and absent
ones stay selectable under **Not connected** in each app's device menu. A rule naming an
absent device is kept, the app stays on the system default meanwhile, and the route
attaches by UID the moment the device reappears — no reconfiguration.

**AirPlay also adds roughly two seconds of latency.** Fine for music, visibly out of sync
for video. AirPlay devices are marked in the device menu.

Volume boost above 100% is off by default, under the gear menu. With it on, the slider
range becomes 0–200%, which puts unity gain at the midpoint. Boost multiplies samples in
the IOProc, so it can only add level that is not already there: on loud material it drives
samples past full scale and they hard-clip. The render loop clamps to -1...1 and counts
clipped samples (`clipped` in the self-test output) — without the clamp, out-of-range
floats reach the driver, which is undefined and can wrap instead of clipping.

Some system sounds cannot be tapped.

## Layout

```
Sources/TomatoJuice/
  TomatoJuiceApp.swift          @main, MenuBarExtra, launch/termination
  Core/
    CoreAudioSupport.swift    property helpers, scoped listeners
    AudioOutputDevice.swift   output device enumeration
    AudioProcessCatalog.swift process -> user-facing app identity
    ProcessTap.swift          tap creation
    AggregateDevice.swift     private aggregate device
    RoutedTap.swift           aggregate + realtime IOProc with gain and metering
    RouteController.swift     owns live objects, off the main thread
    RoutingEngine.swift       main-actor state and planning
    Diagnostics.swift         --selftest
  Model/Store.swift           rules, profiles, persistence
  UI/                         menu bar content and per-app rows
```

Settings live in `~/Library/Application Support/TomatoJuice/settings.json`.
