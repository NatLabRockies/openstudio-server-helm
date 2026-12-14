#!/usr/bin/env bash
# Submit an openstudio-bem-to-surrogate-gem rake task (e.g. execute_sequential)
# from *inside* the cluster via the jump-pod, instead of over the
# kubectl port-forward tunnel (localhost:61570), which drops on long runs.
#
# Requires jump_pod.enabled=true (helm --set jump_pod.enabled=true).
#
# What this does:
#   1. Packs a minimal copy of the gem project (skips vendored .bundle gems, .venv,
#      measure test output,
#      old outputs/, spec/integration, tmp, sweep_results, SR1, notebook)
#   2. Copies it into the jump pod under /mnt/openstudio/bem-to-surrogate (PVC)
#   3. Rewrites the *copy's* configs.yml to use the in-cluster server URL
#      and the openstudio_meta CLI already baked into the pod image
#   4. Installs any missing gem deps (image ships most of them already),
#      self-healing stale Gemfile.lock entries that bundler flags
#   5. Launches `rake <task>` detached (setsid/nohup) inside the pod so a
#      dropped kubectl exec/tunnel does NOT kill the run
#
# Usage:
#   ./submit_from_jump_pod.sh /path/to/openstudio-bem-to-surrogate-gem [rake_task]
#
# rake_task defaults to execute_sequential (e.g. pass "execute" or
# "submit_osa" to run something else).
#
# Env overrides: NAMESPACE, JUMP_POD_LABEL, IN_CLUSTER_SERVER_URI,
#                OS_META_PATH, REMOTE_ROOT, SKIP_COPY, SKIP_BUNDLE,
#                CHECK_ONLY (1 = read-only: report expected vs created batches
#                using the already-staged project; nothing is copied or deleted),
#                PVC_ROOT, FORCE_RESTAGE (1 = restage even if rake is running),
#                JUMP_POD_RELEASE (Helm release label to select the pod),
#                RELOCK_ON_FAILURE (1 = last-resort full lockfile re-resolve)

set -euo pipefail

# macOS has no `timeout`; use GNU `gtimeout` (brew install coreutils) when
# present and otherwise run the command without a timeout.
with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"
  else "$@"; fi
}

NAMESPACE="${NAMESPACE:-openstudio-server}"
JUMP_POD_LABEL="${JUMP_POD_LABEL:-jump-pod}"
IN_CLUSTER_SERVER_URI="${IN_CLUSTER_SERVER_URI:-http://web}"
OS_META_PATH="${OS_META_PATH:-/opt/openstudio/bin/openstudio_meta}"
# openstudio_meta forces this GEM_HOME internally; its gems must live here.
META_GEM_HOME="${META_GEM_HOME:-/opt/openstudio/gems}"
# Default to the NFS PVC (/mnt/openstudio) so the staged repo, log, PID lock and
# submit manifest survive pod eviction/recreation (/outputs is an emptyDir).
REMOTE_ROOT="${REMOTE_ROOT:-/mnt/openstudio/bem-to-surrogate}"
PVC_ROOT="${PVC_ROOT:-/mnt/openstudio}"
# REMOTE_ROOT is wiped on re-stage; it must be a strict descendant of the PVC so the
# wipe can't hit unrelated data and the sibling STATE_DIR stays on durable storage.
REMOTE_ROOT="${REMOTE_ROOT%/}"
case "$REMOTE_ROOT" in
  "${PVC_ROOT}"/?*) ;;
  *) echo "REMOTE_ROOT (${REMOTE_ROOT}) must be a subdirectory of ${PVC_ROOT}" >&2; exit 1 ;;
esac
case "$REMOTE_ROOT" in
  *..*|*[[:space:]\'\"]*) echo "REMOTE_ROOT contains unsupported characters" >&2; exit 1 ;;
esac
STATE_DIR="${REMOTE_ROOT}.state"   # survives the re-stage wipe of REMOTE_ROOT
FORCE_RESTAGE="${FORCE_RESTAGE:-0}" # 1 = restage even if a submission is still running
BATCH_ONLY_MATCH="${BATCH_ONLY_MATCH:-0}"   # 1 = match server analyses by Batch<N> only (names lack project name)
CHECK_ONLY="${CHECK_ONLY:-0}"      # 1 = only compare expected vs created batches
CHUNK_SIZE="${CHUNK_SIZE:-100m}"   # split size for the resilient copy
MAX_RETRIES="${MAX_RETRIES:-6}"    # retries per chunk/command before giving up
SKIP_COPY="${SKIP_COPY:-0}"        # 1 = reuse project already staged in the pod
SKIP_BUNDLE="${SKIP_BUNDLE:-0}"    # 1 = skip bundle install (already done)
RELOCK_ON_FAILURE="${RELOCK_ON_FAILURE:-0}" # 1 = allow full Gemfile.lock re-resolve in pod as last resort
BUNDLE_FATAL_RC=86                 # in-pod exit code meaning "bundler failed deterministically"
# Shared caches on the PVC, outside every lane's REMOTE_ROOT (which each submit wipes), 2026-11-26:
#   gems:    ${CACHE_ROOT}/bundle/<hash of Gemfile, Gemfile.lock, gemspec>; a changed lock gets a new directory
#   weather: ${CACHE_ROOT}/weather (only files missing there are uploaded; the stage gets a symlink to it)
CACHE_ROOT="${CACHE_ROOT:-${PVC_ROOT}/bem-to-surrogate-cache}"
NO_CACHE="${NO_CACHE:-0}"          # 1 = old behaviour (gems in REMOTE_ROOT/.bundle, weather in the repo tarball)

# Retry a kubectl command a few times with backoff; the apiserver connection
# (same one port-forward uses) can drop mid-transfer, so treat that as
# transient rather than fatal. If RETRY_STOP_RC is set and the command exits
# with that code, the failure is permanent and is returned without retrying.
retry_kubectl() {
  local attempt=1
  local delay=5
  local rc
  while true; do
    rc=0
    "$@" || rc=$?
    (( rc == 0 )) && return 0
    if [[ -n "${RETRY_STOP_RC:-}" && "$rc" == "$RETRY_STOP_RC" ]]; then
      echo "Command failed permanently (exit ${rc}), not retrying: $*" >&2
      return "$rc"
    fi
    if (( attempt >= MAX_RETRIES )); then
      echo "Command failed after ${attempt} attempts: $*" >&2
      return 1
    fi
    echo "  (attempt ${attempt} failed, retrying in ${delay}s: $*)" >&2
    sleep "$delay"
    attempt=$(( attempt + 1 ))
    delay=$(( delay * 2 ))
  done
}

GEM_DIR="${1:?Usage: $0 /path/to/openstudio-bem-to-surrogate-gem [rake_task]}"
RAKE_TASK="${2:-execute_sequential}"

GEM_DIR="$(cd "$GEM_DIR" && pwd)"
CONFIG_FILE="${GEM_DIR}/configs.yml"
if [[ "$NO_CACHE" == "1" ]]; then
  BUNDLE_DIR="${REMOTE_ROOT}/.bundle"
else
  BUNDLE_KEY="$(cat "$GEM_DIR/Gemfile" "$GEM_DIR/Gemfile.lock" "$GEM_DIR"/*.gemspec | shasum -a 256 | cut -c1-16)"
  BUNDLE_DIR="${CACHE_ROOT}/bundle/${BUNDLE_KEY}"
fi
WEATHER_CACHE="${CACHE_ROOT}/weather"
[[ -f "$CONFIG_FILE" ]] || { echo "configs.yml not found at ${CONFIG_FILE}" >&2; exit 1; }

# The batch definitions (parametric_space_Batch*.json / measure_space_Batch*.json)
# live in outputs/<project_name>/. _read_parametric_spaces globs that folder, so
# the project dir MUST be copied or the run silently falls back to the single
# default parametric_space.json instead of the full batch set.
PROJECT_NAME="$(awk '/^project_structure:/{f=1} f&&/^[[:space:]]+project_name:/{print $2; exit}' "$CONFIG_FILE" | tr -d '"'"'"'')"
[[ -n "$PROJECT_NAME" ]] || { echo "Could not read project_name from ${CONFIG_FILE}" >&2; exit 1; }
PROJECT_DIR="${GEM_DIR}/outputs/${PROJECT_NAME}"
[[ -d "$PROJECT_DIR" ]] || { echo "Project dir not found at ${PROJECT_DIR}" >&2; exit 1; }
BATCH_COUNT="$(find "$PROJECT_DIR" -maxdepth 1 -name 'parametric_space*.json' | wc -l | tr -d ' ')"
echo "=== Project '${PROJECT_NAME}': ${BATCH_COUNT} parametric_space batch file(s) ==="

JUMP_POD_SELECTOR="app=${JUMP_POD_LABEL}${JUMP_POD_RELEASE:+,release=${JUMP_POD_RELEASE}}"
get_jump_pod() {
  local pod="" attempt=1 delay=5 selector="$JUMP_POD_SELECTOR" pods n
  until [[ -n "$pod" ]]; do
    # Only Running pods: an evicted pod lingers in Error state and sorts first.
    pods="$(kubectl get pods -n "$NAMESPACE" -l "$selector" --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
    n="$(printf '%s\n' "$pods" | grep -c . || true)"
    if (( n > 1 )); then
      echo "Multiple running jump pods match '${selector}':" >&2
      printf '%s\n' "$pods" | sed 's/^/  /' >&2
      echo "Set JUMP_POD_RELEASE=<helm release> to disambiguate." >&2
      return 0
    fi
    pod="$(printf '%s' "$pods" | head -1)"
    [[ -n "$pod" ]] && break
    if (( attempt >= MAX_RETRIES )); then
      break
    fi
    echo "  (attempt ${attempt} failed to look up jump-pod, retrying in ${delay}s)" >&2
    sleep "$delay"
    attempt=$(( attempt + 1 ))
    delay=$(( delay * 2 ))
  done
  echo "$pod"
}
POD="$(get_jump_pod)"
if [[ -z "$POD" ]]; then
  echo "No running jump-pod found in namespace '${NAMESPACE}'." >&2
  echo "Enable it first: helm upgrade openstudio-server ./openstudio-server --set jump_pod.enabled=true ..." >&2
  exit 1
fi
echo "=== Using jump pod: ${POD} ==="

# Verify the PVC mount in jump-pod is healthy (not a stale NFS file handle after
# nfs-server-provisioner pod eviction/restart). If stale, automatically rollout-restart
# the jump-pod deployment and pick up the fresh pod.
PVC_CHECK_OUT="$(kubectl exec -n "$NAMESPACE" "$POD" -- ls -d "$PVC_ROOT" 2>&1 || true)"
if echo "$PVC_CHECK_OUT" | grep -qi "Stale file handle"; then
  echo "WARNING: ${POD} has a stale NFS file handle on ${PVC_ROOT}; restarting jump-pod deployment..." >&2
  JUMP_DEPLOY="$(kubectl get deployment -n "$NAMESPACE" -l "$JUMP_POD_SELECTOR" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [[ -n "$JUMP_DEPLOY" ]] || JUMP_DEPLOY="$JUMP_POD_LABEL"
  kubectl rollout restart deployment -n "$NAMESPACE" "$JUMP_DEPLOY"
  kubectl rollout status deployment -n "$NAMESPACE" "$JUMP_DEPLOY" --timeout=180s
  POD="$(get_jump_pod)"
  if [[ -z "$POD" ]]; then
    echo "No running jump-pod found after rollout restart." >&2
    exit 1
  fi
  echo "=== Using restarted jump pod: ${POD} ==="
fi

# Preflight: confirm jump-pod can actually reach the web service over the
# cluster pod network *before* spending minutes packing/copying/bundling.
# On this infrastructure, pod-to-pod overlay connectivity between specific
# node pairs has been observed to silently black-hole (TCP connect times
# out, no error) even though the Service/Endpoints/DNS all look healthy and
# kubectl exec/cp into the pod works fine -- so a submission can run for
# hours writing "started" without a single analysis ever reaching the
# server. Fail fast and loud here instead of discovering that after the
# fact by noticing no new analyses in the web UI.
# Preflight: confirm jump-pod can actually reach the web service over the
# cluster pod network *before* spending minutes packing/copying/bundling.
# NOTE: extensive live testing (see docs/port-forward-and-jump-pod-troubleshooting.md) confirmed
# in-cluster pod-to-pod networking is consistently healthy -- the real
# risk here is the *local* kubectl exec call itself failing to establish
# through the cluster's known intermittent external API gateway. That
# gateway has been observed to be *bursty*: stretches of ~75-80% failure
# lasting roughly a minute or two, alternating with stretches back down
# to the ~15-25% baseline. A backoff that grows unbounded (e.g. up to
# 160s) samples too infrequently to reliably catch the end of a bad
# burst -- capping the delay and using more attempts instead gives more
# samples across the same wall-clock time, which matters more here than a
# long final wait.
echo "=== Preflight: checking jump-pod -> ${IN_CLUSTER_SERVER_URI} connectivity ==="
PREFLIGHT_OK=0
PREFLIGHT_DELAY=5
PREFLIGHT_MAX_DELAY=15
PREFLIGHT_MAX_ATTEMPTS=$(( MAX_RETRIES * 2 ))
for attempt in $(seq 1 "$PREFLIGHT_MAX_ATTEMPTS"); do
  # Guard against `set -e`: kubectl exec propagates curl's own exit code
  # (e.g. 28 on connection timeout) into this assignment, which would
  # otherwise abort the whole script on the very first failed attempt
  # instead of actually retrying -- "|| true" keeps that from happening.
  # Test a lightweight JSON API endpoint (/projects.json), NOT the root
  # path ("/"). The root path renders a full dashboard page and can take
  # 8+ seconds under load, far exceeding what looked like a generous
  # timeout and producing false "unreachable" failures even while the
  # server was actively, successfully serving other clients the entire
  # time (confirmed live: /projects.json succeeded in ~8s while "/" kept
  # timing out at both 5s and 10s). --max-time is generous (20s) since the
  # app can be genuinely this slow under real load, not just unreachable.
  CODE="$(kubectl exec -n "$NAMESPACE" "$POD" -- curl -s -o /dev/null --max-time 150 -w "%{http_code}" "${IN_CLUSTER_SERVER_URI}/projects.json" 2>/dev/null || true)"
  # curl prints "000" (not a real status line) when the connection itself
  # times out/refuses/fails -- that must NOT count as success, even though
  # it's numeric. Any genuine HTTP response (even a 4xx/5xx from the app)
  # proves the pod network path is open, which is all this check verifies.
  if [[ "$CODE" =~ ^[0-9]{3}$ ]] && [[ "$CODE" != "000" ]]; then
    PREFLIGHT_OK=1
    break
  fi
  if (( attempt >= PREFLIGHT_MAX_ATTEMPTS )); then
    break
  fi
  echo "  (attempt ${attempt}/${PREFLIGHT_MAX_ATTEMPTS} could not reach ${IN_CLUSTER_SERVER_URI} from ${POD}, got '${CODE:-<no response>}', retrying in ${PREFLIGHT_DELAY}s)" >&2
  sleep "$PREFLIGHT_DELAY"
  if (( PREFLIGHT_DELAY * 2 <= PREFLIGHT_MAX_DELAY )); then
    PREFLIGHT_DELAY=$(( PREFLIGHT_DELAY * 2 ))
  else
    PREFLIGHT_DELAY=$PREFLIGHT_MAX_DELAY
  fi
done
if [[ "$PREFLIGHT_OK" != "1" ]]; then
  cat >&2 <<EOF
FATAL: jump-pod (${POD}) could not reach ${IN_CLUSTER_SERVER_URI} in
${PREFLIGHT_MAX_ATTEMPTS} attempts. In-cluster pod-to-pod networking has
been confirmed reliable (see docs/port-forward-and-jump-pod-troubleshooting.md) -- this most likely
means the cluster's known intermittent external API gateway (the same
issue behind occasional kubectl/helm 502s) had an unusually long bad
streak covering every attempt above, not that the pod network is down.
That gateway has been observed to be bursty (stretches of ~75-80% failure
lasting roughly a minute or two, alternating with much better stretches).

Just try again -- a second run succeeding is expected and does not mean
anything was "fixed"; it just means this run's attempts didn't all land
in a bad window. If it fails this way many times in a row, that's worth
re-reporting, since it would suggest a longer/broader gateway outage than
previously observed.
EOF
  exit 1
fi
echo "  OK: jump-pod can reach ${IN_CLUSTER_SERVER_URI}"

RECONCILE_RB="$(dirname "$0")/jump_pod_reconcile.rb"
run_reconcile() {
  kubectl exec -i -n "$NAMESPACE" "$POD" -- env BATCH_ONLY_MATCH="${BATCH_ONLY_MATCH:-0}" ruby - "$1" "$IN_CLUSTER_SERVER_URI" "${REMOTE_ROOT}/outputs/${PROJECT_NAME}" "$PROJECT_NAME" < "$RECONCILE_RB"
}
if [[ "$CHECK_ONLY" == "1" ]]; then
  echo "=== CHECK_ONLY=1: expected vs created batches (read-only, using staged project) ==="
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- test -d "${REMOTE_ROOT}/outputs/${PROJECT_NAME}" \
    || { echo "No staged project at ${REMOTE_ROOT}; run without CHECK_ONLY first" >&2; exit 1; }
  run_reconcile check
  exit $?
fi

LOCK_FILE="${REMOTE_ROOT}/${RAKE_TASK}.log.pid"
if [[ "$SKIP_COPY" == "1" ]]; then
  echo "=== SKIP_COPY=1: reusing project already staged at ${REMOTE_ROOT} ==="
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- test -f "${REMOTE_ROOT}/Rakefile" \
    || { echo "No staged project at ${REMOTE_ROOT}; rerun without SKIP_COPY=1" >&2; exit 1; }
else

# Restaging wipes REMOTE_ROOT (including the running task's log and lock), so refuse
# if the rake task is still alive.
if [[ "$FORCE_RESTAGE" != "1" ]]; then
  LIVE_PID="$(retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c '
    PID=$(cat "$1" 2>/dev/null); [ -n "$PID" ] && ps -p "$PID" -o pid= 2>/dev/null | grep -q . && echo "$PID"; true' _ "$LOCK_FILE" | tr -d ' \r')"
  if [[ -n "$LIVE_PID" ]]; then
    echo "rake ${RAKE_TASK} is still running in the pod (PID ${LIVE_PID}); restaging would wipe ${REMOTE_ROOT}." >&2
    echo "Use CHECK_ONLY=1 to inspect, SKIP_COPY=1 to reuse the stage, or FORCE_RESTAGE=1 to override." >&2
    exit 1
  fi
fi

# Stage chunks on the PVC, not /tmp: pod ephemeral storage is capped (10Gi) and
# exceeding it evicts the pod.
REMOTE_TMP="${REMOTE_ROOT}.chunks.$(date +%s).$$"
# Best-effort remote cleanup on any exit so a failed run doesn't leave GBs on the PVC.
cleanup_remote_tmp() {
  kubectl exec -n "$NAMESPACE" "$POD" -- rm -rf "$REMOTE_TMP" >/dev/null 2>&1 || true
}
trap cleanup_remote_tmp EXIT
REPO_EXCLUDES=(--exclude='.bundle' --exclude='outputs' --exclude='spec/integration'
  --exclude='.venv' --exclude='venv' --exclude='__pycache__' --exclude='*.pyc'
  --exclude='*/tests/output' --exclude='*/tests/run' --exclude='node_modules'
  --exclude='tmp' --exclude='tmp_analysis' --exclude='sweep_results' --exclude='SR1' --exclude='notebook'
  --exclude='.git' --exclude='.DS_Store')
[[ "$NO_CACHE" == "1" ]] || REPO_EXCLUDES+=(--exclude=./spec/files/weather)
# Stage re-use (2026-11-26): an unchanged repo (same tar stream hash as this lane's last stage) keeps the lane's stage
# and re-stages only the project folder. REUSE_STAGE=0 forces the full wipe.
# the weather folder is outside the tar (cached), so its file names and sizes join the hash: a new file forces a full stage
# The project name is not part of the hash, so a change of project keeps the stage (run 8, 2026-12-04): the sequencer
# writes project_name in configs.yml at each change, and on a kept stage this script writes it in the pod's copy.
# The top folder is not in the tar stream (its time changes when configs.yml is replaced), only what is in it.
# configs.yml joins the hash by its content without the project_name line, so each other change in it forces a full stage.
repo_sha() {  # $1 = the gem checkout
  { ( cd "$1" && ls -A | grep -vxE 'configs\.yml(\.tmp)?' | sed 's|^|./|' ) |
      COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$1" "${REPO_EXCLUDES[@]}" -T -
    grep -vE '^[[:space:]]+project_name:' "$1/configs.yml"
    ( cd "$1/spec/files/weather" && for f in *; do echo "$f $(($(wc -c < "$f")))"; done ); } | shasum -a 256 | cut -c1-32
}
REPO_SHA="$(repo_sha "$GEM_DIR")"
REUSE=0
if [[ "${REUSE_STAGE:-1}" == "1" && "$NO_CACHE" != "1" ]]; then
  old_sha="$(kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "[ -f '${REMOTE_ROOT}/Rakefile' ] && cat '${STATE_DIR}/repo.sha' 2>/dev/null" | tr -d '\r\n' || true)"
  [[ -n "$old_sha" && "$old_sha" == "$REPO_SHA" ]] && REUSE=1
fi
echo "=== Preparing remote directories (repo ${REPO_SHA:0:12}, reuse stage: ${REUSE}) ==="
# Run 8 sequencer: each submit of a lane is a new set of batches, so the submit state of the last group must not come back
# (with a reused stage it made "9 batch file(s) in pod (expected 5)" and the submit stopped).
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "rm -rf '${STATE_DIR}/submitted' '${STATE_DIR}/osa_submit_manifest.jsonl' '${REMOTE_ROOT}/outputs/${PROJECT_NAME}/submitted' '${REMOTE_ROOT}/outputs/${PROJECT_NAME}/osa_submit_manifest.jsonl'"
# Keep the submit manifest and already-submitted batch files across a re-stage
# so a rerun after eviction resumes instead of starting from zero. Merge-copy
# (never delete saved state first) and fail hard: the wipe below must not run
# unless the state is safely saved.
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "
set -e
mkdir -p '${STATE_DIR}'
P='${REMOTE_ROOT}/outputs/${PROJECT_NAME}'
if [ -f \"\$P/osa_submit_manifest.jsonl\" ]; then
  cp -f \"\$P/osa_submit_manifest.jsonl\" '${STATE_DIR}/osa_submit_manifest.jsonl.tmp'
  mv -f '${STATE_DIR}/osa_submit_manifest.jsonl.tmp' '${STATE_DIR}/osa_submit_manifest.jsonl'
fi
if [ -d \"\$P/submitted\" ]; then
  mkdir -p '${STATE_DIR}/submitted'
  cp -a \"\$P/submitted/.\" '${STATE_DIR}/submitted/'
fi
" || { echo "Failed to save submit state to ${STATE_DIR}; not wiping ${REMOTE_ROOT}" >&2; exit 1; }
# rm can fail on NFS ".nfsXXXX" files held open by a still-running process from an
# interrupted earlier run; stop those first, then wipe. The [c] keeps pkill from
# matching (and SIGTERMing, exit 143) its own bash -c command line.
kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "pkill -f '[c]at ${REMOTE_ROOT}.chunks' 2>/dev/null; sleep 1; true" || true
if [[ "$REUSE" == "1" ]]; then
  # all of outputs: a kept stage can hold the folder of the project before this one
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- rm -rf "${REMOTE_ROOT}/outputs"
else
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- rm -rf "$REMOTE_ROOT"
fi
# Drop chunk dirs orphaned by hard-killed/evicted earlier runs (older than 12h).
kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
  'find "$(dirname "$1")" -maxdepth 1 -name "$(basename "$1").chunks.*" -mmin +720 -exec rm -rf {} + 2>/dev/null; true' _ "$REMOTE_ROOT" || true
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- mkdir -p "$REMOTE_ROOT" "$REMOTE_TMP"

# Split a tarball into chunks and copy each with retry, so one dropped
# websocket only costs that chunk instead of the whole multi-GB transfer.
copy_tarball_to_pod() {
  local tarball="$1" label="$2"
  local chunk_dir num_chunks
  chunk_dir="$(mktemp -d -t bem_to_surrogate_chunks_XXXX)"
  split -b "$CHUNK_SIZE" "$tarball" "${chunk_dir}/${label}_"
  rm -f "$tarball"
  num_chunks="$(ls -1 "$chunk_dir" | wc -l | tr -d ' ')"
  echo "  -> ${label}: ${num_chunks} chunk(s)"
  local chunk name
  for chunk in "${chunk_dir}"/${label}_*; do
    name="$(basename "$chunk")"
    echo "     ${name}"
    retry_kubectl kubectl cp "$chunk" "${NAMESPACE}/${POD}:${REMOTE_TMP}/${name}"
  done
  rm -rf "$chunk_dir"
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
    'set -o pipefail; cat "$1"/"$2"_* | tar -xzf - -C "$3" && rm -f "$1"/"$2"_*' _ "$REMOTE_TMP" "$label" "$REMOTE_ROOT"
}

if [[ "$REUSE" != "1" ]]; then
echo "=== Packing repo (excluding .bundle, outputs, spec/integration, tmp, tmp_analysis, sweep_results, SR1, notebook, .git) ==="
# COPYFILE_DISABLE stops macOS tar from emitting AppleDouble "._*" resource
# files, which otherwise litter the pod and confuse Dir globs.
REPO_TARBALL="$(mktemp -t bem_to_surrogate_XXXX).tar.gz"
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$REPO_TARBALL" -C "$GEM_DIR" "${REPO_EXCLUDES[@]}" .
copy_tarball_to_pod "$REPO_TARBALL" repo

if [[ "$NO_CACHE" != "1" ]]; then
  echo "=== Weather cache: upload files missing in ${WEATHER_CACHE}, link it into the stage ==="
  have="$(retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
    "mkdir -p '${WEATHER_CACHE}' && cd '${WEATHER_CACHE}' && find . -maxdepth 1 -type f -printf '%f %s\\n'" | tr -d '\r')"
  WLIST="$(mktemp -t bem_to_surrogate_wlist_XXXX)"
  ( cd "${GEM_DIR}/spec/files/weather" && for f in *; do
      [ -f "$f" ] || continue
      grep -qxF "$f $(($(wc -c < "$f")))" <<<"$have" || echo "$f"
    done ) > "$WLIST"
  echo "  -> $(wc -l < "$WLIST" | tr -d ' ') weather file(s) to upload"
  if [ -s "$WLIST" ]; then
    WTARBALL="$(mktemp -t bem_to_surrogate_w_XXXX).tar.gz"
    COPYFILE_DISABLE=1 tar --no-xattrs -czf "$WTARBALL" -C "${GEM_DIR}/spec/files/weather" -T "$WLIST"
    WREMOTE="${CACHE_ROOT}/weather.incoming.$$"
    REMOTE_ROOT_SAVED="$REMOTE_ROOT"; REMOTE_ROOT="$WREMOTE"  # copy_tarball_to_pod extracts into REMOTE_ROOT
    retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- mkdir -p "$WREMOTE"
    copy_tarball_to_pod "$WTARBALL" weather
    REMOTE_ROOT="$REMOTE_ROOT_SAVED"
    # whole files only: move each extracted file into the cache (same filesystem, atomic rename)
    retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
      'set -e; cd "$1"; for f in *; do mv -f "$f" "$2/$f"; done; cd /; rmdir "$1"' _ "$WREMOTE" "$WEATHER_CACHE"
  fi
  rm -f "$WLIST"
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
    "mkdir -p '${REMOTE_ROOT}/spec/files' && rm -rf '${REMOTE_ROOT}/spec/files/weather' && ln -s '${WEATHER_CACHE}' '${REMOTE_ROOT}/spec/files/weather' && ls '${REMOTE_ROOT}/spec/files/weather/' | wc -l"
fi

retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "mkdir -p '${STATE_DIR}' && echo '${REPO_SHA}' > '${STATE_DIR}/repo.sha'"
else
  echo "=== Repo unchanged: stage kept (only the project folder is re-staged) ==="
fi

echo "=== Packing project dir outputs/${PROJECT_NAME} (${BATCH_COUNT} batch files) ==="
# Stale osa_workflow* artifacts from earlier runs are excluded; sequential mode
# The run-weather folder (rebuilt per batch from spec/files/weather by _refresh_weather_dir_for_batch, 173 MB) and the
# local logs are excluded too (2026-11-26).
# regenerates each batch's OSA immediately before submitting it.
PROJ_TARBALL="$(mktemp -t bem_to_surrogate_proj_XXXX).tar.gz"
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$PROJ_TARBALL" -C "$GEM_DIR" \
  --exclude='.DS_Store' --exclude='osa_workflow*' --exclude='osa_submit_manifest.jsonl' \
  --exclude="outputs/${PROJECT_NAME}/weather" --exclude='*.log' \
  "outputs/${PROJECT_NAME}"
copy_tarball_to_pod "$PROJ_TARBALL" proj

retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- rm -rf "$REMOTE_TMP"
# Restore saved state into the fresh stage.
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "
set -e
P='${REMOTE_ROOT}/outputs/${PROJECT_NAME}'
mkdir -p \"\$P\"
if [ -f '${STATE_DIR}/osa_submit_manifest.jsonl' ]; then
  cp -f '${STATE_DIR}/osa_submit_manifest.jsonl' \"\$P/\"
fi
if [ -d '${STATE_DIR}/submitted' ]; then
  mkdir -p \"\$P/submitted\"
  cp -a '${STATE_DIR}/submitted/.' \"\$P/submitted/\"
fi
"
fi

echo "=== Preparing project in pod (strip macOS cruft, git init, outputs dir) ==="
# The gemspec calls `git ls-files`, so a git repo must exist or the Rakefile
# load emits fatal errors. outputs/ is excluded from the tarball but required.
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -lc "
set -e
cd '${REMOTE_ROOT}'
find . -name '._*' -delete 2>/dev/null || true
find . -name '.DS_Store' -delete 2>/dev/null || true
mkdir -p outputs
git config --global --add safe.directory '${REMOTE_ROOT}' 2>/dev/null || true
if [ ! -d .git ]; then git init -q && git add -A >/dev/null 2>&1 || true; fi
"

echo "=== Rewriting configs for the pod (server URI, paths, batch discovery) ==="
# Two configs matter:
#   1. the root configs.yml
#   2. outputs/<project>/configs.yml, the per-project config, which on a normal
#      macOS run holds absolute /Users/... paths and the localhost tunnel URL.
# The project config also needs measure_space_from_existing_project_folder=true
# so _read_parametric_spaces globs the project folder for all batch files
# instead of silently falling back to the single default parametric_space.json.
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- ruby -e "
require 'yaml'
root = '${REMOTE_ROOT}'
[
  File.join(root, 'configs.yml'),
  File.join(root, 'outputs', '${PROJECT_NAME}', 'configs.yml'),
].each do |path|
  next unless File.file?(path)
  cfg = YAML.load_file(path)
  et = cfg['external_tools'] ||= {}
  et['server_uri']   = '${IN_CLUSTER_SERVER_URI}'
  et['os_meta_path'] = '${OS_META_PATH}'
  et['ruby_path']    = nil
  if (ps = cfg['project_structure'])
    ps['project_name'] = '${PROJECT_NAME}'  # a kept stage has the configs.yml of the stage before
    ps['dir_output']   = File.join(root, 'outputs')
    ps['dir_measures'] = File.join(root, 'lib', 'measures')
    ps['dir_weather']  = File.join(root, 'spec', 'files', 'weather')
    ps['dir_models']   = File.join(root, 'spec', 'files', 'models')
  end
  cfg['measure_space_from_existing_project_folder'] = true
  File.write(path, cfg.to_yaml)
  puts \"rewrote #{path}\"
end
"

echo "=== Verifying batch files landed in the pod ==="
POD_BATCHES="$(retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
  "for f in '${REMOTE_ROOT}/outputs/${PROJECT_NAME}'/parametric_space*.json '${REMOTE_ROOT}/outputs/${PROJECT_NAME}/submitted'/parametric_space*.json; do [ -e \"\$f\" ] && basename \"\$f\"; done | sort -u | wc -l" | tr -d ' \r')"
echo "  -> ${POD_BATCHES} batch file(s) in pod (expected ${BATCH_COUNT})"
if [[ "$POD_BATCHES" != "$BATCH_COUNT" ]]; then
  echo "Batch file count mismatch; aborting rather than submitting a partial run." >&2
  exit 1
fi

# The pod image ships some of these gems at the wrong versions and is missing
# openstudio-extension entirely, so resolve the real Gemfile.lock instead.
if [[ "$SKIP_BUNDLE" == "1" ]]; then
  echo "=== SKIP_BUNDLE=1: skipping bundle install ==="
else
  # The copied Gemfile.lock is gitignored and generated on macOS, so it can be
  # stale or inconsistent for the pod (e.g. `reline (0.6.3)` listed without its
  # `io-console` dep -> exit 34 "revealed dependencies not in the API or the
  # lockfile"; or a locked version since yanked from rubygems). Retrying the
  # same install can never fix those, so inside the pod we loop: on failure,
  # pull the gem names bundler itself flags (`Running \`bundle update X\``,
  # "locked to X (ver)"), unlock only those with `bundle lock --update`, and
  # try again. All other locked versions stay pinned. RELOCK_ON_FAILURE=1
  # additionally allows a last-resort full re-resolve from the Gemfile.
  # A deterministic bundler failure exits ${BUNDLE_FATAL_RC} so retry_kubectl
  # doesn't waste retries on it; other failures (dropped exec) are retried.
  echo "=== bundle install in jump pod (this can take several minutes) ==="
  RETRY_STOP_RC="$BUNDLE_FATAL_RC" retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -lc "
cd '${REMOTE_ROOT}' || exit ${BUNDLE_FATAL_RC}
mkdir -p '${BUNDLE_DIR}'
for i in \$(seq 1 1080); do  # wait up to 90 min: a first install into an empty cache is slow on this NFS
  mkdir '${BUNDLE_DIR}.lock' 2>/dev/null && break
  [ -n \"\$(find '${BUNDLE_DIR}.lock' -maxdepth 0 -mmin +90 2>/dev/null)\" ] && rmdir '${BUNDLE_DIR}.lock'
  sleep 5
done
trap \"rmdir '${BUNDLE_DIR}.lock' 2>/dev/null\" EXIT
export BUNDLE_PATH='${BUNDLE_DIR}' BUNDLE_WITHOUT=native_ext
log=\$(mktemp)
relocked_all=0
for pass in 1 2 3 4 5 6; do
  bundle install 2>&1 | tee \"\$log\"
  [ \"\${PIPESTATUS[0]}\" -eq 0 ] && { rm -f \"\$log\"; exit 0; }
  gems=\$( { grep -oE 'bundle update [A-Za-z0-9_.-]+' \"\$log\" | awk '{print \$3}'
             grep -oE 'locked to [A-Za-z0-9_.-]+ \\(' \"\$log\" | awk '{print \$3}'; } | sort -u | tr '\n' ' ')
  if [ -n \"\${gems// }\" ]; then
    echo \"=== bundler flagged stale lock entries: \${gems}-> bundle lock --update \${gems}===\"
    bundle lock --update \${gems} && continue
  fi
  if [ '${RELOCK_ON_FAILURE}' = 1 ] && [ \"\$relocked_all\" = 0 ] && [ -f Gemfile.lock ]; then
    echo '=== RELOCK_ON_FAILURE=1: re-resolving Gemfile.lock from scratch ==='
    mv Gemfile.lock Gemfile.lock.orig && relocked_all=1 && continue
  fi
  break
done
rm -f \"\$log\"
exit ${BUNDLE_FATAL_RC}
" || { echo "bundle install failed (see bundler output above; try RELOCK_ON_FAILURE=1)" >&2; exit 1; }

  # openstudio_meta hardcodes ENV['GEM_HOME'] = /opt/openstudio/gems (line 13),
  # which ships EMPTY in the server image, so its `require 'zip'` /
  # 'openstudio-analysis' / 'openstudio-aws' all fail. These must be installed
  # into that exact dir -- BUNDLE_PATH and GEM_HOME overrides cannot help.
  # openstudio-aws is pinned to 0.4.1 (not the gemspec's 0.7.1) because 0.7.1
  # pulls aws-sdk-core 2.2.37, which is broken on Ruby 3.2
  # ("tried to create Proc object without a block"). 0.4.1 pulls 2.11.632,
  # matching a known-working local PAT install.
  echo "=== Installing openstudio_meta CLI gems into /opt/openstudio/gems ==="
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c "
set -e
export GEM_HOME=${META_GEM_HOME} GEM_PATH=${META_GEM_HOME}
install_if_missing() {
  if ! ruby -e \"gem '\$1', '\$2'\" >/dev/null 2>&1; then
    echo \"  installing \$1 \$2\"
    gem install \"\$1\" -v \"\$2\" --no-document --install-dir ${META_GEM_HOME} >/dev/null
  else
    echo \"  \$1 \$2 already present\"
  fi
}
install_if_missing rubyzip 2.3.2
install_if_missing openstudio-analysis 1.5.2
install_if_missing openstudio-aws 0.4.1
"

  echo "=== Verifying openstudio_meta can load its gems ==="
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
    "GEM_HOME=${META_GEM_HOME} GEM_PATH=${META_GEM_HOME} ruby -e \"require 'zip'; require 'openstudio-analysis'; require 'openstudio-aws'; puts 'openstudio_meta gems OK'\"" \
    || { echo "openstudio_meta gem prerequisites are still broken" >&2; exit 1; }
fi

echo "=== Verifying Rakefile + configs load under bundler ==="
retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- bash -lc \
  "cd '${REMOTE_ROOT}' && export BUNDLE_PATH='${BUNDLE_DIR}' BUNDLE_WITHOUT=native_ext && bundle exec rake -T > /dev/null" \
  || { echo "Rakefile failed to load in pod" >&2; exit 1; }

# Resume support: delete empty stub analyses and hide batches the server already
# has, so the rake task only submits what is missing (no duplicates).
echo "=== Reconciling with server (skip completed batches, remove empty stubs) ==="
run_reconcile reconcile || { echo "FATAL: reconcile failed; refusing to submit (would risk duplicates)" >&2; exit 1; }

# Completion is decided by the server (reconcile above), not the manifest line count.
REMAINING="$(kubectl exec -n "$NAMESPACE" "$POD" -- bash -c 'ls "$1"/parametric_space*Batch*.json 2>/dev/null | wc -l' _ "${REMOTE_ROOT}/outputs/${PROJECT_NAME}" | tr -d ' \r')"
if [[ "$REMAINING" == "0" ]]; then
  echo "=== All ${BATCH_COUNT} batches already on the server — nothing to submit ==="
  exit 0
fi

LOG_FILE="${REMOTE_ROOT}/${RAKE_TASK}.log"
# SERIAL_START=1: load serial_batch_run_start.rb into the rake (and openstudio_meta) processes, so the batch_run start
# waits for the lhs data points. Needed only with more than one analysis_wrappers worker (REPORT.md "Wave 23").
RUBYOPT_EXPORT=""
if [ "${SERIAL_START:-0}" = "1" ]; then
  retry_kubectl kubectl cp "$(dirname "$0")/serial_batch_run_start.rb" "${NAMESPACE}/${POD}:${REMOTE_ROOT}/serial_batch_run_start.rb"
  RUBYOPT_EXPORT=" RUBYOPT='-r${REMOTE_ROOT}/serial_batch_run_start.rb'"
  echo "=== SERIAL_START=1: batch_run start waits for the lhs data points ==="
fi
echo "=== Launching 'bundle exec rake ${RAKE_TASK}' detached in jump pod ==="
# NOTE: this step is deliberately NOT just `retry_kubectl kubectl exec ...`.
# Observed live: the remote command can genuinely succeed (it echoes
# "started" after backgrounding the rake process) but the *exec session
# itself* then dies on close with "websocket: close 1006 (abnormal
# closure)" -- a transport-layer failure on the way OUT, after the launch
# already happened. A naive retry_kubectl sees only the non-zero exit
# code and retries the whole launch command, which actually spawned a
# SECOND, duplicate `rake execute_sequential` process writing to the same
# log file (reproduced live in this session). Before every launch
# attempt -- including the first retry after a reported failure -- check
# whether the task is already running remotely, and skip launching again
# if so, so a false-failure retry can never create a duplicate.
LAUNCHED=0
LAUNCH_DELAY=5
for attempt in $(seq 1 "$MAX_RETRIES"); do
  # Measure 1 + 7: Check remote PID lock file (not just pgrep) and clean stale locks.
  LOCK_FILE="${LOG_FILE}.pid"
  LOCK_STATUS="$(kubectl exec -n "$NAMESPACE" "$POD" -- bash -c '
    LOCK="'"'${LOCK_FILE}'"'"
    if [ -f "$LOCK" ]; then
      PID=$(cat "$LOCK" 2>/dev/null)
      if [ -n "$PID" ] && ps -p "$PID" -o pid= 2>/dev/null | grep -q .; then
        echo "alive:$PID"
      else
        echo "stale:$PID"
        rm -f "$LOCK" 2>/dev/null || true
      fi
    else
      echo "none"
    fi
  ' 2>/dev/null || echo "none")"
  ALREADY_RUNNING=""
  if echo "$LOCK_STATUS" | grep -q '^alive:'; then
    ALREADY_RUNNING="$(echo "$LOCK_STATUS" | cut -d: -f2)"
    echo "  (rake ${RAKE_TASK} already running remotely (PID ${ALREADY_RUNNING}) -- not re-launching)"
    LAUNCHED=1
    break
  elif echo "$LOCK_STATUS" | grep -q '^stale:'; then
    echo "  (stale PID lock ${LOCK_FILE} cleaned; archiving old log and trying launch)"
    kubectl exec -n "$NAMESPACE" "$POD" -- bash -c 'mv -f "$1" "$1.$(date +%s).old" 2>/dev/null || true' _ "$LOG_FILE" || true
  fi
  if with_timeout 30 kubectl exec -n "$NAMESPACE" "$POD" -- bash -lc \
    "cd '${REMOTE_ROOT}' && export BUNDLE_PATH='${BUNDLE_DIR}' BUNDLE_WITHOUT=native_ext OSA_SUBMIT_TIMEOUT_SECONDS='${OSA_SUBMIT_TIMEOUT_SECONDS:-3600}' ALLOW_STALE='${ALLOW_STALE:-1}'${RUBYOPT_EXPORT} && (setsid nohup bundle exec rake ${RAKE_TASK} > '${LOG_FILE}' 2>&1 < /dev/null & echo \$! > '${LOCK_FILE}') ; echo started" \
    2>&1 | tee /dev/stderr | grep -q "^started$"; then
    LAUNCHED=1
    break
  fi
  if (( attempt >= MAX_RETRIES )); then
    break
  fi
  # Measure 2: Log-evidence check — only retry if no submission keywords found.
  SUBMIT_IN_LOG="$(kubectl exec -n "$NAMESPACE" "$POD" -- bash -c 'grep -qEi \"analysis|osa|submit|project\" \"'"'${LOG_FILE}'"'\" 2>/dev/null && echo yes || echo no' 2>/dev/null || echo "no")"
  if [[ -z "$ALREADY_RUNNING" && "$SUBMIT_IN_LOG" == "yes" ]]; then
    echo "  (log shows prior submission activity for ${LOG_FILE}; not relaunching -- submissions already in flight)"
    LAUNCHED=1
    break
  fi
  # Measure 5: Faster capped retry sampling (not unbounded exponential).
  echo "  (attempt ${attempt}/${MAX_RETRIES} did not confirm launch, retrying in ${LAUNCH_DELAY}s -- will check for an already-running process first)" >&2
  sleep "$LAUNCH_DELAY"
  # Cap delay at 15s instead of unbounded growth, matching PREFLIGHT_MAX_DELAY.
  if (( LAUNCH_DELAY < 15 )); then
    LAUNCH_DELAY=$(( LAUNCH_DELAY + 5 ))
  fi
done
if [[ "$LAUNCHED" != "1" ]]; then
  echo "FATAL: could not confirm the rake task launched after ${MAX_RETRIES} attempts." >&2
  exit 1
fi

echo "=== Confirming the process is alive ==="
sleep 15
# Prints alive/dead for the PID in the lock file; prints nothing if the exec itself
# failed (inconclusive, so callers must not treat it as "dead").
rake_state() {
  kubectl exec -n "$NAMESPACE" "$POD" -- bash -c '
    PID=$(cat "$1" 2>/dev/null)
    if [ -n "$PID" ] && ps -p "$PID" -o pid= 2>/dev/null | grep -q .; then echo alive; else echo dead; fi' _ "$LOCK_FILE" 2>/dev/null | tr -d ' \r'
}
if retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- pgrep -f "rake ${RAKE_TASK}" > /dev/null 2>&1; then
  # Measure 3 + 6: Count processes; kill duplicates if more than one.
  PROCESS_COUNT="$(kubectl exec -n "$NAMESPACE" "$POD" -- bash -c 'echo $(pgrep -f "rake '${RAKE_TASK}'" | wc -l | tr -d " ")' 2>/dev/null || echo "0")"
  if [[ -n "$PROCESS_COUNT" && "$PROCESS_COUNT" != "0" && "$PROCESS_COUNT" -gt 1 ]]; then
    echo "WARNING: ${PROCESS_COUNT} rake ${RAKE_TASK} processes detected. Removing duplicates (Measure 3 + 6)."
    # Kill all except the most recent (highest PID) or the one in the lock file.
    PRIMARY_PID="$(kubectl exec -n "$NAMESPACE" "$POD" -- bash -c 'cat "'"'${LOCK_FILE}'"'" 2>/dev/null | head -1' 2>/dev/null || echo "")"
    kubectl exec -n "$NAMESPACE" "$POD" -- bash -c '
      for pid in $(pgrep -f "rake '"'${RAKE_TASK}'"'"); do
        if [ -n "'"'${PRIMARY_PID}'"'" ] && [ "$pid" = "'"'${PRIMARY_PID}'"'" ]; then
          echo "keeping primary: $pid"
        else
          echo "killing duplicate: $pid"
          kill -TERM "$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    ' 2>/dev/null || true
  fi
  echo "OK: rake ${RAKE_TASK} is running in ${POD}."
else
  echo "ERROR: no rake process detected. It exited right after launch (crashed or aborted)." >&2
  echo "--- last 40 log lines ---" >&2
  retry_kubectl kubectl exec -n "$NAMESPACE" "$POD" -- tail -40 "$LOG_FILE" >&2 || true
  exit 1
fi

# Second-layer verification: the rake process being alive only proves the
# ruby process started -- not that any batch has actually reached the
# server (see the preflight check above for why that distinction matters
# on this cluster). Poll the log for the first sign of an actual HTTP
# submission attempt so a completely-stuck run is caught within a couple
# of minutes instead of being discovered hours later via the empty web UI.
echo "=== Watching for first submission activity (up to 2 min) ==="
SUBMIT_SEEN=0
for i in $(seq 1 12); do
  sleep 10
  # Plain kubectl, not retry_kubectl: grep exiting 1 just means "no match yet",
  # and retrying it with backoff turned a 2 min watch into ~30 min.
  if kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
    "grep -qEi 'analysis|osa|submit|project' '${LOG_FILE}' 2>/dev/null" 2>/dev/null; then
    SUBMIT_SEEN=1
    break
  fi
  # A task that died after launch (e.g. aborted pre-submit check) must fail the
  # script instead of being reported as submitted. A failed exec is inconclusive.
  if [[ "$(rake_state)" == "dead" ]]; then
    if kubectl exec -n "$NAMESPACE" "$POD" -- bash -c \
      "grep -qEi 'analysis|osa|submit|project' '${LOG_FILE}' 2>/dev/null" 2>/dev/null; then
      SUBMIT_SEEN=1   # finished quickly after submitting
      break
    fi
    echo "ERROR: rake ${RAKE_TASK} exited before any submission activity." >&2
    echo "--- last 40 log lines ---" >&2
    kubectl exec -n "$NAMESPACE" "$POD" -- tail -40 "$LOG_FILE" >&2 || true
    exit 1
  fi
done
if [[ "$SUBMIT_SEEN" == "1" ]]; then
  echo "OK: log shows submission-related activity."
else
  echo "WARNING: no submission-related activity seen in ${LOG_FILE} after 2 min." >&2
  echo "The rake process may be alive but stuck before its first HTTP call" >&2
  echo "(e.g. still loading measures/weather files). Check manually:" >&2
  echo "  kubectl exec -n ${NAMESPACE} ${POD} -- tail -60 ${LOG_FILE}" >&2
fi

cat <<EOF

Submitted. The task keeps running detached inside pod '${POD}' even if this
shell, kubectl exec, or the port-forward tunnel disconnects.

Tail progress:
  kubectl exec -n ${NAMESPACE} ${POD} -- tail -f ${LOG_FILE}

Check if it's still running:
  kubectl exec -n ${NAMESPACE} ${POD} -- pgrep -fal rake

Verify expected vs created batches (non-zero exit + missing list if incomplete);
safe to rerun this script after a pod eviction -- it resumes where it stopped:
  CHECK_ONLY=1 $0 ${GEM_DIR} ${RAKE_TASK}

Pull results back to your machine when done:
  kubectl cp ${NAMESPACE}/${POD}:${REMOTE_ROOT}/outputs ${GEM_DIR}/outputs_from_jump_pod
EOF
