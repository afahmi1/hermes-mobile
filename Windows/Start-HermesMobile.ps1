param(
    [Parameter(Mandatory)][ValidateSet('Bridge','Status','Idle','PhoneNote')][string]$Service,
    [Parameter(ValueFromRemainingArguments)][string[]]$Rest
)
# Runs one companion service on Hermes's Python. The scheduled tasks start it with Windows PowerShell 5.1
# (powershell.exe), so everything here must work there as well as in PowerShell 7.
# -Service Idle runs Bridge/gateway_idle.py (is the gateway idle?), which the updater uses.
# -Service PhoneNote install copies and enables the prometheus-phone Hermes plugin (Bridge/bridge_phone_context.py).
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (-not $env:HERMES_HOME) { $env:HERMES_HOME = Join-Path $env:LOCALAPPDATA 'hermes' }
$runtime = Join-Path $env:HERMES_HOME 'hermes-agent'

# Hermes's package manager keeps its dependencies in a committed environment that moves on every update; the
# in-tree .venv/venv predates it and goes stale. Ask Hermes which one is current, every start.
function Resolve-HermesPython {
    # Windows PowerShell 5.1 turns any stderr line of a redirected native program into an error record, and with
    # 'Stop' that throws: one warning from the query would silently select the legacy venv. Only this function
    # relaxes it.
    $ErrorActionPreference = 'Continue'
    if ($env:HERMES_PYTHON -and (Test-Path -LiteralPath $env:HERMES_PYTHON)) { return $env:HERMES_PYTHON }
    $boots = @(Get-ChildItem (Join-Path $env:HERMES_HOME 'tools') -Directory -Filter 'python-*' -ErrorAction SilentlyContinue |
               Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'python.exe' } | Where-Object { Test-Path -LiteralPath $_ })
    $py = Get-Command py.exe -ErrorAction SilentlyContinue
    $boots += @($(if ($py) { $py.Source }))
    # No double quotes in this argument: Windows PowerShell 5.1 strips them when it passes a string to a native
    # program, the query then fails to parse, and the bridge silently falls back to a legacy venv that may lack aiohttp.
    $query = 'import os, sys; sys.path.insert(0, os.curdir); from pathlib import Path; from pm.environments import committed_venv; e = committed_venv(Path(os.curdir).resolve()); print(e or str())'
    foreach ($boot in $boots) {
        Push-Location -LiteralPath $runtime
        try { $envDir = (& $boot -I -c $query 2>$null | Select-Object -Last 1) } catch { $envDir = '' } finally { Pop-Location }
        if ($envDir) {
            $candidate = Join-Path $envDir 'Scripts/python.exe'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }
    foreach ($legacy in '.venv/Scripts/python.exe', 'venv/Scripts/python.exe') {
        $candidate = Join-Path $runtime $legacy
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    throw "Couldn't find Hermes's Python under $env:HERMES_HOME. Set HERMES_PYTHON and run again."
}

# Companion settings (HERMES_MOBILE_ADMISSIONS_DIR, the APNs push settings Install-HermesMobile.ps1 writes, ...) are
# user environment variables. Read them from the registry rather than trusting the inherited environment: a doctor
# run from a shell opened before the install misses them, and so can a task whose environment was built earlier.
# A value already set in this process wins, so a one-off override still works.
$userEnv = [Environment]::GetEnvironmentVariables('User')
foreach ($name in @($userEnv.Keys)) {
    if ($name -like 'HERMES_MOBILE_*' -and -not [Environment]::GetEnvironmentVariable($name, 'Process')) {
        [Environment]::SetEnvironmentVariable($name, [string]$userEnv[$name], 'Process')
    }
}

$python = Resolve-HermesPython
$env:PYTHONPATH = $runtime
$env:PYTHONUTF8 = '1'
$env:HERMES_BIN = Join-Path $env:HERMES_HOME 'bin/hermes.exe'
$env:HERMES_STATUS_STATE = Join-Path $env:HERMES_HOME 'mobile/seen.json'
# Loopback only (Tailscale Serve publishes it) and no automatic API keys, whatever the user variables say.
$env:HERMES_MOBILE_BIND = '127.0.0.1'
$env:HERMES_MOBILE_AUTO_KEYS = '0'
$script = @{ Bridge = 'Bridge/hermes_mobile_bridge.py'; Status = 'Status/hermes_status_server.py'; Idle = 'Bridge/gateway_idle.py'
            PhoneNote = 'Bridge/bridge_phone_context.py' }[$Service]
& $python (Join-Path $root $script) @Rest
exit $LASTEXITCODE
