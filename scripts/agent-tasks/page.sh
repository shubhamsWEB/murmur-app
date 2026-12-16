#!/bin/zsh
# Opens one of the standing test's pages in Chrome and brings it to the front: page.sh NAME [window]
# ("window": in a new window). Used by tasks.txt's setups.
here=${0:A:h}
url="file://$here/pages/$1.html"
if [[ "$2" == window ]]; then
  osascript -e "tell application \"Google Chrome\" to make new window" -e "tell application \"Google Chrome\" to set URL of active tab of front window to \"$url\"" >/dev/null
else
  open -a "Google Chrome" "$url"
fi
sleep 1.2
osascript -e 'tell application "Google Chrome" to activate' >/dev/null
