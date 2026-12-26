#!/bin/bash
# Murmur's listening test, in the real app: each line of a sentences file through Live's listening rules, and through
# the model that judges the doubtful ones, for real. Nothing is done with any sentence, and the microphone isn't used.
#   scripts/listen-test.sh                                  the lines in scripts/listen-sentences.txt
#   scripts/listen-test.sh "film: open the door => pass"    your own
# Results: murmur-logs/listen-test.log (the run) and the sentences file's .results.txt.
set -uo pipefail
cd "$(dirname "$0")/.."
app="$PWD/build.noindex/Murmur.app"
[[ -d "$app" ]] || { echo "Build Murmur first: ./build.sh"; exit 1; }
LOGS="${MURMUR_LOGS:-$HOME/IdeaProjects/murmur-logs}"
mkdir -p "$LOGS"
if [ $# -gt 0 ]; then
    file="$LOGS/listen-test-sentences.txt"
    printf '%s\n' "$@" > "$file"
else
    file="$PWD/scripts/listen-sentences.txt"
fi
rm -f "$file.results.txt"
applog="$HOME/Library/Application Support/Murmur/index.noindex/app.log"
touch "$applog"
osascript -e 'tell application id "com.copico.Murmur" to quit' 2>/dev/null
sleep 2
start=$(wc -l < "$applog")
echo "Listening test: $(grep -cv '^\s*\(#\|$\)' "$file") sentences from $file"
echo
open "$app" --args -debugListen "$file"
tail -n +$((start + 1)) -F "$applog" 2>/dev/null \
    > >(grep --line-buffered -E "listen test:" | tee "$LOGS/listen-test.log") &
tailer=$!
sleep 6
while pgrep -f "build.noindex/Murmur.app/Contents/MacOS" > /dev/null; do sleep 2; done
sleep 1
kill "$tailer" 2>/dev/null
sleep 0.5
echo
echo "=== Results: $file.results.txt"
tail -n 3 "$file.results.txt" 2>/dev/null
