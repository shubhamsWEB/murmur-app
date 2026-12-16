#!/bin/bash
# Murmur's standing test: the thirty everyday tasks in tasks.txt, each through the agent of the Murmur built in
# ~/IdeaProjects/murmur (./build.sh first), checked against the real apps. It drives the screen for 10 to 20 minutes:
# leave the Mac alone while it runs (a click or key press of yours stops the task it's on).
# Results: tasks.txt.results.txt beside this script, and "tasks:" lines in Murmur's log.
#   bash run.command                 all of them
#   bash run.command tab-switch,form just these
here="$(cd "$(dirname "$0")" && pwd)"
app="$here/../../build.noindex/Murmur.app"
[[ -d "$app" ]] || { echo "Build Murmur first (./build.sh)"; exit 1; }
osascript -e 'tell application id "com.copico.Murmur" to quit' 2>/dev/null
sleep 2
rm -f "$here/tasks.txt.results.txt"
args=(-debugTasks "$here/tasks.txt" -debugQuit YES)
[[ -n "$1" ]] && args+=(-debugTasksOnly "$1")
open -W "$app" --args "${args[@]}"
cat "$here/tasks.txt.results.txt" 2>/dev/null || echo "No results: see Murmur's log (grep 'tasks:')."
echo "To use Murmur again: open \"$app\""
