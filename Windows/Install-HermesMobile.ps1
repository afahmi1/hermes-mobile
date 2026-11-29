# Installs the companion as two scheduled tasks for the signed-in user, then runs the doctor.
# Usage: powershell -ExecutionPolicy Bypass -File Windows\Install-HermesMobile.ps1
#        [-ApnsKeyPath <AuthKey_XXXXXXXXXX.p8> -ApnsTeamId <TEAMID> [-ApnsKeyId <KEYID>] [-ApnsTopic <bundle id>]]
# The push settings are optional. Given a key, it copies it into the private %LOCALAPPDATA%\hermes\mobile\apns folder
# and stores the settings as user environment variables, which Start-HermesMobile.ps1 reads on every start.
# Rerunning it keeps settings you don't pass. Works in Windows PowerShell 5.1 and PowerShell 7.
param(
    [string]$ApnsKeyPath,
    [string]$ApnsKeyId,
    [string]$ApnsTeamId,
    [string]$ApnsTopic
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'HermesMobileTasks.ps1')
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$hermesHome = if ($env:HERMES_HOME) { $env:HERMES_HOME } else { Join-Path $env:LOCALAPPDATA 'hermes' }
$protect = Join-Path $PSScriptRoot 'Protect-HermesMobileStore.ps1'
$mobile = Join-Path $hermesHome 'mobile'
& $protect -Path $mobile
$admissions = [Environment]::GetEnvironmentVariable('HERMES_MOBILE_ADMISSIONS_DIR', 'User')
if ($admissions) {  # an existing directory keeps its volume's default ACL unless protected here
    & $protect -Path $admissions
}

# Push notifications (APNs). Validate everything before changing anything.
if ($ApnsKeyPath -or $ApnsKeyId -or $ApnsTeamId) {
    if (-not $ApnsKeyPath) { throw 'Push needs -ApnsKeyPath (the AuthKey_<KEYID>.p8 file from Apple Developer > Keys).' }
    $source = (Resolve-Path -LiteralPath $ApnsKeyPath).ProviderPath
    if (-not $ApnsKeyId -and ([IO.Path]::GetFileName($source) -match '^AuthKey_([A-Z0-9]{10})\.p8$')) { $ApnsKeyId = $Matches[1] }
    if (-not $ApnsTeamId) { throw 'Push needs -ApnsTeamId (Apple Developer > Membership details).' }
    foreach ($pair in @(@('-ApnsKeyId', $ApnsKeyId), @('-ApnsTeamId', $ApnsTeamId))) {
        if ($pair[1] -cnotmatch '^[A-Z0-9]{10}$') { throw "$($pair[0]) must be the 10-character Apple ID (upper-case letters and digits)." }
    }
    if ((Get-Content -LiteralPath $source -Raw) -notmatch '-----BEGIN PRIVATE KEY-----') {
        throw "$source isn't an APNs .p8 key."
    }
    # The key lives in the private state folder (owner, SYSTEM and Administrators only), never in the code folder:
    # an update replaces that folder, and it inherits whatever %LOCALAPPDATA% grants to other accounts.
    $apns = Join-Path $mobile 'apns'
    & $protect -Path $apns
    $key = Join-Path $apns ("AuthKey_{0}.p8" -f $ApnsKeyId)
    # A copy is a new file, so it takes the private folder's ACL rather than the source's.
    if ([IO.Path]::GetFullPath($source) -ne [IO.Path]::GetFullPath($key)) {
        if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Force }
        Copy-Item -LiteralPath $source -Destination $key
    }
    [Environment]::SetEnvironmentVariable('HERMES_MOBILE_APNS_KEY_PATH', $key, 'User')
    [Environment]::SetEnvironmentVariable('HERMES_MOBILE_APNS_KEY_ID', $ApnsKeyId, 'User')
    [Environment]::SetEnvironmentVariable('HERMES_MOBILE_APNS_TEAM_ID', $ApnsTeamId, 'User')
    Write-Host "Push: key copied to $key; settings saved as user environment variables."
}
if ($ApnsTopic) { [Environment]::SetEnvironmentVariable('HERMES_MOBILE_APNS_TOPIC', $ApnsTopic, 'User') }

$launcher = Join-Path $PSScriptRoot 'Start-HermesMobile.ps1'
# A folder unpacked from a downloaded zip carries the internet mark, and RemoteSigned then refuses to run the unsigned
# launcher, so the task would start and exit at once without a word.
Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' | Unblock-File
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
# Defaults would stop the bridge whenever a laptop runs on battery and give up after three crashes in a row.
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
foreach ($service in 'Bridge','Status') {
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{0}" -Service {1}' -f $launcher,$service
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
    $existing = Get-ScheduledTask -TaskName "HermesMobile$service" -ErrorAction SilentlyContinue
    if ($existing -and $existing.Actions[0].Arguments -ne $arguments) {
        throw ("HermesMobile$service already runs a launcher from another folder ({0}). Install from that folder, or " +
               "remove the task first: Unregister-ScheduledTask HermesMobile$service") -f $existing.Actions[0].Arguments
    }
    Register-ScheduledTask -Force -TaskName "HermesMobile$service" -Action $action -Trigger $trigger -Settings $settings -User $user | Out-Null
    # Starting a task that is already running does nothing (IgnoreNew), so a reinstall after `git pull` used to leave
    # the old code running. Stop it, and anything of it left behind, then start it on this folder's code.
    $killed = Stop-HermesMobileTask $service (Split-Path $PSScriptRoot -Parent)
    if ($killed) { Write-Host "Stopped leftover $service processes: $($killed -join ', ')" }
    Start-ScheduledTask -TaskName "HermesMobile$service"
}
# The prometheus-phone Hermes plugin tells the agent when a message came from the phone. Never fails the install.
& powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File $launcher -Service PhoneNote install
Start-Sleep -Seconds 3
Write-Host "`nChecking everything the phone needs:"
& powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File $launcher -Service Bridge --doctor
Write-Host "`nPair the phone with a one-time code:  powershell -File `"$launcher`" -Service Bridge --pair-code"
