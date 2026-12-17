#!/bin/bash
# Tests for scripts/install.sh against a fake release folder (file:// URL), on any OS: the Mac tools it calls
# (sw_vers, hdiutil, codesign, defaults, spctl, ditto, pgrep, osascript, open) are stand-ins on PATH. A bad or missing
# checksum, or an app that isn't signed, notarized or Murmur, must fail and install nothing. No network, no sudo,
# nothing outside a temp folder.   bash scripts/test-install.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/install.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0; failed=0

ok() { passed=$((passed + 1)); echo "ok   $1"; }
bad() { failed=$((failed + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }

# The stand-ins. hdiutil attach "mounts" the DMG by copying the folder named in it; the others read switches from env.
mkdir -p "$work/bin"
cat > "$work/bin/sw_vers" <<'EOF'
#!/bin/sh
echo "${FAKE_MACOS:-15.2}"
EOF
cat > "$work/bin/hdiutil" <<'EOF'
#!/bin/sh
case "$1" in
  attach) mnt=""; dmg=""; while [ $# -gt 0 ]; do case "$1" in -mountpoint) mnt=$2; shift ;; *.dmg) dmg=$1 ;; esac; shift; done
          src=$(cat "$dmg"); cp -R "$src/." "$mnt/" ;;
  detach) exit 0 ;;
esac
EOF
cat > "$work/bin/codesign" <<'EOF'
#!/bin/sh
[ "${FAKE_SIGNED:-1}" = 1 ]
EOF
cat > "$work/bin/spctl" <<'EOF'
#!/bin/sh
[ "${FAKE_NOTARIZED:-1}" = 1 ]
EOF
cat > "$work/bin/defaults" <<'EOF'
#!/bin/sh
cat "$2.id" 2>/dev/null
EOF
cat > "$work/bin/ditto" <<'EOF'
#!/bin/sh
cp -R "$1" "$2"
EOF
cat > "$work/bin/pgrep" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$work/bin/osascript" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$work/bin/open" <<'EOF'
#!/bin/sh
echo "$1" >> "$OPENED"
EOF
chmod +x "$work/bin/"*

# A release: Murmur.dmg (here: the path of the folder it "holds") and SHA256SUMS.txt.
make_release() {  # make_release NAME BUNDLE_ID SUMS_MODE(good|bad|missing|malformed)
  local r="$work/$1"; mkdir -p "$r/content/Murmur.app/Contents"
  echo "$2" > "$r/content/Murmur.app/Contents/Info.id"
  echo "app $1" > "$r/content/Murmur.app/Contents/marker"
  printf '%s' "$r/content" > "$r/Murmur.dmg"
  local sum; sum=$(sha256sum "$r/Murmur.dmg" | awk '{print $1}')
  case "$3" in
    good) printf '%s  Murmur.dmg\n%s  Murmur-Windows-Setup.exe\n' "$sum" "$(printf 'x%.0s' {1..64} | tr x 0)" > "$r/SHA256SUMS.txt" ;;
    bad) printf '%s  Murmur.dmg\n' "$(printf '%064d' 0)" > "$r/SHA256SUMS.txt" ;;
    missing) printf '%s  Murmur-Windows-Setup.exe\n' "$sum" > "$r/SHA256SUMS.txt" ;;
    malformed) printf 'zz%s  Murmur.dmg\n' "${sum:2}" > "$r/SHA256SUMS.txt" ;;
  esac
  echo "$r"
}

run() {  # run RELEASE DEST [VAR=VALUE...]
  local release=$1 dest=$2; shift 2
  mkdir -p "$work/tmp" "$work/home"
  env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work/home" TMPDIR="$work/tmp" OPENED="$work/opened" \
    MURMUR_RELEASE_URL="file://$release" MURMUR_INSTALL_DIR="$dest" MURMUR_OS=Darwin MURMUR_ARCH=arm64 "$@" \
    sh "$script" > "$work/out" 2>&1
  echo $? > "$work/code"
}
code() { cat "$work/code"; }
out() { cat "$work/out"; }
clean_tmp() { [ -z "$(ls -A "$work/tmp" 2>/dev/null)" ]; }

# 1. A good release installs Murmur.app and opens it.
r=$(make_release good com.copico.Murmur good); d="$work/apps1"; rm -f "$work/opened"
run "$r" "$d"
if [ "$(code)" = 0 ] && [ -f "$d/Murmur.app/Contents/marker" ] && grep -q "Murmur.app" "$work/opened" && clean_tmp \
   && out | grep -q "Checksum OK" && out | grep -q "Signature OK"; then ok "good release installs and opens"; else bad "good release" "$(out)"; fi

# 2. It replaces an older Murmur.app, leaving no staging folder.
echo old > "$d/Murmur.app/Contents/marker"; run "$r" "$d" MURMUR_NO_OPEN=1
if [ "$(code)" = 0 ] && grep -q "app good" "$d/Murmur.app/Contents/marker" && [ ! -e "$d/Murmur.app.new" ]; then
  ok "replaces an older Murmur"; else bad "replace" "$(out)"; fi

# 3-6. Wrong, missing or malformed checksums, and refusals, install nothing.
for mode in bad missing malformed; do
  r=$(make_release "$mode" com.copico.Murmur "$mode"); d="$work/apps-$mode"
  run "$r" "$d" MURMUR_NO_OPEN=1
  if [ "$(code)" != 0 ] && [ ! -e "$d/Murmur.app" ] && clean_tmp && out | grep -q "nothing was installed"; then
    ok "$mode checksum installs nothing"; else bad "$mode checksum" "$(out)"; fi
done
r=$(make_release unsigned com.copico.Murmur good); d="$work/apps-unsigned"
run "$r" "$d" MURMUR_NO_OPEN=1 FAKE_SIGNED=0
if [ "$(code)" != 0 ] && [ ! -e "$d/Murmur.app" ] && out | grep -q "isn't validly signed"; then ok "unsigned app installs nothing"; else bad "unsigned" "$(out)"; fi
run "$r" "$d" MURMUR_NO_OPEN=1 FAKE_NOTARIZED=0
if [ "$(code)" != 0 ] && [ ! -e "$d/Murmur.app" ] && out | grep -q "not notarized"; then ok "un-notarized app installs nothing"; else bad "notarized" "$(out)"; fi
r=$(make_release other com.example.Other good); d="$work/apps-other"
run "$r" "$d" MURMUR_NO_OPEN=1
if [ "$(code)" != 0 ] && [ ! -e "$d/Murmur.app" ] && out | grep -q "isn't Murmur"; then ok "another app installs nothing"; else bad "other app" "$(out)"; fi

# 7. Intel Macs and old macOS are told plainly, before any download.
r=$(make_release intel com.copico.Murmur good)
run "$r" "$work/apps-intel" MURMUR_ARCH=x86_64
if [ "$(code)" != 0 ] && out | grep -q "Apple silicon" && [ ! -e "$work/apps-intel" ]; then ok "Intel Mac refused"; else bad "intel" "$(out)"; fi
run "$r" "$work/apps-old" FAKE_MACOS=13.6
if [ "$(code)" != 0 ] && out | grep -q "macOS 14"; then ok "macOS 13 refused"; else bad "old macOS" "$(out)"; fi

# 8. Windows gets the PowerShell line; Linux is told there's no build.
run "$r" "$work/x" MURMUR_OS=MINGW64_NT-10.0
if [ "$(code)" = 0 ] && out | grep -q "irm https://usemurmur.live/install.ps1 | iex"; then ok "Windows gets the PowerShell line"; else bad "windows" "$(out)"; fi
run "$r" "$work/x" MURMUR_OS=Linux
if [ "$(code)" != 0 ] && out | grep -q "no Murmur for Linux"; then ok "Linux told plainly"; else bad "linux" "$(out)"; fi

# 9. A download that isn't there fails cleanly.
run "$work/no-such-release" "$work/apps-none" MURMUR_NO_OPEN=1
if [ "$(code)" != 0 ] && [ ! -e "$work/apps-none/Murmur.app" ] && out | grep -q "couldn't download" && clean_tmp; then
  ok "missing release fails cleanly"; else bad "missing release" "$(out)"; fi

# 10. The Windows script (install.ps1), when PowerShell is here (pwsh): the same checks, with a stand-in installer that
# "installs" Murmur.exe where the real one does (%LOCALAPPDATA%\Murmur).
pwsh=$(command -v pwsh || echo "${PWSH:-}")
if [ -n "$pwsh" ] && [ -x "$pwsh" ]; then
  win_release() {  # win_release NAME SUMS_MODE(good|bad|missing)
    local r="$work/win-$1"; mkdir -p "$r"
    printf '#!/bin/sh\nmkdir -p "$LOCALAPPDATA/Murmur" && echo installed > "$LOCALAPPDATA/Murmur/Murmur.exe"\n' > "$r/Murmur-Windows-Setup.exe"
    chmod +x "$r/Murmur-Windows-Setup.exe"
    local sum; sum=$(sha256sum "$r/Murmur-Windows-Setup.exe" | awk '{print $1}')
    case "$2" in
      good) printf '%s  Murmur.dmg\n%s  Murmur-Windows-Setup.exe\n' "$(printf '%064d' 0)" "$sum" > "$r/SHA256SUMS.txt" ;;
      bad) printf '%s  Murmur-Windows-Setup.exe\n' "$(printf '%064d' 0)" > "$r/SHA256SUMS.txt" ;;
      missing) printf '%s  Murmur.dmg\n' "$sum" > "$r/SHA256SUMS.txt" ;;
    esac
    echo "$r"
  }
  winrun() {  # winrun RELEASE LOCALAPPDATA
    env -i PATH="/usr/bin:/bin" HOME="$work/home" TMPDIR="$work/tmp" LOCALAPPDATA="$2" MURMUR_TEST=1 MURMUR_NO_OPEN=1 \
      MURMUR_RELEASE_URL="file://$1" "$pwsh" -NoProfile -NonInteractive -Command "Get-Content -Raw '$here/install.ps1' | Invoke-Expression" > "$work/out" 2>&1
    echo $? > "$work/code"
  }
  r=$(win_release good good); winrun "$r" "$work/lad-good"
  if [ "$(code)" = 0 ] && [ -f "$work/lad-good/Murmur/Murmur.exe" ] && out | grep -q "Checksum OK"; then ok "Windows: good release installs"; else bad "windows good" "$(out)"; fi
  for mode in bad missing; do
    r=$(win_release "$mode" "$mode"); winrun "$r" "$work/lad-$mode"
    if [ "$(code)" != 0 ] && [ ! -e "$work/lad-$mode/Murmur" ] && out | grep -q "nothing was installed"; then
      ok "Windows: $mode checksum installs nothing"; else bad "windows $mode" "$(out)"; fi
  done
else
  echo "skip the Windows script (no pwsh)"
fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
