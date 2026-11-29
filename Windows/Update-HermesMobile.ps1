# Swap a staged Hermes Mobile build into place on this Windows machine once Hermes is idle, then restart and check.
# Usage: Update-HermesMobile.ps1 -Staged <dir with Bridge, Status, Windows> [-WaitMinutes 180] [-Force] [-KeepStaged]
#        Update-HermesMobile.ps1 -Staged <dir> -CheckOnly   checks the staged copy and asks once whether Hermes is idle,
#                                                           changes nothing (it doesn't write the log either)
# Run it as a one-shot scheduled task with LogonType S4U (Windows OpenSSH kills children when the session closes, and an
# Interactive task never logs). Always pass -Staged: it's mandatory, and a task without it hangs on a hidden prompt.
# Works in Windows PowerShell 5.1 and PowerShell 7. Logs (UTF-8) to %LOCALAPPDATA%\hermes\mobile\update.log.
#
# Idle means the running gateway's own count is 0 (asked live, so a stale gateway_state.json can't hold the update
# forever), three readings in a row. It gives up after -WaitMinutes and says why. -Force skips the wait: use it only
# after confirming no reply is running, because restarting the bridge drops the phone's live stream.
# The staged folder is deleted after a successful swap when its name ends in .staged (unless -KeepStaged).
param(
    [Parameter(Mandatory)][string]$Staged,
    [int]$WaitMinutes = 180,
    [switch]$Force,
    [switch]$KeepStaged,
    [switch]$CheckOnly,
    [int]$BridgePort = 9131,
    [int]$StatusPort = 9230
)
$ErrorActionPreference = 'Stop'
$live = Join-Path $env:LOCALAPPDATA 'HermesMobileCompanion'
$hermesHome = if ($env:HERMES_HOME) { $env:HERMES_HOME } else { Join-Path $env:LOCALAPPDATA 'hermes' }
$logDir = Join-Path $hermesHome 'mobile'
$log = Join-Path $logDir 'update.log'
$utf8 = New-Object Text.UTF8Encoding($false)
if (-not $CheckOnly -and -not (Test-Path -LiteralPath $logDir)) { [void](New-Item -ItemType Directory -Path $logDir) }
# Older updaters wrote this log as UTF-16 and then appended UTF-8 to it, which no tool reads back. Start a clean one.
if (-not $CheckOnly -and (Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -ge 2) {
    $head = New-Object byte[] 2
    $fs = [IO.File]::OpenRead($log); try { [void]$fs.Read($head, 0, 2) } finally { $fs.Dispose() }
    if ($head[0] -eq 0xFF -and $head[1] -eq 0xFE) { Move-Item -LiteralPath $log -Destination "$log.utf16-old" -Force }
}
# Tee-Object -Encoding doesn't exist in 5.1, so write the file directly; always UTF-8 without a BOM.
function Say([string]$m) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m"
    Write-Output $line
    if (-not $CheckOnly) { [IO.File]::AppendAllText($log, $line + "`r`n", $utf8) }
}

try { $Staged = (Resolve-Path -LiteralPath $Staged).ProviderPath } catch { Say "staged folder $Staged doesn't exist; nothing changed"; exit 2 }
$Staged = $Staged.TrimEnd('\')
if ([IO.Path]::GetFullPath($Staged) -eq [IO.Path]::GetFullPath($live)) { Say "-Staged is the live folder itself; nothing changed"; exit 2 }
$missing = @('Bridge\hermes_mobile_bridge.py', 'Bridge\gateway_idle.py', 'Status\hermes_status_server.py',
             'Windows\Start-HermesMobile.ps1', 'Windows\HermesMobileTasks.ps1') |
           Where-Object { -not (Test-Path -LiteralPath (Join-Path $Staged $_)) }
if ($missing) { Say "staged folder $Staged is incomplete (missing $($missing -join ', ')); nothing changed"; exit 2 }
. (Join-Path $Staged 'Windows\HermesMobileTasks.ps1')
$release = Join-Path $Staged 'RELEASE.txt'
$what = if (Test-Path -LiteralPath $release) { "release $("$(Get-Content -LiteralPath $release -TotalCount 1)".Trim())" } else { 'a build without RELEASE.txt' }

if ($CheckOnly) {
    Say "check only: staged $Staged ($what) is complete; live copy $live"
    foreach ($service in 'Bridge','Status') {
        Say ("  {0} processes running from the live copy: {1}" -f $service,
             ((Get-HermesMobileProcesses $live $service | ForEach-Object { "$($_.ProcessId) $($_.Name)" }) -join ', '))
    }
    $owner = Get-HermesMobileListener $BridgePort
    Say ("  port {0}: {1}" -f $BridgePort, $(if ($owner) { "process $($owner.ProcessId), started $($owner.CreationDate)" } else { 'nobody listening' }))
    $ErrorActionPreference = 'Continue'
    & (Join-Path $Staged 'Windows\Start-HermesMobile.ps1') -Service Idle --once | ForEach-Object { Say "  idle check: $_" }
    exit $LASTEXITCODE
}

if ($Force) {
    Say "update staged from $Staged ($what); -Force: not waiting for Hermes to be idle"
} else {
    Say "update staged from $Staged ($what); waiting for Hermes to be idle (up to $WaitMinutes min)"
    # The staged copy's launcher runs the check on Hermes's own Python. Everything it says goes to the log; it writes
    # to stdout only, so 5.1 never sees native stderr. Exit 0 = idle, 1 = gave up (its last line says why).
    $ErrorActionPreference = 'Continue'
    & (Join-Path $Staged 'Windows\Start-HermesMobile.ps1') -Service Idle --wait-minutes $WaitMinutes | ForEach-Object { Say "  $_" }
    $idleCode = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($idleCode -ne 0) { Say "not idle (exit $idleCode); nothing changed"; exit 1 }
}

$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$old = "$live.old-$stamp"
$swapAt = Get-Date

function Stop-Services([string]$Root) {
    foreach ($service in 'Bridge','Status') {
        $killed = Stop-HermesMobileTask $service $Root
        if ($killed) { Say "stopped leftover $service processes still running from ${Root}: $($killed -join ', ')" }
    }
}

# Put the previous copy back and start it. The failed copy is renamed aside, not deleted: a rename works where a
# recursive delete can trip over one locked file and leave no copy in place at all.
function Restore-Previous {
    Stop-Services $live
    if (Test-Path -LiteralPath $old) {
        if (Test-Path -LiteralPath $live) { Rename-Item -LiteralPath $live -NewName ("HermesMobileCompanion.failed-$stamp") }
        Rename-Item -LiteralPath $old -NewName (Split-Path $live -Leaf)
    }
    Start-ScheduledTask -TaskName HermesMobileBridge -ErrorAction SilentlyContinue
    Start-ScheduledTask -TaskName HermesMobileStatus -ErrorAction SilentlyContinue
}

# Swap. Anything that fails from here puts the previous copy back and starts it again, so the phone is never left
# without a bridge.
try {
    Stop-Services $live
    if (Test-Path -LiteralPath $live) { Rename-Item -LiteralPath $live -NewName (Split-Path $old -Leaf) }
    Copy-Item -LiteralPath $Staged -Destination $live -Recurse
    # Keep what lives only in the installed folder (a key someone put there, notes): a swap must not lose it.
    if (Test-Path -LiteralPath $old) {
        foreach ($item in Get-ChildItem -LiteralPath $old -Force) {
            if ($item.Name -in 'Bridge','Status','Windows','RELEASE.txt') { continue }
            $target = Join-Path $live $item.Name
            if (-not (Test-Path -LiteralPath $target)) {
                Copy-Item -LiteralPath $item.FullName -Destination $target -Recurse
                Say "kept $($item.Name) from the previous copy"
            }
        }
    }
    Start-ScheduledTask -TaskName HermesMobileBridge
    Start-ScheduledTask -TaskName HermesMobileStatus
    Say "swapped in; previous copy kept at $old"
} catch {
    Say "swap failed ($($_.Exception.Message)); restoring the previous copy"
    Restore-Previous
    Say "restored the previous copy"
    exit 1
}

# The new bridge must answer, and it must be the new process: an old one left on the port answers /m/ping too.
$ok = $false
$why = 'nothing answered'
foreach ($i in 1..45) {
    Start-Sleep -Seconds 2
    try { $code = (Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$BridgePort/m/ping" -TimeoutSec 3).StatusCode } catch { $code = 0 }
    if ($code -ne 200) { continue }
    $owner = Get-HermesMobileListener $BridgePort
    if ($owner -and $owner.CreationDate -and $owner.CreationDate -lt $swapAt) {
        $why = "port $BridgePort is held by process $($owner.ProcessId), started before the swap"
        continue
    }
    $ok = $true
    break
}
if (-not $ok) {
    Say "new bridge did not answer ($why); rolling back"
    Restore-Previous
    Say "rolled back to the previous copy; the failed one is at $live.failed-$stamp"
    exit 1
}
Say "bridge answers"
try { [void](Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$StatusPort/" -TimeoutSec 5) }
catch { Say "warning: the status page on port $StatusPort didn't answer yet ($($_.Exception.Message))" }

$ErrorActionPreference = 'Continue'
# Keep the prometheus-phone Hermes plugin current (it tells the agent a message came from the phone).
$note = & (Join-Path $live 'Windows\Start-HermesMobile.ps1') -Service PhoneNote install 2>&1 | Out-String
[IO.File]::AppendAllText($log, $note, $utf8)
Write-Output $note
Say "doctor:"
$doctor = & (Join-Path $live 'Windows\Start-HermesMobile.ps1') -Service Bridge --doctor 2>&1 | Out-String
$ErrorActionPreference = 'Stop'
[IO.File]::AppendAllText($log, $doctor, $utf8)
Write-Output $doctor

# Keep the two newest old copies and the newest failed one, and don't leave the staged copy behind to be mistaken for
# the next build.
foreach ($keep in @(@('HermesMobileCompanion.old-*', 2), @('HermesMobileCompanion.failed-*', 1))) {
    Get-ChildItem -LiteralPath (Split-Path $live) -Directory -Filter $keep[0] | Sort-Object Name -Descending |
        Select-Object -Skip $keep[1] | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}
if (-not $KeepStaged -and (Split-Path $Staged -Leaf) -like '*.staged') {
    try { Remove-Item -LiteralPath $Staged -Recurse -Force; Say "removed the staged copy $Staged" }
    catch { Say "couldn't remove the staged copy $Staged ($($_.Exception.Message))" }
}
Say "done"
