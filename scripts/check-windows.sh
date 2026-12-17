#!/bin/bash
# Before launching Murmur: can it open and tile windows on this Mac, by what you'd say? Run from Terminal:
#   ./scripts/check-windows.sh            builds Murmur, then checks it
#   ./scripts/check-windows.sh --no-build checks the build that's there
# 1. The logic (no permissions): the sentences reach the tool, the grid is right.
# 2. The real thing, inside Murmur with its own Accessibility and Automation permissions (Terminal needs none): a
#    running Murmur is quit, the build opens with -debugWindows, says "open 4 tabs on the same screen in chrome" and
#    "open two finder windows side by side", reads back where every window is, writes the result and quits.
#    It opens and moves real Chrome and Finder windows. The first time, Murmur may ask to control Chrome and Finder.
set -uo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; fi
APP="build.noindex/Murmur.app"
OUT="/tmp/murmur-check-windows.txt"
SAY="open 4 tabs on the same screen in chrome;open 4 new chrome windows;open four new chrome windows in the same view;now in the first windows open youtube;and in the second video window open instagram;in the final window that is the fourth window open grow.com;open two finder windows side by side"

echo "1/2  The logic (unit tests)…"
if swift test --filter "WindowLayoutTests" > /tmp/murmur-check-windows-tests.log 2>&1; then
  echo "     ✅ the sentences reach arrange_windows, and the grid is right"
else
  grep -E "✘|Expectation failed|error:" /tmp/murmur-check-windows-tests.log | head -20
  echo "     ❌ unit tests failed (full log: /tmp/murmur-check-windows-tests.log)"; exit 1
fi

if [[ "${1:-}" != "--no-build" ]]; then
  echo "     Building Murmur…"
  ./build.sh > /tmp/murmur-check-windows-build.log 2>&1 || { tail -20 /tmp/murmur-check-windows-build.log; echo "❌ build failed"; exit 1; }
fi
[[ -d "$APP" ]] || { echo "❌ $APP isn't there: run ./build.sh first"; exit 1; }

echo "2/2  The real thing, inside Murmur…"
if pgrep -f "Murmur.app/Contents/MacOS/Murmur" > /dev/null; then
  echo "     Quitting the running Murmur for the check"
  osascript -e 'tell application id "com.copico.Murmur" to quit' > /dev/null 2>&1
  for _ in $(seq 1 50); do pgrep -f "Murmur.app/Contents/MacOS/Murmur" > /dev/null || break; sleep 0.2; done
fi
rm -f "$OUT"
open -n "$APP" --args -debugWindows "$SAY" -debugWindowsOut "$OUT"
for _ in $(seq 1 120); do [[ -s "$OUT" ]] && break; sleep 1; done
sleep 1
if [[ ! -s "$OUT" ]]; then
  echo "     ❌ Murmur didn't write $OUT within 2 minutes (it may be waiting on a permission prompt: answer it, then run again)"
  exit 1
fi
sed 's/^/     /' "$OUT"
echo
if grep -q "RESULT: PASS" "$OUT"; then
  echo "✅ Windows: Murmur can open and tile windows on this Mac. Open Murmur again: open $APP"
  exit 0
fi
echo "❌ Windows: see above. Send me these lines."
exit 1
