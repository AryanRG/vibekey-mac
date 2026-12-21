# Vibe Key for Mac

Makes the Ulanzi AU05 "Vibe Key" keypad work well with [T3 Code](https://t3.codes) on macOS. It runs inside [Hammerspoon](https://www.hammerspoon.org).

This is an unofficial personal project. It is not affiliated with Ulanzi, T3 Code or Microsoft.

![Battery level drawn on the icon outline, from low to full](docs/images/battery-outline.png)

## What it does

| Key | In T3 Code | In other apps |
| --- | --- | --- |
| Mic | Record into the message box or a Cite comment. Tap to start and stop, or hold to talk. | Shows a reminder |
| × | Delete, discard a recording, or close a dialog. Twice on an empty message box stops the running thread. | Escape |
| ✓ | Return. Twice quickly opens your thread list. | Return |
| Turn the dial | Scroll, or browse the open list | Scroll |
| Press the dial | ⌘N, or select in the open list | ⌘N |
| Press, then turn | Switch apps (off by default) | Switch apps (off by default) |

- **Teams mute guard:** if you are in a call in the Microsoft Teams desktop app, it mutes Teams and confirms the mute before recording. If it cannot confirm, it does not record.
- **Thread list:** open threads, with the ones waiting on you first.
- **Menu bar icon:** shows recording, warnings and the keypad battery. The colored part of the outline is the charge left: red below 10%, orange below 30%, green otherwise.
- **Error log:** problems are saved to `~/Library/Logs/VibeKey` with a screenshot of the T3 window. Nothing is uploaded. Look at the screenshots before sharing them, because they show your chats.

![Icon states: ready, recording, dictation, checking Teams, needs attention, paused, unplugged](docs/images/icon-states.png)

## Requirements

- The AU05 keypad with its USB receiver
- [Hammerspoon](https://www.hammerspoon.org) with its `hs` command line tool, and Accessibility permission
- Xcode Command Line Tools (`xcode-select --install`)
- T3 Code Nightly for Mac (`com.t3tools.t3code`)

It was built and used on one Mac running macOS 27. Other versions are untested.

## Setup

1. **Set the keypad keys** in Ulanzi Studio: mic ⇧⌘D, ✓ Return, × Esc, dial press ⌘N, dial turn scroll. Then quit Studio. The dial direction check expects scrolling to be reversed from the factory setting, so with the factory direction the icon shows a warning.

2. **Set the T3 shortcut.** In `~/.t3/userdata/keybindings.json`, use this rule for dictation:

   ```json
   { "key": "ctrl+cmd+shift+d", "command": "composer.dictation", "when": "!terminalFocus" }
   ```

3. **Load it from Hammerspoon.** Add this to `~/.hammerspoon/init.lua`:

   ```lua
   require("hs.ipc")
   vibeKeyGuard = require("vibekey")
   vibeKeyGuard.start()
   ```

4. **Install:**

   ```sh
   git clone https://github.com/AryanRG/vibekey-mac.git
   cd vibekey-mac
   macos/install.sh
   ```

5. **Optional:** in the menu bar icon's Settings, turn on **Switch Apps from the Dial**. For error screenshots, allow Hammerspoon under System Settings > Privacy & Security > Screen Recording.

Press ⌃⌥K at any time to open the menu, which includes a guide to every key. More shortcuts and behavior details are in the [reference](macos/README.md).

## Known limits

- The mute guard covers the Teams desktop app in English. It does not mute Google Meet, Zoom or Teams in a browser. It automates the Teams window and is not audio isolation, so check your mute state when it matters.
- It finds T3 and Teams buttons by their English labels, and reads T3's local database (read-only) for the thread list. An app update can break either.
- With **Switch Apps from the Dial** on, a single ⌘N waits 0.42 seconds while the receiver is plugged in, including from the Mac keyboard.
- The first ✓ of a double press is a normal Return, so it sends a draft if there is one.
- × and ✓ on the keypad do nothing while a password field is focused.

## Tests

```sh
macos/run-tests.sh
```

The tests run offline inside Hammerspoon. They do not record, click or switch apps.

## Credits

The keypad battery helper adapts code from [OpenVibeKey](https://github.com/palaemonboy/OpenVibeKey) by palaemonboy (MIT). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE)
