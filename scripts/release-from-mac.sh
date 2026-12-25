#!/bin/bash
# Finishes a release from your own Mac, for when GitHub has no Mac free to build on ("The job was not acquired by Runner").
# Run it after scripts/release.sh <version>, once the Release run's Windows job is green:
#
#   scripts/release-from-mac.sh 1.11.2
#
# It does what .github/workflows/release.yml would have done with a Mac:
#   1. takes the Windows installer that run built
#   2. builds, signs and notarizes the Mac app here (scripts/make-dmg.sh), and signs it for in-app updates
#   3. asks, then publishes both as the newest release, and writes the update feeds on main
# Everything it needs is checked first, before the long build. If it stops partway, run it again: a Mac build that's
# finished isn't made twice. It deletes nothing; what it makes is in dist/release-<version> (yours to delete after).
#
# Needs, in your login keychain: the Developer ID certificate, notary credentials (profile murmur-notary, see
# make-dmg.sh) and Sparkle's private key (made by its generate_keys). And the GitHub CLI, signed in.
set -euo pipefail
cd "$(dirname "$0")/.."

NEW="${1:-}"
[[ $NEW =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: scripts/release-from-mac.sh <version>, e.g. 1.11.2" >&2; exit 1; }
TAG="v$NEW"
REPO="shubhamsWEB/murmur-app"
WORK="dist/release-$NEW"
DMG="dist/Murmur-$NEW.dmg"
SPARKLE=".build/artifacts/sparkle/Sparkle/bin"
stop() { echo "✗ $1" >&2; exit 1; }

echo "› Checking what this needs"
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || stop "this needs an Apple silicon Mac"
command -v gh > /dev/null || stop "the GitHub CLI isn't installed: brew install gh && gh auth login"
gh auth status > /dev/null 2>&1 || stop "sign in to GitHub first: gh auth login"
[[ $(git rev-parse --abbrev-ref HEAD) == main ]] || stop "release from main (git checkout main)"
git diff --quiet HEAD || stop "there are changes that aren't committed: git stash first"
git fetch -q origin main --tags || stop "couldn't reach GitHub"
git rev-parse -q --verify "refs/tags/$TAG" > /dev/null || stop "there's no tag $TAG: scripts/release.sh $NEW first"
# What's built must be what the tag says (the feeds and scripts may have moved on).
git diff --quiet "$TAG" HEAD -- Sources Resources Vendor Package.swift Package.resolved build.sh \
  || stop "the app's code has changed since $TAG: git checkout main && git pull, then scripts/release.sh $NEW again"
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist) == "$NEW" ]] || stop "Resources/Info.plist isn't at $NEW"
[[ $(security find-identity -v -p codesigning) == *"Developer ID Application:"* ]] || stop "no Developer ID certificate in your keychain"
xcrun notarytool history --keychain-profile "${NOTARY_PROFILE:-murmur-notary}" > /dev/null 2>&1 \
  || stop "Apple's notary service didn't accept the saved credentials (or can't be reached). Save them again with:
    xcrun notarytool store-credentials murmur-notary"
[[ -x $SPARKLE/sign_update ]] || swift package resolve
# The key installed copies check updates against. Another key would leave everyone unable to update.
KEY=$(gh api "repos/$REPO/actions/variables/SPARKLE_PUBLIC_KEY" --jq .value) || stop "couldn't read SPARKLE_PUBLIC_KEY from GitHub"
MINE=$("$SPARKLE/generate_keys" -p 2> /dev/null) || MINE=""
[[ -n $KEY && $MINE == *"$KEY"* ]] || stop "Sparkle's private key in this Mac's keychain isn't the one Murmur's updates are signed with"

mkdir -p "$WORK"
COMMIT=$(git rev-parse "$TAG^{commit}")

echo "› The Windows installer from GitHub"
# windows.txt: the commit it was built from, and the folder it's in.
read -r BUILT_FROM WINDOWS 2> /dev/null < "$WORK/windows.txt" || true
if [[ ${BUILT_FROM:-} != "$COMMIT" || ! -s ${WINDOWS:-none}/Murmur_${NEW}_x64-setup.exe ]]; then
  RUN=""
  for id in $(gh run list -R "$REPO" --workflow release.yml --commit "$COMMIT" --limit 10 --json databaseId --jq '.[].databaseId'); do
    names=$(gh api "repos/$REPO/actions/runs/$id/artifacts" --jq '.artifacts[] | select(.expired | not) | .name')
    if [[ $names == *Murmur-windows-x64* ]]; then RUN=$id; break; fi
  done
  [[ -n $RUN ]] || stop "no finished Windows build for $TAG yet: see https://github.com/$REPO/actions"
  WINDOWS=$(mktemp -d "$WORK/windows.XXXXXX")
  gh run download "$RUN" -R "$REPO" -n Murmur-windows-x64 -D "$WINDOWS"
  [[ -s $WINDOWS/Murmur_${NEW}_x64-setup.exe ]] || stop "the Windows build has no Murmur_${NEW}_x64-setup.exe"
  echo "$COMMIT $WINDOWS" > "$WORK/windows.txt"
fi
SETUP="$WINDOWS/Murmur_${NEW}_x64-setup.exe"
[[ -s $SETUP.sig ]] || echo "  no .sig: the Windows update feed won't be written"

mac_done() { echo "$COMMIT $(shasum -a 256 "$DMG" | cut -d' ' -f1)"; }
if [[ -s $DMG && -s $WORK/sparkle.txt && -s $WORK/mac.txt && $(cat "$WORK/mac.txt") == "$(mac_done)" ]]; then
  echo "› The Mac app is built already: $DMG"
else
  # CI=1: no Finder window at the end.
  CI=1 REQUIRE_NOTARIZATION=1 SPARKLE_KEY="$KEY" \
    SPARKLE_FEED="https://raw.githubusercontent.com/$REPO/main/updates/appcast.xml" scripts/make-dmg.sh
  echo "› Signing it for in-app updates (macOS may ask to use the key: Allow)"
  "$SPARKLE/sign_update" "$DMG" > "$WORK/sparkle.txt"
  [[ $(cat "$WORK/sparkle.txt") == *'sparkle:edSignature="'* ]] || stop "Sparkle didn't sign it"
  [[ $(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' build.noindex/Murmur.app/Contents/Info.plist) == "$KEY" ]] || stop "the app has the wrong update key"
  spctl -a -t execute build.noindex/Murmur.app || stop "macOS wouldn't open the app"
  mac_done > "$WORK/mac.txt"
fi

# The release's files and notes, as release.yml makes them.
OUT=$(mktemp -d "$WORK/files.XXXXXX")
cp "$DMG" "$OUT/"
cp "$DMG" "$OUT/Murmur.dmg"
cp "$SETUP" "$OUT/"
cp "$SETUP" "$OUT/Murmur-Windows-Setup.exe"
if [[ -s $SETUP.sig ]]; then cp "$SETUP.sig" "$OUT/"; fi
git show "$TAG:scripts/release-notes/$NEW.md" > "$WORK/notes.md"
cat "$WORK/notes.md" - > "$WORK/release-notes.md" <<'TXT'

**Mac**: download **Murmur.dmg**, open it and drag Murmur to Applications. Needs an Apple silicon Mac on macOS 14 or later.

**Windows**: download **Murmur-Windows-Setup.exe** and run it; it installs for your account, no admin rights needed. If SmartScreen warns, click **More info → Run anyway**. Needs 64-bit Windows 10 or 11.

Both download their speech and search models on first launch, and copies already installed update themselves.
TXT
SUMS=$(cd "$OUT" && shasum -a 256 *)
echo "$SUMS" > "$OUT/SHA256SUMS.txt"

echo
(cd "$OUT" && ls -lh | awk 'NR > 1 { print "  " $5 "\t" $NF }')
echo
read -r -p "Publish Murmur $NEW for Mac and Windows now? [y/N] " answer
[[ $answer == [yY]* ]] || { echo "Nothing published. Run this again when you're ready: the builds are kept."; exit 0; }

echo "› Publishing"
if gh release view "$TAG" -R "$REPO" > /dev/null 2>&1; then
  gh release upload "$TAG" "$OUT"/* -R "$REPO" --clobber
  gh release edit "$TAG" -R "$REPO" --notes-file "$WORK/release-notes.md" --latest --prerelease=false --draft=false
else
  gh release create "$TAG" "$OUT"/* -R "$REPO" --verify-tag --title "Murmur $NEW" --notes-file "$WORK/release-notes.md" --latest
fi

# After the release, so installed copies never see an update before its files are there.
echo "› Update feeds"
git pull --rebase -q origin main
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' build.noindex/Murmur.app/Contents/Info.plist)
python3 scripts/appcast.py "$NEW" "$BUILD" "$OUT/Murmur-$NEW.dmg" "$WORK/sparkle.txt" "$WORK/notes.md" updates/appcast.xml
if [[ -s $SETUP.sig ]]; then python3 scripts/update-feed.py "$OUT" updates --notes "$WORK/notes.md" --tag "$TAG"; fi
git add updates
if git diff --cached --quiet; then
  echo "  they're up to date"
else
  git commit -q -m "Update feeds: Murmur $NEW"
  git push -q origin HEAD:main || { git pull --rebase -q origin main && git push -q origin HEAD:main; }
fi
echo
echo "Murmur $NEW is out: https://github.com/$REPO/releases/tag/$TAG"
