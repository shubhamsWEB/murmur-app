# Murmur for Windows, installed with one line in PowerShell:
#
#   irm https://usemurmur.live/install.ps1 | iex
#
# It downloads Murmur-Windows-Setup.exe and SHA256SUMS.txt from the newest release of github.com/shubhamsWEB/murmur-app,
# stops unless the installer's SHA-256 is the one listed for it, then runs the installer silently. Murmur installs for
# this account only, so no admin rights are needed, and a download made by PowerShell skips the SmartScreen prompt a
# browser download gets. Nothing runs when the check fails.
#
# Settings, from the environment:
#   MURMUR_RELEASE_URL   where the release files are (a mirror, or file:// in scripts/test-install.sh)
#   MURMUR_NO_OPEN=1     leave Murmur closed afterwards

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'   # the progress bar slows big downloads to a crawl
    $installerName = 'Murmur-Windows-Setup.exe'
    $listName = 'SHA256SUMS.txt'
    $release = 'https://github.com/shubhamsWEB/murmur-app/releases/latest/download'
    if ($env:MURMUR_RELEASE_URL) { $release = $env:MURMUR_RELEASE_URL.TrimEnd('/') }

    function Stop-Install([string] $why) {
        Write-Host "error: $why" -ForegroundColor Red
        throw $why
    }

    # scripts/test-install.sh runs this on any computer, with a stand-in installer, and sets MURMUR_TEST.
    if ($env:MURMUR_TEST -ne '1') {
        if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
            Stop-Install 'This is the Windows installer. On a Mac, run: curl -fsSL https://usemurmur.live/install.sh | sh'
        }
        if (-not [Environment]::Is64BitOperatingSystem) { Stop-Install 'Murmur needs 64-bit Windows.' }
        if ([Environment]::OSVersion.Version.Major -lt 10) { Stop-Install 'Murmur needs Windows 10 or 11.' }
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    # Only https, or file:// for a mirror on disk.
    function Save-ReleaseFile([string] $name, [string] $folder) {
        $from = "$release/$name"
        $to = Join-Path $folder $name
        if ($from.StartsWith('file://')) { Copy-Item -LiteralPath ([Uri] $from).LocalPath -Destination $to }
        elseif ($from.StartsWith('https://')) { Invoke-WebRequest -UseBasicParsing -Uri $from -OutFile $to }
        else { throw "only https downloads are allowed: $from" }
        return $to
    }

    # The hash SHA256SUMS.txt gives for a file name, in lower case; $null when the file isn't listed.
    function Get-ListedHash([string] $list, [string] $name) {
        foreach ($entry in [IO.File]::ReadAllLines($list)) {
            $fields = $entry.Trim() -split '\s+', 2
            if ($fields.Count -eq 2 -and $fields[1].TrimStart('*') -eq $name) { return $fields[0].ToLowerInvariant() }
        }
        return $null
    }

    $folder = Join-Path ([IO.Path]::GetTempPath()) ('murmur-install-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $folder | Out-Null
    try {
        Write-Host "Downloading $installerName"
        try {
            $list = Save-ReleaseFile $listName $folder
            $installer = Save-ReleaseFile $installerName $folder
        } catch {
            Stop-Install "couldn't download from $release. Check your internet connection and try again."
        }

        $want = Get-ListedHash $list $installerName
        if (-not $want) { Stop-Install "$installerName isn't listed in $listName; nothing was installed" }
        if ($want -notmatch '^[0-9a-f]{64}$') { Stop-Install "$listName has a malformed line for $installerName; nothing was installed" }
        $got = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $want) { Stop-Install "checksum mismatch for $installerName (expected $want, got $got); nothing was installed" }
        Write-Host "Checksum OK ($installerName)"

        # Close a running Murmur so the new one replaces it cleanly, and open Murmur again afterwards.
        $wasRunning = @(Get-Process -Name 'Murmur' -ErrorAction SilentlyContinue)
        if ($wasRunning.Count -gt 0) {
            foreach ($p in $wasRunning) { [void] $p.CloseMainWindow() }
            Start-Sleep -Seconds 2
            Get-Process -Name 'Murmur' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        }

        Write-Host 'Installing Murmur for this account'
        $run = Start-Process -FilePath $installer -ArgumentList '/S' -Wait -PassThru
        if ($run.ExitCode -ne 0) { Stop-Install "the installer stopped with code $($run.ExitCode)" }

        $murmur = Join-Path $env:LOCALAPPDATA 'Murmur\Murmur.exe'
        if (-not (Test-Path -LiteralPath $murmur)) { Stop-Install "the installer finished, but $murmur isn't there" }
        Write-Host "Installed $murmur"
        if ($env:MURMUR_NO_OPEN -ne '1' -or $wasRunning.Count -gt 0) { Start-Process -FilePath $murmur }
    } finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}
