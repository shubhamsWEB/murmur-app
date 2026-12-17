#!/bin/sh
# Murmur, installed with one line in Terminal:
#
#   curl -fsSL https://usemurmur.live/install.sh | sh
#
# On a Mac with Apple silicon and macOS 14 or later, it:
#   1. downloads Murmur.dmg and SHA256SUMS.txt from the newest release of github.com/shubhamsWEB/murmur-app,
#   2. stops unless the disk image's SHA-256 is the one listed for it,
#   3. stops unless the Murmur.app inside is Murmur (com.copico.Murmur), validly signed, and accepted by Gatekeeper
#      (notarized by Apple),
#   4. puts it in /Applications (or ~/Applications when /Applications isn't yours to write), quitting a running Murmur
#      first, and opens it.
# Nothing is installed when a check fails. It never asks for your password or uses sudo.
# On Windows it prints the PowerShell line instead; there's no Linux app.
#
# Settings, from the environment:
#   MURMUR_INSTALL_DIR    the folder Murmur.app goes in
#   MURMUR_NO_OPEN=1      leave Murmur closed afterwards
#   MURMUR_RELEASE_URL    where the release files are (a mirror, or file:// in scripts/test-install.sh)
#   MURMUR_OS, MURMUR_ARCH    what the script takes this computer to be (tests)
set -eu

app_id='com.copico.Murmur'
dmg='Murmur.dmg'
sums='SHA256SUMS.txt'
windows_line='irm https://usemurmur.live/install.ps1 | iex'

workdir=''
mountpoint=''
incoming=''

stop() {
  echo "error: $*" >&2
  exit 1
}

# Whatever happens, leave no disk image attached and no half-copied app or download behind.
tidy_up() {
  if [ -n "$mountpoint" ]; then
    hdiutil detach -quiet "$mountpoint" >/dev/null 2>&1 || hdiutil detach -force -quiet "$mountpoint" >/dev/null 2>&1 || true
  fi
  [ -z "$incoming" ] || rm -rf "$incoming"
  [ -z "$workdir" ] || rm -rf "$workdir"
}

murmur_is_running() {
  pgrep -x Murmur >/dev/null 2>&1 || pgrep -x MurmurApp >/dev/null 2>&1
}

# Only https (and file:// for a mirror on disk); a redirect may only go to https.
download() {
  url="$release/$1"
  curl --fail --silent --show-error --location --retry 2 --proto '=https,file' --proto-redir '=https' \
    --output "$workdir/$1" "$url" || stop "couldn't download $url. Check your internet connection and try again."
}

sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d ' ' -f 1
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  else
    stop "this Mac has neither shasum nor sha256sum to check the download; nothing was installed"
  fi
}

# The hash SHA256SUMS.txt gives for a file name, in lower case; nothing when the file isn't listed.
listed_hash() {
  while read -r hash name rest; do
    name=${name#\*}
    if [ "$name" = "$1" ]; then
      printf '%s\n' "$hash" | tr 'A-F' 'a-f'
      return 0
    fi
  done < "$workdir/$sums"
}

check_download() {
  want=$(listed_hash "$1" || true)
  [ -n "$want" ] || stop "$1 isn't listed in $sums; nothing was installed"
  if [ "${#want}" -ne 64 ] || printf '%s' "$want" | grep -q '[^0-9a-f]'; then
    stop "$sums has a malformed line for $1; nothing was installed"
  fi
  got=$(sha256 "$workdir/$1")
  [ "$got" = "$want" ] || stop "checksum mismatch for $1 (expected $want, got $got); nothing was installed"
  echo "Checksum OK ($1)"
}

check_app() {
  codesign --verify --deep --strict "$1" >/dev/null 2>&1 \
    || stop "Murmur.app in $dmg isn't validly signed; nothing was installed"
  found_id=$(defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
  [ "$found_id" = "$app_id" ] || stop "the app in $dmg isn't Murmur ($found_id); nothing was installed"
  spctl --assess --type execute "$1" >/dev/null 2>&1 \
    || stop "macOS doesn't accept Murmur.app (not notarized); nothing was installed"
  echo "Signature OK (Developer ID, notarized)"
}

this_mac_can_run_murmur() {
  version=$(sw_vers -productVersion 2>/dev/null || echo 0)
  [ "${version%%.*}" -ge 14 ] 2>/dev/null || stop "Murmur needs macOS 14 or newer (this Mac has $version)."
  chip=${MURMUR_ARCH:-}
  if [ -z "$chip" ]; then
    # A Terminal running under Rosetta reports x86_64 from uname, so ask the hardware.
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then chip=arm64; else chip=$(uname -m); fi
  fi
  [ "$chip" = arm64 ] || stop "Murmur needs a Mac with Apple silicon (this Mac is $chip)."
  command -v hdiutil >/dev/null 2>&1 || stop "hdiutil not found"
}

install_on_mac() {
  this_mac_can_run_murmur

  folder=${MURMUR_INSTALL_DIR:-}
  if [ -z "$folder" ]; then
    if [ -w /Applications ]; then
      folder=/Applications
    else
      folder="$HOME/Applications"
      echo "/Applications isn't writable for this user, so Murmur goes in $folder"
    fi
  fi

  workdir=$(mktemp -d "${TMPDIR:-/tmp}/murmur-install.XXXXXX")
  echo "Downloading $dmg"
  download "$sums"
  download "$dmg"
  check_download "$dmg"

  mountpoint="$workdir/volume"
  mkdir "$mountpoint"
  hdiutil attach -readonly -nobrowse -noautoopen -quiet -mountpoint "$mountpoint" "$workdir/$dmg" \
    || stop "couldn't open $dmg"
  [ -d "$mountpoint/Murmur.app" ] || stop "Murmur.app isn't in $dmg"
  check_app "$mountpoint/Murmur.app"

  mkdir -p "$folder" || stop "can't create $folder"
  [ -w "$folder" ] || stop "can't write to $folder"
  incoming="$folder/Murmur.app.new"
  rm -rf "$incoming"
  ditto "$mountpoint/Murmur.app" "$incoming" || stop "couldn't copy Murmur.app to $folder"
  hdiutil detach -quiet "$mountpoint" >/dev/null 2>&1 || hdiutil detach -force -quiet "$mountpoint" >/dev/null 2>&1 || true
  mountpoint=''

  # Quit the Murmur you use (as its menu would) so the new one starts clean, and open it again after. A copy going
  # into a folder of your own choosing is left alone: the running Murmur may not be that one.
  reopen=0
  if [ -z "${MURMUR_INSTALL_DIR:-}" ] && murmur_is_running; then
    reopen=1
    osascript -e "tell application id \"$app_id\" to quit" >/dev/null 2>&1 || true
    tries=0
    while murmur_is_running && [ "$tries" -lt 20 ]; do
      sleep 0.5
      tries=$((tries + 1))
    done
  fi

  if [ -e "$folder/Murmur.app" ]; then
    rm -rf "$folder/Murmur.app" || stop "couldn't replace $folder/Murmur.app"
  fi
  mv "$incoming" "$folder/Murmur.app" || stop "couldn't move Murmur.app into $folder"
  incoming=''
  echo "Installed $folder/Murmur.app"

  if [ "${MURMUR_NO_OPEN:-0}" != 1 ] || [ "$reopen" = 1 ]; then
    open "$folder/Murmur.app" || echo "Open Murmur from $folder."
  fi
}

run() {
  trap tidy_up EXIT
  trap 'exit 130' INT TERM
  command -v curl >/dev/null 2>&1 || stop "curl not found"
  release=${MURMUR_RELEASE_URL:-https://github.com/shubhamsWEB/murmur-app/releases/latest/download}
  release=${release%/}
  system=${MURMUR_OS:-$(uname -s)}
  case "$system" in
    Darwin | darwin) install_on_mac ;;
    MINGW* | MSYS* | CYGWIN* | Windows* | windows)
      echo "On Windows, run this in PowerShell instead (it checks the download the same way):"
      echo "  $windows_line"
      ;;
    Linux | linux) stop "there's no Murmur for Linux to download yet. Murmur is for Macs with Apple silicon and Windows." ;;
    *) stop "there's no Murmur for $system. Murmur is for Macs with Apple silicon and Windows." ;;
  esac
}

# The whole script is read before anything runs, so a download cut short does nothing.
run "$@"
