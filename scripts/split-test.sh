#!/bin/bash
# A real-time test of split tasks: builds murmur-split and runs requests on Murmur Cloud, with the run's log as it
# happens (also written to murmur-logs/split-test.log).
#   scripts/split-test.sh                      the three requests below
#   scripts/split-test.sh "your own request"   one of yours
# Needs Murmur Cloud's sign-in (in Murmur). Each run spends a little of the month's allowance.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product murmur-split
BIN="$(swift build --show-bin-path)/murmur-split"
LOGS="${MURMUR_LOGS:-$HOME/IdeaProjects/murmur-logs}"
mkdir -p "$LOGS"
LOG="$LOGS/split-test.log"
echo "=== split test $(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG"
if [ $# -gt 0 ]; then
    requests=("$*")
else
    requests=(
        "Compare the price in India and the battery life of the iPhone 17 and the Google Pixel 10, and tell me which is better value"
        "What's the weather in Bangalore today, and what are the top three tech news stories today?"
        "Solve the Sudoku on screen"
    )
fi
for r in "${requests[@]}"; do
    echo
    echo "################################################################"
    "$BIN" "$r" 2>&1 | tee -a "$LOG"
done
echo
echo "Log: $LOG"
