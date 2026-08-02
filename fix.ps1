<#
.SYNOPSIS
  Find a Devialet Phantom pair on the LAN and recover it from the "no audio after
  pairing" fault by restarting both speakers WITHOUT splitting the pair.

.EXAMPLE
  .\fix.ps1                 # discover, diagnose, confirm, restart, wait
  .\fix.ps1 -Yes            # no confirmation prompt
  .\fix.ps1 -DryRun         # diagnose only, change nothing
  .\fix.ps1 -SpeakerHosts 192.168.1.10,192.168.1.11

.NOTES
  Windows PowerShell 5.1 and PowerShell 7+. No modules required.
  Windows cannot browse mDNS service types, so discovery scans the local /24 for
  the IP Control API. Use -SpeakerHosts to skip the scan.
  If scripts are blocked:  powershell -ExecutionPolicy Bypass -File .\fix.ps1
#>

[CmdletBinding()]
param(
    [string[]]$SpeakerHosts,
    [switch]$Yes,
    [switch]$DryRun,
    [int]$Wait = 240          # seconds; ~4 min observed from restart to both audible
)

$ErrorActionPreference = 'Continue'
$API = '/ipcontrol/v1'

function Show-Banner($msg) {
    Write-Host ''
    Write-Host ('=' * 72)
    Write-Host $msg
    Write-Host ('=' * 72)
}

function Get-Api($SpeakerHost, $Path, $TimeoutSec = 5) {
    try {
        return Invoke-RestMethod -Uri "http://$SpeakerHost$API$Path" -TimeoutSec $TimeoutSec -ErrorAction Stop
    } catch { return $null }
}

function Invoke-ApiPost($SpeakerHost, $Path, $TimeoutSec = 8) {
    try {
        return Invoke-RestMethod -Uri "http://$SpeakerHost$API$Path" -Method Post -Body '{}' `
            -ContentType 'application/json' -TimeoutSec $TimeoutSec -ErrorAction Stop
    } catch { return $null }
}

function Test-Alive($SpeakerHost) {
    return $null -ne (Get-Api $SpeakerHost '/devices/current' 2)
}

function Find-Speakers {
    # Fast async TCP sweep of the local /24 for port 80, then confirm the API.
    $ip = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
          Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
          Sort-Object -Property SkipAsSource | Select-Object -First 1
    if (-not $ip) { return @() }

    $prefix = ($ip.IPAddress -split '\.')[0..2] -join '.'
    Write-Host "  scanning $prefix.0/24 for the IP Control API ..."

    $clients = @{}
    foreach ($i in 1..254) {
        $addr = "$prefix.$i"
        $c = New-Object System.Net.Sockets.TcpClient
        try { $clients[$addr] = @{ Client = $c; Async = $c.BeginConnect($addr, 80, $null, $null) } }
        catch { $c.Close() }
    }
    Start-Sleep -Milliseconds 1200

    $open = @()
    foreach ($addr in $clients.Keys) {
        $e = $clients[$addr]
        try { if ($e.Client.Connected) { $open += $addr } } catch { }
        try { $e.Client.Close() } catch { }
    }

    $found = @()
    foreach ($addr in $open) {
        if (Get-Api $addr '/devices/current' 3) { $found += $addr }
    }
    return $found
}

# ------------------------------------------------------------------ 1. discover
Show-Banner '1. FINDING SPEAKERS'
if ($SpeakerHosts) {
    $targets = $SpeakerHosts
} else {
    $targets = Find-Speakers
}
if (-not $targets -or $targets.Count -eq 0) {
    Write-Host '  none found. Are you on the same network as the speakers?'
    Write-Host '  Bypass discovery with: .\fix.ps1 -SpeakerHosts 192.168.1.10,192.168.1.11'
    exit 1
}

# ------------------------------------------------------------------ 2. diagnose
Show-Banner '2. CURRENT STATE'
$reachable = @()
foreach ($h in $targets) {
    $d = Get-Api $h '/devices/current'
    if (-not $d) { Write-Host ('  {0,-16} UNREACHABLE' -f $h); continue }
    $s = Get-Api $h '/systems/current'
    $role = if ($d.isSystemLeader) { 'LEADER  ' } else { 'follower' }
    $members = if ($s.devices) { $s.devices.Count } else { 0 }
    Write-Host ('  {0,-16} {1,-16} {2,-11} {3} fw {4,-14} system={5}/{6}' -f `
        $d.serial, $h, $d.role, $role, $d.release.canonicalVersion, $s.systemType, $members)
    $reachable += $h
}
if ($reachable.Count -eq 0) { Write-Host '  nothing answered over HTTP.'; exit 1 }

$first = $reachable[0]
$sys = Get-Api $first '/systems/current'
$cur = Get-Api $first '/groups/current/sources/current'
$vol = Get-Api $first '/groups/current/sources/current/soundControl/volume'

$paired = ($sys.systemType -eq 'stereo')
$fault  = ($null -eq $cur.source.sourceId)

Write-Host ''
if (-not $fault) {
    $si = $cur.streamInfo
    $live = if ($si.samplingRate) { "YES ($($si.samplingRate)Hz $($si.bitDepth)bit $($si.channels))" } else { 'no' }
    Write-Host "  current source : $($cur.source.type) ($($cur.playingState))"
    Write-Host "  volume         : $($vol.volume)"
    Write-Host "  decoding a real stream: $live"
} else {
    Write-Host '  current source : *** NONE ***   <- fault signature present'
    Write-Host "  volume         : $($vol.error.code)"
}
Write-Host ("  paired         : " + $(if ($paired) { 'yes (stereo)' } else { 'NO' }))

if (-not $paired) {
    Write-Host ''
    Write-Host '  NOTE: not currently a stereo pair. This recovery is for a PAIRED system.'
    Write-Host '  Create the pair in the Devialet app FIRST, then run this. Never split a'
    Write-Host '  pair to fix it -- that is what makes the fault unrecoverable.'
}
if (-not $fault) {
    Write-Host ''
    Write-Host '  NOTE: a source is already selected, so the usual fault signature is absent.'
    Write-Host '  If you still hear nothing, restart anyway -- the API cannot see whether'
    Write-Host '  audio is actually reaching the drivers.'
}

if ($DryRun) { Write-Host ''; Write-Host '  -DryRun: stopping here, nothing changed.'; exit 0 }

# ------------------------------------------------------------------- 3. restart
Show-Banner '3. RESTART (pair left intact)'
Write-Host ('  will restart: ' + ($reachable -join ', '))
if (-not $Yes) {
    $ans = Read-Host '  proceed? [Y/n]'
    if ($ans -match '^[nN]') { Write-Host '  aborted.'; exit 1 }
}
foreach ($h in $reachable) {
    Invoke-ApiPost $h '/devices/current/restart' | Out-Null
    Write-Host "  restart sent -> $h"
}

# --------------------------------------------------------------------- 4. wait
Show-Banner '4. WAITING FOR SPEAKERS TO COME BACK'
# The speakers keep serving for a few seconds after accepting the restart, so a
# naive "poll until reachable" returns immediately. Require them to go down first,
# then come back for several consecutive checks.
$streak = 0; $seenDown = $false; $deadline = (Get-Date).AddSeconds(300)
while ((Get-Date) -lt $deadline) {
    $up = 0
    foreach ($h in $reachable) { if (Test-Alive $h) { $up++ } }
    if ($up -lt $reachable.Count) { $seenDown = $true; $streak = 0 }
    elseif ($seenDown) { $streak++ }
    if ($streak -ge 4) { break }
    $note = if (-not $seenDown) { '  (waiting for shutdown)' } else { '' }
    Write-Host -NoNewline ("`r    $up/$($reachable.Count) up$note        ")
    Start-Sleep -Seconds 3
}
Write-Host ''
if ($streak -lt 4) { Write-Host '  timed out. Check power/network and re-run.'; exit 1 }
Write-Host '  all speakers back online'

# --------------------------------------------------------------- 5. audio onset
Show-Banner '5. WAITING FOR AUDIO'
Write-Host '  Speakers rejoin in ~30s but AUDIO LAGS BY MINUTES, and the two sides start at'
Write-Host '  different times -- one channel playing alone is normal here. The API cannot'
Write-Host '  detect audio, so this is just a timer. Listen.'
Write-Host ''
$t0 = Get-Date
while (((Get-Date) - $t0).TotalSeconds -lt $Wait) {
    $c = Get-Api $first '/groups/current/sources/current' 3
    $st = if ($c.source.sourceId) { "$($c.source.type) / $($c.playingState)" } else { 'NONE' }
    if ($c.streamInfo.samplingRate) { $st += ' / stream=live' }
    Write-Host -NoNewline ("`r    +{0,3}s  {1}          " -f [int]((Get-Date) - $t0).TotalSeconds, $st)
    Start-Sleep -Seconds 5
}
Write-Host ''

# --------------------------------------------------------------------- 6. done
Show-Banner '6. DONE'
$cur = Get-Api $first '/groups/current/sources/current'
$vol = Get-Api $first '/groups/current/sources/current/soundControl/volume'
if ($cur.source.sourceId) {
    Write-Host "  current source : $($cur.source.type) ($($cur.playingState))   volume $($vol.volume)"
} else {
    Write-Host '  current source : NONE  -- still faulted'
}
Write-Host ''
Write-Host '  Listen now. If both speakers are playing, you are done.'
Write-Host '  If still silent, wait another couple of minutes -- the onset lag is long.'
Write-Host ''
Write-Host '  To keep it working:'
Write-Host '    - do NOT split the pair to troubleshoot; that makes it unrecoverable'
Write-Host '    - do NOT switch source (casting Spotify to a working pair re-breaks it)'
Write-Host '    - after any power interruption, expect to run this again'
