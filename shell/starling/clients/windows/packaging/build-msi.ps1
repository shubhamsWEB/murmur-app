<#
.SYNOPSIS
  Build the Starling MSI for Windows x64: the client and the bundled brain.

.DESCRIPTION
  1. cargo build --locked --release of starling-windows.
  2. The python.org Windows embeddable Python (pinned version and SHA-256
     below). Its python.exe, DLLs and .pyd files are signed by the Python
     Software Foundation, so Windows Smart App Control (signed or reputable
     code only) lets the brain start (public #810: the unsigned
     python-build-standalone _asyncio.pyd and _overlapped.pyd were blocked).
     The build fails unless each one is validly signed by its exact expected
     signer (the PSF, or Microsoft for the two Visual C++ runtime DLLs).
  3. The brain's dependencies from the hash lock scripts\brain-lock-windows.txt
     (--require-hashes --no-deps, wheels only, PyPI only, no pip config), then
     the brain built offline from this checkout, by a host Python of the same
     minor version (the embeddable one has no pip).
  4. WiX Toolset 5 (pinned) builds out\Starling-<version>-x64.msi.

  It builds a file. It does not sign, upload or publish anything. It prints
  the shipped executables, DLLs and .pyd files that are not signed (the
  client and some dependency wheels); Smart App Control judges those by
  reputation.

.EXAMPLE
  pwsh clients/windows/packaging/build-msi.ps1 -HostPython python
#>
param(
  # python.org stopped Windows binaries for 3.13 after 3.13.17 (security-only
  # releases are source only). Bump both values together: the SHA-256 is the
  # one python.org lists for python-<version>-embed-amd64.zip.
  [ValidatePattern('^3\.\d+\.\d+$')] [string] $PythonVersion = "3.13.17",
  [ValidatePattern('^[0-9a-fA-F]{64}$')] [string] $PythonSha256 = "9e35319bffedab8b36ad44d8f377cb4f1733bcec257a0b6d04d94f01486ddb38",
  # A full Python of the same major.minor that runs pip (CI: actions/setup-python).
  [string] $HostPython = "python",
  [string] $Version = "0.2.0",
  [string] $WixVersion = "5.0.2"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Here = $PSScriptRoot
$Root = (Resolve-Path -LiteralPath (Join-Path $Here "..\..\..")).Path
$Out = Join-Path $Here "out"
$Stage = Join-Path $Out "stage"

if (Test-Path -LiteralPath $Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $Stage "bin"), (Join-Path $Stage "brain") | Out-Null

Write-Host "1/4 client (release)"
# No build-machine paths in the binary: panic locations name the checkout
# and the cargo registry (which holds the user name); map both to neutral names.
$CargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $HOME ".cargo" }
$PreviousRustFlags = $env:RUSTFLAGS
try {
  $env:RUSTFLAGS = "--remap-path-prefix=$Root=starling --remap-path-prefix=$CargoHome=cargo"
  cargo build --locked --release --manifest-path (Join-Path $Root "clients\Cargo.toml") -p starling-windows --bin starling-windows
  if ($LASTEXITCODE -ne 0) { throw "cargo build failed" }
} finally {
  $env:RUSTFLAGS = $PreviousRustFlags
}
Copy-Item -LiteralPath (Join-Path $Root "clients\target\release\starling-windows.exe") -Destination (Join-Path $Stage "bin")

Write-Host "2/4 python.org embeddable Python $PythonVersion, checked and signed"
$PythonUrl = "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-embed-amd64.zip"
$Archive = Join-Path $Out "python-embed.zip"
Invoke-WebRequest -Uri $PythonUrl -OutFile $Archive -UseBasicParsing
$Actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $Archive).Hash
if ($Actual -ne $PythonSha256.ToUpperInvariant()) { throw "Python archive SHA-256 is $Actual, expected $PythonSha256" }
$PyDir = Join-Path $Stage "brain\python"
Expand-Archive -LiteralPath $Archive -DestinationPath $PyDir
$Python = Join-Path $PyDir "python.exe"
if (-not (Test-Path -LiteralPath $Python)) { throw "the archive has no python.exe (use the embed-amd64 zip)" }
# Every executable file python.org ships must carry a valid signature from an
# exact, expected signer: that is what Smart App Control lets run. The two
# Visual C++ runtime DLLs are Microsoft's; everything else is the Python
# Software Foundation's, under one of the certificates python.org used for
# this release. Signers are matched by certificate thumbprint (SHA-1, as
# Windows reports it) and by exact common name, never by substring. The
# SHA-256 pin on the archive above is what fixes the files themselves.
# A version bump can change the signers: the error names every file that did
# not match, with its signer and thumbprint.
$PsfName = "Python Software Foundation"
$PsfThumbprints = @(
  "BC3C0F36FC89EE2CAB2F6A91C724C8C0DB625032",  # python.exe, the core DLLs and the .pyd files
  "D168B1A7474EF0190D23B7CABEB4482986ED73F6",  # libcrypto-3.dll, libssl-3.dll
  "36168EE17C1A240517388540C903BB6717DD2563"   # libffi-8.dll
)
# Microsoft's signer for the runtime DLLs, as exact (thumbprint, name) pairs.
# The file's own signature is "Microsoft Windows Software Compatibility
# Publisher". Windows ships the same runtime DLLs, and on a Windows runner
# Get-AuthenticodeSignature reported the system catalog's "Microsoft Windows"
# signature for vcruntime140_1.dll instead. Either one is accepted.
$MsSigners = @{
  "2650247AC56048BC7928663C02733D25898A1D6E" = "Microsoft Windows Software Compatibility Publisher"  # embedded
  "AD714D3C4B2B794A95441375C954130E9109EF4C" = "Microsoft Windows"  # Windows system catalog
}
$MsFiles = @("vcruntime140.dll", "vcruntime140_1.dll")
$PeFilter = { $_.Extension -in @(".exe", ".dll", ".pyd") }
$SimpleName = [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName
$PyBinaries = @(Get-ChildItem -LiteralPath $PyDir -Recurse -File | Where-Object $PeFilter)
if ($PyBinaries.Count -lt 10) { throw "too few binaries in the embeddable Python ($($PyBinaries.Count))" }
$Unexpected = @()
foreach ($f in $PyBinaries) {
  $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
  $cert = $sig.SignerCertificate
  $cn = if ($cert) { $cert.GetNameInfo($SimpleName, $false) } else { "" }
  $thumb = if ($cert) { $cert.Thumbprint.ToUpperInvariant() } else { "" }
  if ($MsFiles -ccontains $f.Name -and $f.DirectoryName -eq $PyDir) {
    $ok = $sig.Status -eq "Valid" -and $MsSigners.ContainsKey($thumb) -and $cn -ceq $MsSigners[$thumb]
  } else {
    $ok = $sig.Status -eq "Valid" -and $cn -ceq $PsfName -and $PsfThumbprints -ccontains $thumb
  }
  if (-not $ok) {
    $Unexpected += "$($f.Name): status $($sig.Status), signer '$cn', thumbprint $thumb"
  }
}
if ($Unexpected.Count -gt 0) {
  # Every file at once, so one run shows all of them.
  foreach ($line in $Unexpected) { Write-Host "unexpected signature: $line" }
  throw "$($Unexpected.Count) file(s) in the embeddable Python have an unexpected signature: $($Unexpected -join '; ')"
}
# The ._pth file is the whole sys.path of an embeddable Python (environment
# variables and the registry are ignored). Add site-packages for the brain and
# its dependencies, and import site so their .pth files are read.
$Pth = @(Get-ChildItem -LiteralPath $PyDir -Filter "python*._pth")
if ($Pth.Count -ne 1) { throw "expected one python*._pth file, found $($Pth.Count)" }
$StdlibZip = $Pth[0].BaseName + ".zip"
Set-Content -LiteralPath $Pth[0].FullName -Encoding ascii -Value @($StdlibZip, ".", "Lib\site-packages", "import site")
$SitePackages = Join-Path $PyDir "Lib\site-packages"
New-Item -ItemType Directory -Force -Path $SitePackages | Out-Null

Write-Host "3/4 brain and its hash-locked dependencies (wheels only)"
$Want = ($PythonVersion -split '\.')[0..1] -join '.'
$HostMinor = (& $HostPython -c "import sys; print('%d.%d' % sys.version_info[:2])").Trim()
if ($LASTEXITCODE -ne 0) { throw "cannot run the host Python '$HostPython'" }
if ($HostMinor -ne $Want) { throw "the host Python is $HostMinor; it must be $Want, like the embeddable Python" }
# As the macOS DMG build does (scripts/dmg_brain.py): every dependency is an
# exact pin in pyproject.toml, installed from scripts/brain-lock-windows.txt
# with --require-hashes --no-deps from PyPI only, with no pip config file and
# no PIP_* variable from this machine. The lock must match the pins, and pip's
# report must hold exact pins only. The brain itself is then built offline
# with the setuptools the lock installed into a throwaway build venv
# (--no-build-isolation --no-index), so nothing unhashed is downloaded.
$Lock = Join-Path $Root "scripts\brain-lock-windows.txt"
$LockTool = Join-Path $Root "scripts\dmg_brain.py"
Get-ChildItem env: | Where-Object { $_.Name -like "PIP_*" } | ForEach-Object { Remove-Item -LiteralPath "env:$($_.Name)" }
$env:PIP_CONFIG_FILE = "nul"  # os.devnull on Windows: pip reads no config file
$env:PIP_NO_INPUT = "1"
& $HostPython -I $LockTool check-lock --target windows
if ($LASTEXITCODE -ne 0) { throw "scripts\brain-lock-windows.txt does not match pyproject.toml" }
$BuildVenv = Join-Path $Out "build-venv"
if (Test-Path -LiteralPath $BuildVenv) { Remove-Item -LiteralPath $BuildVenv -Recurse -Force }
& $HostPython -I -m venv $BuildVenv
if ($LASTEXITCODE -ne 0) { throw "cannot create the build venv" }
$Pip = Join-Path $BuildVenv "Scripts\python.exe"
$Common = @("-I", "-m", "pip", "install", "--disable-pip-version-check", "--no-cache-dir", "--no-compile",
  "--no-warn-script-location", "--no-deps")
$Locked = @("--require-hashes", "--only-binary", ":all:", "--index-url", "https://pypi.org/simple", "-r", $Lock)
& $Pip @Common @Locked
if ($LASTEXITCODE -ne 0) { throw "pip could not install the locked wheels into the build venv" }
# The venv holds the same locked set: every dependency's own requirements are met.
& $Pip -I -m pip check
if ($LASTEXITCODE -ne 0) { throw "the locked wheels do not satisfy each other's requirements" }
$Report = Join-Path $Out "pip-report.json"
& $Pip @Common @Locked --target $SitePackages --report $Report
if ($LASTEXITCODE -ne 0) { throw "pip could not install the locked wheels" }
& $HostPython -I $LockTool check-report --target windows --report $Report
if ($LASTEXITCODE -ne 0) { throw "pip installed something that is not an exact pin" }
& $Pip @Common --target $SitePackages --no-build-isolation --no-index $Root
if ($LASTEXITCODE -ne 0) { throw "pip install of the brain failed" }
Remove-Item -LiteralPath $BuildVenv -Recurse -Force
# Strip this machine's paths, as the macOS DMG build does:
# - direct_url.json records the checkout this was installed from (file:///...);
# - console-script launchers (site-packages\bin) embed the build-time python.exe path
#   (the brain runs as `python.exe -m starling.cli`, pip as `python -m pip`);
# - byte-code is compiled once here with the stage folder stripped (-s) and a
#   neutral prefix (-p), and unchecked-hash so it stays valid wherever it lands.
#   -B and -f, as the macOS DMG build does: -I ignores PYTHONDONTWRITEBYTECODE,
#   so the modules compileall and its workers import would be cached with full
#   paths first and then skipped as up to date.
Get-ChildItem -LiteralPath $SitePackages -Recurse -Filter "direct_url.json" | Remove-Item -Force
# pip --target puts console-script launchers in site-packages\bin.
foreach ($Scripts in @((Join-Path $SitePackages "bin"), (Join-Path $PyDir "Scripts"))) {
  if (Test-Path -LiteralPath $Scripts) { Remove-Item -LiteralPath $Scripts -Recurse -Force }
}
Get-ChildItem -LiteralPath $PyDir -Recurse -Directory -Filter "__pycache__" | Remove-Item -Recurse -Force
& $Python -I -B -m compileall -f -q -j 0 --invalidation-mode unchecked-hash -s $PyDir -p "brain\python" (Join-Path $PyDir "Lib")
if ($LASTEXITCODE -ne 0) { throw "compileall failed" }
& $Python -I -B -c "import starling, sys; print('brain', starling.__name__, sys.version)"
if ($LASTEXITCODE -ne 0) { throw "the bundled brain does not import" }
Copy-Item -LiteralPath (Join-Path $Here "starling-brain.cmd") -Destination $Stage
Copy-Item -LiteralPath (Join-Path $Root "LICENSE") -Destination (Join-Path $Stage "LICENSE.txt")

# Nothing in the package may name the checkout or the stage folder: fail the
# build if any file does. The cargo home (the build user's profile) is checked
# in the files we build ourselves: the client, the brain's own package, its
# dist-info and the launcher. Not in the prebuilt PyPI wheels: their Rust
# extensions (cryptography, pydantic-core, rpds-py) are built by their
# maintainers on GitHub-hosted runners and carry that runner's
# C:\Users\runneradmin\.cargo paths, the same string as this runner's cargo
# home but not this machine.
$Needles = @($Root, $Stage) | ForEach-Object { $_; $_.Replace('\', '/') } | Select-Object -Unique
$CargoNeedles = @($CargoHome) | ForEach-Object { $_; $_.Replace('\', '/') } | Select-Object -Unique
$Own = @(Get-ChildItem -LiteralPath (Join-Path $Stage "bin") -Recurse -File) +
  @(Get-ChildItem -LiteralPath $SitePackages -Directory | Where-Object { $_.Name -eq "starling" -or $_.Name -like "starling-*.dist-info" } |
    Get-ChildItem -Recurse -File) +
  @(Get-Item -LiteralPath (Join-Path $Stage "starling-brain.cmd"))
if ($Own.Count -lt 3) { throw "the files to check for the cargo home were not found" }
$Hits = @(Get-ChildItem -LiteralPath $Stage -Recurse -File | Select-String -SimpleMatch -Pattern $Needles -List) +
  @($Own | Select-String -SimpleMatch -Pattern $CargoNeedles -List)
if ($Hits) {
  $Hits | ForEach-Object { Write-Host "build path in: $($_.Path)" }
  throw "build-machine paths left in the package (see above)"
}

# What still ships unsigned: the client (until it has a code-signing
# certificate) and the compiled parts of some dependency wheels. Smart App
# Control judges these by reputation, not signature.
$Unsigned = @(Get-ChildItem -LiteralPath $Stage -Recurse -File | Where-Object $PeFilter |
  Where-Object { (Get-AuthenticodeSignature -LiteralPath $_.FullName).Status -ne "Valid" })
Write-Host "not signed ($($Unsigned.Count)):"
$Unsigned | ForEach-Object { Write-Host "  $($_.FullName.Substring($Stage.Length + 1))" }

Write-Host "4/4 MSI (WiX $WixVersion)"
# Keep each pin in its own directory so changing -WixVersion or building
# another release cannot silently reuse the previous wix.exe.
$Tools = Join-Path $Out ("tools\wix-" + [Uri]::EscapeDataString($WixVersion))
if (-not (Test-Path -LiteralPath (Join-Path $Tools "wix.exe"))) {
  dotnet tool install --tool-path $Tools wix --version $WixVersion
  if ($LASTEXITCODE -ne 0) { throw "cannot install WiX $WixVersion" }
}
$Msi = Join-Path $Out "Starling-$Version-x64.msi"
& (Join-Path $Tools "wix.exe") build (Join-Path $Here "Starling.wxs") -arch x64 -d "Version=$Version" -d "StageDir=$Stage" -o $Msi
if ($LASTEXITCODE -ne 0) { throw "wix build failed" }

$Hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Msi).Hash
Write-Host "built $Msi"
Write-Host "sha256 $Hash"
Write-Host "Not signed and not published. Install for a test with: msiexec /i `"$Msi`""
