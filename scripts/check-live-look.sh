#!/bin/bash
# Before using Live: does the orb and the typed answers look and behave as designed on this Mac? Run from Terminal:
#   ./scripts/check-live-look.sh            builds Murmur, then checks it
#   ./scripts/check-live-look.sh --no-build checks the build that's there
# 1. The logic (no permissions): typing speed, reading time, where a box goes, "okay", what the orb shows.
# 2. The real thing, inside Murmur (no microphone, no model, nothing clicked or typed): a running Murmur is quit, the
#    build opens with -debugLiveLook and, for about 30 seconds, plays the orb through each moment of a session (waiting,
#    you talking, thinking, working), types two answers on screen (one beside a line on the left, one under the orb),
#    closes them as "okay" would, lets a third hide by itself, checks each step, writes the result and quits.
#    Watch the top of your screen while it runs.
set -uo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; fi
APP="build.noindex/Murmur.app"
OUT="/tmp/murmur-check-live-look.txt"

echo "1/2  The logic (unit tests)…"
if swift test --filter "LiveAnswerLayoutTests" > /tmp/murmur-check-live-look-tests.log 2>&1; then
  echo "     ✅ timing, placement, \"okay\" and the orb's moments"
else
  grep -E "✘|error:" /tmp/murmur-check-live-look-tests.log | head -20
  echo "     ❌ unit tests failed (full log: /tmp/murmur-check-live-look-tests.log)"; exit 1
fi

if [[ "${1:-}" != "--no-build" ]]; then
  echo "     Building Murmur…"
  ./build.sh > /tmp/murmur-check-live-look-build.log 2>&1 || { tail -20 /tmp/murmur-check-live-look-build.log; echo "❌ build failed"; exit 1; }
fi
[[ -d "$APP" ]] || { echo "❌ $APP isn't there: run ./build.sh first"; exit 1; }

echo "2/2  The real thing, inside Murmur: watch the top of your screen (about 30 s)…"
if pgrep -f "Murmur.app/Contents/MacOS/Murmur" > /dev/null; then
  echo "     Quitting the running Murmur for the check"
  osascript -e 'tell application id "com.copico.Murmur" to quit' > /dev/null 2>&1
  for _ in $(seq 1 50); do pgrep -f "Murmur.app/Contents/MacOS/Murmur" > /dev/null || break; sleep 0.2; done
fi
rm -f "$OUT"
open -n "$APP" --args -debugLiveLook "$OUT"
for _ in $(seq 1 90); do [[ -s "$OUT" ]] && break; sleep 1; done
sleep 1
if [[ ! -s "$OUT" ]]; then
  echo "     ❌ Murmur didn't write $OUT within 90 seconds"
  exit 1
fi
sed 's/^/     /' "$OUT"
echo
if grep -q "RESULT: PASS" "$OUT"; then
  echo "✅ Live look: the orb and the typed answers work on this Mac. Open Murmur again: open $APP"
  exit 0
fi
echo "❌ Live look: see above. Send me these lines."
exit 1
