#!/bin/bash
# Tests real screen capture, mouse, keyboard and full screen in a practice window.
# Needs Screen Recording and Accessibility permission for Desktop Assistant. Don't touch the mouse while it runs.
# With --watch-only it tests just the live screen view and sends no mouse or keyboard input.
cd "$(dirname "$0")/.."
app="build/Desktop Assistant.app"
[[ -d "$app" ]] || { echo "Run scripts/build.sh first."; exit 1; }
output="$(mktemp)"
trap 'rm -f "$output"' EXIT
# Launched with `open`, so macOS checks the app's own permissions rather than the terminal's.
open -n -W --stdout "$output" --stderr "$output" "$app" --args --check "$@"
cat "$output"
grep -q "^RESULT: passed" "$output"
