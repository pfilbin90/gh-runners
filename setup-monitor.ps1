<#
.SYNOPSIS
    Registers a Windows scheduled task that runs monitor-runners.ps1 periodically.

.DESCRIPTION
    Runs every -IntervalMinutes (default 5) as the current user, hidden, with no expiry.
    The Slack webhook is read from SLACK_WEBHOOK_URL in .env (kept out of the task definition).

.PARAMETER Force
    Replace an existing task without prompting.

.EXAMPLE
    .\setup-monitor.ps1
    .\setup-monitor.ps1 -IntervalMinutes 5 -Force
#>

param(
    [int]$IntervalMinutes = 5,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$MonitorScript = Join-Path $ScriptDir "monitor-runners.ps1"
$TaskName = "GitHubActionsRunnerMonitor"

if (-not (Test-Path $MonitorScript)) { Write-Error "monitor-runners.ps1 not found in $ScriptDir"; exit 1 }

if (-not (Select-String -Path (Join-Path $ScriptDir ".env") -Pattern '^\s*SLACK_WEBHOOK_URL=\S+' -Quiet -ErrorAction SilentlyContinue)) {
    Write-Warning "SLACK_WEBHOOK_URL is not set in .env - the monitor will log an error until it is."
}

$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existingTask) {
    if (-not $Force) {
        $response = Read-Host "Task '$TaskName' already exists. Replace it? (y/N)"
        if ($response -notmatch '^[yY]$') { Write-Host "Setup cancelled."; exit 0 }
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$MonitorScript`"" `
    -WorkingDirectory $ScriptDir

# Repeat indefinitely (no RepetitionDuration), starting a minute from now.
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 4)

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
    -Description "Alerts Slack when the self-hosted GitHub Actions runners are down (see monitor-runners.ps1)" | Out-Null

Write-Host "Scheduled task '$TaskName' registered: every $IntervalMinutes min, log at $(Join-Path $ScriptDir 'monitor.log')." -ForegroundColor Green
Write-Host "Send a test alert:  .\monitor-runners.ps1 -Test"
Write-Host "Remove:             Unregister-ScheduledTask -TaskName '$TaskName' -Confirm:`$false"
