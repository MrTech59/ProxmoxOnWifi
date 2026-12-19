#Requires -Version 5.1
<#
.SYNOPSIS
Build the Proxmox Wi-Fi bundle on Windows through WSL2 Debian 13.

.DESCRIPTION
Windows front door for bundle/build-locally.sh. Interactive runs prompt for the
workflow (Proxmox VE host bundle or normal Linux distro bundle) before any WSL
probe, package install or build step. In this phase only the Proxmox workflow
is implemented; selecting the normal distro workflow reports that it is not
implemented yet and exits without touching WSL or the repository.

For the Proxmox workflow native Windows cannot compile the Linux kernel module
(wl.ko), so this script finds a Debian 13 WSL distribution, installs the
required Debian build packages if needed, converts Windows paths, and runs the
official-source build script inside WSL.

Environment:
  PWE_TARGET       proxmox|distro default workflow when --target is omitted
  PWE_WSL_DISTRO   WSL distribution to use instead of auto-detecting Debian 13
  PWE_NO_PAUSE     In build-locally.cmd: set to 1 to skip the end pause
#>
# Native wsl.exe may print harmless stderr warnings (for example systemd user
# session notices) while succeeding; keep native stderr from terminating the
# wrapper. All failure paths check $LASTEXITCODE / Fail explicitly.
$ErrorActionPreference = 'Continue'

function Show-Usage {
    $usage = @'
Usage: build-locally.cmd [--target proxmox|distro] [--work DIR] [--out DIR] [--help]
       powershell -NoProfile -ExecutionPolicy Bypass -File bundle\build-locally.ps1 [options]

Builds the Wi-Fi bundle. Interactive runs without --target/PWE_TARGET prompt for
the workflow before any WSL probe, package install or build step. Non-interactive
runs default to proxmox to preserve existing automation.

Workflows:
  proxmox  Proxmox VE host bundle (implemented; runs inside Debian 13 WSL2).
           Requires Windows 10 2004+ or Windows 11 with WSL2 and a Debian 13
           (trixie) distribution installed (elevated PowerShell: wsl --install -d Debian).
  distro   Normal Linux distro bundle (Tier 1 Debian/Ubuntu; runs on the target
           Linux host, not on Windows).

Options:
  --target MODE  Workflow: proxmox (default) or distro (not implemented yet)
  --work DIR     Proxmox mode scratch/cache root in WSL (default: /var/tmp/pwe-local-bundle)
  --out DIR      Proxmox mode output directory (default: <repo>\dist)
  --help         Show this help

Windows paths passed to --work or --out are translated for WSL automatically.
Environment:
  PWE_TARGET      Default workflow when --target is omitted (proxmox|distro)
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

function Normalize-Target {
    param([string]$Value)
    switch ($Value.Trim().ToLowerInvariant()) {
        'proxmox' { return 'proxmox' }
        'distro' { return 'distro' }
        default { Fail "invalid target '$Value' (expected proxmox or distro)" }
    }
}

function Prompt-Target {
    Write-Host ""
    Write-Host "Proxmox Wi-Fi Edition - build workflow"
    Write-Host "What are you building for?"
    Write-Host "  1) Proxmox VE host bundle (existing pinned workflow) [default]"
    Write-Host "  2) Normal Linux distro bundle (Tier 1 Debian/Ubuntu; run on target host)"
    while ($true) {
        $choice = Read-Host "Select [1/2] (default 1)"
        if ([string]::IsNullOrWhiteSpace($choice)) {
            return 'proxmox'
        }
        switch ($choice.Trim().ToLowerInvariant()) {
            '1' { return 'proxmox' }
            'proxmox' { return 'proxmox' }
            'p' { return 'proxmox' }
            '2' { return 'distro' }
            'distro' { return 'distro' }
            'normal' { return 'distro' }
            'linux' { return 'distro' }
            'n' { return 'distro' }
            default { Write-Host "Invalid selection '$choice'; enter 1 or 2." }
        }
    }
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

# Parse --target and validate option syntax before prompting or touching WSL.
$targetRaw = $env:PWE_TARGET
$forwardArgs = @()
for ($i = 0; $i -lt $ScriptArgs.Count; $i++) {
    $arg = $ScriptArgs[$i]
    if ($arg -eq '--target') {
        if ($i + 1 -ge $ScriptArgs.Count) {
            Fail "--target needs a value (proxmox|distro)"
        }
        $targetRaw = $ScriptArgs[$i + 1]
        $i++
    } elseif ($arg -like '--target=*') {
        $targetRaw = $arg.Substring(9)
        if ([string]::IsNullOrWhiteSpace($targetRaw)) {
            Fail "--target needs a value (proxmox|distro)"
        }
    } elseif ($arg -eq '--work' -or $arg -eq '--out') {
        if ($i + 1 -ge $ScriptArgs.Count) {
            Fail "$arg needs a directory"
        }
        $forwardArgs += $arg
        $forwardArgs += $ScriptArgs[$i + 1]
        $i++
    } else {
        $forwardArgs += $arg
    }
}

if ($null -eq $targetRaw) {
    $targetRaw = ''
} else {
    $targetRaw = $targetRaw.Trim()
}

if ($targetRaw) {
    $target = Normalize-Target -Value $targetRaw
} else {
    $isInteractive = $true
    try {
        $isInteractive = -not [Console]::IsInputRedirected
    } catch {
        $isInteractive = $false
    }
    if ($isInteractive) {
        $target = Prompt-Target
    } else {
        [Console]::Error.WriteLine("build-locally.ps1: no --target/PWE_TARGET and stdin is not a terminal; defaulting to proxmox")
        $target = 'proxmox'
    }
}

if ($target -eq 'distro') {
    [Console]::Error.WriteLine("build-locally.ps1: error: the normal Linux distro workflow must run on the target Debian/Ubuntu host with its kernel headers and APT sources; run: bash bundle/build-locally.sh --target distro there. This Windows wrapper supports the Proxmox VE workflow (--target proxmox).")
    exit 1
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
$bashArgs = @('--target', $target)
$outDisplay = Join-Path $repoRoot 'dist'
for ($i = 0; $i -lt $forwardArgs.Count; $i++) {
    $arg = $forwardArgs[$i]
    if ($arg -eq '--work' -or $arg -eq '--out') {
        if ($i + 1 -ge $forwardArgs.Count) {
            Fail "$arg needs a directory"
        }
        $resolved = Resolve-WindowsPath -Path $forwardArgs[$i + 1]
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
