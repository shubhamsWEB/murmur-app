#!/bin/bash
# Builds Murmur's Windows installer: the Tauri shell (shell/) with Murmur's helper, llama.cpp, PDFium, the Swift and C++
# runtimes and ffmpeg in its helper folder, as an NSIS installer that installs for the current user (no admin prompt).
# Run it in Git for Windows' bash inside a Visual Studio developer environment, after scripts/fetch-vendor.sh,
# scripts/build-llama.sh and scripts/build-ffmpeg.sh (that one in MSYS2's MINGW64 shell). Needs Swift, Rust, Python and
# Node (for Tauri's CLI). Dictation's speech runtime (sherpa-onnx with ONNX Runtime, without its text to speech) is
# linked into Murmur.exe itself: scripts/fetch-speech-runtime.sh gets it.
#   scripts/package-windows.sh      → shell/src-tauri/target/release/bundle/nsis/
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -x Vendor/ffmpeg/bin/ffmpeg.exe ]] || { echo "no Vendor/ffmpeg/bin/ffmpeg.exe: run scripts/build-ffmpeg.sh in MSYS2" >&2; exit 1; }
TAURI_CLI=2.12.2

scripts/fetch-speech-runtime.sh
swift build -c release --product murmur-engine

# What the installer puts beside Murmur.exe, in helper\ (the engine's DLLs kept apart from the app's own folder): the helper
# finds the DLLs, llama.cpp's backends and ffmpeg in its own folder. The C++ runtime goes with them, so nothing needs
# installing first; the shell itself links its C runtime statically (.cargo/config.toml).
swift_root=$(cd "$(dirname "$(command -v swift)")/../../../.." && pwd)   # …/Swift from …/Swift/Toolchains/*/usr/bin
swift_runtime=$(ls -d "$swift_root"/Runtimes/*/usr/bin | tail -1)
crt=$(ls -d "$(cygpath "$VCToolsRedistDir")"x64/Microsoft.VC*.CRT | tail -1)   # set by the developer environment
helper=shell/src-tauri/helper
rm -rf "$helper"
mkdir -p "$helper"
cp .build/release/murmur-engine.exe Vendor/llama/lib/*.dll Vendor/pdfium/bin/pdfium.dll "$helper/"
cp "$swift_runtime"/*.dll "$helper/"
cp "$crt"/*.dll "$helper/"   # over the Swift runtime's copies of the same: the newer C++ runtime
# OpenMP's runtime (vcomp140.dll), which llama.cpp's ggml-base and CPU backends are linked with. It's apart from the C++
# runtime's folder: without it, murmur-engine.exe doesn't start on a PC without Visual Studio's redistributable
# ("VCOMP140.DLL was not found"), and the speech and search models never download.
openmp=$(ls -d "$(cygpath "$VCToolsRedistDir")"x64/Microsoft.VC*.OpenMP | tail -1)
cp "$openmp"/*.dll "$helper/"
mkdir -p "$helper/Voice" && cp Resources/Voice/*.onnx Resources/Voice/*.json Resources/Voice/*.gz "$helper/Voice/"   # Murmur's voice
cp Vendor/ffmpeg/bin/ffmpeg.exe Vendor/ffmpeg/bin/ffprobe.exe "$helper/"   # the small static build, no DLLs

# Every DLL the helper's programs and libraries load is in helper\ or comes with Windows itself. The build machine has
# Visual Studio's runtimes installed, so a missing one would pass every check here and fail on the person's PC: those
# are refused unless they're in helper\. vulkan-1.dll comes with the graphics driver, and ggml-vulkan.dll is loaded only
# where it's there.
missing=
for file in "$helper"/*.exe "$helper"/*.dll; do
  for dll in $(dumpbin //nologo //dependents "$(cygpath -w "$file")" | tr -d '\r' | grep -iE '^ +[^ ]+\.dll$' | tr -d ' '); do
    lower=$(echo "$dll" | tr '[:upper:]' '[:lower:]')
    [[ -e "$helper/$dll" ]] && continue
    case "$lower" in api-ms-*|ext-ms-*|vulkan-1.dll) continue ;; esac
    if [[ $lower =~ ^(vcomp|vcruntime|msvcp|concrt|vccorlib|ucrtbased|msvcr[0-9]) || ! -e "/c/Windows/System32/$dll" ]]; then
      missing+=" $(basename "$file")→$dll"
    fi
  done
done
if [[ -n $missing ]]; then
  echo "the installer would be missing DLLs these need:$missing" >&2
  exit 1
fi

# With the release's signing key (TAURI_SIGNING_PRIVATE_KEY, and its password) the packages that update themselves are
# signed for in-app updates (a .sig beside each). Installed copies check those signatures with the public key in
# tauri.conf.json (plugins.updater.pubkey): a release built without it could never update.
signing=
if [[ -n "${TAURI_SIGNING_PRIVATE_KEY:-}" ]]; then
  if grep -q '"pubkey": ""' shell/src-tauri/tauri.conf.json; then
    echo "the signing key is set, but plugins.updater.pubkey in shell/src-tauri/tauri.conf.json is empty" >&2
    exit 1
  fi
  signing=',"createUpdaterArtifacts":true'
fi
# The license of everything the installer carries, installed beside the app. (python3 can be the Store's stub.)
python=python3
python3 -c '' 2> /dev/null || python=python
"$python" scripts/notices.py windows shell/src-tauri/THIRD-PARTY-NOTICES.txt
# Installers of an earlier build (another version) would be taken for this one's.
rm -rf shell/src-tauri/target/release/bundle/nsis
# The helper folder goes in as the installer's resources here only: Tauri checks resources on every build.
resources='{"helper/":"helper/","THIRD-PARTY-NOTICES.txt":"THIRD-PARTY-NOTICES.txt"}'
(cd shell/src-tauri && npx --yes "@tauri-apps/cli@$TAURI_CLI" build --bundles nsis \
  --config "{\"bundle\":{\"resources\":$resources$signing}}")
# The speech runtime went in without text to speech: nothing of espeak-ng (GPL-3.0) in Murmur.exe.
# (Tauri's CLI names the built app after the product: Murmur.exe, not Cargo's murmur-shell.exe.)
app=shell/src-tauri/target/release/Murmur.exe
[[ -f $app ]] || app=shell/src-tauri/target/release/murmur-shell.exe
[[ -f $app ]] || { echo "no Murmur.exe in shell/src-tauri/target/release" >&2; exit 1; }
if grep -aq -e "espeak-ng-data" -e "espeak_ng_" "$app"; then
  echo "Murmur.exe has espeak-ng in it: it was linked with sherpa-onnx's text-to-speech build" >&2
  exit 1
fi
ls -la shell/src-tauri/target/release/bundle/nsis/
