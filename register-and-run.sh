#!/usr/bin/env bash
set -euo pipefail

: "${GH_OWNER:?}"
: "${GH_PAT:?}"
: "${GH_REPO:=}"  # Optional - leave empty for org-level registration
: "${RUNNER_LABELS:=self-hosted,Linux,X64}"
: "${RUNNER_NAME:=runner-$(hostname)-$$}"
: "${RUNNER_GROUP:=Default}"
: "${RUNNER_NO_DEFAULT_LABELS:=0}"  # 1 = register with RUNNER_LABELS only
: "${RUNNER_GRADLE_CACHE_MAX_GB:=10}"
: "${RUNNER_BUN_CACHE_MAX_GB:=5}"

# Determine if org-level or repo-level registration
if [ -z "$GH_REPO" ]; then
  API="https://api.github.com/orgs/${GH_OWNER}/actions/runners/registration-token"
  RUNNER_URL="https://github.com/${GH_OWNER}"
  echo "[runner] starting; org=${GH_OWNER} labels=${RUNNER_LABELS} group=${RUNNER_GROUP}"
else
  API="https://api.github.com/repos/${GH_OWNER}/${GH_REPO}/actions/runners/registration-token"
  RUNNER_URL="https://github.com/${GH_OWNER}/${GH_REPO}"
  echo "[runner] starting; repo=${GH_OWNER}/${GH_REPO} labels=${RUNNER_LABELS} group=${RUNNER_GROUP}"
fi

# --- Locate config.sh (varies by image/tag) ---
CANDIDATES=(
  "/home/runner/actions-runner"
  "/actions-runner"
  "/home/runner"
  "/"
)
RUNNER_DIR=""
for d in "${CANDIDATES[@]}"; do
  if [ -f "$d/config.sh" ]; then
    RUNNER_DIR="$d"
    break
  fi
done
if [ -z "$RUNNER_DIR" ]; then
  # last resort: search shallowly (cheap)
  found=$(find / -maxdepth 3 -type f -name config.sh 2>/dev/null | head -n1 || true)
  if [ -n "$found" ]; then
    RUNNER_DIR="$(dirname "$found")"
  fi
fi

if [ -z "$RUNNER_DIR" ]; then
  echo "[runner] FATAL: could not locate config.sh in known paths."
  echo "[runner] Debug listing under /home/runner:"
  ls -lah /home/runner || true
  echo "[runner] Debug listing under /:"
  ls -lah / || true
  exit 1
fi

echo "[runner] using RUNNER_DIR=$RUNNER_DIR"
cd "$RUNNER_DIR"
export RUNNER_ALLOW_RUNASROOT=1
# Jobs run as root, so their caches land in $HOME (/root), not /home/runner.
# Until 2026-12-07 this defaulted to /home/runner, so the cleanup below never
# touched the real caches and each container's writable layer grew to ~90 GB.
RUNNER_HOME="${RUNNER_HOME:-$HOME}"

# GitHub adds self-hosted/Linux/X64 to every runner unless told not to, and any job
# asking for only those could then land on a dedicated runner.
LABEL_ARGS=(--labels "$RUNNER_LABELS")
if [ "$RUNNER_NO_DEFAULT_LABELS" = "1" ]; then
  LABEL_ARGS+=(--no-default-labels)
fi

# --- Main loop: re-register and run after each ephemeral job completes ---
# Instead of exiting and relying on Docker’s restart policy (which causes
# full container lifecycle churn and makes com.docker.backend burn CPU),
# we loop inside the container. The ephemeral runner exits after one job,
# then we re-register with a fresh token and start again.
ITERATION=0

cleanup() {
  echo "[runner] received shutdown signal, exiting loop ..."
  exit 0
}
trap cleanup SIGTERM SIGINT

# After a restart the old GitHub entry for this runner still has an open session.
# `config.sh --replace` reuses that entry, and the runner can then show as online
# but never get a job. Delete the entry so config.sh creates a new one. Best effort:
# if this fails (GitHub refuses while a job is assigned), --replace still applies.
remove_stale_registration() {
  local runners_api="${API%/registration-token}" ids id code
  ids=$(curl -fsS --max-time 30 -G \
    -H "Authorization: token ${GH_PAT}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "User-Agent: spinfreeze-runner" \
    --data-urlencode "name=${RUNNER_NAME}" \
    "$runners_api" | \
    jq -r --arg name "$RUNNER_NAME" '.runners[] | select(.name == $name) | .id') || {
    echo "[runner] could not look up old registrations, continuing"
    return 0
  }
  for id in $ids; do
    code=$(curl -sS --max-time 30 -o /dev/null -w "%{http_code}" -X DELETE \
      -H "Authorization: token ${GH_PAT}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -H "User-Agent: spinfreeze-runner" \
      "$runners_api/$id") || true
    echo "[runner] delete old registration id=$id http=$code"
  done
}

dir_kb() {
  { du -sk "$1" 2>/dev/null || true; } | \
    awk 'NR { print $1+0; found=1 } END { if (!found) print 0 }'
}

cleanup_after_job() {
  local work_dir="$RUNNER_DIR/_work"
  local before_kb after_kb gradle_kb gradle_limit_kb

  before_kb=$(dir_kb "$work_dir")
  before_kb=$((before_kb + $(dir_kb "$RUNNER_HOME/.gradle") + $(dir_kb "$RUNNER_HOME/.android/avd")))
  echo "[runner] post-job cleanup starting; disposable=${before_kb}KB"

  # The runner is ephemeral, but this container intentionally stays alive and
  # re-registers. Remove the completed job's checkout/build tree before the
  # next registration so it cannot accumulate in the writable container layer.
  if [ -d "$work_dir" ]; then
    find "$work_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
  fi

  # Emulator user data is disposable CI state, but the AVD definitions are not:
  # the image pre-creates test_avd under /root/.android/avd. Keep each AVD's
  # config.ini and pristine userdata.img and drop everything a run generated
  # (userdata-qemu.img, snapshots, cache.img, locks).
  for avd in "$RUNNER_HOME"/.android/avd/*.avd; do
    [ -d "$avd" ] || continue
    find "$avd" -mindepth 1 -maxdepth 1 ! -name config.ini ! -name userdata.img \
      -exec rm -rf -- {} + 2>/dev/null || true
  done
  rm -rf "$RUNNER_HOME/.android/cache" 2>/dev/null || true

  # Keep Gradle warm while it is small, but cap its persistent writable-layer
  # cost. Wrapper distributions are retained to avoid needless redownloads.
  gradle_kb=$(dir_kb "$RUNNER_HOME/.gradle")
  gradle_limit_kb=$((RUNNER_GRADLE_CACHE_MAX_GB * 1024 * 1024))
  if (( gradle_kb >= gradle_limit_kb )); then
    echo "[runner] Gradle state is ${gradle_kb}KB; pruning at ${RUNNER_GRADLE_CACHE_MAX_GB}GB cap"
    rm -rf "$RUNNER_HOME/.gradle/caches" "$RUNNER_HOME/.gradle/daemon" \
      "$RUNNER_HOME/.gradle/native" "$RUNNER_HOME/.gradle/workers" 2>/dev/null || true
  fi

  # Bun's package cache has no built-in bound (it reached 21 GB per container).
  local bun_kb bun_limit_kb
  bun_kb=$(dir_kb "$RUNNER_HOME/.bun/install/cache")
  bun_limit_kb=$((RUNNER_BUN_CACHE_MAX_GB * 1024 * 1024))
  if (( bun_kb >= bun_limit_kb )); then
    echo "[runner] Bun cache is ${bun_kb}KB; pruning at ${RUNNER_BUN_CACHE_MAX_GB}GB cap"
    rm -rf "$RUNNER_HOME/.bun/install/cache" 2>/dev/null || true
  fi

  # Dart analysis-server state is per-checkout and disposable (reached 7 GB).
  rm -rf "$RUNNER_HOME/.dartServer" 2>/dev/null || true

  # Runner diagnostic logs accumulate one set per job.
  find "$RUNNER_DIR/_diag" -type f -mtime +1 -delete 2>/dev/null || true

  # Remove abandoned job temp files without touching files from the current day.
  find /tmp -mindepth 1 -maxdepth 1 -mtime +1 -exec rm -rf -- {} + 2>/dev/null || true

  after_kb=$(dir_kb "$work_dir")
  after_kb=$((after_kb + $(dir_kb "$RUNNER_HOME/.gradle") + $(dir_kb "$RUNNER_HOME/.android/avd")))
  echo "[runner] post-job cleanup complete; disposable=${before_kb}KB -> ${after_kb}KB"
}

if [ "${RUNNER_CLEANUP_ONLY:-0}" = "1" ]; then
  cleanup_after_job
  exit 0
fi

while true; do
  ITERATION=$((ITERATION + 1))
  echo "[runner] === iteration $ITERATION ==="

  # --- Get a fresh registration token ---
  echo "[runner] fetching registration token ..."
  HTTP=$(curl -fsS --max-time 30 -w "%{http_code}" -D /tmp/h -o /tmp/b -X POST \
    -H "Authorization: token ${GH_PAT}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "User-Agent: spinfreeze-runner" \
    "${API}" || true)

  if [ "$HTTP" != "201" ]; then
    echo "[runner] GitHub API http=$HTTP"
    echo "--- RESPONSE HEADERS ---"; cat /tmp/h || true
    echo "--- RESPONSE BODY ---"; cat /tmp/b || true
    echo "[runner] If http=404, ensure Actions are enabled for the repo (Settings > Actions)."
    echo "[runner] retrying in 30s ..."
    sleep 30
    continue
  fi
  REG_TOKEN=$(jq -r .token < /tmp/b)

  # --- Clean up stale configuration from previous ephemeral runs ---
  if [ -f ".runner" ]; then
    echo "[runner] cleaning up stale configuration files ..."
    rm -f .runner .credentials .credentials_rsaparams .env .path 2>/dev/null || true
  fi

  remove_stale_registration

  # --- Configure ephemeral runner ---
  if ! ./config.sh \
    --ephemeral \
    --unattended \
    --replace \
    --url "${RUNNER_URL}" \
    --token "${REG_TOKEN}" \
    --name "${RUNNER_NAME}" \
    "${LABEL_ARGS[@]}" \
    --runnergroup "${RUNNER_GROUP}"; then
    echo "[runner] config.sh failed, retrying in 30s ..."
    sleep 30
    continue
  fi

  echo "[runner] listening for jobs ..."
  ./run.sh || true

  cleanup_after_job

  echo "[runner] run exited, re-registering in 5s ..."
  sleep 5
done
