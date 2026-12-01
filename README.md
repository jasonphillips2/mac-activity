# Mac Activity

A small floating macOS dashboard that shows what is slowing your Mac down, in priority order, and lets you quit the offenders. It tracks Wi-Fi, CPU, memory and disk writes.

It has two parts:

- `src/mac-activity.py`: a Python collector that reads system stats (libproc, Mach, IOKit) and streams JSON samples. It also runs on its own as a curses dashboard in the terminal.
- `src/MacActivity.swift`: the AppKit window that launches the collector and displays the results.

## Install

1. Download `MacActivity-3.0.dmg` from the [Releases](../../releases) page.
2. Open it and drag **Mac Activity** to **Applications**.
3. The app is not notarized, so the first launch needs one extra step: right-click the app, choose **Open**, then confirm. If macOS still blocks it, run `xattr -dr com.apple.quarantine "/Applications/Mac Activity.app"`.

## Requirements

- macOS 12 or later, Apple silicon or Intel (the app is a universal binary)
- Python 3. Mac Activity uses Homebrew Python if present, otherwise the Python 3 that ships with the Xcode command line tools. If you have neither, run `xcode-select --install` once. The collector uses only the Python standard library and works on the 3.9 that Apple ships.

## What it reads

Everything is read locally. Mac Activity makes no network connections and sends nothing anywhere. It uses `libproc`, Mach host statistics, `sysctl`, IOKit, and the system tools `top`, `nettop`, `netstat` and `route`.

## Build from source

```
./build.sh              # builds build/Mac Activity.app (universal)
./build.sh --dmg        # also builds build/MacActivity-3.0.dmg
./build.sh --install    # also copies it to /Applications and opens it
./run-terminal.sh       # terminal version, no build needed
```

Building needs the Xcode command line tools (`xcode-select --install`). Force Quit on protected system processes asks for your password through macOS.

## Open for use

This project is open source under the MIT license. You can use, copy, modify and redistribute it, including commercially, as long as the license notice stays with it. It comes with no warranty. Issues and pull requests are welcome.

## License

MIT, see [LICENSE](LICENSE).
