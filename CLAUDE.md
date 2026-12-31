# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Self-hosted GitHub Actions runners for Flutter CI/CD, packaged as Docker containers with all dependencies pre-installed. The runner image is designed to eliminate SDK download times in workflows.

## Architecture

- **Dockerfile.runner**: Custom runner image (x86_64) extending `ghcr.io/actions/actions-runner` with Android SDK (including pre-created AVD), Node.js, Chrome, and build tools
- **Dockerfile.flutter-sdk**: Minimal init container image that installs/updates Flutter SDK in a shared Docker volume
- **init-flutter.sh**: Entrypoint script for the Flutter init container (clone, upgrade, precache)
- **Dockerfile.runner.arm64**: ARM64 variant for Apple Silicon Macs (no Chrome/emulator, build-only)
- **docker-compose.yml**: Runs 4 parallel ephemeral runners with shared caches for pub, npm, pnpm, and Flutter, plus a dedicated Android release runner
- **docker-compose.local.yml**: Override for local ARM64 Mac development (builds from Dockerfile.runner.arm64, removes KVM)
- **register-and-run.sh**: Entrypoint script that fetches GitHub registration token and configures ephemeral runner
- **.github/workflows/rebuild-image.yml**: Monthly automated image rebuild with Slack notifications

## Common Commands

### Windows (Production)

```powershell
# Start runners
docker compose up -d

# Stop runners
docker compose down

# Update to latest image
.\update-runners.ps1
# or manually:
docker compose pull && docker compose down && docker compose up -d

# View runner logs
docker compose logs -f

# Build image locally (instead of pulling from GHCR)
.\build-and-push.ps1 <github-username>

# Update Flutter SDK (no image rebuild needed)
.\update-flutter.ps1
# or pin to a specific version:
.\update-flutter.ps1 -Version 3.41.9
```

### macOS ARM64 (Local Development)

On Mac, Flutter is **not** baked into the image. The `flutter-sdk` Docker volume
is populated on container start by `mac-bootstrap-flutter.sh`, which syncs to
the git ref of the host's Flutter install (bind-mounted read-only from
`/opt/homebrew/share/flutter` by default). After `flutter upgrade` on the host,
a `restart` brings the runners current — no image rebuild needed.

If your Flutter is installed somewhere other than the Homebrew default, set
`HOST_FLUTTER_PATH=/your/path/to/flutter` in `.env`.

**One-time Docker Desktop setup:** Docker Desktop only shares a default set of
host paths into containers (`/Users`, `/Volumes`, `/private`, `/tmp`,
`/var/folders`). If your Flutter lives outside those — e.g., the Homebrew
default at `/opt/homebrew/share/flutter` — add the parent directory in
**Docker Desktop → Settings → Resources → File sharing** (add `/opt/homebrew`,
or the parent of whatever you set `HOST_FLUTTER_PATH` to), then click "Apply &
Restart". Without this, `up -d` will fail with "mounts denied".

```bash
# Build and start runners (first time or after Dockerfile changes)
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d --build

# Start runners (image already built)
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d

# Stop runners
docker compose -f docker-compose.yml -f docker-compose.local.yml down

# View logs
docker compose -f docker-compose.yml -f docker-compose.local.yml logs -f

# Rebuild after Dockerfile.runner.arm64 changes
docker compose -f docker-compose.yml -f docker-compose.local.yml build runner-1
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d

# Pick up a host Flutter upgrade (no image rebuild required)
./upgrade-flutter-mac.sh
# (equivalent to: flutter upgrade && docker compose ... restart, with a
#  no-op short-circuit when the host Flutter is already current)
```

## Environment Configuration

Copy `.env.example` to `.env` and set:
- `GH_OWNER`: GitHub username or org
- `GH_REPO`: Repository to register runners with
- `GH_PAT`: Personal Access Token (needs `repo`, `workflow` scopes)
- `RUNNER_NAME_PREFIX`: Prefix for runner names (creates 5 runners: prefix-1 through prefix-5)
- `RUNNER_LABELS`: Runner labels for workflow targeting
- `FLUTTER_VERSION` (optional): Pin Flutter to a specific version (e.g., `3.41.9`). Omit for latest stable.

## Pre-installed Tools in Runner Image

| Tool | Version | Notes |
|------|---------|-------|
| Flutter | Latest stable | Linux/Windows: `flutter-sdk` init container volume. macOS: synced from host. `$FLUTTER_HOME=/opt/flutter` |
| Android SDK | 33, 34 | Pre-created AVD named "test_avd" (Pixel 4, API 33) |
| Java | 8, 21 | Both versions available; 21 is default |
| Node.js | 22.x | With pnpm 9.x |
| Chrome + ChromeDriver | Latest stable | |
| Supabase CLI | Latest | |

## Key Implementation Details

- Runners are **ephemeral** (`--ephemeral` flag) - they auto-deregister after one job
- Docker socket is mounted from host for Docker-in-Docker support
- `/dev/kvm` is mounted for hardware-accelerated Android emulator (Linux hosts only, via `x-kvm-device` anchor)
- Volumes persist package caches across container restarts
- **ARM64 Mac note**: The `docker-compose.local.yml` override uses `!reset` to remove KVM device mapping since `/dev/kvm` doesn't exist on macOS

## Heavy and light runners

All five runners share one 24 GB VM. Runners 1 to 4 fit two Flutter/Gradle jobs, not four.
`docker-compose.yml` gives runner-1 and runner-2 a `heavy` label and 5.5 GB RAM + 3 GB swap;
runner-3 and runner-4 get `light` and 2 GB + 1 GB. At most two heavy jobs run at once and
the rest queue.

- Any job that runs `flutter analyze/test/build`, Gradle or the emulator **must** include
  `heavy` in `runs-on`. Without it, the job can land on a light runner and be OOM-killed.
- A long job that only waits for a heavy job must use `light`, or the waiters can hold both
  heavy runners and deadlock. Unlabelled jobs can run on any of runners 1 to 4.
- When adding a label, recreate the runners with it **before** merging the workflow change, while
  no jobs or releases are running or queued. `pull_request` workflows run the PR's own version,
  so a required check that asks for a label no runner has yet never starts and blocks the merge.
- Full Flutter test runs peaked at 8.3 GB with the default 6 test processes, so the workflows
  pass `--concurrency=4`.
- Caps can be overridden in `.env` (see `.env.example`). `memswap_limit - mem_limit` is a
  runner's swap allowance; RAM and swap must each fit the VM across all five runners.
- Containers that jobs start through the Docker socket are outside these caps.

## Android release runner

runner-5 builds the signed production Android bundle for the SpinFreeze app and nothing else.
It gets 8.5 GB RAM + 4 GB swap, because that build peaks at about 9 GB.

- Its only label is `spinfreeze-android-release`. `RUNNER_NO_DEFAULT_LABELS=1` drops
  `self-hosted`, `Linux` and `X64`, so ordinary jobs can't land on it. Jobs select it with
  `runs-on: spinfreeze-android-release`.
- It has no Docker socket and no shared cache or tool volumes, because PR jobs can write to
  those. This is not full isolation: PR jobs on runners 1 to 4 hold the host's Docker socket.
- The Mac override (`docker-compose.local.yml`) does not start it.

It needs a bigger VM than the 16 GB one used before. To set it up on the Windows desktop,
while no jobs or releases are running or queued:

1. Pause the watchdog, or it starts runner-5 before the VM has grown:
   `New-Item .maintenance`
2. In `%UserProfile%\.wslconfig`, under `[wsl2]`, set `memory=24GB` and `swap=12GB`.
3. `git pull`, then `docker compose down`.
4. Quit Docker Desktop, run `wsl --shutdown`, and start Docker Desktop again.
5. `wsl -d docker-desktop -e free -m` must show about 24000 MB of memory and 12288 MB of
   swap. If it doesn't, stop here.
6. `docker compose up -d`
7. Check that all five runners are online in the organization's runner list and that
   `<prefix>-5` has only the `spinfreeze-android-release` label.
8. `Remove-Item .maintenance`

If `.env` sets `MONITOR_RUNNER_COUNT` or `MONITOR_EXPECTED_RUNNERS`, add runner-5 there too.

## Self-healing and disk cleanup (Windows host)

`runner-watchdog.ps1` runs every 5 min as the scheduled task `GitHubActionsRunnerWatchdog`
(install with `.\setup-watchdog.ps1`; log in `watchdog.log`). It escalates:

1. Runner container not running → `docker compose up -d`.
2. Container up but the runner is offline or missing on GitHub for 15+ min → restart that service.
3. Docker engine unresponsive for 3 checks **and** GitHub agrees the runners are down →
   save diagnostics to `diagnostics/`, kill Docker Desktop, `wsl --shutdown`, restart.
   This is capped at 2 recoveries per 6h, after which it only alerts.

It also prunes Docker once a day: containers stopped for 24h, dangling images, build
cache over 20 GB, and anonymous volumes. When disk is under pressure it also removes
all unused images.

**Pause it for maintenance** by creating a `.maintenance` file in the repo root.
Slack messages go out only when `SLACK_WEBHOOK_URL` is set.

Jobs run as **root** (`HOME=/root`), so caches live under `/root`. The cache volumes are
mounted there, and `register-and-run.sh` caps Gradle (10 GB) and Bun (5 GB) and clears
`.dartServer` and old `_diag` logs after each job. Before 2026-12-07 the caps targeted
`/home/runner`, and each container's writable layer grew to ~90 GB.

Recreating runner containers resets them to the image's runner version. GitHub then
makes them self-update (~1 min), sometimes after a first job; this is expected.

`register-and-run.sh` deletes the runner's old GitHub entry before registering. Without that,
a restarted runner can show as online but never get jobs, and the watchdog can't tell.

## Synology NAS Deployment

For running these runners on a Synology NAS, see **[SYNOLOGY.md](SYNOLOGY.md)** for complete setup and update instructions.

Key differences from standard deployment:
- Uses shared folders (`/volume1/gh-runner`, `/volume1/gh-runner2`) instead of Docker volumes
- Requires manual script upload and permission setup
- Uses `update-synology-runners.sh` instead of PowerShell update script
- KVM hardware acceleration not available (software emulation only)

## Updating Flutter Version

Flutter SDK lives in a shared Docker volume, managed by the `flutter-sdk` init container. Updating does not require an image rebuild.

```powershell
# Update to latest stable (~2 minutes)
.\update-flutter.ps1

# Or pin to a specific version
.\update-flutter.ps1 -Version 3.41.9
```

Runners pick up the new version on their next ephemeral cycle. No restart needed.
