#!/usr/bin/env bash
# Non-interactive worker used by systemd timer and manual manager actions.
set -Eeuo pipefail
umask 077
unset VBM_DIGEST_CACHE_DIR

CONFIG_FILE="${VW_CONFIG_FILE:-/etc/vaultwarden-backup.conf}"
LOG_FILE="${VW_LOG_FILE:-/var/log/vaultwarden-backup.log}"
LOCK_FILE="${VW_LOCK_FILE:-/run/lock/vaultwarden-backup.lock}"
COMMON_LIB="${VW_COMMON_LIB:-/usr/local/libexec/vw-common.sh}"
MANIFEST_TOOL="${VW_MANIFEST_TOOL:-/usr/local/libexec/vw-manifest.py}"
STORAGE_TOOL="$(dirname -- "${BASH_SOURCE[0]}")/vw-storage.py"
[[ -f "$STORAGE_TOOL" ]] || STORAGE_TOOL="/usr/local/libexec/vw-storage.py"
STATE_DIR="${VW_STATE_DIR:-/var/lib/vaultwarden-backup}"
# Trust anchor (root only): the VW_* overrides above stay available so the
# manager and tests can relocate paths, but when this worker runs as root
# the code it is about to load must be root-owned and not writable by
# group/other users, and the log/lock/state paths must not be symlinks.
# Without this, a crafted environment could redirect code execution.
if (( EUID == 0 )); then
  code_file_trusted() {
    [[ -f "$1" && ! -L "$1" && "$(stat -c '%u' -- "$1")" == 0 ]] && (( (8#$(stat -c '%a' -- "$1") & 022) == 0 ))
  }
  # The common library is sourced below, so it must exist and be trusted.
  if ! code_file_trusted "$COMMON_LIB"; then
    echo "ERROR: Refusing to load a code file that is not root-owned and locked down: $COMMON_LIB" >&2
    exit 1
  fi
  # Tools run later in the flow: when present they must be trusted too.
  # A missing tool keeps the existing later "missing tool" error path.
  for code_file in "$MANIFEST_TOOL" "$STORAGE_TOOL"; do
    if [[ -e "$code_file" || -L "$code_file" ]] && ! code_file_trusted "$code_file"; then
      echo "ERROR: Refusing to load a code file that is not root-owned and locked down: $code_file" >&2
      exit 1
    fi
  done
  for link_path in "$LOG_FILE" "$LOCK_FILE" "$STATE_DIR"; do
    if [[ -L "$link_path" ]]; then
      echo "ERROR: Refusing symlink path: $link_path" >&2
      exit 1
    fi
  done
fi
mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$LOCK_FILE")" "$STATE_DIR"
touch "$LOG_FILE"; chmod 600 "$LOG_FILE"; chmod 700 "$STATE_DIR"
exec >>"$LOG_FILE" 2>&1

echo
echo "===== Vaultwarden backup started: $(date '+%F %T %Z') ====="
RUN_ID="${VW_RUN_ID:-$(date '+%Y%m%d-%H%M%S')-$$}"
[[ "$RUN_ID" =~ ^[A-Za-z0-9._-]{1,100}$ ]] || { echo "ERROR: Invalid run ID."; exit 2; }
RUN_RESULT_DIR="$STATE_DIR/runs"
mkdir -p "$RUN_RESULT_DIR"
chmod 700 "$RUN_RESULT_DIR"
TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"
SNAPSHOT_CREATED=false
LOCAL_VERIFIED=false
DECRYPT_VERIFIED=false
SERVICE_RESTORED=false
REMOTE_VERIFIED=false
REMOTE_VERIFIED_GITHUB=false
REMOTE_VERIFIED_WEBDAV=false
REQUESTED_TARGET="${1:-}"
CONTAINER="unknown"
DATA_DIR="unknown"
FILENAME="unknown"
SIZE_BYTES=0
VALIDATE_DIR=""
ONLINE_DIR=""
OUTPUT_CREATED=false
MANIFEST_CREATED=false
MANIFEST_COMPLETE=false
MANIFEST_VERIFIED=false

write_result() {
  local status="$1" reason="$2" publish_last="${3:-true}" target tmp
  target="$RUN_RESULT_DIR/$RUN_ID.env"
  tmp=$(mktemp "${target}.XXXXXX") || return 1
  {
    printf 'STATUS=%q\n' "$status"
    printf 'RUN_ID=%q\n' "$RUN_ID"
    printf 'TIMESTAMP=%q\n' "$TIMESTAMP"
    printf 'FINISHED_AT=%q\n' "$(date '+%F %T %Z')"
    printf 'CONTAINER=%q\n' "$CONTAINER"
    printf 'DATA_DIR=%q\n' "$DATA_DIR"
    printf 'BACKUP_FILE=%q\n' "$FILENAME"
    printf 'BACKUP_BYTES=%q\n' "$SIZE_BYTES"
    printf 'SNAPSHOT_CREATED=%q\n' "$SNAPSHOT_CREATED"
    printf 'OUTPUT_CREATED=%q\n' "$OUTPUT_CREATED"
    printf 'MANIFEST_COMPLETE=%q\n' "$MANIFEST_COMPLETE"
    printf 'MANIFEST_VERIFIED=%q\n' "$MANIFEST_VERIFIED"
    printf 'LOCAL_VERIFIED=%q\n' "$LOCAL_VERIFIED"
    printf 'DECRYPT_VERIFIED=%q\n' "$DECRYPT_VERIFIED"
    printf 'SERVICE_RESTORED=%q\n' "$SERVICE_RESTORED"
    printf 'REMOTE_VERIFIED=%q\n' "$REMOTE_VERIFIED"
    printf 'REMOTE_VERIFIED_GITHUB=%q\n' "$REMOTE_VERIFIED_GITHUB"
    printf 'REMOTE_VERIFIED_WEBDAV=%q\n' "$REMOTE_VERIFIED_WEBDAV"
    printf 'BACKUP_TARGET=%q\n' "${REQUESTED_TARGET:-${BACKUP_TARGET:-github}}"
    printf 'REASON=%q\n' "$reason"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  if (( EUID == 0 )); then chown root:root "$tmp" || { rm -f -- "$tmp"; return 1; }; fi
  vw_atomic_replace "$tmp" "$target" || { rm -f -- "$tmp"; return 1; }
  if [[ "$publish_last" == true ]]; then
    tmp=$(mktemp "$STATE_DIR/last-result.XXXXXX") || return 1
    cp -- "$target" "$tmp" || { rm -f -- "$tmp"; return 1; }
    chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
    if (( EUID == 0 )); then chown root:root "$tmp" || { rm -f -- "$tmp"; return 1; }; fi
    vw_atomic_replace "$tmp" "$STATE_DIR/last-result.env" || { rm -f -- "$tmp"; return 1; }
  fi
}

# shellcheck disable=SC1090
source "$COMMON_LIB"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another backup/restore operation is running; this run was skipped."
  write_result skipped "another backup/restore operation holds the lock" false || echo "ERROR: Could not record skipped run."
  exit 75
fi

notify_preflight_failure() {
  local status=$?
  if (( status != 0 )); then
    write_result failed "preflight failed (exit $status)" || echo "ERROR: Could not record preflight failure."
    vw_notify failure "Vaultwarden backup FAILED on $(hostname): preflight failed (exit $status). See /var/log/vaultwarden-backup.log." || true
  fi
}
trap notify_preflight_failure EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
write_result running "preflight started" || exit 1

[[ -f "$CONFIG_FILE" ]] || { echo "ERROR: Missing config: $CONFIG_FILE"; exit 1; }
vw_require_secure_config "$CONFIG_FILE" || exit 1
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# Backward-compatible defaults for configs created by older releases.
SYSTEMD_TIME="${SYSTEMD_TIME:-*-*-* 05:20:00}"
BACKUP_FREQUENCY="${BACKUP_FREQUENCY:-daily}"
MIN_FREE_MB="${MIN_FREE_MB:-512}"
GIT_PUSH_RETRIES="${GIT_PUSH_RETRIES:-3}"
GIT_RETRY_DELAY="${GIT_RETRY_DELAY:-15}"
NOTIFY_METHOD="${NOTIFY_METHOD:-none}"
NOTIFY_ON_SUCCESS="${NOTIFY_ON_SUCCESS:-true}"
NOTIFY_ON_FAILURE="${NOTIFY_ON_FAILURE:-true}"
BACKUP_TARGET="${PRIMARY_TARGET:-${BACKUP_TARGET:-github}}"
REQUESTED_TARGET="${1:-$BACKUP_TARGET}"
UPLOAD_TARGET="$REQUESTED_TARGET"
SECONDARY_TARGET="${SECONDARY_TARGET:-none}"
[[ $# == 0 ]] || SECONDARY_TARGET=none
if [[ "$REQUESTED_TARGET" == both ]]; then UPLOAD_TARGET=github; SECONDARY_TARGET=webdav; fi
SNAPSHOT_MODE="${SNAPSHOT_MODE:-stop}"
[[ "$SECONDARY_TARGET" == none || "$SECONDARY_TARGET" == github || "$SECONDARY_TARGET" == webdav ]] || exit 2
[[ "$SNAPSHOT_MODE" == stop || "$SNAPSHOT_MODE" == online ]] || exit 2
[[ "$UPLOAD_TARGET" == github || "$UPLOAD_TARGET" == webdav ]] || { echo "ERROR: Backup target must be github, webdav or both."; exit 2; }
REPO_DIR="${REPO_DIR:-/opt/vw-github-repo}"
MAX_FILE_MIB="${MAX_FILE_MIB:-90}"
GITHUB_REPO_WARN_MIB=$(vw_github_warn_mib) || exit 1

required_vars=(CONTAINER DATA_DIR AGE_RECIPIENT BACKUP_DIR RETENTION_DAYS)
for var in "${required_vars[@]}"; do [[ -n "${!var:-}" ]] || { echo "ERROR: Config value $var is empty."; exit 1; }; done
for cmd in docker age sha256sum stat readlink find cp flock date tar gzip awk head du df python3 sqlite3 timeout; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Required command missing: $cmd"; exit 1; }
done
[[ -f "$MANIFEST_TOOL" ]] || { echo "ERROR: Missing deployment manifest tool: $MANIFEST_TOOL"; exit 1; }
python3 "$STORAGE_TOOL" check-signing --deploy-key "${GITHUB_SSH_KEY:-}" || exit 1
[[ "$AGE_RECIPIENT" =~ ^age1[[:alnum:]]+$ ]] || { echo "ERROR: AGE_RECIPIENT is not a valid age public-key-shaped value."; exit 1; }
[[ "$RETENTION_DAYS" =~ ^[0-9]+$ ]] && (( RETENTION_DAYS >= 1 )) || { echo "ERROR: RETENTION_DAYS must be positive."; exit 1; }
[[ "$MAX_FILE_MIB" =~ ^[0-9]+$ ]] && (( MAX_FILE_MIB >= 1 && MAX_FILE_MIB <= 95 )) || { echo "ERROR: MAX_FILE_MIB must be 1..95."; exit 1; }
[[ "$MIN_FREE_MB" =~ ^[0-9]+$ ]] || { echo "ERROR: MIN_FREE_MB must be an integer."; exit 1; }
[[ "$GIT_PUSH_RETRIES" =~ ^[0-9]+$ ]] && (( GIT_PUSH_RETRIES >= 1 && GIT_PUSH_RETRIES <= 10 )) || { echo "ERROR: GIT_PUSH_RETRIES must be 1..10."; exit 1; }
DOCKER_TIMEOUT_SECONDS="${DOCKER_TIMEOUT_SECONDS:-45}"
SQLITE_TIMEOUT_SECONDS="${SQLITE_TIMEOUT_SECONDS:-120}"
SNAPSHOT_TIMEOUT_SECONDS="${SNAPSHOT_TIMEOUT_SECONDS:-900}"
HEALTH_TIMEOUT_SECONDS="${HEALTH_TIMEOUT_SECONDS:-120}"
for var in DOCKER_TIMEOUT_SECONDS SQLITE_TIMEOUT_SECONDS SNAPSHOT_TIMEOUT_SECONDS HEALTH_TIMEOUT_SECONDS; do
  [[ "${!var}" =~ ^[1-9][0-9]{0,4}$ ]] || { echo "ERROR: $var must be 1..99999 seconds."; exit 2; }
done

VW_PERF_FILE="${VW_PERF_FILE:-/var/lib/vaultwarden-backup/performance.tsv}"
export VW_PERF_FILE
vw_perf_init backup "$RUN_ID"
echo "Performance records: ${VW_PERF_FILE}"
vw_perf_stage_begin "container_discovery_preflight"
FILENAME="vw-${TIMESTAMP}.tar.gz.age"
MANIFEST_FILENAME="vw-${TIMESTAMP}.manifest.json.age"
BACKUP_GROUP_DIR="$BACKUP_DIR/${FILENAME%.tar.gz.age}"
OUTPUT="$BACKUP_GROUP_DIR/$FILENAME"
MANIFEST_OUTPUT="$BACKUP_GROUP_DIR/$MANIFEST_FILENAME"
TMP_ROOT="$(mktemp -d /var/tmp/vw-backup.XXXXXX)"
STOPPED=0
VW_CONTAINER_STOPPED_BY_HELPER=0
SNAPSHOT_CREATED=false
LOCAL_VERIFIED=false
DECRYPT_VERIFIED=false
SERVICE_RESTORED=false
REMOTE_VERIFIED=false
OUTPUT_CREATED=false
MANIFEST_CREATED=false
MANIFEST_COMPLETE=false
MANIFEST_VERIFIED=false
FINAL_STATUS="failed"
FAILURE_REASON="backup aborted"
ALERT_REPEAT_SECONDS=$((24 * 3600))
declare -A upload_pids=() upload_births=() upload_logs=()
targets=()
upload_starting=false
upload_pending_signal=""
upload_pending_exit=0

upload_process_birth() {
  local process_stat
  local -a fields
  [[ "$OSTYPE" == linux* && -r "/proc/$1/stat" ]] || return 1
  read -r process_stat < "/proc/$1/stat" || return 1
  read -r -a fields <<< "${process_stat##*) }"
  printf '%s' "${fields[19]}"
}

signal_upload_group() {
  local target="$1" signal="$2" pid="${upload_pids[$1]}" birth
  if birth=$(upload_process_birth "$pid"); then
    [[ "$birth" == "${upload_births[$target]}" ]] || return 0
  fi
  kill -s "$signal" -- "-$pid" 2>/dev/null || true
}

print_upload_log() {
  local target="$1" log="${upload_logs[$1]:-}"
  unset 'upload_logs[$target]'
  [[ -z "$log" ]] || cat -- "$log"
}

cancel_uploads() {
  local target attempt alive
  for target in "${!upload_pids[@]}"; do signal_upload_group "$target" TERM; done
  # Timeout supervisors need a short grace period to reap their own sessions.
  for ((attempt = 0; attempt < 50; attempt++)); do
    alive=0
    for target in "${!upload_pids[@]}"; do
      if kill -0 -- "-${upload_pids[$target]}" 2>/dev/null; then alive=1; fi
    done
    (( alive != 0 )) || break
    sleep 0.02
  done
  for target in "${!upload_pids[@]}"; do
    signal_upload_group "$target" KILL
    wait "${upload_pids[$target]}" 2>/dev/null || true
    unset 'upload_pids[$target]' 'upload_births[$target]'
  done
  for target in "${targets[@]}"; do print_upload_log "$target"; done
}

backup_signal() {
  local signal="$1" status="$2"
  if [[ "$upload_starting" == true ]]; then
    if [[ -z "$upload_pending_signal" ]]; then
      upload_pending_signal="$signal"
      upload_pending_exit="$status"
    fi
    return 0
  fi
  FAILURE_REASON="backup interrupted by SIG$signal"
  exit "$status"
}

wait_container_healthy() {
  local name="$1" timeout_s="${2:-120}" delay_s="${3:-2}" consecutive="${4:-2}"
  vw_wait_healthy "$name" "$timeout_s" "$delay_s" "$consecutive"
}

# Send a monitoring alert at most once per ALERT_REPEAT_SECONDS for the same
# condition. clear_alert re-arms it once the condition has recovered.
alert_once() {
  local key="$1" message="$2" stamp now
  stamp="$STATE_DIR/alerts/$key"
  now=$(date +%s)
  if [[ -f "$stamp" && ! -L "$stamp" ]] && (( now - $(stat -c %Y -- "$stamp") < ALERT_REPEAT_SECONDS )); then
    echo "INFO: alert already sent within the last 24 hours, suppressed: $key"
    return 0
  fi
  mkdir -p "$STATE_DIR/alerts" && chmod 700 "$STATE_DIR/alerts"
  vw_notify failure "$message" || true
  touch -- "$stamp"
}

clear_alert() {
  rm -f -- "$STATE_DIR/alerts/$1"
}

# Runs from on_exit, after this run's result has been recorded, so a run that
# has just succeeded is not reported as overdue and failed runs still alert.
check_backup_ages() {
  [[ "${VW_EXECUTION_MODE:-}" == systemd ]] || return 0
  local hours="${ALERT_MAX_BACKUP_AGE_HOURS:-}" days="${ALERT_MAX_DRILL_AGE_DAYS:-90}" now timestamp pending_mtimes oldest count=0 repo_kib
  case "$BACKUP_FREQUENCY" in
    weekly) hours="${hours:-192}" ;;
    monthly) hours="${hours:-768}" ;;
    *) hours="${hours:-36}" ;;
  esac
  [[ "$hours" =~ ^[1-9][0-9]{0,4}$ && "$days" =~ ^[1-9][0-9]{0,3}$ ]] || return 0
  now=$(date +%s)
  local monitored_target
  local -a monitored_targets=("$BACKUP_TARGET")
  [[ "$BACKUP_TARGET" != both ]] || monitored_targets=(github webdav)
  for monitored_target in "${monitored_targets[@]}"; do
    if [[ -f "$STATE_DIR/verified-$monitored_target" ]]; then
      clear_alert "never-verified-$monitored_target"
      timestamp=$(stat -c %Y "$STATE_DIR/verified-$monitored_target")
      if (( now - timestamp > hours * 3600 )); then
        alert_once "backup-overdue-$monitored_target" "Vaultwarden: $monitored_target backup verification is overdue."
      else
        clear_alert "backup-overdue-$monitored_target"
      fi
    else
      alert_once "never-verified-$monitored_target" "Vaultwarden: no successful $monitored_target verification has been recorded since upgrading."
    fi
  done
  touch -a "$STATE_DIR/monitor-start"
  timestamp=$(stat -c %Y "$STATE_DIR/drill-verified" 2>/dev/null || stat -c %Y "$STATE_DIR/monitor-start")
  if (( now - timestamp > days * 86400 )); then
    alert_once drill-overdue "Vaultwarden: an isolated recovery drill is overdue."
  else
    clear_alert drill-overdue
  fi
  pending_mtimes=$(vw_timeout 300 find "$STATE_DIR/pending" -type f -name 'vw-*.tar.gz.age' -printf '%T@\n' 2>/dev/null || true)
  oldest=$now
  for timestamp in $pending_mtimes; do
    timestamp=${timestamp%.*}
    count=$((count + 1))
    if (( timestamp < oldest )); then oldest=$timestamp; fi
  done
  if (( count >= 7 || now - oldest > hours * 3600 )); then
    alert_once pending-backlog "Vaultwarden: $count uploads pending, please check connectivity and backup logs."
  else
    clear_alert pending-backlog
  fi
  if [[ "$BACKUP_TARGET" == github || "$BACKUP_TARGET" == both || "${SECONDARY_TARGET:-none}" == github ]] && [[ -d "${REPO_DIR:-}/.git" ]] &&
    declare -F vw_git_repo_kib >/dev/null && repo_kib=$(vw_git_repo_kib "$REPO_DIR"); then
    if (( repo_kib >= ${GITHUB_REPO_WARN_MIB:-500} * 1024 )); then
      alert_once github-repo-size "Vaultwarden: the GitHub backup repository holds $((repo_kib / 1024)) MiB of Git objects (threshold ${GITHUB_REPO_WARN_MIB:-500} MiB). Deleting backups does not shrink Git history; rotate the repository and keep the old repository as cold backup."
    else
      clear_alert github-repo-size
    fi
  fi
}

on_exit() {
  local rc=$?
  trap - EXIT
  trap '' INT TERM HUP
  set +e
  cancel_uploads
  if [[ "$STOPPED" == 1 || "${VW_CONTAINER_STOPPED_BY_HELPER:-0}" == 1 ]]; then
    CONTAINER="${VW_DETECTED_CONTAINER:-$CONTAINER}"
    echo "CRITICAL: attempting to restart Vaultwarden after backup error..."
    vw_perf_stage_begin "recovery_container_start_command"
    if vw_docker start "$CONTAINER" >/dev/null; then
      STOPPED=0
      vw_perf_stage_end success
      vw_perf_stage_begin "recovery_health_check_wait"
      local health_rc=0
      if wait_container_healthy "$CONTAINER" "$HEALTH_TIMEOUT_SECONDS" 2 2; then health_rc=0; else health_rc=$?; fi
      vw_perf_stage_end aggregate
      if (( health_rc == 0 )); then
        VW_CONTAINER_STOPPED_BY_HELPER=0
        SERVICE_RESTORED=true
        vw_perf_downtime_end success
        echo "Vaultwarden restart succeeded."
      else
        vw_perf_downtime_end failed
        echo "CRITICAL: Vaultwarden could not be confirmed healthy. Start/check it (1Panel or docker compose) immediately."
        vw_notify failure "CRITICAL: Vaultwarden backup task failed and container $CONTAINER could not be confirmed healthy. Check it (1Panel or docker compose) immediately." || true
        rc=1
      fi
    else
      vw_perf_stage_end failed
      vw_perf_downtime_end failed
      echo "CRITICAL: docker start failed. Start/check Vaultwarden (1Panel or docker compose) immediately."
      vw_notify failure "CRITICAL: Vaultwarden backup task failed and docker start failed for $CONTAINER. Check it (1Panel or docker compose) immediately." || true
      rc=1
    fi
  fi
  if [[ -n "${VW_PERF_DOWNTIME_START_MS:-}" ]]; then vw_perf_downtime_end aggregate; fi
  local directory
  for directory in "${TMP_ROOT:-}" "${VALIDATE_DIR:-}" "${ONLINE_DIR:-}"; do
    if [[ -n "$directory" && -d "$directory" ]] && ! rm -rf -- "$directory"; then
      echo "ERROR: Could not remove backup temporary directory: $directory"
      FAILURE_REASON="${FAILURE_REASON:-} temporary directory cleanup failed"
      rc=1
    fi
  done
  if (( rc == 0 )); then
    if [[ "${FINAL_STATUS:-failed}" != success ]]; then
      FAILURE_REASON="backup ended before all verification steps completed"
      rc=1
    elif ! write_result success "uploaded and $REQUESTED_TARGET remote verified"; then
      FAILURE_REASON="could not persist successful backup result"
      rc=1
    fi
  fi
  if (( rc != 0 )); then
    if [[ "${SNAPSHOT_CREATED:-false}" != true && "${OUTPUT_CREATED:-false}" == true ]]; then
      rm -f -- "$OUTPUT" "$OUTPUT.sha256"
    fi
    if [[ "${MANIFEST_CREATED:-false}" == true ]]; then
      if [[ "${MANIFEST_COMPLETE:-false}" != true ]]; then
        rm -f -- "$MANIFEST_OUTPUT" "$MANIFEST_OUTPUT.sha256"
      elif [[ "${MANIFEST_VERIFIED:-false}" != true ]]; then
        rm -f -- "$MANIFEST_OUTPUT.sha256"
      fi
    fi
    FAILURE_REASON="${FAILURE_REASON:-exit code $rc}"
    write_result failed "$FAILURE_REASON" || echo "ERROR: Could not write final run result."
    vw_notify failure "Vaultwarden backup FAILED on $(hostname): $FAILURE_REASON. See /var/log/vaultwarden-backup.log." || true
  else
    echo "$SUMMARY"
    echo "Manifest: $MANIFEST_FILENAME"
    echo "Finished: $(date '+%F %T %Z')"
    vw_notify success "$SUMMARY" || true
  fi
  if [[ "${VW_PERF_STARTED:-0}" == 1 && "${VW_PERF_FINISHED:-0}" != 1 ]]; then
    if (( rc == 0 )); then vw_perf_finish success; else vw_perf_finish failed; fi
  fi
  check_backup_ages || echo "WARNING: backup age checks did not complete."
  echo "===== Backup finished with exit code $rc ====="
  exit "$rc"
}
trap on_exit EXIT
trap 'backup_signal INT 130' INT
trap 'backup_signal TERM 143' TERM
trap 'backup_signal HUP 129' HUP
mkdir -m 700 "$TMP_ROOT/digests"
export VBM_DIGEST_CACHE_DIR="$TMP_ROOT/digests"
write_result running "backup started" || { FAILURE_REASON="could not record run state"; exit 1; }
if [[ -e "$OUTPUT" || -e "$MANIFEST_OUTPUT" ]]; then
  FAILURE_REASON="output filename already exists; refusing to overwrite an earlier artifact"
  echo "ERROR: $FAILURE_REASON"
  exit 1
fi

# Discover the current container and its data mount every run. DATA_DIR is the
# identity anchor; a different mount is never silently selected.
OLD_CONTAINER="$CONTAINER"; OLD_DATA_DIR="$DATA_DIR"
if ! vw_find_target "$CONTAINER" "$DATA_DIR" true; then FAILURE_REASON="cannot identify unique running Vaultwarden container"; exit 1; fi
CONTAINER="$VW_DETECTED_CONTAINER"; DATA_DIR="$VW_DETECTED_DATA_DIR"
vw_require_single_data_mount "$CONTAINER" "$DATA_DIR" || { FAILURE_REASON="cannot verify a single complete /data mount"; exit 1; }
[[ "$CONTAINER" == "$OLD_CONTAINER" ]] || echo "INFO: container was recreated: $OLD_CONTAINER -> $CONTAINER"
[[ "$DATA_DIR" == "$OLD_DATA_DIR" ]] || echo "INFO: data path updated: $OLD_DATA_DIR -> $DATA_DIR"
# Only rewrite the config when discovery changed it, so a scheduled run does
# not overwrite settings saved from the menu while this run is in progress.
if [[ "$CONTAINER" != "$OLD_CONTAINER" || "$DATA_DIR" != "$OLD_DATA_DIR" ]]; then
  if ! vw_update_config_values "CONTAINER=$CONTAINER" "DATA_DIR=$DATA_DIR"; then FAILURE_REASON="could not persist discovered container/data path"; exit 1; fi
fi

echo "Container: $CONTAINER"
echo "Image: $VW_DETECTED_IMAGE"
echo "Health: $VW_DETECTED_HEALTH"
if [[ "$VW_DETECTED_HEALTH" == "unhealthy" ]]; then FAILURE_REASON="Vaultwarden container health is unhealthy before backup"; echo "ERROR: $FAILURE_REASON"; exit 1; fi
echo "Complete /data host path: $DATA_DIR"
[[ -s "$DATA_DIR/db.sqlite3" ]] || { FAILURE_REASON="db.sqlite3 missing or empty"; echo "ERROR: $FAILURE_REASON"; exit 1; }
vw_data_preflight "$DATA_DIR" > "$TMP_ROOT/data-preflight" || exit $?
mapfile -d '' -t DATA_PREFLIGHT < "$TMP_ROOT/data-preflight"
[[ ${#DATA_PREFLIGHT[@]} == 3 && "${DATA_PREFLIGHT[1]}" =~ ^[0-9]+$ && "${DATA_PREFLIGHT[2]}" =~ ^[0-9]+$ ]] || exit 1
UNSUPPORTED_ENTRY="${DATA_PREFLIGHT[0]}"
SOURCE_BYTES="${DATA_PREFLIGHT[1]}"
DB_BYTES="${DATA_PREFLIGHT[2]}"
if [[ -n "$UNSUPPORTED_ENTRY" ]]; then
  FAILURE_REASON="/data contains a link or special permission/file type that secure restore does not accept: $UNSUPPORTED_ENTRY"
  echo "ERROR: $FAILURE_REASON"
  exit 1
fi

DATA_CANON=$(readlink -f -- "$DATA_DIR"); BACKUP_CANON=$(readlink -m -- "$BACKUP_DIR")
if vw_paths_overlap "$DATA_CANON" "$BACKUP_CANON"; then
  FAILURE_REASON="DATA_DIR and BACKUP_DIR overlap"; echo "ERROR: $FAILURE_REASON"; exit 1
fi
if [[ "$UPLOAD_TARGET" == github || "$SECONDARY_TARGET" == github || -d "$STATE_DIR/pending/github" ]]; then
  REPO_CANON=$(readlink -m -- "$REPO_DIR")
  if vw_paths_overlap "$DATA_CANON" "$REPO_CANON" || vw_paths_overlap "$BACKUP_CANON" "$REPO_CANON"; then
    FAILURE_REASON="DATA_DIR, BACKUP_DIR and REPO_DIR overlap"; echo "ERROR: $FAILURE_REASON"; exit 1
  fi
fi
MIN_FREE_BYTES=$((MIN_FREE_MB * 1024 * 1024))
echo "Source /data size: $(vw_format_bytes "$SOURCE_BYTES")"
echo "SQLite db.sqlite3: $(vw_format_bytes "$DB_BYTES")"

[[ ! -L "$BACKUP_DIR" ]] || { FAILURE_REASON="backup directory must not be a symlink"; exit 1; }
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
mkdir -- "$BACKUP_GROUP_DIR" || { FAILURE_REASON="backup group directory already exists or cannot be created"; exit 1; }
chmod 700 "$BACKUP_GROUP_DIR"
vw_require_free_space "$DATA_DIR" "$MIN_FREE_BYTES" "数据盘" || { FAILURE_REASON="insufficient free space on DATA_DIR filesystem"; exit 1; }
BACKUP_REQUIRED_BYTES=$(( SOURCE_BYTES + SOURCE_BYTES / 5 ))
if (( BACKUP_REQUIRED_BYTES < MIN_FREE_BYTES )); then BACKUP_REQUIRED_BYTES="$MIN_FREE_BYTES"; fi
vw_require_free_space "$BACKUP_DIR" "$BACKUP_REQUIRED_BYTES" "本地备份目录" || { FAILURE_REASON="insufficient free space on BACKUP_DIR filesystem"; exit 1; }
vw_require_free_space /var/tmp "$MIN_FREE_BYTES" "临时目录" || { FAILURE_REASON="insufficient free space on temporary filesystem"; exit 1; }
AVAILABLE_BYTES=$(df -PB1 -- "$BACKUP_DIR" | awk 'NR==2 {print $4}')
echo "Available backup disk: $(vw_format_bytes "$AVAILABLE_BYTES")"
upload_snapshot() (
  local target="$1" archive="$2" name manifest member remote_head local_head attempt existing_url fetch_log index_rc=0
  git_with_backup_identity() {
    vw_timeout 300 git -C "$REPO_DIR" -c user.name='Vaultwarden Backup' -c user.email='vaultwarden-backup@localhost' "$@"
  }
  sync_branch() {
    if ! git_with_backup_identity -c rebase.updateRefs=false rebase --no-autostash "origin/$GITHUB_BRANCH"; then
      vw_timeout 300 git -C "$REPO_DIR" rebase --abort >/dev/null 2>&1 || true
      echo "GitHub sync could not rebase onto the latest remote branch; local ciphertext retained." >&2
      return 1
    fi
  }
  python3 "$STORAGE_TOOL" verify-signature "$archive" || return 1
  manifest="${archive%.tar.gz.age}.manifest.json.age"
  python3 "$STORAGE_TOOL" verify-signature "$manifest" || return 1
  if [[ "$target" == webdav ]]; then
    # Normalize: exit code 3 is reserved for "never retry" below.
    vw_timeout 1800 python3 "$STORAGE_TOOL" upload "$archive" || return 1
    return 0
  fi
  [[ -d "$REPO_DIR/.git" && -n "${GITHUB_REPO:-}" && -n "${GITHUB_BRANCH:-}" && -f "${GITHUB_SSH_KEY:-}" ]] || { echo "GitHub target configuration is incomplete."; return 1; }
  name=$(basename -- "$archive") || return 1
  # Exit code 3: permanent, non-retryable failure (the file can never fit).
  (( $(stat -c '%s' "$archive") <= MAX_FILE_MIB * 1024 * 1024 )) || { echo "Backup exceeds the GitHub single-file limit (MAX_FILE_MIB=$MAX_FILE_MIB)."; return 3; }
  vw_require_free_space "$REPO_DIR" "$MIN_FREE_BYTES" "Git 仓库目录" || return 1
  existing_url=$(git -C "$REPO_DIR" remote get-url origin) || return 1
  [[ "$existing_url" == "$GITHUB_REPO" ]] || { echo "GitHub worktree origin does not match the backup configuration."; return 1; }
  vw_timeout 300 git -C "$REPO_DIR" diff --cached --quiet || { echo "GitHub worktree index is not clean or cannot be read; staged changes were left untouched." >&2; return 1; }
  printf -v GIT_SSH_COMMAND 'ssh -i %q -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts' "$GITHUB_SSH_KEY"
  export GIT_SSH_COMMAND
  export GIT_TERMINAL_PROMPT=0
  fetch_log=$(mktemp "$TMP_ROOT/github-fetch.XXXXXX") || return 1
  if vw_timeout 300 git -C "$REPO_DIR" fetch origin "+refs/heads/$GITHUB_BRANCH:refs/remotes/origin/$GITHUB_BRANCH" 2>"$fetch_log"; then
    cat -- "$fetch_log" >&2
    remote_head=$(git -C "$REPO_DIR" rev-parse --verify "refs/remotes/origin/$GITHUB_BRANCH") || return 1
  else
    remote_head=$(vw_timeout 300 git -C "$REPO_DIR" ls-remote --heads origin "refs/heads/$GITHUB_BRANCH") || { cat -- "$fetch_log" >&2; return 1; }
    if [[ -n "$remote_head" ]]; then cat -- "$fetch_log" >&2; return 1; fi
  fi
  rm -- "$fetch_log" || return 1
  if [[ -n "$remote_head" ]]; then
    if ! git -C "$REPO_DIR" show-ref --verify --quiet "refs/heads/$GITHUB_BRANCH"; then
      vw_timeout 300 git -C "$REPO_DIR" switch -c "$GITHUB_BRANCH" --track "origin/$GITHUB_BRANCH" || return 1
    fi
  fi
  [[ "$(git -C "$REPO_DIR" branch --show-current)" == "$GITHUB_BRANCH" ]] || git -C "$REPO_DIR" switch "$GITHUB_BRANCH" || return 1
  if [[ -n "$remote_head" ]]; then sync_branch || return 1; fi
  vw_timeout 300 git -C "$REPO_DIR" diff --cached --quiet || return 1
  local -a members=()
  local group_dir="$REPO_DIR/${name%.tar.gz.age}"
  local destination_dir="$group_dir" destination_prefix="${name%.tar.gz.age}/" legacy_exists=false grouped_exists=false
  [[ ! -L "$group_dir" && ( ! -e "$group_dir" || -d "$group_dir" ) ]] || return 1
  for member in "$archive" "$archive.sha256" "$archive.sha256.sig" "$manifest" "$manifest.sha256" "$manifest.sha256.sig"; do
    [[ ! -e "$REPO_DIR/${member##*/}" && ! -L "$REPO_DIR/${member##*/}" ]] || legacy_exists=true
    [[ ! -e "$group_dir/${member##*/}" && ! -L "$group_dir/${member##*/}" ]] || grouped_exists=true
  done
  if [[ "$legacy_exists" == true ]]; then
    [[ "$grouped_exists" == false ]] || { echo "Both backup layouts exist for the same ID; refusing ambiguous upload." >&2; return 1; }
    destination_dir="$REPO_DIR"
    destination_prefix=""
  else
    mkdir -p -- "$group_dir" || return 1
  fi
  for member in "$archive" "$archive.sha256" "$archive.sha256.sig" "$manifest" "$manifest.sha256" "$manifest.sha256.sig"; do
    local destination
    destination="$destination_dir/$(basename -- "$member")"
    if [[ -e "$destination" || -L "$destination" ]]; then
      [[ -f "$destination" && ! -L "$destination" ]] && cmp -s -- "$member" "$destination" || return 1
    else
      vw_timeout 1800 cp -p -- "$member" "$destination" || return 1
    fi
    members+=("$destination_prefix$(basename -- "$member")")
  done
  if vw_timeout 300 git -C "$REPO_DIR" add -- "${members[@]}"; then
    vw_timeout 300 git -C "$REPO_DIR" diff --cached --quiet || index_rc=$?
  else
    index_rc=2
  fi
  if (( index_rc > 1 )) ||
    { (( index_rc == 1 )) && ! git_with_backup_identity commit -m "Vaultwarden encrypted backup $name"; }; then
    if ! vw_timeout 300 git -C "$REPO_DIR" reset -q -- "${members[@]}"; then
      echo "Could not clear the staged backup paths; inspect the GitHub worktree index before retrying." >&2
    fi
    echo "Could not commit the backup to the Git worktree; local ciphertext retained." >&2
    return 1
  fi
  for ((attempt=1; attempt<=GIT_PUSH_RETRIES; attempt++)); do
    if vw_timeout 300 git -C "$REPO_DIR" push origin "$GITHUB_BRANCH"; then
      local_head=$(git -C "$REPO_DIR" rev-parse HEAD) || return 1
      remote_head=$(vw_timeout 300 git -C "$REPO_DIR" ls-remote --heads origin "refs/heads/$GITHUB_BRANCH") || return 1
      [[ "${remote_head%%$'\t'*}" == "$local_head" ]] || return 1
      for member in "${members[@]}"; do
        vw_timeout 300 git -C "$REPO_DIR" show "$local_head:$member" | cmp -s -- "$(dirname -- "$archive")/${member##*/}" - || return 1
      done
      printf '%s\n' "$local_head" > "$TMP_ROOT/github-verified-commit"
      return $?
    fi
    if ((attempt < GIT_PUSH_RETRIES)); then
      echo "GitHub push attempt $attempt failed; refreshing remote state before retry."
      sleep "$GIT_RETRY_DELAY"
      vw_timeout 300 git -C "$REPO_DIR" fetch origin "+refs/heads/$GITHUB_BRANCH:refs/remotes/origin/$GITHUB_BRANCH" || return 1
      sync_branch || return 1
    fi
  done
  return 1
)

try_pending_upload() {
  local target="$1" marker="$2" rc=0
  local pending_name="${marker##*/}" pending_archive
  pending_archive="$BACKUP_DIR/${pending_name%.tar.gz.age}/$pending_name"
  [[ -f "$pending_archive" ]] || pending_archive="$BACKUP_DIR/$pending_name"
  upload_snapshot "$target" "$pending_archive" || rc=$?
  if (( rc == 0 )); then
    touch "$STATE_DIR/verified-$target" && rm -- "$marker"
    return
  fi
  if (( rc == 3 )); then
    # Never retry a file that can not fit; keep a record instead of a pending
    # marker so the queue does not grow forever. Local ciphertext is retained.
    mkdir -p "$STATE_DIR/rejected/$target"
    mv -- "$marker" "$STATE_DIR/rejected/$target/${marker##*/}"
    echo "ERROR: ${marker##*/} exceeds the $target single-file limit and was removed from the retry queue. Switch the primary target to WebDAV."
    return 3
  fi
  echo "Upload to $target failed, pending: ${marker##*/}"
  return 1
}

run_current_upload() {
  local target="$1" status=0
  if [[ "$target" == github ]]; then
    vw_perf_stage_begin "github_sync_retention_push_verify"
  else
    vw_perf_stage_begin "webdav_upload_readback_verify"
  fi
  try_pending_upload "$target" "$STATE_DIR/pending/$target/$FILENAME" || status=$?
  if (( status == 0 )); then
    vw_perf_stage_end success "$SIZE_BYTES"
  else
    vw_perf_stage_end failed "$SIZE_BYTES"
  fi
  return "$status"
}

run_parallel_upload() {
  trap - EXIT
  trap 'vw_perf_stage_end interrupted "$SIZE_BYTES"; exit 130' INT
  trap 'vw_perf_stage_end interrupted "$SIZE_BYTES"; exit 143' TERM
  trap 'vw_perf_stage_end interrupted "$SIZE_BYTES"; exit 129' HUP
  set +m
  local target="$1" status=0
  unset VW_PERF_CURRENT_STAGE VW_PERF_STAGE_START_MS
  if [[ "$OSTYPE" == linux* ]]; then
    # Keep the current supervisor contract within this task, including a signal
    # that arrives while Popen has launched its session but has not returned.
    vw_timeout() {
      python3 -c '
import os
import signal
import subprocess
import sys

process = None
starting = True
pending_signal = 0
def stop(signum, frame):
    global pending_signal
    if starting:
        pending_signal = pending_signal or signum
        return
    if process is not None:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=0.3)
        except subprocess.TimeoutExpired:
            pass
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    raise SystemExit(128 + signum)

for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(signum, stop)
try:
    process = subprocess.Popen(sys.argv[2:], start_new_session=True)
    starting = False
    if pending_signal:
        stop(pending_signal, None)
    try:
        status = process.wait(timeout=float(sys.argv[1]))
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
        status = 124
    sys.exit(status if status >= 0 else 128 - status)
except OSError as error:
    if pending_signal:
        sys.exit(128 + pending_signal)
    print("Bounded command failed:", type(error).__name__, file=sys.stderr)
    sys.exit(125)
finally:
    if process is not None and process.poll() is None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
' "$@"
    }
    export -f vw_timeout
  fi
  run_current_upload "$target" || status=$?
  exit "$status"
}

prune_github_retention() (
  local retention_repo="$TMP_ROOT/retention-repo"
  local retention_head existing_url
  local -a deleted=()
  retention_cleanup() {
    [[ -f "$retention_repo/.git" ]] || return 0
    vw_timeout 300 git -C "$REPO_DIR" worktree remove --force "$retention_repo" || {
      echo "Could not unregister the temporary GitHub retention worktree: $retention_repo" >&2
      return 1
    }
  }
  trap 'retention_cleanup || exit 1' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  export GIT_NO_REPLACE_OBJECTS=1
  existing_url=$(git -C "$REPO_DIR" remote get-url origin) || return 1
  [[ "$existing_url" == "$GITHUB_REPO" ]] || return 1
  git check-ref-format "refs/heads/$GITHUB_BRANCH" || return 1
  [[ -z "$(git -C "$REPO_DIR" for-each-ref --format='%(refname)' refs/replace/)" ]] || return 1
  local graft_file
  graft_file=$(git -C "$REPO_DIR" rev-parse --git-path info/grafts) || return 1
  [[ ! -s "$graft_file" ]] || return 1
  vw_timeout 300 git -C "$REPO_DIR" fetch --quiet origin "+refs/heads/$GITHUB_BRANCH:refs/remotes/origin/$GITHUB_BRANCH" || return 1
  retention_head=$(git -C "$REPO_DIR" rev-parse --verify "refs/remotes/origin/$GITHUB_BRANCH^{commit}") || return 1
  [[ "$retention_head" =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]] || return 1
  git -C "$REPO_DIR" cat-file -e "$retention_head^{commit}" || return 1
  vw_timeout 300 git -C "$REPO_DIR" worktree add --quiet --detach "$retention_repo" "$retention_head" || return 1

  python3 "$STORAGE_TOOL" prune-github "$retention_repo" "$RETENTION_DAYS" "$BACKUP_DIR" --pending "$STATE_DIR/pending" > "$TMP_ROOT/retention-paths" || return 1
  mapfile -d '' -t deleted < "$TMP_ROOT/retention-paths"
  ((${#deleted[@]})) || return 0
  vw_timeout 300 git -C "$retention_repo" add -u -- "${deleted[@]}" || return 1
  vw_timeout 300 git -C "$retention_repo" -c user.name='Vaultwarden Backup' -c user.email='vaultwarden-backup@localhost' commit -qm 'Expire verified backup groups' || return 1
  vw_timeout 300 git -C "$retention_repo" push origin "HEAD:refs/heads/$GITHUB_BRANCH"
)

mkdir -p "$STATE_DIR/pending/github" "$STATE_DIR/pending/webdav"

vw_perf_stage_end success
vw_perf_stage_begin "manifest_generation"

# Capture sanitized deployment information before stopping the container.
MANIFEST_PLAIN="$TMP_ROOT/deployment-manifest.json"
if ! python3 "$MANIFEST_TOOL" "$CONTAINER" "$MANIFEST_PLAIN"; then FAILURE_REASON="could not create sanitized deployment manifest"; exit 1; fi
vw_perf_stage_end success
# Snapshot the whole /data mount while the app is stopped. All SQLite DB/WAL/SHM
# files and attachments therefore belong to one consistent point in time.
SNAPSHOT_SOURCE="$DATA_DIR"
if [[ "$SNAPSHOT_MODE" == online ]]; then
  echo "Creating an online SQLite snapshot while Vaultwarden is running..."
  echo "NOTE: online mode keeps db.sqlite3 consistent; attachments/sends are copied best-effort while the service runs."
  ONLINE_DIR=$(vw_require_tmpfs_dir vw-backup-online) || { FAILURE_REASON="online SQLite snapshot requires /dev/shm tmpfs"; exit 1; }
  SNAPSHOT_SOURCE="$ONLINE_DIR"
  ONLINE_REQUIRED_BYTES=$(( DB_BYTES + DB_BYTES / 5 + 32 * 1024 * 1024 ))
  if [[ -f "$DATA_DIR/db.sqlite3-wal" ]]; then
    WAL_BYTES=$(stat -c '%s' -- "$DATA_DIR/db.sqlite3-wal" 2>/dev/null) || WAL_BYTES=0
    ONLINE_REQUIRED_BYTES=$(( ONLINE_REQUIRED_BYTES + WAL_BYTES ))
  fi
  vw_require_free_space "$ONLINE_DIR" "$ONLINE_REQUIRED_BYTES" "在线备份 tmpfs" || { FAILURE_REASON="insufficient tmpfs space for online SQLite snapshot; increase /dev/shm or use stop mode"; exit 1; }
  if ! vw_timeout "$SQLITE_TIMEOUT_SECONDS" sqlite3 -readonly "$DATA_DIR/db.sqlite3" ".timeout 10000" ".backup '$SNAPSHOT_SOURCE/db.sqlite3'"; then
    FAILURE_REASON="online SQLite .backup snapshot failed (database busy for more than 10s or unreadable)"
    echo "ERROR: $FAILURE_REASON"
    exit 1
  fi
  chmod --reference="$DATA_DIR/db.sqlite3" "$SNAPSHOT_SOURCE/db.sqlite3"
  if (( EUID == 0 )); then chown --reference="$DATA_DIR/db.sqlite3" "$SNAPSHOT_SOURCE/db.sqlite3"; fi
else
echo "Stopping Vaultwarden briefly to create a consistent /data snapshot..."
vw_perf_downtime_begin
vw_perf_stage_begin "container_stop"
stop_rc=0
if vw_ensure_target_stopped "$CONTAINER" "$DATA_DIR" 30; then stop_rc=0; else stop_rc=$?; fi
if [[ "${VW_CONTAINER_STOPPED_BY_HELPER:-0}" == 1 ]]; then STOPPED=1; fi
if (( stop_rc != 0 )); then FAILURE_REASON="could not confirm the target container stopped"; exit 1; fi
CONTAINER="$VW_DETECTED_CONTAINER"
vw_perf_stage_end success
fi

vw_perf_stage_begin "sqlite_quick_check"
if command -v sqlite3 >/dev/null 2>&1; then
  SQLITE_RESULT=$(vw_timeout "$SQLITE_TIMEOUT_SECONDS" sqlite3 -readonly "$SNAPSHOT_SOURCE/db.sqlite3" 'PRAGMA quick_check;' 2>&1) || { FAILURE_REASON="SQLite quick_check failed or timed out: $SQLITE_RESULT"; echo "ERROR: $FAILURE_REASON"; exit 1; }
  [[ "$SQLITE_RESULT" == "ok" ]] || { FAILURE_REASON="SQLite quick_check failed: $SQLITE_RESULT"; echo "ERROR: $FAILURE_REASON"; exit 1; }
  echo "SQLite quick_check: OK"
  vw_perf_stage_end success "$(stat -c '%s' "$SNAPSHOT_SOURCE/db.sqlite3")"
else
  echo "WARNING: sqlite3 command missing; DB quick_check skipped."
  vw_perf_stage_end skipped
fi

vw_perf_stage_begin "snapshot_tar_age"
echo "Creating encrypted complete /data snapshot..."
OUTPUT_CREATED=true
snapshot_integrity() {
  vw_timeout "$SNAPSHOT_TIMEOUT_SECONDS" python3 -c '
from pathlib import Path
import runpy
import sys

try:
    runpy.run_path(sys.argv[1])["load_main"]()
    integrity = sys.modules["vw_storage_integrity"]
    if sys.argv[2] == "write":
        integrity.write_snapshot(Path(sys.argv[3]), sys.stdin.buffer)
    else:
        integrity.verify_snapshot(Path(sys.argv[3]))
except (OSError, ValueError) as error:
    detail = str(error) if isinstance(error, ValueError) else type(error).__name__
    print(f"[错误] {detail}", file=sys.stderr)
    sys.exit(1)
' "$STORAGE_TOOL" "$1" "$OUTPUT"
}
snapshot_compression=(-z)
if command -v pigz >/dev/null 2>&1; then
  compression_threads=$(nproc 2>/dev/null || printf '1')
  [[ "$compression_threads" =~ ^[1-9][0-9]*$ ]] || compression_threads=1
  (( compression_threads <= 8 )) || compression_threads=8
  snapshot_compression=(--use-compress-program="pigz -p $compression_threads")
fi
create_encrypted_snapshot() {
  local -a pipe_status=(0 0 0) tar_args=(--numeric-owner)
  if [[ "$SNAPSHOT_MODE" == online ]]; then
    tar_args+=(--exclude='./db.sqlite3' --exclude='./db.sqlite3-*')
  fi
  tar_args+=("${snapshot_compression[@]}" -cpf - -C "$DATA_DIR" .)
  [[ "$SNAPSHOT_MODE" != online ]] || tar_args+=(-C "$SNAPSHOT_SOURCE" db.sqlite3)
  vw_timeout "$SNAPSHOT_TIMEOUT_SECONDS" tar "${tar_args[@]}" |
    vw_timeout "$SNAPSHOT_TIMEOUT_SECONDS" age -r "$AGE_RECIPIENT" -o - |
    snapshot_integrity write || pipe_status=("${PIPESTATUS[@]}")
  SNAPSHOT_TAR_RC="${pipe_status[0]:-1}"
  SNAPSHOT_AGE_RC="${pipe_status[1]:-1}"
  SNAPSHOT_WRITE_RC="${pipe_status[2]:-1}"
  [[ "$SNAPSHOT_TAR_RC" == 0 && "$SNAPSHOT_AGE_RC" == 0 && "$SNAPSHOT_WRITE_RC" == 0 ]]
}
snapshot_attempt=1
while ! create_encrypted_snapshot; do
  rm -f -- "$OUTPUT" "$OUTPUT.sha256"
  # GNU tar exits 1 when a file changed while it was read. That can only
  # happen in online mode; retry once, then fail with an actionable reason.
  if [[ "$SNAPSHOT_MODE" == online && "$SNAPSHOT_TAR_RC" == 1 && "$SNAPSHOT_AGE_RC" == 0 && "$SNAPSHOT_WRITE_RC" == 0 ]]; then
    if (( snapshot_attempt < 2 )); then
      echo "WARNING: files under /data changed while the online snapshot was read (tar exit 1); retrying once."
      snapshot_attempt=$((snapshot_attempt + 1))
      continue
    fi
    FAILURE_REASON="online snapshot failed twice because files under /data changed during tar (exit 1); online mode only guarantees the database, set SNAPSHOT_MODE=stop in the backup policy menu for a consistent snapshot"
  elif [[ "$SNAPSHOT_TAR_RC" != 0 ]]; then
    FAILURE_REASON="tar failed while creating the /data snapshot (exit $SNAPSHOT_TAR_RC)"
  elif [[ "$SNAPSHOT_AGE_RC" != 0 ]]; then
    FAILURE_REASON="age encryption of the /data snapshot failed (exit $SNAPSHOT_AGE_RC)"
  else
    FAILURE_REASON="snapshot SHA256 validation failed or timed out"
  fi
  echo "ERROR: $FAILURE_REASON"
  exit 1
done
[[ -s "$OUTPUT" ]] || { FAILURE_REASON="encrypted archive is empty"; exit 1; }
if [[ -n "$ONLINE_DIR" ]]; then
  rm -rf -- "$ONLINE_DIR"
  ONLINE_DIR=""
fi
SNAPSHOT_CREATED=true
SIZE_BYTES=$(stat -c '%s' "$OUTPUT")
HEADER=$(head -n 1 "$OUTPUT" 2>/dev/null || true)
[[ "$HEADER" == "age-encryption.org/v1" ]] || { FAILURE_REASON="output is not a valid age file header"; exit 1; }
snapshot_integrity verify || { FAILURE_REASON="snapshot SHA256 validation failed or timed out"; exit 1; }
LOCAL_VERIFIED=true
touch "$STATE_DIR/local-snapshot"
write_result running "encrypted snapshot created and SHA256 verified" || { FAILURE_REASON="could not persist snapshot result state"; exit 1; }
vw_perf_stage_end success "$SIZE_BYTES"

# Start the service immediately after snapshot generation, before Git/network work.
if [[ "$STOPPED" == 1 ]]; then
echo "Encrypted snapshot created. Restarting Vaultwarden before network upload..."
vw_perf_stage_begin "container_start_command"
if ! vw_docker start "$CONTAINER" >/dev/null; then FAILURE_REASON="snapshot made but docker start failed or timed out"; vw_perf_stage_end failed; exit 1; fi
STOPPED=0
VW_CONTAINER_STOPPED_BY_HELPER=0
vw_perf_stage_end success
else
  vw_perf_record_event SERVICE_DOWNTIME 0 aggregate 0
fi

vw_perf_stage_begin "container_health_check_wait"
health_rc=0
if wait_container_healthy "$CONTAINER" "$HEALTH_TIMEOUT_SECONDS" 2 2; then health_rc=0; else health_rc=$?; fi
vw_perf_stage_end aggregate
if (( health_rc != 0 )); then FAILURE_REASON="container did not pass active health probes after snapshot"; exit 1; fi
SERVICE_RESTORED=true
vw_perf_downtime_end success
vw_perf_stage_begin "local_validation_manifest_checksum"

echo "Vaultwarden is running; continuing offline validation and $UPLOAD_TARGET upload."
echo "Encrypted backup size: $(vw_format_bytes "$SIZE_BYTES")"

# If the original identity was deliberately kept on this host, perform actual
# decrypt + tar + SQLite validation. This is optional: normal scheduled backup
# requires only the public recipient and does not keep the private key online.
if [[ -n "${AGE_IDENTITY_DEFAULT:-}" && -f "$AGE_IDENTITY_DEFAULT" ]]; then
  ID_PUB=$(age-keygen -y "$AGE_IDENTITY_DEFAULT" 2>/dev/null || true)
  if [[ "$ID_PUB" == "$AGE_RECIPIENT" ]]; then
    VALIDATE_REQUIRED_BYTES=$((SOURCE_BYTES + SOURCE_BYTES / 5))
    SHM_TYPE=$(stat -f -c '%T' /dev/shm 2>/dev/null || true)
    SHM_AVAILABLE_BYTES=$(df -PB1 -- /dev/shm 2>/dev/null | awk 'NR==2 {print $4}' || true)
    if [[ "$SHM_TYPE" == tmpfs && "$SHM_AVAILABLE_BYTES" =~ ^[0-9]+$ ]] && (( SHM_AVAILABLE_BYTES >= VALIDATE_REQUIRED_BYTES )); then
      VALIDATE_DIR=$(mktemp -d /dev/shm/vw-backup-validation.XXXXXX)
      chmod 700 "$VALIDATE_DIR"
      if ! age -d -i "$AGE_IDENTITY_DEFAULT" "$OUTPUT" | tar --numeric-owner -xzpf - -C "$VALIDATE_DIR"; then FAILURE_REASON="optional local decrypt/extract validation failed"; exit 1; fi
      [[ -s "$VALIDATE_DIR/db.sqlite3" ]] || { FAILURE_REASON="decrypted backup has no db.sqlite3"; exit 1; }
      SQLITE_RESULT=$(sqlite3 -readonly "$VALIDATE_DIR/db.sqlite3" 'PRAGMA quick_check;' 2>&1) || { FAILURE_REASON="decrypted SQLite quick_check failed: $SQLITE_RESULT"; exit 1; }
      [[ "$SQLITE_RESULT" == "ok" ]] || { FAILURE_REASON="decrypted SQLite quick_check returned: $SQLITE_RESULT"; exit 1; }
      DECRYPT_VERIFIED=true
      touch "$STATE_DIR/decrypt-verified"
      echo "Local age decrypt + tar + SQLite validation on tmpfs: PASS"
      rm -rf -- "$VALIDATE_DIR"
      VALIDATE_DIR=""
    else
      echo "INFO: /dev/shm is not tmpfs or lacks enough free space; optional decrypt validation skipped to avoid writing plaintext to persistent storage."
    fi
  else
    echo "WARNING: AGE_IDENTITY_DEFAULT does not match AGE_RECIPIENT; decrypt validation skipped."
  fi
else
  echo "INFO: age private key is offline/not present; encryption pipeline, age header and SHA256 will be checked. Use menu 'Verify backup' with offline key for a real decryption rehearsal."
fi

# Create separately-encrypted deployment manifest; it contains no secret values.
echo "Encrypting sanitized deployment manifest..."
MANIFEST_CREATED=true
if ! age -r "$AGE_RECIPIENT" -o "$MANIFEST_OUTPUT" "$MANIFEST_PLAIN"; then FAILURE_REASON="deployment manifest encryption failed"; exit 1; fi
[[ -s "$MANIFEST_OUTPUT" ]] || { FAILURE_REASON="encrypted deployment manifest is empty"; exit 1; }
MANIFEST_COMPLETE=true

(cd "$BACKUP_GROUP_DIR" && sha256sum "$MANIFEST_FILENAME" > "$MANIFEST_FILENAME.sha256")
snapshot_integrity verify
(cd "$BACKUP_GROUP_DIR" && sha256sum -c "$MANIFEST_FILENAME.sha256")
LOCAL_VERIFIED=true
MANIFEST_VERIFIED=true
python3 "$STORAGE_TOOL" sign "$OUTPUT" && python3 "$STORAGE_TOOL" sign "$MANIFEST_OUTPUT" || { FAILURE_REASON="backup signing failed; local ciphertext retained"; exit 1; }
vw_perf_stage_end success "$SIZE_BYTES"
targets=("$UPLOAD_TARGET")
declare -A current_upload_failed=()
if [[ "$SECONDARY_TARGET" != none && "$SECONDARY_TARGET" != "$UPLOAD_TARGET" ]]; then
  targets+=("$SECONDARY_TARGET")
fi
for target in "${targets[@]}"; do
  touch "$STATE_DIR/pending/$target/$FILENAME"
done
if (( ${#targets[@]} > 1 )); then
  upload_monitor=false
  [[ "$-" != *m* ]] || upload_monitor=true
  for target in "${targets[@]}"; do
    upload_logs[$target]="$TMP_ROOT/upload-$target.log"
    upload_starting=true
    set -m
    run_parallel_upload "$target" > "${upload_logs[$target]}" 2>&1 &
    upload_pids[$target]=$!
    upload_births[$target]=$(upload_process_birth "${upload_pids[$target]}" || true)
    [[ "$upload_monitor" == true ]] || set +m
    upload_starting=false
    if [[ -n "$upload_pending_signal" ]]; then
      backup_signal "$upload_pending_signal" "$upload_pending_exit"
    fi
  done
fi
for target in "${targets[@]}"; do
  upload_rc=0
  if (( ${#targets[@]} > 1 )); then
    wait "${upload_pids[$target]}" || upload_rc=$?
    unset 'upload_pids[$target]' 'upload_births[$target]'
    print_upload_log "$target"
  else
    run_current_upload "$target" || upload_rc=$?
  fi
  if (( upload_rc == 0 )); then
    if [[ "$target" == github ]]; then
      REMOTE_VERIFIED_GITHUB=true
    else
      REMOTE_VERIFIED_WEBDAV=true
    fi
    [[ "$target" != "$UPLOAD_TARGET" ]] || REMOTE_VERIFIED=true
  else
    current_upload_failed[$target]=1
    if [[ "$target" == "$UPLOAD_TARGET" ]]; then
      (( upload_rc != 3 )) || PRIMARY_REJECTED=true
    elif (( upload_rc == 3 )); then
      vw_notify failure "Vaultwarden: secondary backup to $target exceeds its single-file limit and will not be retried ($FILENAME)." || true
    else
      vw_notify failure "Vaultwarden: secondary backup to $target is pending ($FILENAME)." || true
    fi
  fi
done
current_git_commit=""
if [[ "$REMOTE_VERIFIED_GITHUB" == true ]]; then
  current_git_commit=$(cat "$TMP_ROOT/github-verified-commit")
fi
for queued_target in github webdav; do
  [[ "${current_upload_failed[$queued_target]:-0}" == 0 ]] || continue
  for pending_marker in "$STATE_DIR/pending/$queued_target"/vw-*.tar.gz.age; do
    [[ -f "$pending_marker" && ! -L "$pending_marker" ]] || continue
    queue_rc=0
    try_pending_upload "$queued_target" "$pending_marker" || queue_rc=$?
    if (( queue_rc == 0 )) && [[ "$queued_target" == github && -n "$current_git_commit" ]]; then
      current_git_commit=$(cat "$TMP_ROOT/github-verified-commit")
    fi
    (( queue_rc == 0 || queue_rc == 3 )) || break
  done
done
if [[ "$REQUESTED_TARGET" == both && ( "$REMOTE_VERIFIED_GITHUB" != true || "$REMOTE_VERIFIED_WEBDAV" != true ) ]]; then
  REMOTE_VERIFIED=false
  FAILURE_REASON="dual-target backup incomplete: github=$REMOTE_VERIFIED_GITHUB webdav=$REMOTE_VERIFIED_WEBDAV; failed uploads retained locally"
  exit 1
fi
if [[ "$REMOTE_VERIFIED" != true ]]; then
  if [[ "${PRIMARY_REJECTED:-false}" == true ]]; then
    FAILURE_REASON="backup exceeds the $UPLOAD_TARGET single-file limit (MAX_FILE_MIB=$MAX_FILE_MIB); not queued for retry, local ciphertext retained, switch the backup target to WebDAV"
  else
    FAILURE_REASON="primary target $UPLOAD_TARGET was not verified; local ciphertext retained and queued"
  fi
  exit 1
fi
if [[ "$UPLOAD_TARGET" == webdav ]]; then
  python3 "$STORAGE_TOOL" prune-webdav "$BACKUP_DIR" "${WEBDAV_RETENTION_DAYS:-0}" "${WEBDAV_MIN_KEEP:-7}" --local-days "$RETENTION_DAYS" --pending "$STATE_DIR/pending" || echo "WARNING: WebDAV coordinated retention cleanup did not complete."
else
  python3 "$STORAGE_TOOL" prune-local "$BACKUP_DIR" "$RETENTION_DAYS" --replica-git "$REPO_DIR" "$current_git_commit" --pending "$STATE_DIR/pending" || echo "WARNING: GitHub local retention cleanup did not complete."
fi
if [[ "$REMOTE_VERIFIED_GITHUB" == true ]]; then
  printf -v GIT_SSH_COMMAND 'ssh -i %q -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts' "$GITHUB_SSH_KEY"
  export GIT_SSH_COMMAND GIT_TERMINAL_PROMPT=0
  prune_github_retention || echo "WARNING: GitHub expiration cleanup skipped or push conflicted; no forced update was attempted."
fi
if [[ "$UPLOAD_TARGET" != webdav && "$REMOTE_VERIFIED_WEBDAV" == true && "${WEBDAV_RETENTION_DAYS:-0}" != 0 ]]; then
  python3 "$STORAGE_TOOL" prune-webdav "$BACKUP_DIR" "$WEBDAV_RETENTION_DAYS" "${WEBDAV_MIN_KEEP:-7}" --pending "$STATE_DIR/pending" || echo "WARNING: WebDAV remote retention cleanup did not complete."
fi
# shellcheck disable=SC2034 # 由 vw-common.sh 的 vw_perf_append_row 跨文件读取
VW_PERF_ARTIFACT_BYTES="$SIZE_BYTES"

FINAL_STATUS="success"; FAILURE_REASON=""
SUMMARY="Vaultwarden backup SUCCESS on $(hostname). Container: $CONTAINER. File: $FILENAME. Size: $(vw_format_bytes "$SIZE_BYTES"). Target=$REQUESTED_TARGET GitHub=$REMOTE_VERIFIED_GITHUB WebDAV=$REMOTE_VERIFIED_WEBDAV."
