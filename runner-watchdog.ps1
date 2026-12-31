<#
.SYNOPSIS
    Self-heals the Docker runners and keeps Docker's disk in check. Runs every 5 min
    as a scheduled task (see setup-watchdog.ps1).

.DESCRIPTION
    Escalating recovery, least disruptive first:
      1. A runner container is not running         -> docker compose up -d
      2. Container running but the runner has been
         missing/offline on GitHub > -StaleMinutes -> docker compose restart <service>
      3. Docker engine unresponsive for
         -EngineFailThreshold checks in a row AND a
         runner offline/missing on GitHub
         > -StaleMinutes (or GitHub unreachable)    -> capture diagnostics, kill Docker
                                                      Desktop, wsl --shutdown, restart,
                                                      docker compose up -d
    Level 3 is capped at -MaxRecoveries per 6 hours; beyond that it only alerts.
    A slow docker CLI on its own never triggers recovery while GitHub shows the runners
    online, because that would kill jobs in progress.

    Once a day (when healthy) it prunes: containers stopped for 24h, dangling images,
    build cache above -BuildCacheMax, and anonymous volumes. When the Docker data disk is over
    -DiskPressurePct full, or the host drive holding it has < -HostFreeGB free, it also
    removes unused images. (The VHDX file itself never shrinks on its own; compacting it
    needs admin and Docker stopped. See docs/superpowers/plans/2026-12-07-docker-disk-cleanup.md.)

    Create a file named .maintenance next to this script to pause everything.
    Slack (SLACK_WEBHOOK_URL in .env) is optional; actions are logged either way.

.PARAMETER DryRun
    Log what would be done without doing it.
#>
param(
    [int]$EngineFailThreshold = 3,
    [int]$StaleMinutes = 15,
    [int]$MaxRecoveries = 2,
    [int]$CleanupIntervalHours = 24,
    [string]$BuildCacheMax = "20GB",
    [int]$DiskPressurePct = 60,
    [int]$HostFreeGB = 100,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir
$logPath = Join-Path $ScriptDir "watchdog.log"
$statePath = Join-Path $ScriptDir ".watchdog-state.json"
$diagDir = Join-Path $ScriptDir "diagnostics"
$DockerDesktopExe = "C:\Program Files\Docker\Docker\Docker Desktop.exe"
$Services = @("runner-1", "runner-2", "runner-3", "runner-4", "runner-5")

function Write-Log([string]$Message) {
    $line = "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $(if ($DryRun) { '[dry-run] ' })$Message"
    Write-Host $line
    try {
        if ((Test-Path $logPath) -and (Get-Item $logPath).Length -gt 2MB) { Move-Item $logPath "$logPath.1" -Force }
        Add-Content -Path $logPath -Value $line -Encoding UTF8
    } catch { }
}

if (Test-Path (Join-Path $ScriptDir ".maintenance")) { Write-Log "maintenance flag present; skipping"; exit 0 }

# --- .env ----------------------------------------------------------------------------------
$envFile = Join-Path $ScriptDir ".env"
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([^#][^=]+)=(.*)$') {
            $k = $matches[1].Trim(); $v = $matches[2].Trim().Trim('"').Trim("'")
            if ($k -and $v) { [Environment]::SetEnvironmentVariable($k, $v, "Process") }
        }
    }
}
$prefix = if ($env:RUNNER_NAME_PREFIX) { $env:RUNNER_NAME_PREFIX } else { "runner" }
$runnerName = @{}; $i = 1; foreach ($s in $Services) { $runnerName[$s] = "$prefix-$i"; $i++ }

# --- helpers -------------------------------------------------------------------------------
function Invoke-Cmd([string]$File, [string]$Arguments, [int]$TimeoutSec = 30) {
    # Returns @{ ok; out }. Never blocks longer than the timeout (docker/wsl hang when wedged).
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $File; $psi.Arguments = $Arguments; $psi.WorkingDirectory = $ScriptDir
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch { }
            return @{ ok = $false; out = "(timed out after ${TimeoutSec}s)" }
        }
        # wsl.exe writes UTF-16; strip NULs so its output is readable
        $text = (($o.Result + $e.Result) -replace "`0", "").Trim()
        return @{ ok = ($p.ExitCode -eq 0); out = $text }
    } catch {
        return @{ ok = $false; out = "(failed: $($_.Exception.Message))" }
    }
}

function Invoke-Action([string]$What, [string]$File, [string]$Arguments, [int]$TimeoutSec = 300) {
    if ($DryRun) { Write-Log "would run: $File $Arguments"; return @{ ok = $true; out = "" } }
    Write-Log "run: $What"
    $r = Invoke-Cmd $File $Arguments $TimeoutSec
    $tail = ($r.out -split "`n" | Select-Object -Last 3) -join " | "
    Write-Log "  -> ok=$($r.ok) $tail"
    return $r
}

function Send-Slack([string]$Text) {
    if (-not $env:SLACK_WEBHOOK_URL -or $DryRun) { return }
    try {
        $body = [Text.Encoding]::UTF8.GetBytes((@{ text = $Text } | ConvertTo-Json -Compress))
        Invoke-RestMethod -Uri $env:SLACK_WEBHOOK_URL -Method Post -Body $body -ContentType "application/json; charset=utf-8" -TimeoutSec 20 | Out-Null
    } catch { Write-Log "WARN: Slack post failed: $($_.Exception.Message)" }
}

function Test-Engine { (Invoke-Cmd "docker" "version --format {{.Server.Version}}" 30).ok }

function Get-GitHubRunners {
    # Returns hashtable name -> runner, or $null when GitHub can't be queried.
    if (-not $env:GH_OWNER -or -not $env:GH_PAT) { return $null }
    $base = if ($env:GH_REPO) { "https://api.github.com/repos/$($env:GH_OWNER)/$($env:GH_REPO)/actions/runners" }
            else { "https://api.github.com/orgs/$($env:GH_OWNER)/actions/runners" }
    try {
        $h = @{}; $page = 1
        do {
            $r = Invoke-RestMethod -Uri "${base}?per_page=100&page=$page" -TimeoutSec 30 -Headers @{
                Authorization = "token $($env:GH_PAT)"; Accept = "application/vnd.github+json"; "User-Agent" = "gh-runners-watchdog" }
            foreach ($x in $r.runners) { $h[$x.name] = $x }
            $page++
        } while (@($r.runners).Count -eq 100)
        return $h
    } catch { Write-Log "WARN: GitHub API failed: $($_.Exception.Message)"; return $null }
}

function Get-DataDiskPct {
    $r = Invoke-Cmd "wsl" "-d docker-desktop -e df -P /mnt/docker-desktop-disk" 30
    if ($r.ok -and $r.out -match '\s(\d+)%\s') { return [int]$matches[1] }
    return $null
}

function Get-VhdxHostFreeGB {
    $base = Join-Path $env:LOCALAPPDATA "Docker\wsl\disk\docker_data.vhdx"
    $s = Get-Content "$env:APPDATA\Docker\settings-store.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
    $dir = if ($s -and $s.CustomWslDistroDir) { $s.CustomWslDistroDir } else { Split-Path $base }
    $drive = (Split-Path $dir -Qualifier).TrimEnd(':')
    $d = Get-PSDrive $drive -ErrorAction SilentlyContinue
    if ($d) { return [int]($d.Free / 1GB) } else { return $null }
}

# --- state ---------------------------------------------------------------------------------
$state = @{ engineFailures = 0; staleSince = @{}; lastRestart = @{}; recoveries = @(); lastCleanup = $null }
if (Test-Path $statePath) {
    try {
        $raw = Get-Content $statePath -Raw | ConvertFrom-Json
        $state.engineFailures = [int]$raw.engineFailures
        $state.lastCleanup = $raw.lastCleanup
        if ($raw.recoveries) { $state.recoveries = @($raw.recoveries) }
        if ($raw.staleSince) { $raw.staleSince.PSObject.Properties | ForEach-Object { $state.staleSince[$_.Name] = $_.Value } }
        if ($raw.lastRestart) { $raw.lastRestart.PSObject.Properties | ForEach-Object { $state.lastRestart[$_.Name] = $_.Value } }
    } catch { Write-Log "WARN: unreadable state, starting fresh" }
}
function Save-State { if (-not $DryRun) { $state | ConvertTo-Json -Depth 5 | Set-Content $statePath -Encoding UTF8 } }
function Minutes-Since($iso) { if (-not $iso) { return [double]::MaxValue }; ((Get-Date) - [datetime]::Parse([string]$iso)).TotalMinutes }
$nowIso = (Get-Date).ToString("o")

# --- GitHub view: which runners are offline/missing, and for how long ----------------------
$gh = Get-GitHubRunners
$stale = @()   # services whose runner has been missing/offline > StaleMinutes
if ($gh) {
    foreach ($svc in $Services) {
        $r = $gh[$runnerName[$svc]]
        if (-not $r -or $r.status -ne "online") {
            if (-not $state.staleSince[$svc]) { $state.staleSince[$svc] = $nowIso }
            if ((Minutes-Since $state.staleSince[$svc]) -ge $StaleMinutes) { $stale += $svc }
        } else { $state.staleSince.Remove($svc) }
    }
}

# --- Level 3: engine wedged ----------------------------------------------------------------
if (-not (Test-Engine)) {
    $state.engineFailures++
    Write-Log "engine unresponsive ($($state.engineFailures) in a row); github=$(if ($gh) { "stale: $($stale -join ',')" } else { 'unreachable' })"
    $githubAgrees = (-not $gh) -or ($stale.Count -gt 0)
    if ($state.engineFailures -ge $EngineFailThreshold -and $githubAgrees) {
        $state.recoveries = @($state.recoveries | Where-Object { (Minutes-Since $_) -lt 360 })
        if ($state.recoveries.Count -ge $MaxRecoveries) {
            Write-Log "recovery cap reached ($MaxRecoveries in 6h); alert only"
            Send-Slack ":rotating_light: Docker engine on $env:COMPUTERNAME is wedged and auto-recovery already ran $MaxRecoveries times in 6h. Needs a human."
        } else {
            # Capture evidence first: each recovery destroys it, and the root cause is still unknown.
            if (-not $DryRun) {
                New-Item -ItemType Directory -Force $diagDir | Out-Null
                $f = Join-Path $diagDir ("wedge-" + (Get-Date).ToString("yyyyMMdd-HHmmss") + ".txt")
                $vm = Invoke-Cmd "wsl" "-d docker-desktop -e sh -c `"uptime; free -m; df -h /mnt/docker-desktop-disk; dmesg | tail -60`"" 30
                $be = Get-Content (Join-Path $env:LOCALAPPDATA "Docker\log\host\com.docker.backend.exe.log") -Tail 80 -ErrorAction SilentlyContinue
                $drives = Get-PSDrive -PSProvider FileSystem | ForEach-Object { "$($_.Name): free $([int]($_.Free/1GB)) GB" }
                Set-Content $f -Encoding UTF8 -Value (@("== vm", $vm.out, "== drives") + $drives + @("== backend log tail") + $be)
                Write-Log "diagnostics saved to $f"
            }
            # Count the attempt before touching Docker, so a recovery that hangs or kills this
            # run still counts toward the cap.
            $state.recoveries = @($state.recoveries) + $nowIso
            Save-State
            Send-Slack ":wrench: Docker engine on $env:COMPUTERNAME unresponsive for $($state.engineFailures) checks; auto-recovering (restart Docker Desktop + WSL)."
            if (-not $DryRun) {
                Get-Process "Docker Desktop", "com.docker.backend", "com.docker.build", "docker-sandbox" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep 5
            }
            Invoke-Action "wsl --shutdown" "wsl" "--shutdown" 120 | Out-Null
            if (-not $DryRun) { Start-Process $DockerDesktopExe }
            $up = $false
            if (-not $DryRun) {
                $deadline = (Get-Date).AddMinutes(8)
                while (-not $up -and (Get-Date) -lt $deadline) { Start-Sleep 10; $up = Test-Engine }
            }
            if ($up -or $DryRun) {
                Invoke-Action "docker compose up -d" "docker" "compose up -d" 600 | Out-Null
                $state.engineFailures = 0
                Write-Log "recovery complete"
                Send-Slack ":white_check_mark: Docker on $env:COMPUTERNAME recovered; runners restarted."
            } else {
                Write-Log "engine still down after recovery"
                Send-Slack ":rotating_light: Docker on $env:COMPUTERNAME did NOT come back after auto-recovery. Needs a human."
            }
        }
    }
    Save-State
    exit 0
}
$state.engineFailures = 0

# --- Level 1: containers not running -------------------------------------------------------
$ps = Invoke-Cmd "docker" 'compose ps -a --format "{{.Service}} {{.State}}"' 60
$notRunning = @()
if ($ps.ok) {
    foreach ($svc in $Services) {
        if ($ps.out -notmatch "(?m)^$svc running") { $notRunning += $svc }
    }
}
if ($notRunning.Count -gt 0) {
    Write-Log "not running: $($notRunning -join ', ')"
    Invoke-Action "docker compose up -d" "docker" "compose up -d" 600 | Out-Null
    Send-Slack ":wrench: Runner containers not running on $env:COMPUTERNAME ($($notRunning -join ', ')); ran docker compose up -d."
    Save-State
    exit 0
}

# --- Level 2: container running but runner stale on GitHub ---------------------------------
foreach ($svc in $stale) {
    if ((Minutes-Since $state.lastRestart[$svc]) -lt 30) { continue }   # give a restart time to work
    Write-Log "$svc running but $($runnerName[$svc]) offline/missing on GitHub for $([int](Minutes-Since $state.staleSince[$svc])) min"
    $r = Invoke-Action "restart $svc" "docker" "compose restart $svc" 300
    if ($r.ok) {
        $state.lastRestart[$svc] = $nowIso   # cooldown only after a restart that worked
        Send-Slack ":wrench: $($runnerName[$svc]) on $env:COMPUTERNAME was offline on GitHub for $StaleMinutes+ min; restarted its container."
    } else {
        Send-Slack ":warning: $($runnerName[$svc]) on $env:COMPUTERNAME is offline on GitHub and restarting its container failed; will retry."
    }
}

# --- Daily cleanup -------------------------------------------------------------------------
if ((Minutes-Since $state.lastCleanup) -ge ($CleanupIntervalHours * 60)) {
    Write-Log "daily cleanup"
    $results = @(
        Invoke-Action "prune stopped containers (24h)" "docker" 'container prune -f --filter "until=24h"'
        Invoke-Action "prune dangling images" "docker" "image prune -f"
        Invoke-Action "cap build cache at $BuildCacheMax" "docker" "builder prune -f --max-used-space $BuildCacheMax"
        Invoke-Action "prune anonymous volumes" "docker" "volume prune -f"
    )

    $pct = Get-DataDiskPct
    $free = Get-VhdxHostFreeGB
    Write-Log "data disk ${pct}% used; host drive free ${free} GB"
    if (($pct -ne $null -and $pct -ge $DiskPressurePct) -or ($free -ne $null -and $free -lt $HostFreeGB)) {
        # Unused images only: the runner image is in use by the running containers.
        Invoke-Action "disk pressure: prune all unused images" "docker" "image prune -af" 900 | Out-Null
        Invoke-Action "disk pressure: drop all build cache" "docker" "builder prune -af" 900 | Out-Null
        Send-Slack ":broom: Docker disk pressure on $env:COMPUTERNAME (data ${pct}%, host free ${free} GB); pruned unused images and build cache."
    }
    # Only mark the day done when every prune worked; a failed one retries on the next run.
    if (-not ($results | Where-Object { -not $_.ok })) { $state.lastCleanup = $nowIso }
    else { Write-Log "some cleanup steps failed; will retry next run" }
}

Save-State
exit 0
