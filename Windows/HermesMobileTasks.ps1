# Shared by Install-HermesMobile.ps1 and Update-HermesMobile.ps1 (dot-source it). Windows PowerShell 5.1 and 7.

$script:HermesMobileScripts = @{ Bridge = 'hermes_mobile_bridge.py'; Status = 'hermes_status_server.py' }

function Get-HermesMobileProcesses([string]$Root, [string]$Service) {
    # Every process of one service that runs from $Root: the launcher, the venv's python.exe and the interpreter it
    # starts. Matched on the command line as plain text (a path can hold wildcard characters such as [ ]).
    $needles = @($script:HermesMobileScripts[$Service], "-Service $Service")
    @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $line = [string]$_.CommandLine
        $line -and $line.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
            @($needles | Where-Object { $line.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0 -and
            $line.IndexOf('Win32_Process', [StringComparison]::OrdinalIgnoreCase) -lt 0
    })
}

function Stop-HermesMobileTask([string]$Service, [string]$Root, [int]$WaitSeconds = 15) {
    # Stop-ScheduledTask ends the task's own process; make sure nothing of that service is left running from $Root
    # (an orphaned bridge keeps port 9131, the new one can't bind, and /m/ping is answered by the OLD code).
    # Returns the ids it had to kill.
    Stop-ScheduledTask -TaskName "HermesMobile$Service" -ErrorAction SilentlyContinue
    $until = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $until -and (Get-HermesMobileProcesses $Root $Service).Count) { Start-Sleep -Milliseconds 500 }
    $left = @(Get-HermesMobileProcesses $Root $Service)
    foreach ($p in $left) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    @($left | ForEach-Object { $_.ProcessId })
}

function Get-HermesMobileListener([int]$Port) {
    # The process listening on 127.0.0.1:$Port, or $null (also when Get-NetTCPConnection isn't available).
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { return $null }
    Get-CimInstance Win32_Process -Filter ("ProcessId = {0}" -f [int]$c.OwningProcess) -ErrorAction SilentlyContinue
}
