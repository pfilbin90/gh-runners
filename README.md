# Self-Hosted GitHub Actions Runners

Docker-based self-hosted GitHub Actions runners pre-loaded with Flutter, Android SDK, Node.js, Chrome, and CI tools. Designed to eliminate SDK download times in workflows.

## What's Included

| Tool | Version | Notes |
|------|---------|-------|
| Flutter | Latest stable | Auto-fetched at build time |
| Android SDK | API 33, 34 | Pre-created AVD "test_avd" (Pixel 4) |
| Java | 8, 21 | Both available; 21 is default |
| Node.js | 22.x | With pnpm 9.x |
| Chrome + ChromeDriver | Latest stable | Auto-matched versions |
| Supabase CLI | Latest | |
| Docker CLI | Latest | For Docker-in-Docker support |

---

## Prerequisites

1. **Docker** installed and running
2. **GitHub Personal Access Token (PAT)** with `repo` and `workflow` scopes
   - Create at: https://github.com/settings/tokens
3. **GitHub Container Registry access** (for pushing/pulling images)
   - PAT also needs `write:packages` scope for pushing

---

## Quick Start

### 1. Build the Image

```powershell
.\build-and-push.ps1 <your-github-username>
```

This will:
- Build the Docker image with all tools
- Optionally push to GitHub Container Registry (GHCR)

The image will be tagged as `ghcr.io/<your-github-username>/actions-runner-flutter:latest`

### 2. Configure Environment

Create a `.env` file in the project root:

```env
GH_OWNER=your-github-username
GH_REPO=your-repo-name
GH_PAT=ghp_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
RUNNER_NAME_PREFIX=my-runner
RUNNER_GROUP=Default
RUNNER_LABELS=self-hosted,Linux,X64
```

### 3. Start Runners

```powershell
docker compose up -d
```

This starts 4 parallel runners and one for Android release builds (see
[Android release runner](CLAUDE.md#android-release-runner) for the VM size it needs). Check status:

```powershell
docker compose ps
docker compose logs -f
```

---

## Deployment: Local Desktop (Windows)

### Initial Setup

1. Clone this repo
2. Build and push the image:
   ```powershell
   .\build-and-push.ps1 <your-github-username>
   ```
3. Create `.env` file (see above)
4. Start runners:
   ```powershell
   docker compose up -d
   ```

### Auto-Start on Boot

Run the setup script to create a Windows Task Scheduler task:

```powershell
.\setup-startup.ps1
```

Or manually start with:

```powershell
.\start-runners.ps1
```

### Daily Operations

```powershell
# Start runners
docker compose up -d

# Stop runners
docker compose down

# View logs
docker compose logs -f

# Check status
docker compose ps
```

### October 2026 Node security baseline

Both Dockerfiles use Actions Runner 2.338.1 and require Node 22.23.4 for shell
commands and Node 24.22.1 for JavaScript actions. `actions/setup-node` only
changes the former. Rebuild and roll out the image to retain these fixes after
container replacement; changing a running container alone is temporary.

For an existing idle runner, `patch-node-binary.sh VERSION /absolute/path/to/node`
can apply the same baseline. It verifies the official archive SHA-256, rejects
major-version changes, preserves newer patch versions, and atomically replaces
only the executable. npm, caches, credentials, and runner registration remain
untouched. Use `readlink -f` on Linux to resolve a symlink before passing a target.
Run between jobs: a process that was already running retains its old executable
until it exits. Do not interrupt an active job to patch it.

Examples (confirm paths on the target first):

```bash
bash patch-node-binary.sh 22.23.4 /usr/bin/node
bash patch-node-binary.sh 24.22.1 /home/runner/externals/node24/bin/node
```

Native Mac runners use the same script for their `externals/node24/bin/node`.
Update the interactive Node installation separately through its version manager.
GitHub's retained `externals/node20` is end-of-life; do not opt into
`ACTIONS_ALLOW_USE_UNSECURE_NODE_VERSION`. Current runner releases execute
JavaScript actions with Node 24 by default. Recheck bundled runtime versions
after runner upgrades.

### Updating to a New Image

When you want to rebuild with the latest Flutter/tools:

```powershell
# Rebuild and push
.\build-and-push.ps1 <your-github-username>

# Update running containers
.\update-runners.ps1

# Or manually:
docker compose pull
docker compose down
docker compose up -d
```

---

## Deployment: ARM64 Mac (Apple Silicon)

For running on Apple Silicon Macs. Uses a simplified ARM64 Dockerfile without Chrome or Android emulator (those require x86_64).

### Initial Setup

1. Clone this repo
2. Create `.env` file (same as Windows)
3. Build and start:
   ```bash
   docker compose -f docker-compose.yml -f docker-compose.local.yml up -d --build
   ```

### How It Works

The `docker-compose.local.yml` override:
- Builds from `Dockerfile.runner.arm64` instead of pulling from GHCR
- Only `runner-1` builds the image; others reuse it via `depends_on`
- Uses `devices: !reset []` to remove the `/dev/kvm` mapping (doesn't exist on macOS)

### Daily Operations

```bash
# Start runners
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d

# Stop runners
docker compose -f docker-compose.yml -f docker-compose.local.yml down

# View logs
docker compose -f docker-compose.yml -f docker-compose.local.yml logs -f

# Rebuild after Dockerfile changes
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d --build
```

### Force rebuild after Flutter/tool update

To pick up a new Flutter stable release (or other tool updates), rebuild the image without cache so the install layers run again:

```bash
# Rebuild image from scratch (no cache), then start
docker compose -f docker-compose.yml -f docker-compose.local.yml build --no-cache runner-1
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d
```

Using `--no-cache` ensures the image rebuilds from scratch so the Dockerfile fetches the latest Flutter (and other tools) at build time.

### Limitations

- No Android emulator (no KVM on macOS, no x86_64 system images for ARM)
- No Chrome/ChromeDriver (x86_64 only)
- Best suited for Flutter build/test tasks that don't require emulator or browser

### Native macOS runner hosts

For Xcode and signing jobs that must run directly on macOS, use
`mac-runner-launchd-install.sh` rather than installing the stock persistent
`runsvc.sh` service. The installer registers the runners at organization scope,
places them in the requested runner group, and runs one job per registration:

```bash
GH_OWNER=SpinFreezeApp \
GH_REPO=spinfreeze_app \
RUNNER_HOME=/Users/pete \
RUNNER_SCRIPTS_DIR=/Users/pete/repos/gh-runners \
SHARED_RUNNER_DIR=/Users/pete/actions-runner-spinfreeze-1 \
PRODUCTION_RUNNER_DIR=/Users/pete/actions-runner-spinfreeze-2 \
bash mac-runner-launchd-install.sh
```

The loop uses a fresh registration token and `--ephemeral` for every job, then
deletes the runner checkout and temp state. A launchd cleanup agent runs every
six hours, but only when both managed runners are idle. It bounds diagnostic
logs, Gradle state, and oversized Xcode DerivedData. CocoaPods and pub caches
are left intact: package files retain upstream timestamps, so pruning files
by age can corrupt even freshly downloaded packages. Cache eviction must use
the package manager to remove complete entries and their metadata.
The cleanup thresholds are configurable with `GRADLE_MAX_GB`,
`DERIVED_DATA_MAX_GB`, and `LOG_MAX_MB`.

### Device reaper (dev Mac)

Agents boot iOS simulators and Android emulators and leave them running.
`mac-device-reaper.sh` shuts down any that no process has used for 20 minutes
(5 under memory pressure, and everything idle at 3am). Physical devices, the CI
`test_avd`, and anything in use by a running Actions job are never touched.

```bash
bash mac-device-reaper-install.sh   # links ~/.local/bin/device-reaper, loads launchd agents
~/.local/bin/device-reaper status   # dry run
touch ~/.keep-sims                  # pause for 12 hours
```

Log: `~/Library/Logs/device-reaper.log`.

Optional: to have Claude Code shut down devices a session booted when it exits,
add these entries to the `hooks` arrays in `~/.claude/settings.json` (the
installer does not touch that file). A device another live session could own is
left to the idle reaper.

```json
"SessionStart": [{ "hooks": [{ "type": "command", "command": "~/.local/bin/device-reaper session-start", "timeout": 10 }] }],
"SessionEnd":   [{ "hooks": [{ "type": "command", "command": "~/.local/bin/device-reaper session-end", "timeout": 5 }] }]
```

Runner groups provide GitHub routing and repository/workflow access control;
they do not replace OS-level isolation. Do not place untrusted PR jobs and
production signing credentials on the same macOS account or host if a true
security boundary is required.

---

## Deployment: Synology NAS

See [SYNOLOGY.md](SYNOLOGY.md) for detailed instructions.

### Quick Summary

1. **Create shared folders** via DSM: `gh-runner`, `gh-runner2`

2. **SSH in and create directories:**
   ```bash
   sudo mkdir -p /volume1/gh-runner/{work,pub-cache,npm-cache,pnpm-store,flutter-cache}
   sudo mkdir -p /volume1/gh-runner2/{work,pub-cache,npm-cache,pnpm-store,flutter-cache}
   sudo chown -R 1001:1001 /volume1/gh-runner /volume1/gh-runner2
   ```

3. **Upload `register-and-run.sh`** to both folders and make executable:
   ```bash
   chmod +x /volume1/gh-runner/register-and-run.sh
   chmod +x /volume1/gh-runner2/register-and-run.sh
   ```

4. **Pull the image:**
   ```bash
   echo $GH_PAT | docker login ghcr.io -u <your-github-username> --password-stdin
   docker pull ghcr.io/<your-github-username>/actions-runner-flutter:latest
   ```

5. **Create containers** (see SYNOLOGY.md for full commands)

### Updating Synology Runners

1. Edit `update-synology-runners.sh` with your credentials
2. Upload to Synology
3. Run:
   ```bash
   bash update-synology-runners.sh
   ```

---

## Rebuilding the Image

Rebuild whenever you want to pick up:
- New Flutter stable release
- Chrome/ChromeDriver updates
- Android SDK updates
- Security patches

**Windows (pull from GHCR):**

```powershell
.\build-and-push.ps1 <your-github-username>

# Then update local runners
.\update-runners.ps1

# And update Synology runners (via SSH)
bash update-synology-runners.sh
```

**ARM64 Mac (Apple Silicon):** You build locally (no GHCR). To force a full rebuild and get the latest Flutter/tools:

```bash
docker compose -f docker-compose.yml -f docker-compose.local.yml build --no-cache runner-1
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d
```

See [Deployment: ARM64 Mac (Apple Silicon)](#deployment-arm64-mac-apple-silicon) for more detail.

The Dockerfile automatically fetches the **latest stable Flutter version** at build time - no manual version bumping needed.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│  GitHub Repository                                          │
│  ┌─────────────────────────────────────────────────────┐   │
│  │  Actions Workflow                                    │   │
│  │  runs-on: [self-hosted, Linux, X64]                 │   │
│  └─────────────────────────────────────────────────────┘   │
└──────────────────────────┬──────────────────────────────────┘
                           │
    ┌──────────────────────┼──────────────────────┐
    ▼                      ▼                      ▼
┌────────────────┐  ┌────────────────┐  ┌────────────────┐
│ Windows Desktop│  │ ARM64 Mac      │  │ Synology NAS   │
│ docker-compose │  │ docker-compose │  │ docker run     │
│                │  │ + local.yml    │  │                │
│ runner-1..5    │  │ runner-1..4    │  │ gh-runner-1..2 │
│ x86_64 image   │  │ arm64 image    │  │ x86_64 image   │
│ + KVM + Chrome │  │ build-only     │  │ no KVM         │
└────────────────┘  └────────────────┘  └────────────────┘
```

### Key Features

- **Ephemeral runners**: Auto-deregister after each job for clean state
- **Persistent caches**: pub, npm, pnpm, Flutter caches survive restarts
- **Pre-installed Claude Code**: Shared volume with auto-updates every 6 hours
- **Docker-in-Docker**: Host Docker socket mounted for container workflows
- **KVM acceleration**: Hardware-accelerated Android emulator (desktop only)

---

## Claude Code Pre-Installation

The runners include a shared Docker volume (`claude-code`) for pre-installed Claude Code CLI. This avoids installation overhead on each AI Review Autofix workflow run.

### Initial Installation (Windows)

After starting runners for the first time:

```powershell
# Install Claude Code into the shared volume
docker exec gh-runners-runner-1-1 npm install -g @anthropic-ai/claude-code --prefix /opt/claude-code

# Verify installation
docker exec gh-runners-runner-1-1 /opt/claude-code/bin/claude --version
```

### Scheduled Updates (Every 6 Hours)

**Windows:** Set up a scheduled task to keep Claude Code updated:

```powershell
# Using Task Scheduler GUI:
# 1. Open Task Scheduler
# 2. Create Basic Task -> "Update Claude Code"
# 3. Trigger: Daily, repeat every 6 hours
# 4. Action: Start a program
#    Program: powershell.exe
#    Arguments: -ExecutionPolicy Bypass -File "C:\repos\gh-runners\update-claude-code.ps1"
```

Or run manually:

```powershell
.\update-claude-code.ps1
```

**Synology:** See [SYNOLOGY.md](SYNOLOGY.md#claude-code-scheduled-update) for DSM Task Scheduler setup.

### Workflow Configuration

The `ai-review-autofix.yml` workflow is configured to use the pre-installed Claude Code:

```yaml
path_to_claude_code_executable: /opt/claude-code/bin/claude
path_to_bun_executable: /usr/local/bin/bun
```

---

## Troubleshooting

### Runners not appearing in GitHub
- Verify PAT has `repo` and `workflow` scopes
- Check Actions are enabled: Repo → Settings → Actions → General
- Check logs: `docker compose logs` or `docker logs gh-runner-1`

### Container exits immediately
```powershell
docker compose logs
# or
docker logs gh-runner-1
```
Common causes:
- Invalid/expired GitHub PAT
- Repository doesn't exist or Actions disabled
- Network connectivity issues

### Permission denied on Synology
```bash
chmod +x /volume1/gh-runner/register-and-run.sh
sudo chown -R 1001:1001 /volume1/gh-runner
```

### Image won't push to GHCR
```powershell
# Login first (will prompt for password - use your PAT)
docker login ghcr.io -u <your-github-username>
```
Ensure PAT has `write:packages` scope.

---

## Slack Notifications for Updates

A GitHub Actions workflow checks daily for new versions of Flutter and the actions-runner base image, and sends you a Slack notification when updates are available.

### Setup

1. **Create a Slack Webhook:**
   - Go to https://api.slack.com/apps → Create New App → From scratch
   - Enable "Incoming Webhooks" → Add New Webhook to Workspace
   - Copy the webhook URL

2. **Add GitHub Secrets:**
   - Go to your repo → Settings → Secrets and variables → Actions
   - Add secret: `SLACK_WEBHOOK_URL` = your webhook URL
   - (Optional) Add secret: `GH_PAT_VARS` = a PAT with `repo` scope for version tracking

3. **Enable the workflow:**
   - The workflow runs daily at 9 AM UTC
   - You can also trigger it manually from Actions → Check for Updates → Run workflow

### What it checks

- **Flutter**: Queries Flutter's releases API for the latest stable version
- **actions-runner**: Checks GHCR for new image versions

When updates are detected, you'll get a Slack message like:

> 🔄 **GitHub Actions Runner Image Updates Available**
> • Flutter: 3.24.0 → 3.25.0
> 
> Rebuild your runner image to get the latest versions:
> ```./build-and-push.ps1```

---

## Runner Offline Monitoring & Slack Alerts

Get notified via Slack whenever your GitHub Actions runners go offline. The monitoring script checks runner status periodically and sends alerts when runners transition from online to offline.

### Setup

1. **Ensure you have a Slack Webhook URL:**
   - If you already set up `SLACK_WEBHOOK_URL` for update notifications, you can reuse it
   - Otherwise, create one at https://api.slack.com/apps → Create New App → From scratch
   - Enable "Incoming Webhooks" → Add New Webhook to Workspace
   - Copy the webhook URL

2. **Add to your `.env` file:**
   ```env
   SLACK_WEBHOOK_URL=https://hooks.slack.com/services/YOUR/WEBHOOK/URL
   ```
   (The script will also read `GH_OWNER`, `GH_REPO`, and `GH_PAT` from `.env`)

3. **Set up automated monitoring:**
   ```powershell
   .\setup-monitor.ps1 -IntervalMinutes 5
   ```
   This creates a Windows Task Scheduler task that checks runner status every 5 minutes (adjustable).

### Manual Monitoring

You can also run the monitor manually:
```powershell
.\monitor-runners.ps1
```

Or with a custom Slack webhook:
```powershell
.\monitor-runners.ps1 -SlackWebhookUrl "https://hooks.slack.com/services/YOUR/WEBHOOK/URL"
```

### How It Works

- The script queries the GitHub API to get current runner status
- It compares current status with the previous check (stored in `.runner-state.json`)
- When a runner transitions from `online` to `offline`, a Slack alert is sent
- The alert includes runner name, OS, architecture, and labels
- State is persisted between runs to detect transitions

### Slack Alert Example

When a runner goes offline, you'll receive a Slack message like:

> ⚠️ **GitHub Actions Runner Offline**
> 
> The following runner(s) have gone *offline*:
> 
> • *my-runner-1* (OS: Linux, Arch: X64, Labels: self-hosted, Linux, X64)
> 
> **Repository:** your-username/your-repo  
> **Time:** 2024-01-15 14:30:00 UTC
> 
> [View Runners] button

### Managing the Scheduled Task

- **View task:** Open Task Scheduler → Task Scheduler Library → `GitHubActionsRunnerMonitor`
- **Remove task:**
  ```powershell
  Unregister-ScheduledTask -TaskName "GitHubActionsRunnerMonitor" -Confirm:$false
  ```
- **Modify interval:** Re-run `setup-monitor.ps1` with a different `-IntervalMinutes` value

### Troubleshooting

- **No alerts received:** Check that `SLACK_WEBHOOK_URL` is set correctly in `.env`
- **Script fails:** Ensure `GH_PAT` has `repo` scope and Actions are enabled for the repository
- **State file issues:** Delete `.runner-state.json` to reset state tracking

---

## Files Reference

| File | Purpose |
|------|---------|
| `Dockerfile.runner` | Runner image definition (x86_64) |
| `Dockerfile.runner.arm64` | Runner image for Apple Silicon (ARM64) |
| `docker-compose.yml` | Multi-runner orchestration (Windows/Linux) |
| `docker-compose.local.yml` | Override for local ARM64 Mac development |
| `register-and-run.sh` | Container entrypoint script |
| `build-and-push.ps1` | Build and push image to GHCR |
| `start-runners.ps1` | Start runners (for Task Scheduler) |
| `update-runners.ps1` | Pull latest image and restart |
| `update-claude-code.ps1` | Update Claude Code in shared volume |
| `update-synology-runners.sh` | Update script for Synology |
| `monitor-runners.ps1` | Monitor runner status and send Slack alerts |
| `setup-monitor.ps1` | Set up scheduled monitoring task |
| `.github/workflows/check-updates.yml` | Daily update checker with Slack notifications |
| `SYNOLOGY.md` | Detailed Synology setup guide |
