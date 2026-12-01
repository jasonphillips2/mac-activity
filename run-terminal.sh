#!/bin/zsh
# Runs the terminal (curses) dashboard without building the app.
exec python3 "${0:A:h}/src/mac-activity.py" "$@"
