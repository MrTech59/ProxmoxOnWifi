#Requires -Version 5.1
<#
.SYNOPSIS
Build the offline Proxmox Wi-Fi bundle on Windows through WSL2 Debian 13.

.DESCRIPTION
Windows wrapper for bundle/build-locally.sh. Native Windows cannot compile the
Linux kernel module (wl.ko), so this script finds a Debian 13 WSL distribution,
installs the required Debian build packages if needed, converts Windows paths,
and runs the official-source build script inside WSL.

The build downloads only from official Debian/Proxmox hosts (deb.debian.org,
security.debian.org, download.proxmox.com) and writes the git-ignored zip to
the repository's dist directory by default.

Environment:
  PWE_WSL_DISTRO  Use this WSL distribution instead of auto-detecting Debian 13
  PWE_NO_PAUSE    In build-locally.cmd: set to 1 to skip the end pause
#>
# Native wsl.exe may print harmless stderr warnings (for example systemd user
# session notices) while succeeding; keep native stderr from terminating the
# wrapper. All failure paths check $LASTEXITCODE / Fail explicitly.
$ErrorActionPreference = 'Continue'

function Show-Usage {
    $usage = @'
Usage: build-locally.cmd [--work DIR] [--out DIR] [--help]
       powershell -NoProfile -ExecutionPolicy Bypass -File bundle\build-locally.ps1 [options]

Runs bundle/build-locally.sh inside a Debian 13 WSL2 distribution.
Requires Windows 10 2004+ or Windows 11 with WSL2 and a Debian 13 (trixie)
distribution installed (install from an elevated PowerShell: wsl --install -d Debian).

Options:
  --work DIR   Scratch/cache root in WSL (default: /var/tmp/pwe-local-bundle)
  --out DIR    Output directory for the zip (default: <repo>\dist)
  --help       Show this help

Windows paths passed to --work or --out are translated for WSL automatically.
Environment:
  PWE_WSL_DISTRO  WSL distribution to use instead of auto-detecting Debian 13
  PWE_NO_PAUSE    .cmd only: set to 1 to skip pause at the end
'@
    Write-Host $usage
}

function Fail {
    param([string]$Message)
    [Console]::Error.WriteLine("build-locally.ps1: error: $Message")
    exit 1
}

function Get-WslDistroNames {
    $raw = @(& wsl.exe -l -q)
    $rc = $LASTEXITCODE
    if ($rc -ne 0) {
        return @()
    }
    $names = @()
    foreach ($line in $raw) {
        # wsl.exe -l -q can emit UTF-16LE-looking output with embedded NULs.
        $clean = ($line -replace "`0", '').Trim()
        if ($clean) {
            $names += $clean
        }
    }
    return $names
}

function Get-WslDistroInfo {
    param([string]$Name)
    $raw = @(& wsl.exe -d $Name -- /bin/cat /etc/os-release 2>$null)
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    $map = @{}
    foreach ($line in $raw) {
        $clean = ($line -replace "`0", '').Trim()
        if ($clean -match '^([A-Z][A-Z0-9_]*)=(.*)$') {
            $key = $Matches[1]
            $val = $Matches[2].Trim()
            if ($val.Length -ge 2 -and (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'")))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
            $map[$key] = $val
        }
    }
    return [pscustomobject]@{
        Name      = $Name
        Id        = $map['ID']
        VersionId = $map['VERSION_ID']
        Pretty    = $map['PRETTY_NAME']
    }
}

function Resolve-WindowsPath {
    param([string]$Path)
    $p = $Path.Trim()
    if ($p.StartsWith('/')) {
        return $p
    }
    try {
        if (-not [System.IO.Path]::IsPathRooted($p)) {
            $p = Join-Path (Get-Location).Path $p
        }
        return [System.IO.Path]::GetFullPath($p)
    } catch {
        Fail "invalid path: $Path ($($_.Exception.Message))"
    }
}

function Convert-WinPathToWsl {
    param([string]$Distro, [string]$Path)
    if ($Path.StartsWith('/')) {
        return $Path
    }
    $forward = $Path.Replace('\', '/')
    $out = @(& wsl.exe -d $Distro -- /usr/bin/wslpath -a -u $forward 2>$null)
    if ($LASTEXITCODE -ne 0 -or $out.Count -eq 0) {
        Fail "cannot convert Windows path to WSL path: $Path"
    }
    $wslPath = (($out[0]) -replace "`0", '').Trim()
    if (-not $wslPath) {
        Fail "cannot convert Windows path to WSL path: $Path"
    }
    return $wslPath
}

$ScriptArgs = @($args)
foreach ($arg in $ScriptArgs) {
    if ($arg -in @('--help', '-h', '/?', '-?')) {
        Show-Usage
        exit 0
    }
}
for ($i = 0; $i -lt $ScriptArgs.Count; $i++) {
    if ($ScriptArgs[$i] -eq '--work' -or $ScriptArgs[$i] -eq '--out') {
        if ($i + 1 -ge $ScriptArgs.Count) {
            Fail "$($ScriptArgs[$i]) needs a directory"
        }
        $i++
    }
}

if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    Fail "wsl.exe was not found. Install WSL2 and Debian 13 from an elevated PowerShell: wsl --install -d Debian (reboot if prompted), then rerun this script."
}

$bundleDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($bundleDir)) {
    $bundleDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$repoRoot = Split-Path -Parent $bundleDir
$localScript = Join-Path $bundleDir 'build-locally.sh'
if (-not (Test-Path -LiteralPath $localScript -PathType Leaf)) {
    Fail "bundle/build-locally.sh not found next to this wrapper (expected under $repoRoot)."
}

# Find a Debian 13 (trixie) WSL distribution.
$distroNames = @(Get-WslDistroNames)
$overrideDistro = $env:PWE_WSL_DISTRO
if ($overrideDistro) {
    $overrideDistro = $overrideDistro.Trim()
}

if ($overrideDistro) {
    $match = $distroNames | Where-Object { $_ -ieq $overrideDistro } | Select-Object -First 1
    if (-not $match) {
        Fail "PWE_WSL_DISTRO='$overrideDistro' was not found. Installed WSL distributions: $($distroNames -join ', ')"
    }
    $info = Get-WslDistroInfo -Name $match
    if ($null -eq $info -or $info.Id -ne 'debian' -or $info.VersionId -notmatch '^13($|\.)') {
        $found = if ($null -eq $info) { 'could not read /etc/os-release' } else { "$($info.Pretty) (ID=$($info.Id), VERSION_ID=$($info.VersionId))" }
        Fail "PWE_WSL_DISTRO='$match' is not Debian 13 (trixie): $found"
    }
    $distro = $match
    $distroPretty = $info.Pretty
} else {
    if ($distroNames.Count -eq 0) {
        Fail "no WSL distributions found. Install WSL2 and Debian 13 from an elevated PowerShell: wsl --install -d Debian (reboot if prompted), then rerun this script."
    }
    $candidates = @()
    $debianFound = @()
    # Probe Debian-named distributions first and stop at the first Debian 13;
    # probing unrelated/distro-store entries can be slow or noisy.
    $orderedNames = @($distroNames | Where-Object { $_ -match '(?i)debian' }) + @($distroNames | Where-Object { $_ -notmatch '(?i)debian' })
    foreach ($name in $orderedNames) {
        $info = Get-WslDistroInfo -Name $name
        if ($null -eq $info) {
            continue
        }
        if ($info.Id -eq 'debian') {
            $debianFound += "$name ($($info.Pretty), VERSION_ID=$($info.VersionId))"
            if ($info.VersionId -match '^13($|\.)') {
                $candidates += [pscustomobject]@{ Name = $name; Info = $info }
                break
            }
        }
    }
    if ($candidates.Count -eq 0) {
        $foundText = if ($debianFound.Count -gt 0) { "Debian distributions found: $($debianFound -join '; ')" } else { "Installed WSL distributions: $($distroNames -join ', ')" }
        Fail "no Debian 13 (trixie) WSL distribution found. $foundText. Install Debian 13 from an elevated PowerShell with: wsl --install -d Debian (reboot if prompted). If Debian 13 is installed under another name, set PWE_WSL_DISTRO=<name>."
    }
    $chosen = $candidates[0]
    $distro = $chosen.Name
    $distroPretty = $chosen.Info.Pretty
}

Write-Host "WSL distro: $distro ($distroPretty)"

# Ensure the Debian build prerequisites are installed inside WSL.
$aptPackages = @('curl', 'ca-certificates', 'build-essential', 'bc', 'dpkg-dev', 'kmod', 'binutils', 'jq', 'perl', 'zip', 'unzip')
& wsl.exe -d $distro -- /usr/bin/dpkg-query -W @aptPackages 1>$null 2>$null
$depsOk = ($LASTEXITCODE -eq 0)
if (-not $depsOk) {
    Write-Host "Installing build prerequisites in WSL distro '$distro' (official Debian archive via apt-get): $($aptPackages -join ' ')"
    & wsl.exe -d $distro -u root -- /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get update
    if ($LASTEXITCODE -ne 0) {
        Fail "apt-get update failed in WSL distro '$distro' (exit $LASTEXITCODE)"
    }
    $installArgs = @('-d', $distro, '-u', 'root', '--', '/usr/bin/env', 'DEBIAN_FRONTEND=noninteractive', '/usr/bin/apt-get', 'install', '-y', '--no-install-recommends') + $aptPackages
    & wsl.exe @installArgs
    if ($LASTEXITCODE -ne 0) {
        Fail "apt-get install failed in WSL distro '$distro' (exit $LASTEXITCODE)"
    }
    & wsl.exe -d $distro -- /usr/bin/dpkg-query -W @aptPackages 1>$null 2>$null
    if ($LASTEXITCODE -ne 0) {
        Fail "build prerequisites are still missing after apt-get install in WSL distro '$distro'"
    }
}

# Translate Windows --work/--out paths and forward all arguments to the bash builder.
$bashArgs = @()
$outDisplay = Join-Path $repoRoot 'dist'
for ($i = 0; $i -lt $ScriptArgs.Count; $i++) {
    $arg = $ScriptArgs[$i]
    if ($arg -eq '--work' -or $arg -eq '--out') {
        if ($i + 1 -ge $ScriptArgs.Count) {
            Fail "$arg needs a directory"
        }
        $resolved = Resolve-WindowsPath -Path $ScriptArgs[$i + 1]
        if ($arg -eq '--out') {
            $outDisplay = $resolved
        }
        $bashArgs += $arg
        $bashArgs += (Convert-WinPathToWsl -Distro $distro -Path $resolved)
        $i++
    } else {
        $bashArgs += $arg
    }
}

$scriptWsl = Convert-WinPathToWsl -Distro $distro -Path $localScript
$runArgs = @('-d', $distro, '--', '/bin/bash', $scriptWsl) + $bashArgs
& wsl.exe @runArgs
$rc = $LASTEXITCODE
if ($rc -ne 0) {
    [Console]::Error.WriteLine("build-locally.ps1: build failed (exit $rc)")
    exit $rc
}

Write-Host "Output directory: $outDisplay"
exit 0
