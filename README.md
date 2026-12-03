# LidAwake

A small macOS menu bar app that keeps the Mac (and its network) running with the lid closed, so remote sessions keep working.

- **Stay awake with the lid closed**: toggles `pmset -a disablesleep` and holds sleep and network assertions.
- **Auto mode**: stays awake only while an app you chose is running, and goes back to normal sleep 2 minutes after the last one exits.
- **App picker**: a window where you can search your installed apps (or type a command-line process name, such as `claude` or `codex`) and choose which ones keep the Mac awake.
- **Battery guard**: turns itself off below 15% battery.
- **Open at login**, and quitting always restores normal sleep.

![LidAwake window](screenshot.png)

## Build

Needs macOS 13+ and the Xcode command-line tools.

```sh
./build.sh
open LidAwake.app
```

`swift icon.swift` regenerates `Resources/AppIcon.icns`.

Auto mode needs to switch the setting without a password prompt. The app offers to install a sudoers rule (`/etc/sudoers.d/lidawake`) that allows only `pmset -a disablesleep 0` and `1` for your user.
