#Requires -Version 5.1
<#
.SYNOPSIS
    Verify artifacts produced by run-qemu-macmini2014-vm.ps1.

.DESCRIPTION
    Checks that the QEMU command line matches the Mac mini 2014 baseline
    (2 vCPUs, 8 GB RAM, ISO boot, no virtual disk) and that the serial
    log shows the VM booted into the Proxmox installer.
#>
[CmdletBinding()]
param(
    [string]$ArtifactsDir = 'C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0aaae48d-00ab-4e52-8374-49de8d47a2a7'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$cmdFile   = Join-Path $ArtifactsDir 'qemu-command.txt'
$serialFile = Join-Path $ArtifactsDir 'qemu-serial.log'
$summaryFile = Join-Path $ArtifactsDir 'vm-summary.txt'

$PASS = 0
$FAIL = 0
function ok($msg)  { $script:PASS++; Write-Host "ok - $msg" }
function bad($msg) { $script:FAIL++; Write-Host "not ok - $msg" -ForegroundColor Red }

if (Test-Path $cmdFile) {
    $cmd = Get-Content $cmdFile -Raw
    ok 'qemu-command.txt exists'
} else {
    $cmd = ''
    bad 'qemu-command.txt missing'
}

if (Test-Path $serialFile) {
    $serial = Get-Content $serialFile -Raw
    ok 'qemu-serial.log exists'
} else {
    $serial = ''
    bad 'qemu-serial.log missing'
}

if (Test-Path $summaryFile) { ok 'vm-summary.txt exists' } else { bad 'vm-summary.txt missing' }

# Command-line checks
if ($cmd -match '-smp\s+2\b') { ok 'command uses -smp 2' } else { bad 'command missing -smp 2' }
if ($cmd -match '-m\s+8192\b') { ok 'command uses -m 8192' } else { bad 'command missing -m 8192' }
if ($cmd -match '-cdrom\s+\S+proxmox-wifi-iso3\.iso') { ok 'command boots from proxmox-wifi-iso3.iso' } else { bad 'command missing expected ISO' }
if ($cmd -notmatch '-hda\s') { ok 'command has no -hda disk' } else { bad 'command unexpectedly contains -hda' }
if ($cmd -notmatch '-drive\s+') { ok 'command has no -drive disk' } else { bad 'command unexpectedly contains -drive' }
if ($cmd -match '-netdev\s+user,id=net0') { ok 'command includes user-mode network' } else { bad 'command missing user-mode network' }

# Boot evidence checks
if ($serial -match 'GNU GRUB') { ok 'serial log shows GNU GRUB' } else { bad 'serial log missing GNU GRUB' }
if ($serial -match 'Linux version \d+\.\d+\.\d+-\d+-pve') { ok 'serial log shows Proxmox VE kernel boot' } else { bad 'serial log missing Proxmox VE kernel' }
if ($serial -match 'Starting the TUI installer') { ok 'serial log shows TUI installer start' } else { bad 'serial log missing TUI installer start' }
if ($serial -match 'could not find any supported hard disks') { ok 'installer reports no disk, as expected' } else { bad 'installer disk error not observed' }

Write-Host "`n$PASS passed, $FAIL failed"
exit $FAIL
