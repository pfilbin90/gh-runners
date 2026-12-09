# Docker disk cleanup — plan (2026-12-07)

## Why

- C: is 95% full: 94 GB free of 1.8 TB.
- `docker_data.vhdx` (`%LOCALAPPDATA%\Docker\wsl\disk\`) is **727 GB** on C:.
  It was 490 GB in November.
- Inside the VM, the data disk (`/mnt/docker-desktop-disk`) uses **443 GB of a
  1 TB limit**, so about 284 GB of the vhdx is slack that the host can get back.
- **The real hazard is that the limit is larger than the host can supply.** The
  guest thinks it has 512 GB free, but C: can only grow the vhdx by about 94 GB.
  If C: fills, every container write fails at once.
- This is **not** proven to be the cause of the 2026-12-07 hang. No disk-full
  events were logged, and the `sdd` I/O errors in dmesg came from the recovery
  restart. Do it anyway, as risk reduction.

## What we know about the 443 GB

- Docker uses the **containerd image store** (`UseContainerdSnapshotter: true`).
  Image layers and snapshots live under `data/containerd`, not `data/docker`.
- `data/docker` itself is small: volumes 3.1 GB (mostly `flutter-sdk` at 2 GB),
  containers 0.5 GB.
- Listed images total only about 60 GB. The rest is likely **build cache and
  snapshots** left by CI jobs, because the runners mount the host
  `docker.sock`, so every `docker build` or `supabase start` in a job lands on
  the host engine.
- An exact breakdown is still needed (step 1). Running `du` over containerd
  while 4 jobs were active made WSL unresponsive, so measure only when the
  runners are idle.

## Steps

All steps run in a maintenance window with the runners stopped. Estimated
downtime is 30–90 min, mostly compaction or the move.

### 1. Stop runners and measure

```powershell
docker compose stop          # stop, NOT down: keeps the runner image "in use"
docker system df -v > $env:TEMP\df-before.txt
Get-Item "$env:LOCALAPPDATA\Docker\wsl\disk\docker_data.vhdx" | Select Length
```

Record the image, build-cache and container totals here before deleting
anything.

### 2. Prune (Docker still running)

```powershell
docker container prune -f            # stopped job containers
docker builder prune -af             # all build cache, likely the bulk
docker image prune -af               # images not used by any container
docker volume prune -f               # anonymous volumes only (3 × 38 MB)
docker system df                     # compare with step 1
```

- Named volumes (`gh-runners_*`) are **not** touched. `volume prune` without
  `-a` only removes anonymous volumes.
- `image prune -a` keeps `ghcr.io/pfilbin90/actions-runner-flutter` because the
  stopped runner containers still reference it. It **removes**
  `ghcr.io/spinfreezeapp/actions-runner-flutter` (23 GB, unused; see decision
  1), the Supabase Postgres images (4.3 GB × 2, which jobs will re-pull) and
  the misc base images.

### 3. Return freed space to the host

```powershell
# Trim first: with sparseVhd this alone may shrink the file
wsl -d docker-desktop -e fstrim -v /mnt/docker-desktop-disk
```

Then quit Docker Desktop and run `wsl --shutdown`. Compact with diskpart as
admin:

```
select vdisk file="C:\Users\pjf71\AppData\Local\Docker\wsl\disk\docker_data.vhdx"
attach vdisk readonly
compact vdisk
detach vdisk
```

Expect the file to end up about the size of real usage after step 2.

### 4. Fix the size mismatch (pick one; see decision 2)

- **A (recommended):** move the disk image to **D:** (1.6 TB free) via Docker
  Desktop → Settings → Resources → Advanced → Disk image location. C: pressure
  then stops mattering for Docker. Do this *after* steps 2–3, so the copy is
  small.
- **B:** keep it on C: and lower the disk size limit in the same settings pane
  to something C: can actually back, e.g. 300 GB. Check whether Docker Desktop
  allows shrinking in place; it may require a disk reset, which re-pulls
  everything.

### 4b. Raise VM memory (while WSL is shut down)

In `C:\Users\pjf71\.wslconfig` change `memory=16GB` to `memory=24GB`. It takes
effect on the next VM start.

### 5. Restart and verify

```powershell
# start Docker Desktop, then
docker compose up -d
```

Confirm all 4 runners are online in the org runner list, and that a job
succeeds.

### 6. Prevent regrowth

After step 1 shows what actually grows, add a scheduled prune. The simplest is
to extend `monitor-runners.ps1` or add a weekly task:

```powershell
docker builder prune -f --filter "until=168h"
docker image prune -f --filter "until=168h"
docker container prune -f --filter "until=24h"
```

The time filters keep anything recent, so it is safe while jobs run.

## Decisions (2026-12-07; the only goal is stable runners)

1. **Prune `spinfreezeapp/actions-runner-flutter`.** No switch was intended,
   and the runners stay on `pfilbin90`.
2. **Option A: move the disk image to D:.** D: is an internal NVMe SSD (ADATA
   S70 Blade 2 TB, 1.6 TB free), so it is as fast as C:.
3. **Raise the WSL VM memory in the same window**, since it also needs a
   `wsl --shutdown`. In `C:\Users\pjf71\.wslconfig` set `memory=16GB` →
   `memory=24GB` (host has 31 GB). Leave the per-runner `mem_limit` as is.
   Under 4 jobs the VM sat at its full 16 GB, and memory pressure is the
   leading suspect for the engine hangs.
4. **When:** the next time the queue is empty. **Urgency:** the vhdx grew
   about 237 GB in 3 weeks (490 → 727 GB, Nov 17 → Dec 7), roughly 11 GB/day,
   against 94 GB free on C:. Do it within days, not weeks.

## Related findings (separate follow-ups, not part of this cleanup)

- **The VM memory is at its 16 GB cap under load.** Four runners each have
  `mem_limit: 12g` (48 GB total) inside a 16 GB VM (`.wslconfig`). Memory
  pressure is a plausible candidate for the unexplained engine hangs. Consider
  raising `memory=` (host has 31 GB) or lowering per-runner limits.
- **The `pub-cache`, `npm-cache`, `pnpm-store` and `flutter-cache` volumes are
  empty** (8 KB each), so those caches are not caching anything. Something
  probably points them elsewhere or wipes them.
- **The Slack alerts can't fire** until `SLACK_WEBHOOK_URL` is set in `.env`.
