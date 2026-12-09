<#
.SYNOPSIS
    Registers the GitHubActionsRunnerWatchdog scheduled task (runs runner-watchdog.ps1 every 5 min).

.DESCRIPTION
    Runs as the current user (Docker Desktop and WSL are per-user), hidden, no expiry.
    The time limit is 20 min because a full Docker Desktop + WSL recovery takes several minutes.
    Pause it during maintenance by creating a .maintenance file next to the script.

.EXAMPLE
    .\setup-watchdog.ps1
    Unregister-ScheduledTask -TaskName GitHubActionsRunnerWatchdog -Confirm:$false
#>
param([int]$IntervalMinutes = 5)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script = Join-Path $ScriptDir "runner-watchdog.ps1"
$TaskName = "GitHubActionsRunnerWatchdog"

$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Script`"" `
    -WorkingDirectory $ScriptDir
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 20)
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force `
    -Description "Self-heals the Docker GitHub runners and prunes Docker disk daily (see runner-watchdog.ps1)" | Out-Null
Write-Host "Registered '$TaskName' (every $IntervalMinutes min). Log: $(Join-Path $ScriptDir 'watchdog.log')"
