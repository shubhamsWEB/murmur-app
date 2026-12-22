#!/bin/bash
# Murmur's Live test, in the real app: each line of a tasks file said in Live mode, one after another, as if spoken
# (the orb, the task ledger, the model Live uses, Murmur's agent on the screen, split tasks), with Murmur's log shown
# as it runs. Leave the Mac alone meanwhile: it clicks and types, and a click or key of yours stops the task it's on.
#   scripts/live-test.sh                          the lines in scripts/live-tasks.txt
#   scripts/live-test.sh "first" "then this"      your own, in order
# Results: murmur-logs/live-test.log (the run) and the tasks file's .results.txt (each answer and time).
set -uo pipefail
cd "$(dirname "$0")/.."
app="$PWD/build.noindex/Murmur.app"
[[ -d "$app" ]] || { echo "Build Murmur first: ./build.sh"; exit 1; }
LOGS="${MURMUR_LOGS:-$HOME/IdeaProjects/murmur-logs}"
mkdir -p "$LOGS"
if [ $# -gt 0 ]; then
    file="$LOGS/live-test-tasks.txt"
    printf '%s\n' "$@" > "$file"
else
    file="$PWD/scripts/live-tasks.txt"
fi
rm -f "$file.results.txt"
applog="$HOME/Library/Application Support/Murmur/index.noindex/app.log"
touch "$applog"
osascript -e 'tell application id "com.copico.Murmur" to quit' 2>/dev/null
sleep 2
start=$(wc -l < "$applog")
echo "Live test: $(grep -cv '^\s*\(#\|$\)' "$file") requests from $file"
echo "Leave the Mac alone until it says finished."
echo
open "$app" --args -debugLive "$file" -debugQuit YES
# The run as it happens: the test's, Live's, the agent's and split tasks' lines.
tail -n +$((start + 1)) -F "$applog" 2>/dev/null \
    > >(grep --line-buffered -E "live test:|live:|command:|split \+|new agent brain:" | tee "$LOGS/live-test.log") &
tailer=$!
sleep 6
while pgrep -f "build.noindex/Murmur.app/Contents/MacOS" > /dev/null; do sleep 2; done
sleep 1
kill "$tailer" 2>/dev/null
sleep 0.5
echo
echo "=== Results"
cat "$file.results.txt" 2>/dev/null || echo "No results file: see $LOGS/live-test.log"
echo
echo "Run log: $LOGS/live-test.log · To use Murmur again: open \"$app\""
