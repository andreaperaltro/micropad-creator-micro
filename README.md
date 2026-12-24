# MicroPad

**A new brain for the Work Louder Creator Micro: custom QMK firmware + a native macOS app that makes the pad follow whatever app you're using.**

The Creator Micro ships with four layers that you switch by hand, so you always have to remember which one is active. MicroPad flips that around. The pad becomes a simple input/output device, and a small menu bar app on your Mac decides what every key does based on the app in front. Switch from Photoshop to Figma and the pad follows by itself: new commands, new colors.

> Unofficial community project. Not affiliated with or endorsed by Work Louder.

<p align="center">
  <img src="docs/creator-micro.jpg" alt="The Creator Micro running MicroPad: keys lit in per-profile colors and the edge LEDs glowing" width="420">
</p>

<p align="center">
  <img src="docs/editor.png" alt="The MicroPad editor: profiles on the left, the pad in the middle, the selected key's action on the right" width="800">
  <br><sub>The editor (shown with an Italian macOS, so key names are in Italian).</sub>
</p>

---

## Features

- **Per-app profiles, switched automatically.** Ready-made profiles for Claude, ChatGPT, Photoshop, Illustrator, Figma and Chrome, plus a Base profile for every other app. Add as many profiles as you want; you're not limited to 4 layers.
- **Per-key RGB colors.** Each profile has its own color, and any key can override it, so you can tell at a glance which profile is active.
- **Visual editor.** The pad is drawn on screen. Click a key, or just press it on the real pad, then pick a command. Changes show up on the pad instantly, with no reflashing.
- **Searchable shortcut library.** For each app you get a curated list (tools, layers, chat commands…) plus every shortcut the app declares in its own menus, read live via Accessibility.
- **Custom actions.** A key can send any shortcut (the recorder captures even global hotkeys like `⇧⌘D`), type text or prompts, open a URL or an app, press a menu item, scroll or zoom, or control media and volume. Keys stay held while you hold the pad key, so things like Space for the Photoshop hand tool work.
- **Key map overlay.** Hold the bottom-right key to show a translucent map of the current app's keys and encoders on screen; tap it to keep the map open until the next tap. It never steals focus, and pressed keys light up in the map. It can be turned off in the menu.
- **All-apps keys.** Mark any key, or an encoder's rotation, as "All apps" and its command works in every profile, so you set things like volume or app switching once. All-apps keys are drawn in their own color (with a globe) in the editor and key map; optionally on the pad LEDs too. Turning it off brings back each profile's own command.
- **Two encoders.** Separate actions for left/right rotation and click, per profile (brush size, zoom, undo/redo, tab switching…).
- **Notifications on the edge LEDs.** The underglow flashes in the profile color when:
  - **Claude or ChatGPT finishes a reply.** The app finds the "Stop" button next to the chat input (English or Italian UI) and flashes as soon as the finished reply shows its own actions (Retry, Read aloud), or after about 7 seconds without the button. It keeps a close eye on the app for 20 seconds after you switch away, so a question sent just before switching is still caught. If the chat app's own notifications are on, their banners count too.
    Claude and ChatGPT pause when their window isn't visible (for example on another desktop), so the end of a reply shows up only when you go back. Turn on *Keep Claude / ChatGPT running in the background* in the menu to have MicroPad reopen the app with Chromium's options against that (`--disable-backgrounding-occluded-windows --disable-renderer-backgrounding`) each time it starts.
  - **Gmail gets new mail.** Best: *Set up Gmail alerts…* in the menu connects to Gmail over IMAP with an app password (kept in the macOS Keychain) and keeps one connection open, so new mail shows up within seconds (Primary only or the whole inbox), without marking anything as read; the alert clears itself when the mail is read anywhere. Without it, the app falls back to the unread count in the Chrome tab title.
  - **Any app sends a notification.** MicroPad reads Notification Center's own list of delivered notifications (read-only; needs Full Disk Access), so it also works with Do Not Disturb or a Focus on. Notifications from Claude or ChatGPT count as "reply ready"; for other apps, keyword rules (which can be just the app name, e.g. "WhatsApp") pick the color. Without Full Disk Access it falls back to reading banners on screen, which macOS 27 no longer allows.
  - **Anything else triggers it** through the `micropad://` URL scheme, for example Claude Code hooks, scripts or Shortcuts.

  Alerts that need reading (mail, chat replies, permission requests) blink the whole edge three times. After that the **top half of the edge** keeps the alert's color while the **bottom half follows the app in use**; with two alerts the top-left shows one and the top-right the other, and with more they take turns. The three small indicator LEDs stay on while anything is waiting, and the key map (bottom-right key) lists what is waiting. An alert is read when you open its Gmail tab, the unread count drops, you open the app it came from, or you press any key (this last one can be turned off in the menu, which also has *Dismiss alerts*). Which edge LEDs count as "top" is set once with *Set up edge LEDs…* in the menu.
- **LED controls.** Turn key LEDs and edge LEDs on or off. With edge LEDs off, alerts still flash.
- **Dark while the Mac sleeps, lamp on demand.** When the Mac or its display goes to sleep, every LED on the pad turns off. Meanwhile the pad is a small lamp: any key switches it on or off, the right knob changes the color (white, then around the color wheel), the left knob the brightness. Clicking the right knob switches to party mode: every key and the edge drift through the colors, and the right knob sets the speed. Nothing is sent to the Mac, so it keeps sleeping, even with the lid closed (the firmware keeps the lamp running while USB is suspended and does not send a wake-up signal). Lights go back to normal when the Mac wakes.
- **Safe fallback.** If the app isn't running, after 3 seconds the pad goes back to being a normal keyboard with generic Mac shortcuts.

## How it works

```
 ┌────────────────────┐   Raw HID (32-byte reports)   ┌──────────────────────────┐
 │  Creator Micro     │  ── key 7 down / enc 1 cw ──▶ │  MicroPad.app (menu bar) │
 │  QMK "micropad"    │                               │  · which app is in front?│
 │  keymap            │  ◀── colors / underglow ───── │  · profile → action      │
 └────────────────────┘                               │  · CGEvent / AX actions  │
                                                      └──────────────────────────┘
```

- **Firmware** (`firmware/micropad`): a QMK keymap for `work_louder/micro`. While the app is connected (heartbeat every second), keys and encoders send raw events over QMK's Raw HID channel (usage page `0xFF60`) instead of keycodes, and LEDs show whatever colors the app sends. If the heartbeat stops for 3 s, the regular keymap takes over.
- **App** (`app/`): a Swift Package (AppKit + SwiftUI, macOS 13+). It runs in the menu bar, starts at login, wakes up when the pad is plugged in, and maps events to actions for the frontmost app.

### Raw HID protocol

| Direction | Byte 0 | Payload |
|---|---|---|
| Pad → Mac | `0x01` key | `[1]` index 0–15 (row×4+col), `[2]` 1 = down / 0 = up |
| Pad → Mac | `0x02` encoder | `[1]` encoder 0–1, `[2]` 1 = clockwise / 0 = counter-clockwise |
| Pad → Mac | `0x03` hello | `[1]` protocol version |
| Mac → Pad | `0x10` ping | heartbeat; the pad answers with hello |
| Mac → Pad | `0x11` release | the app is quitting, so return to standalone mode now |
| Mac → Pad | `0x12` sleep | the Mac is going to sleep: all LEDs off, keys and knobs drive a local lamp |
| Mac → Pad | `0x13` wake | the Mac woke up: LEDs back on |
| Mac → Pad | `0x20` key colors | `[1]` first index, `[2]` count (≤ 9), then r,g,b per key |
| Mac → Pad | `0x21` fill | r,g,b for all keys |
| Mac → Pad | `0x22` flash | r,g,b, times (0 = until a key is pressed), phase length in 10 ms |
| Mac → Pad | `0x23` brightness | 0–150 |
| Mac → Pad | `0x24` indicators | bitmask for the 3 small LEDs |
| Mac → Pad | `0x25` underglow | r,g,b |
| Mac → Pad | `0x26` edge LEDs | start, count, then r,g,b per edge LED |

## Requirements

- A Work Louder **Creator Micro** (the atmega32u4 version supported by QMK as `work_louder/micro`)
- macOS 13 Ventura or later
- [Homebrew](https://brew.sh), used to install QMK
- Apple Command Line Tools (`xcode-select --install`). Full Xcode is not needed.

## Installation

The installers are double-clickable `.command` scripts. Each one also writes a log file next to itself.

### 1. Flash the firmware

```bash
./install-firmware.command
```

The script:
1. Installs QMK via Homebrew. Recent Homebrew versions require trusting the `qmk/qmk`, `osx-cross/avr` and `osx-cross/arm` taps, and the script does this for you.
2. Falls back to a Python venv in `~/.micropad-qmk` if Homebrew's `qmk` binary is broken.
3. Runs `qmk setup` and copies the keymap into `~/qmk_firmware`.
4. Compiles and flashes.

When it asks, put the pad in bootloader mode: **unplug it, hold the top-left encoder, plug it back in.** Or press the reset button on the back of the PCB.

There's also a prebuilt `firmware/prebuilt/work_louder_micro_micropad.hex`. You can flash it with [QMK Toolbox](https://github.com/qmk/qmk_toolbox) (bootloader: `atmel-dfu`).

### 2. Build and install the app

```bash
./install-app.command
```

It builds with `swift build -c release` (build files go to `~/Library/Caches`, not the repo), creates `/Applications/MicroPad.app`, signs it and launches it. Your configuration is backed up first.

On first launch, grant **Accessibility** permission (System Settings → Privacy & Security → Accessibility; on macOS 27 the list is the one for apps that can bypass system and app protections, and the menu item *Grant Accessibility permission…* opens Privacy & Security with a reminder). MicroPad needs it to send shortcuts and read app menus. macOS ties permissions to the signature, so the installer creates a self-signed certificate once, in your login keychain, and signs every build with it: updates keep the same signature and shouldn't need the permissions again. If the certificate can't be used it falls back to ad-hoc signing, and then every update asks again.

### 3. (Optional) Claude Code integration

```bash
./connect-claude-code.command
```

This adds hooks to `~/.claude/settings.json`. The pad flashes orange when Claude Code finishes, and yellow when it needs your permission.

## Usage

- **Menu bar icon:** a filled grid means the pad is connected. The menu shows the active profile and has the LED toggles, *Test flash* and *Launch at login*.
- **Editor** (*Open editor…*): profiles on the left, the pad in the middle, the selected key on the right.
  - **Choose shortcut…** opens the searchable library for the profile's apps and for macOS.
  - **More** records a shortcut by hand, types text, opens a link or app, or sets up scroll/zoom.
  - **Encoders** (the top corners) have click, left and right actions.
  - **Profile apps:** add them from running apps or from `/Applications`.
- **Alerts** (bell icon): keyword rules for notification banners and tab titles. The window lists the latest banners the app has seen, so you can copy the exact words.

### Flash from anywhere

```bash
open -g "micropad://flash?color=d97757&times=0&speed=350&title=Build%20done"   # blink, then wait on the top edge (listed in the key map)
open -g "micropad://flash?color=10a37f&times=3"              # three blinks
open -g "micropad://stop"
```

## Configuration files

- `~/Library/Application Support/MicroPad/profiles.json`: profiles, keys, encoders, colors
- `~/Library/Application Support/MicroPad/alerts.json`: notification rules
- `~/Library/Application Support/MicroPad/globals.json`: which keys and encoders are set to All apps
- `~/Library/Logs/MicroPad/micropad.log`: diagnostic log of key presses, actions, reply detection and alerts (about 1 MB, plus the previous one). Mail subjects, notification texts and titles are left out unless you turn on *Detailed log* in the menu
- `~/Library/Application Support/MicroPad/Backups/`: dated copies of the files above, made at launch and before a reset. A file that can't be read is set aside and the newest good copy is used

`profiles.json` and `alerts.json` are plain JSON. Updating the app never overwrites them, and newer versions read files written by older ones.

## Project structure

```
firmware/micropad/       QMK keymap (keymap.c, config.h, rules.mk)
firmware/prebuilt/       ready-to-flash .hex
app/Package.swift        Swift Package
app/Info.plist           bundle info (menu bar app, micropad:// URL scheme)
app/Sources/MicroPad/
  PadDevice.swift        IOKit Raw HID connection + protocol
  AppController.swift    profiles ↔ frontmost app, actions, alerts, LEDs
  KeySender.swift        CGEvent shortcuts, typing, scroll, media keys
  AppMenus.swift         reads / presses app menu items via Accessibility
  Watchers.swift         reply watcher, notification banners, Chrome tab titles
  Log.swift              diagnostic log
  Library.swift          curated shortcut lists per app
  Defaults.swift         default profiles
  Model.swift            data model (profiles, actions, alert rules, pad layout)
  SafeStore.swift        JSON files with backups and recovery
  MailWatcher.swift      Gmail unread mail; IMAPConnection.swift is the small IMAP client
  KeepAwake.swift        keeps Claude and ChatGPT running when not visible
  NotificationDB.swift   notifications delivered to any app
  ProfileStore.swift     JSON persistence (profiles, alerts, all-apps keys)
  EditorView.swift       SwiftUI editor
  AppDelegate.swift      menu bar item, URL handling, windows
  Overlay.swift          key map overlay panel
```

## Known limitations

- **Keyboard layouts:** curated shortcuts use physical key positions, so a few (like `[` `]` for brush size in Photoshop) can differ on non-US layouts. Re-record them in the editor, or pick the command from the app's own shortcut list.
- **Reply detection:** it relies on the label of the Stop button (for example "Stop response" or "Interrompi la risposta"). If an app changes it, turn on *Detailed log* in the menu and check the diagnostic log, which then records the buttons it sees, and add the new label to `stopWords` in `Watchers.swift`.
- **Pressed-key highlight:** in the current firmware a pressed key briefly lights white, even with key LEDs turned off.
- **Firmware size:** it uses about 98 % of the atmega32u4's flash. `config.h` lists RGB animations you can disable if you need room.
- **Firmware variants:** only the QMK-supported atmega32u4 Creator Micro is targeted.

## Credits

- [QMK Firmware](https://qmk.fm) and the `work_louder/micro` keyboard definition by Drashna Jael're
- [Work Louder](https://worklouder.cc) for the Creator Micro hardware

## License

GPL-2.0, the same license as QMK. See [LICENSE](LICENSE).
