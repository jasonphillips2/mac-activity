# Mac Activity

A small floating macOS dashboard that shows what is slowing your Mac down, in priority order, and lets you quit the offenders. It tracks Wi-Fi, CPU, memory and disk writes.

It has two parts:

- `src/mac-activity.py`: a Python collector that reads system stats (libproc, Mach, IOKit) and streams JSON samples. It also runs on its own as a curses dashboard in the terminal.
- `src/MacActivity.swift`: the AppKit window that launches the collector and displays the results.

## Changes in 3.2

- **Much lighter**: fixes a leak that let the window grow by about 1.8 GB a day of use. It now stays around 35 MB however long it runs.
- **Less CPU**: total CPU use is down by more than half. `top` runs every 10 seconds instead of every 3, network counters are read directly instead of running `netstat`, and one long-running `ping` replaces a new one every few seconds.
- **Idles when hidden**: while the window is covered, minimized or on another Space, readings slow to every 10 seconds and nothing is redrawn. Memory history keeps recording.
- Mac Activity no longer offers to quit itself.

## Features added in 3.1

- **Quit and Restart**: the quit dialog can now quit an app the normal way and reopen it, which clears memory it has built up. Apps with unsaved work ask to save first and are left alone if you do not.
- **Memory history**: click an app, then Memory History, to see its memory over 1 hour, 24 hours, 7, 30, 90 days or a year. The Memory History button on the main page shows the whole Mac.
- **Restart Memory-Hungry Apps**: finds apps whose memory has climbed over the last day (or large apps open for days) and restarts the ones you tick, all at once. Terminals and Finder are never offered.
- **Uptime strip**: shows when the Mac last fully restarted and when WindowServer (the screen session) started.

History is stored only on your Mac, in `~/Library/Application Support/Mac Activity/history.sqlite`.

## Install

1. Download `MacActivity-3.2.dmg` from the [Releases](../../releases) page.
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
./build.sh --dmg        # also builds build/MacActivity-3.2.dmg
./build.sh --install    # also copies it to /Applications and opens it
./run-terminal.sh       # terminal version, no build needed
```

Building needs the Xcode command line tools (`xcode-select --install`). Force Quit on protected system processes asks for your password through macOS.

## Open for use

This project is open source under the MIT license. You can use, copy, modify and redistribute it, including commercially, as long as the license notice stays with it. It comes with no warranty. Issues and pull requests are welcome.

## License

MIT, see [LICENSE](LICENSE).
