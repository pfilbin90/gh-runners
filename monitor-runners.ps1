<#
.SYNOPSIS
    Monitors the self-hosted GitHub Actions runners and sends Slack alerts when they are down.

.DESCRIPTION
    Checks the GitHub API (org-level runners when GH_REPO is empty, repo-level otherwise) for
    the expected runner names (RUNNER_NAME_PREFIX-1..N by default).

    Runners are ephemeral: they deregister after every job and re-register a few seconds later.
    A runner is therefore "unhealthy" when it is MISSING from the list or OFFLINE, and an alert
    fires only once it has been unhealthy for longer than -GraceMinutes. That catches the case
    where runners crash-loop and never re-register (e.g. Docker DNS breaks), which a simple
    online->offline transition check misses.

    Sends one alert per incident, a reminder every -RealertMinutes while it persists, and a
    recovery message when all expected runners are back. Also alerts when the GitHub API
    itself fails repeatedly (expired PAT, 401/404, network), so the monitor cannot fail silently.

    Configuration (from .env or environment):
      GH_OWNER, GH_REPO, GH_PAT, RUNNER_NAME_PREFIX   - same values the runners use
      SLACK_WEBHOOK_URL                               - Slack incoming webhook (required)
      MONITOR_EXPECTED_RUNNERS (optional)             - comma-separated names; overrides prefix-1..N
      MONITOR_RUNNER_COUNT     (optional, default 4)  - N for prefix-1..N

.PARAMETER Test
    Send a test message to Slack and exit.

.EXAMPLE
    .\monitor-runners.ps1 -Test
    .\monitor-runners.ps1
#>

param(
    [string]$SlackWebhookUrl = "",
    [string]$StateFile = ".runner-state.json",
    [string]$LogFile = "monitor.log",
    [int]$GraceMinutes = 5,
    [int]$RealertMinutes = 60,
    [int]$ApiFailureThreshold = 3,
    [switch]$Test
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir
$logPath = Join-Path $ScriptDir $LogFile
$stateFilePath = Join-Path $ScriptDir $StateFile

function Write-Log([string]$Message) {
    $line = "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $Message"
    Write-Host $line
    try {
        if ((Test-Path $logPath) -and (Get-Item $logPath).Length -gt 1MB) {
            Move-Item $logPath "$logPath.1" -Force
        }
        Add-Content -Path $logPath -Value $line -Encoding UTF8
    } catch { }
}

function Get-NowUtc { [DateTimeOffset]::UtcNow }
function Format-Utc([DateTimeOffset]$t) { $t.ToString("yyyy-MM-dd HH:mm 'UTC'") }
function Format-Duration([TimeSpan]$d) {
    if ($d.TotalHours -ge 1) { return "{0}h {1}m" -f [int][math]::Floor($d.TotalHours), $d.Minutes }
    return "{0}m" -f [int][math]::Ceiling($d.TotalMinutes)
}

# --- Load .env -----------------------------------------------------------------------------
$envFile = Join-Path $ScriptDir ".env"
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([^#][^=]+)=(.*)$') {
            $key = $matches[1].Trim()
            $value = $matches[2].Trim().Trim('"').Trim("'")
            if ($key -and $value) { [Environment]::SetEnvironmentVariable($key, $value, "Process") }
        }
    }
}

$GH_OWNER = $env:GH_OWNER
$GH_REPO = $env:GH_REPO
$GH_PAT = $env:GH_PAT
$SLACK_WEBHOOK = if ($SlackWebhookUrl) { $SlackWebhookUrl } else { $env:SLACK_WEBHOOK_URL }

if (-not $SLACK_WEBHOOK) { Write-Log "ERROR: SLACK_WEBHOOK_URL is not set (.env or -SlackWebhookUrl)."; exit 2 }
if (-not $GH_OWNER -or -not $GH_PAT) { Write-Log "ERROR: GH_OWNER and GH_PAT must be set in .env."; exit 2 }

if ($GH_REPO) {
    $scopeLabel = "$GH_OWNER/$GH_REPO"
    $apiUrl = "https://api.github.com/repos/$GH_OWNER/$GH_REPO/actions/runners?per_page=100"
    $runnersPage = "https://github.com/$GH_OWNER/$GH_REPO/settings/actions/runners"
} else {
    $scopeLabel = "$GH_OWNER (org)"
    $apiUrl = "https://api.github.com/orgs/$GH_OWNER/actions/runners?per_page=100"
    $runnersPage = "https://github.com/organizations/$GH_OWNER/settings/actions/runners"
}

if ($env:MONITOR_EXPECTED_RUNNERS) {
    $expected = @($env:MONITOR_EXPECTED_RUNNERS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
} else {
    $prefix = if ($env:RUNNER_NAME_PREFIX) { $env:RUNNER_NAME_PREFIX } else { "runner" }
    $count = if ($env:MONITOR_RUNNER_COUNT) { [int]$env:MONITOR_RUNNER_COUNT } else { 4 }
    $expected = @(1..$count | ForEach-Object { "$prefix-$_" })
}

# --- Helpers -------------------------------------------------------------------------------
function Invoke-WithTimeout([string]$File, [string]$Arguments, [int]$TimeoutMs = 20000) {
    # docker can hang when Docker Desktop/WSL is wedged; never let that block the alert.
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $File
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $ScriptDir
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch { }
            return "(timed out after $([int]($TimeoutMs/1000))s - Docker may be unresponsive)"
        }
        $out = ($outTask.Result + $errTask.Result).Trim()
        if (-not $out) { return "(no output)" }
        return $out
    } catch {
        return "(failed to run ${File}: $($_.Exception.Message))"
    }
}

function Get-DockerSummary {
    Invoke-WithTimeout "docker" 'compose ps -a --format "{{.Service}}: {{.Status}}"'
}

function Send-Slack([string]$Fallback, [array]$Blocks) {
    $body = @{ text = $Fallback; blocks = $Blocks } | ConvertTo-Json -Depth 10 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    try {
        Invoke-RestMethod -Uri $SLACK_WEBHOOK -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" | Out-Null
        Write-Log "Slack: sent '$Fallback'"
        return $true
    } catch {
        Write-Log "ERROR: Slack post failed: $($_.Exception.Message)"
        return $false
    }
}

function New-Section([string]$Markdown) { @{ type = "section"; text = @{ type = "mrkdwn"; text = $Markdown } } }
function New-Context([string]$Markdown) { @{ type = "context"; elements = @(@{ type = "mrkdwn"; text = $Markdown }) } }
function New-Button {
    @{ type = "actions"; elements = @(@{ type = "button"; text = @{ type = "plain_text"; text = "View runners" }; url = $runnersPage }) }
}

# --- State ---------------------------------------------------------------------------------
$state = @{
    unhealthy        = @{}      # runner name -> ISO time first seen unhealthy
    incidentActive   = $false
    incidentStarted  = $null
    lastAlertAt      = $null
    apiFailures      = 0
    apiAlerted       = $false
    apiFailingSince  = $null
}
if (Test-Path $stateFilePath) {
    try {
        $raw = Get-Content $stateFilePath -Raw | ConvertFrom-Json
        if ($null -ne $raw.incidentActive) {   # ignore the old (pre-rewrite) state format
            foreach ($k in @('incidentActive','incidentStarted','lastAlertAt','apiFailures','apiAlerted','apiFailingSince')) {
                if ($null -ne $raw.$k) { $state[$k] = $raw.$k }
            }
            if ($raw.unhealthy) { $raw.unhealthy.PSObject.Properties | ForEach-Object { $state.unhealthy[$_.Name] = $_.Value } }
        }
    } catch { Write-Log "WARN: could not read state file, starting fresh: $($_.Exception.Message)" }
}
function Save-State { $state | ConvertTo-Json -Depth 5 | Set-Content -Path $stateFilePath -Encoding UTF8 }
function Parse-Time($s) { [DateTimeOffset]::Parse([string]$s, [Globalization.CultureInfo]::InvariantCulture) }

$now = Get-NowUtc
$host_ = $env:COMPUTERNAME

# --- Test mode -----------------------------------------------------------------------------
if ($Test) {
    $ok = Send-Slack "Runner monitor test from $host_" @(
        (New-Section ":white_check_mark: *Runner monitor test* from ``$host_```nWatching $($expected -join ', ') in $scopeLabel."),
        (New-Section "*Docker:*`n``````$(Get-DockerSummary)``````")
    )
    if ($ok) { exit 0 } else { exit 1 }
}

# --- Fetch runners -------------------------------------------------------------------------
$headers = @{
    "Authorization"        = "token $GH_PAT"
    "Accept"               = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "gh-runners-monitor"
}
try {
    $runners = @((Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 30).runners)
} catch {
    $err = $_.Exception.Message
    $state.apiFailures = [int]$state.apiFailures + 1
    if (-not $state.apiFailingSince) { $state.apiFailingSince = $now.ToString("o") }
    Write-Log "ERROR: GitHub API call failed ($($state.apiFailures) in a row): $err"
    if ($state.apiFailures -ge $ApiFailureThreshold -and -not $state.apiAlerted) {
        $state.apiAlerted = Send-Slack "Runner monitor cannot reach the GitHub API on $host_" @(
            (New-Section ":rotating_light: *Runner monitor can't query GitHub* on ``$host_```n$($state.apiFailures) consecutive failures since $(Format-Utc (Parse-Time $state.apiFailingSince)).`n``$err```nRunner status is unknown. Check that ``GH_PAT`` is still valid and the host has network."),
            (New-Section "*Docker:*`n``````$(Get-DockerSummary)``````"),
            (New-Button)
        )
    }
    Save-State
    exit 1
}

if ($state.apiAlerted) {
    Send-Slack "Runner monitor can reach the GitHub API again on $host_" @(
        (New-Section ":white_check_mark: Runner monitor on ``$host_`` can reach the GitHub API again.")
    ) | Out-Null
}
$state.apiFailures = 0
$state.apiAlerted = $false
$state.apiFailingSince = $null

# --- Evaluate expected runners -------------------------------------------------------------
$byName = @{}
foreach ($r in $runners) { $byName[$r.name] = $r }

$problems = @()   # runners past the grace period
$stillUnhealthy = 0
foreach ($name in $expected) {
    $r = $byName[$name]
    $why = $null
    if (-not $r) { $why = "not registered" }
    elseif ($r.status -ne "online") { $why = $r.status }

    if ($why) {
        if (-not $state.unhealthy.ContainsKey($name)) { $state.unhealthy[$name] = $now.ToString("o") }
        $since = Parse-Time $state.unhealthy[$name]
        $stillUnhealthy++
        if (($now - $since).TotalMinutes -ge $GraceMinutes) {
            $problems += [pscustomobject]@{ Name = $name; Why = $why; Since = $since }
        }
    } else {
        $state.unhealthy.Remove($name)
    }
}

$summary = ($expected | ForEach-Object {
    $r = $byName[$_]
    if (-not $r) { "$_=missing" } elseif ($r.busy) { "$_=$($r.status)/busy" } else { "$_=$($r.status)" }
}) -join ' '
Write-Log "check: $summary"

if ($problems.Count -gt 0) {
    $sendNow = $false
    $isReminder = $false
    if (-not $state.incidentActive) {
        $sendNow = $true
    } elseif ($state.lastAlertAt -and ($now - (Parse-Time $state.lastAlertAt)).TotalMinutes -ge $RealertMinutes) {
        $sendNow = $true
        $isReminder = $true
    }

    if ($sendNow) {
        $earliest = ($problems | Sort-Object Since | Select-Object -First 1).Since
        $lines = ($problems | ForEach-Object { "- *$($_.Name)*: $($_.Why) for $(Format-Duration ($now - $_.Since))" }) -join "`n"
        $title = ":rotating_light: *$($problems.Count) of $($expected.Count) GitHub runners down* on ``$host_``"
        if ($isReminder) { $title = ":rotating_light: *Still down:* $($problems.Count) of $($expected.Count) runners on ``$host_``" }
        $sent = Send-Slack "$($problems.Count) of $($expected.Count) GitHub runners down on $host_" @(
            (New-Section "$title`n$lines"),
            (New-Section "*Docker* (``docker compose ps -a``):`n``````$(Get-DockerSummary)``````"),
            (New-Context "$scopeLabel - first seen $(Format-Utc $earliest). Usual fix: ``docker compose up -d`` (restart Docker Desktop if containers can't resolve DNS)."),
            (New-Button)
        )
        if ($sent) {
            if (-not $state.incidentActive) { $state.incidentStarted = $earliest.ToString("o") }
            $state.incidentActive = $true
            $state.lastAlertAt = $now.ToString("o")
        }
    }
} elseif ($stillUnhealthy -eq 0 -and $state.incidentActive) {
    $duration = if ($state.incidentStarted) { " after $(Format-Duration ($now - (Parse-Time $state.incidentStarted)))" } else { "" }
    $sent = Send-Slack "GitHub runners recovered on $host_" @(
        (New-Section ":white_check_mark: *All $($expected.Count) GitHub runners back online* on ``$host_``$duration.")
    )
    if ($sent) {
        $state.incidentActive = $false
        $state.incidentStarted = $null
        $state.lastAlertAt = $null
    }
}

Save-State
exit 0
