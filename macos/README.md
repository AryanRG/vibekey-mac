# Vibe Key reference

Detailed behavior notes. Start with the [main README](../README.md) for setup.

## Everyday controls

- Focus the T3 message field and tap the mic. Wait for recording confirmation before speaking. Tap again to finish or press × to discard.
- Press × to backspace in the T3 composer. Holding repeats if the keypad reports a held key. To stop a running turn, start with an empty composer and tap × twice within 420 ms. After deleting the last character, pause for at least 650 ms before a stop gesture. Repeated deletes cannot turn into a stop.
- Double-press the dial within 420 ms to open the native macOS ⌘Tab switcher. Turn one notch per selection, press to switch or press × to cancel. After six seconds of inactivity the switcher cancels. A single press still sends ⌘N after the double-press window. This delay applies to the keyboard too while the receiver is present.
- Open the menu beside Wi-Fi or press ⌃⌥K. **Keypad Guide** lists what every key does.
- In the thread list the mic key switches to voice search.
- In T3, press ✓ twice within 0.45 s to move the dial from the chat to your threads. Turn to browse, press the dial or ✓ to open, × to go back to scrolling the chat. Typing also closes the list. The first ✓ is still a normal Return, so it sends a draft if there is one. From other apps use ⌃⌥N or the menu.
- Threads waiting on you come first: ones asking for input, then ones with a reply you have not opened. The menu shows the count. It is checked every 20 seconds while T3 is open, and T3's database is read again only when it has changed. Settled and snoozed threads are left out of the list, the count and voice search.
- Pressing the dial once and turning it also opens the app switcher.
- In a Cite box the mic key records into that comment, using T3's own voice shortcut.
- × also closes search fields, dialogs and menus in T3. With no text field focused it needs two taps to stop a thread, and does nothing if more than one running thread is on screen.
- × right after a single dial press cancels that press.
- Outside T3 the mic key only shows a reminder. It used to forward ⇧⌘D, which sends the draft in Apple Mail and declines a call in Teams. The Mac keyboard's own ⇧⌘D is unchanged.

## Menu bar icon

| Icon | Meaning |
| --- | --- |
| Keypad outline | Ready |
| Red waveform | Recording in T3 |
| Purple waveform | macOS Dictation |
| Blue keypad | Checking Teams |
| Orange ! | Thread changed while recording, dial reset, or keypad keys not recognized |
| Faded, with slash | Paused |
| Faded | Receiver unplugged |

When ready, the icon's outline is the keypad battery. The colored part is the charge left: red below 10%, orange below 30%, green otherwise. It shows the last reading, refreshed at most every 5 minutes when you use the mic, × or ✓, because a sleeping keypad cannot be read.

The thread list comes from one read-only query on T3's local database (about 0.1 s). If a T3 update changes that database, it falls back to the slower `t3 thread list` command. Questions raised by T3 workflows are not counted as waiting.

Settings holds three switches, voice search setup, the battery and dial check, and Show Error Log. The T3 terminal, non-T3 and Cite voice modes keep their saved values but no longer have menu entries.

## Error log

Every red Vibe Key message is logged to `~/Library/Logs/VibeKey/errors.jsonl` with a screenshot of the T3 window, the events that led up to it, and the app, Teams, keypad and T3 version state. It also logs problems that show no Vibe Key message: T3 failing to turn a recording into text, a stop that did not work, the thread list or keypad failing to load, and errors in the Vibe Key code.

- Files stay on this Mac. The newest 30 screenshots are kept, for at most 14 days, and the last 300 log lines.
- Only the T3 window is captured, and only when it is in front. Problems in other apps are logged with the app name and no screenshot. None is taken while macOS has a password field focused.
- The same problem within 60 seconds adds a line but no second screenshot.
- Screenshots need Screen Recording permission for Hammerspoon. Without it the log still works and says the screenshot failed.
- It does not record problems inside T3 or other apps that Vibe Key is not involved in.

## Gestures & Controls

| Action | Gesture / Control | Default | Notes |
| --- | --- | --- | --- |
| Open Vibe Key menu | Menu bar icon or **`⌃⌥K`** at pointer | Always on | Status, warnings when there are any, Switch App, Go to Thread, Keypad Guide, Settings and Pause. Go to Thread by Voice appears once speech is set up. `⌃⌥K` works while paused. |
| T3 voice (Composer or Cite) | AU05 Mic / `⌘⇧D` | Guarded ON | Scopes strictly to the clicked mic button or focused pane container (main composer, subagent detail pane composer, or `Comment on selected text` Cite popover), carries that locked scope through Teams mute verification, T3's `Starting…` (`preparing`) phase, monitoring, hold-to-talk, and stop (including `GlobalVoiceInputIndicator` when navigating away). Refuses to guess if multiple composers are open and none is focused; never clicks `Save`/`Send`/`Submit`/`Cancel`/`Approve`. |
| Cite Voice Mode (saved setting) | `Auto` / `On-Device AU05 Only` / `Native T3 Only` | `Auto` | Preserves main composer native raw audio (`Record audio`). In `Auto`, if native Cite voice fails and the speech helper is set up, falls back to dedicated-AU05 on-device transcription (`VibeKeySpeech.app`) inserting strictly into the same focused Cite `AXTextArea` via `AXSelectedText`/`AXValue` (zero clipboard, zero `keyStrokes`, never sends/saves). |
| Hold-to-talk / Tap-to-toggle | `⌘⇧D` release timing | `Auto` | Short tap (`< 0.45s`) toggles recording on/off. Release after `>= 0.45s` ends recording (or finalizes active AU05 Cite capture via `SIGUSR1`) when real key-down/up events occur. Toggle `Tap-to-Toggle Only` in the menu bar if preferred. |
| Guard T3 mouse mic clicks | Click `Record audio` / `Start voice input` | ON (when Teams running) | Fast-exits unless T3 is frontmost AND Teams is running. Passes `Save`/`Send`/`Cancel`/text/links through untouched. Live-toggleable. |
| T3 terminal `⌘⇧D` | `⌘⇧D` in T3 terminal | Pass through (`splitVertical`) | Replays tagged `⌘⇧D` once so terminal splitting works. Opt-in `Guarded voice` available in menu bar. |
| Non-T3 guarded dictation | `⌃⌥D` (or opt-in Non-T3 `⌘⇧D`) | `⌃⌥D` ON; `⌘⇧D` Pass through | Runs Teams mute guard before invoking `Edit -> Start Dictation` in non-T3 apps. Reports honestly if unavailable. |
| Threads | ✓ twice in T3, `⌃⌥N` or menu bar | Closed | Lists open threads, waiting ones first. Opening re-checks the thread and never sends or approves anything. If its status changed since you opened the list, press again to confirm. `Tab` shows only the ones waiting on you. |
| Voice Target Thread | `⌃⌥V`, or the mic key in the thread list | On demand | Re-verifies Teams mute before EVERY speech attempt (`open`, `[R]` retry, post-`[A]` authorize, and immediately post-`check` before listen). Uses ONLY dedicated AU05 USB input (`model=AU05:FFF1:00DD`) with strictly on-device `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`) via `VibeKeySpeech.app`. While it listens, Teams is checked about three times a second: the mute button if you are in a call, otherwise that no other app is using a mic. The Teams windows are searched again when one opens, closes or is renamed, and every 2 seconds. Does NOT fire background macOS Dictation (`[D]` removed). Offers explicit user-only `[A]` authorization and isolated in-HUD manual filter fallback. Preview + explicit `Enter` required for single match; ambiguous names show disambiguation without guessing; `Esc` cancels with `0.18s` residual `keyUp` suppression. |
| Running-App Switcher | `⌃⌥A`, menu bar, or opt-in keypad chord | `⌃⌥A` always; keypad gesture opt-in | The Dock draws the switcher and owns app ordering. Release the dial after the second tap. Dial/`↑↓` highlight only; dial press (`⌘N`) or `Enter` activates confirmed running app (never launches closed apps); `Esc` or `6s` timeout cancels cleanly. Blocked during recording or pending Teams mute checks. Opt-in keypad modes (`hold_chord` / `momentary_chord`) require confirmed receiver presence (`present == true`), use a `0.42s` double-press window, and drop deferred `⌘N` replay if focus changes, voice becomes busy, or another modal opens. |

## AU05 Read-Only Battery & Wheel Direction Check

`vk-status query` is strictly **read-only** (zero HID writes, zero heartbeat, zero background polling). When run on demand (from the menu's **Check Battery and Dial** or cooldown-gated post-keypad-activity), if the keypad is awake it reads battery/firmware plus bounded read-only `GET 06 50` slot 4 and slot 5 assignments:

- **Expected**: `slot4 = ["Scroll5"]`, `slot5 = ["Scroll6"]`
- **Mismatch surfaced on demand**: if slots revert to factory scroll (`Scroll6`/`Scroll5`), clear to empty, or bind elsewhere, the menu shows `⚠ Dial direction was reset` and the icon turns orange. Vibe Key never auto-writes to hardware, never sends heartbeats, and never touches macOS Natural Scrolling.

## Menu Bar Access on macOS 27

Vibe Key uses a single native `hs.menubar` item (`autosaveName = "VibeKey"`, compact AU05 silhouette glyph) and **no floating chip**.

- Press **`⌃⌥K`** anywhere to pop up the same menu at the mouse pointer (works even when the guard is paused).
- Read-only visibility diagnostics (in Settings > Show Error Log, `status.txt`, and `vibeKeyGuard.selfCheck().menubarVisibility`) verify frame geometry, notch occlusion, and Hammerspoon's own `AXExtrasMenuBar` without polling or altering other apps or macOS global settings. If macOS hides Hammerspoon's status items, allow Hammerspoon in **System Settings > Menu Bar**.

## Setup Steps for Dedicated AU05 On-Device Speech

`VibeKeySpeech.app` is installed locally at `~/.hammerspoon/vibekey/bin/VibeKeySpeech.app` (`CFBundleIdentifier: local.vibekey.speech`, `LSUIElement: true`, signed ad-hoc with stable identifier `local.vibekey.speech`, containing `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription`).

1. Ensure the AU05 USB receiver/keypad audio device is connected (`AU05`, `AU05:FFF1:00DD`). System default input does **not** need to be changed: `vk-speech` binds strictly to `engine.inputNode.audioUnit` using `kAudioOutputUnitProperty_CurrentDevice` and refuses to fall back to the built-in mic.
2. Use Settings → Show Error Log and open `status.txt` to check **Speech**. The helper may need microphone and speech permissions.
3. Click **Set Up Voice Search…** (or press `[A]` inside the Voice Target HUD when the manual filter is empty) to grant Speech Recognition permission explicitly.
4. For the Cite popover, the default mode is **Auto** (tries native T3 Cite voice, then falls back to guarded AU05 on-device insertion); it has no menu entry. Main composer always stays on native T3 raw audio (`Record audio`).
5. Review **System Settings > Privacy & Security > Microphone / Speech Recognition** if a permission was previously denied (`permission_denied`).

## AU05 key mapping

Hammerspoon uses macOS `hidutil` on the AU05 USB receiver only. It maps the incoming D to F16, Escape to F17 and Return to F18. This prevents a mic press from entering text and lets × work separately from keyboard Escape. T3 still receives its own guarded voice shortcut. The Mac keyboard is unaffected. While the mapping is active, F16, F17 and F18 from any physical keyboard act as keypad keys. Presses sent by software, such as a keep-awake tool, pass through untouched. While macOS has a password field focused, × and ✓ do nothing.

The mapping is reapplied on receiver connection and Mac wake. The controller leaves conflicting maps alone. Check `vibeKeyGuard.selfCheck().receiverKeys` for `mapped` before relying on ×. If the controller or mapping is unavailable, the keypad may revert to its normal Escape behavior. Stopping the controller, or quitting Hammerspoon normally, removes its own mapping. After a crash the mapping stays until the receiver is unplugged. Unplugging the receiver also clears the session mapping.

## T3 shortcut

`~/.t3/userdata/keybindings.json` needs one `composer.dictation` rule with `key` set to `ctrl+cmd+shift+d` and `when` set to `!terminalFocus`. Hammerspoon checks Teams and the focused pane before forwarding the AU05 shortcut to this T3 command. Keep the keypad on ⇧⌘D. Leave the terminal split shortcut alone. The separate speech helper is optional for raw T3 recordings.

## Verification

- **Offline suite** (no recordings, clicks or app switches): `macos/run-tests.sh`
- **Install / targeted reload** (never runs `hs.reload()`): `macos/install.sh`
- **Read-only live checks**:
  - `hs -c 'print(hs.json.encode(vibeKeyGuard.selfCheck()))'`
  - `~/.hammerspoon/vibekey/bin/vk-status presence`
  - `~/.hammerspoon/vibekey/bin/vk-status query --timeout-ms 450`
  - `~/.hammerspoon/vibekey/bin/VibeKeySpeech.app/Contents/MacOS/vk-speech check`
  - `codesign -dv --verbose=2 ~/.hammerspoon/vibekey/bin/VibeKeySpeech.app`
- **Physical solo check** (only when you choose to test live audio): join a solo desktop Teams meeting, test muted then unmuted in an empty T3 draft and in a Cite comment popover, confirm green cue before speaking, confirm Teams stays muted after stopping, and discard unsent drafts.

## Known Limitations & Hardware Gaps

- **Physical AU05 tests still open**: physical hold-to-talk timing (`holdVerifiedOnHardware` stays `false` until a `>= 0.45s` release actually stops a session), and solo desktop Teams meeting end-to-end audio checks remain for physical confirmation.
- **Speech and microphone permissions**: the speech helper reports that it needs permission until you run **Set Up Voice Search…** from Settings once.
- **Native T3 Cite error cause**: VibeKey observes Cite's AX error/unavailable states neutrally and offers guarded AU05 on-device fallback without assuming a single internal T3 root cause.
- **Device distinction**: AU05 sends ordinary HID keyboard/scroll events (`⌘⇧D`, `⌘N`, wheel), so keypad App Switcher modes stay opt-in (`off` by default) because ordinary keyboard `⌘N` cannot be distinguished from the dial press when the receiver is plugged in.
- **Conferencing scope**: Teams guard covers the English macOS Teams desktop app (`com.microsoft.teams2`) only. This is UI automation, not audio isolation.

## File Paths

- Source: `macos/`
- Installed: `~/.hammerspoon/vibekey.lua` and `~/.hammerspoon/vibekey/`
- Error log: `~/Library/Logs/VibeKey/`

## Uninstall

1. Stop it: `hs -c 'if vibeKeyGuard then vibeKeyGuard.stop() end'`
2. Remove the Vibe Key lines from `~/.hammerspoon/init.lua`.
3. Remove `~/.hammerspoon/vibekey.lua` and `~/.hammerspoon/vibekey/`.
4. In `~/.t3/userdata/keybindings.json`, set the `composer.dictation` rule back to `"key": "mod+shift+d"`.
