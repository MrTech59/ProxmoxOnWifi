#Requires -Version 5.1
<#
.SYNOPSIS
    Boot a QEMU x86_64 VM matching the Mac mini (Late 2014) baseline specs
    for Proxmox Wi-Fi Edition installer testing.

.DESCRIPTION
    - 2 vCPU cores, 8 GB RAM
    - No virtual disk attached
    - Boots from the supplied Proxmox Wi-Fi ISO via -cdrom
    - Attempts to provide Wi-Fi access in this order:
        1. USB Wi-Fi dongle passthrough (preferred)
        2. TAP adapter bridged to the host wireless adapter
        3. QEMU user-mode NAT fallback (documented limitation)

    The VM runs headless with serial output captured to the artifacts
    directory.  The GRUB menu is navigated over the QEMU monitor so the
    serial-console installer entry is selected automatically.

.PARAMETER IsoPath
    Path to the Proxmox Wi-Fi ISO.

.PARAMETER ArtifactsDir
    Directory where command-line, serial log, and summary are written.

.PARAMETER QemuExe
    Path to qemu-system-x86_64.exe.  Defaults to the Scoop shim if present,
    otherwise resolves from PATH.

.PARAMETER WaitSeconds
    Seconds to wait for the installer to appear after selecting the
    serial-console entry.

.PARAMETER MonitorPort
    TCP port for the QEMU monitor used to send GRUB keystrokes.

.PARAMETER ForceUserNetworking
    Always use QEMU user-mode NAT instead of attempting USB/TAP passthrough.
#>
[CmdletBinding()]
param(
    [string]$IsoPath = 'G:\Dev\ProxmoxWifiEdition\ISO\ISO3\proxmox-wifi-iso3.iso',
    [string]$ArtifactsDir = 'C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0aaae48d-00ab-4e52-8374-49de8d47a2a7',
    [string]$QemuExe = '',
    [int]$WaitSeconds = 180,
    [int]$PostKernelWaitSeconds = 120,
    [int]$MonitorPort = 55555,
    [switch]$ForceUserNetworking
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptName = 'run-qemu-macmini2014-vm.ps1'

function Write-Log {
    param([string]$Message)
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    "[$ts] $Message" | Write-Host
}

function Resolve-Qemu {
    if ($QemuExe -and (Test-Path $QemuExe)) { return $QemuExe }
    $scoop = 'C:\Users\Connor\scoop\apps\qemu\current\qemu-system-x86_64.exe'
    if (Test-Path $scoop) { return $scoop }
    $fromPath = Get-Command qemu-system-x86_64.exe -ErrorAction SilentlyContinue
    if ($fromPath) { return $fromPath.Source }
    throw 'qemu-system-x86_64.exe not found. Install QEMU or pass -QemuExe.'
}

function Test-IsoSha256 {
    param([string]$Path)
    $expected = '47350983b1a2af7d8b23f0f5d04f245c0ca482bdee268e212e4f4ba2a2a0b33a'
    $actual = (Get-FileHash $Path -Algorithm SHA256).Hash.ToLower()
    if ($actual -ne $expected) {
        throw "ISO SHA256 mismatch: expected $expected, got $actual"
    }
    return $actual
}

function Find-UsbWiFiDongle {
    # Look for USB devices whose friendly name or hardware IDs suggest Wi-Fi.
    $patterns = 'WiFi','Wireless','WLAN','802.11','Realtek.*Wireless','TP-Link','Edimax','D-Link','ASUS.*USB.*Wireless','Netgear.*Wireless'
    $devs = Get-PnpDevice -Class USB -ErrorAction SilentlyContinue |
        Where-Object Status -eq 'OK' |
        Where-Object FriendlyName -Match ($patterns -join '|')
    return $devs
}

function Get-UsbVidPid {
    param([string]$InstanceId)
    # InstanceId looks like USB\VID_1234&PID_5678\...
    if ($InstanceId -match 'VID_([0-9A-F]{4})&PID_([0-9A-F]{4})') {
        return @{ VendorId = $Matches[1]; ProductId = $Matches[2] }
    }
    return $null
}

function Find-TapAdapter {
    return Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue |
        Where-Object InterfaceDescription -Match 'TAP-Windows|TAP-ProtonVPN'
}

function Send-MonitorCommands {
    param([int]$Port, [string[]]$Commands)
    $client = $null
    $writer = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient('127.0.0.1', $Port)
        $stream = $client.GetStream()
        $writer = New-Object System.IO.StreamWriter($stream, [System.Text.Encoding]::ASCII)
        $writer.AutoFlush = $true
        # Wait for QEMU monitor banner
        Start-Sleep -Milliseconds 200
        foreach ($cmd in $Commands) {
            $writer.WriteLine($cmd)
        }
    } finally {
        if ($writer) { $writer.Dispose() }
        if ($client) { $client.Dispose() }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

New-Item -ItemType Directory -Path $ArtifactsDir -Force | Out-Null
$serialLog = Join-Path $ArtifactsDir 'qemu-serial.log'
$cmdFile   = Join-Path $ArtifactsDir 'qemu-command.txt'
$summaryFile = Join-Path $ArtifactsDir 'vm-summary.txt'

$qemu = Resolve-Qemu
Write-Log "QEMU: $qemu"
Write-Log "ISO:  $IsoPath"

if (-not (Test-Path $IsoPath)) { throw "ISO not found: $IsoPath" }
$sha = Test-IsoSha256 $IsoPath
Write-Log "ISO SHA256 verified: $sha"

# Build network block.
$networkArgs = @()
$wifiNotes = [System.Collections.Generic.List[string]]::new()

$usbWifi = Find-UsbWiFiDongle
if ((-not $ForceUserNetworking) -and $usbWifi) {
    $ids = Get-UsbVidPid $usbWifi[0].InstanceId
    if ($ids) {
        $networkArgs = @('-usb', "-device usb-host,vendorid=0x$($ids.VendorId),productid=0x$($ids.ProductId)")
        $wifiNotes.Add("USB Wi-Fi passthrough selected: $($usbWifi[0].FriendlyName) (VID $($ids.VendorId)/PID $($ids.ProductId)).")
        $wifiNotes.Add('NOTE: QEMU usb-host on Windows normally requires Administrator rights and a libusb-compatible driver.')
    }
}

$tap = Find-TapAdapter
if ((-not $ForceUserNetworking) -and (-not $usbWifi) -and $tap) {
    $ifname = $tap[0].Name
    $networkArgs = @('-netdev', "tap,id=net0,ifname=$ifname", '-device', 'e1000,netdev=net0')
    $wifiNotes.Add("TAP adapter found: $ifname. Bridged wireless configuration requires host Wi-Fi to be enabled.")
}

if (-not $networkArgs) {
    $networkArgs = @('-netdev', 'user,id=net0', '-device', 'e1000,netdev=net0')
    $wifiNotes.Add('No USB Wi-Fi dongle detected and no TAP adapter configured.')
    $wifiNotes.Add('Falling back to QEMU user-mode NAT. Traffic leaves via the host default route.')
    $wifiNotes.Add('If the host is connected to a Wi-Fi network, the VM can reach Wi-Fi-hosted resources via NAT.')
}

# Forward slashes avoid escaping issues when QEMU parses the path.
$isoForward = $IsoPath -replace '\\', '/'
$serialForward = $serialLog -replace '\\', '/'

$qemuArgs = @(
    '-accel', 'tcg',
    '-cpu', 'qemu64',
    '-smp', '2',
    '-m', '8192',
    '-cdrom', $isoForward,
    '-boot', 'd',
    '-display', 'none',
    '-serial', "file:$serialForward",
    '-monitor', "tcp:127.0.0.1:$MonitorPort,server,nowait",
    '-no-reboot',
    '-name', 'ProxmoxWiFi-MacMini2014'
) + $networkArgs

# Do NOT attach any disk: no -hda / -drive arguments are present.

$commandLine = "$qemu $($qemuArgs -join ' ')"
$commandLine | Set-Content -Path $cmdFile -Encoding UTF8
Write-Log "Command line written to $cmdFile"

# Remove stale serial log so the wait loop does not read old content.
if (Test-Path $serialLog) { Remove-Item $serialLog -Force }

$proc = Start-Process -FilePath $qemu -ArgumentList $qemuArgs -NoNewWindow -PassThru
Write-Log "QEMU PID $($proc.Id) started"

# Wait for the GRUB menu to appear on the serial log.
$grubFound = $false
$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline -and -not $grubFound) {
    Start-Sleep -Milliseconds 500
    if (Test-Path $serialLog) {
        $content = Get-Content $serialLog -Raw -ErrorAction SilentlyContinue
        if ($content -match 'Install Proxmox VE') {
            $grubFound = $true
        }
    }
}

if (-not $grubFound) {
    Write-Log 'GRUB menu did not appear on serial console within 90 seconds.'
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    throw 'GRUB menu not observed'
}
Write-Log 'GRUB menu detected; selecting serial-console installer entry'

# Navigate to third entry: Install Proxmox VE (Terminal UI, Serial Console)
Send-MonitorCommands -Port $MonitorPort -Commands @('sendkey down','sendkey down','sendkey ret')

# Wait for the installer kernel to start emitting timestamped messages.
# We intentionally avoid matching the GRUB menu text ("Install Proxmox VE")
# because that appears before any OS is loaded.
$installerFound = $false
$deadline = (Get-Date).AddSeconds($WaitSeconds)
$kernelRegex = 'Linux version \d+\.\d+\.\d+-\d+-pve|BOOT_IMAGE=/boot/linux26|Loading Linux|proxtui|pve-manager'
while ((Get-Date) -lt $deadline -and -not $installerFound) {
    Start-Sleep -Milliseconds 500
    $content = Get-Content $serialLog -Raw -ErrorAction SilentlyContinue
    if ($content -match $kernelRegex) {
        $installerFound = $true
    }
}

# Let the kernel/initrd reach the installer TUI so the log shows the
# Proxmox boot sequence beyond the initial banner.
$waitAfter = if ($installerFound) { $PostKernelWaitSeconds } else { 10 }
Start-Sleep -Seconds $waitAfter
Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
$proc.WaitForExit(5000) | Out-Null
Write-Log 'QEMU process stopped'

# Build summary.
$logTail = Get-Content $serialLog -Tail 80 -ErrorAction SilentlyContinue
$summary = @(
    "Hypervisor: QEMU (qemu-system-x86_64)"
    "Mac mini 2014 baseline: 2 vCPU cores (-smp 2), 8 GB RAM (-m 8192)"
    "Storage disk: NONE (no -hda / -drive attached)"
    "Boot media: $IsoPath"
    "ISO SHA256: $sha"
    "Full command line:"
    "  $qemu $($qemuArgs -join ' ')"
    ""
    "Wi-Fi access notes:"
) + $wifiNotes + @(
    ""
    "Serial log tail (last 80 lines):"
) + $logTail

$summary | Set-Content -Path $summaryFile -Encoding UTF8
Write-Log "Summary written to $summaryFile"

if ($installerFound) {
    Write-Log 'PASS: Proxmox installer boot evidence observed on serial console.'
} else {
    Write-Log 'WARN: Installer-specific strings were not detected; review serial log.'
}

return [PSCustomObject]@{
    QemuExe      = $qemu
    Arguments    = $qemuArgs
    CommandFile  = $cmdFile
    SerialLog    = $serialLog
    SummaryFile  = $summaryFile
    IsoSha256    = $sha
    InstallerObserved = $installerFound
}
