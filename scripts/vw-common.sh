#!/usr/bin/env bash
# Shared helpers for Vaultwarden Backup Manager.
set -Eeuo pipefail

vw_error() { printf '[错误] %s\n' "$*" >&2; }
vw_info()  { printf '[信息] %s\n' "$*"; }
vw_ok()    { printf '[完成] %s\n' "$*"; }

vw_timeout() {
  if [[ "$OSTYPE" != linux* ]]; then
    timeout --signal=TERM --kill-after=0.1s "${1}s" "${@:2}"
    return
  fi
  python3 -c '
import os
import signal
import subprocess
import sys

process = None
def stop(signum, frame):
    if process is not None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    raise SystemExit(128 + signum)

for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(signum, stop)
try:
    process = subprocess.Popen(sys.argv[2:], start_new_session=True)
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

vw_data_preflight() {
  vw_timeout 300 python3 - "$1" <<'PY'
import os
import stat
import subprocess
import sys
import tempfile

root = sys.argv[1]
flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
root_metadata = os.lstat(root)
root_fd = None
source_bytes = root_metadata.st_size
database_bytes = None
unsupported = ""
seen = {(root_metadata.st_dev, root_metadata.st_ino)}

# Reopen the checked directory chain from the root so deep trees use a bounded
# number of descriptors. Each chain node retains the identity observed earlier.
def open_directory(chain):
    components = []
    while chain is not None:
        name, identity, chain = chain
        components.append((name, identity))
    descriptor = os.dup(root_fd)
    try:
        for name, identity in reversed(components):
            child = os.open(name, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
            current = os.fstat(descriptor)
            if (current.st_dev, current.st_ino) != identity:
                raise ValueError("data directory changed during preflight")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise

try:
    if stat.S_ISLNK(root_metadata.st_mode):
        # GNU find -P does not descend into a symbolic-link command-line root.
        database_bytes = os.lstat(os.path.join(root, "db.sqlite3")).st_size
    else:
        # GNU and uutils du differ on directory apparent sizes. Probe one empty
        # private directory so the combined walk keeps the installed du policy.
        with tempfile.TemporaryDirectory(prefix="vbm-size-probe-") as probe:
            directory_size = os.lstat(probe).st_size
            reported = int(subprocess.check_output(["du", "-sb", "--", probe]).split()[0])
        if reported not in (0, directory_size):
            raise ValueError("unsupported directory size accounting")
        include_directories = reported == directory_size
        source_bytes = root_metadata.st_size if include_directories else 0
        root_fd = os.open(root, flags)
        opened = os.fstat(root_fd)
        if (opened.st_dev, opened.st_ino) != (root_metadata.st_dev, root_metadata.st_ino):
            raise ValueError("data root changed during preflight")
        pending = [(None, "", True, None)]
        while pending and not unsupported:
            chain, relative, count_size, metadata = pending.pop()
            if metadata is not None:
                mode = metadata.st_mode
                if (stat.S_ISLNK(mode) or stat.S_ISBLK(mode) or stat.S_ISCHR(mode)
                        or stat.S_ISFIFO(mode) or (stat.S_ISREG(mode) and metadata.st_nlink > 1)
                        or mode & 0o6000):
                    unsupported = os.path.join(root, relative).rstrip("\n")
                    break
                if relative == "db.sqlite3":
                    database_bytes = metadata.st_size
                identity = (metadata.st_dev, metadata.st_ino)
                unique = identity not in seen
                if stat.S_ISDIR(mode) or metadata.st_nlink > 1:
                    seen.add(identity)
                if count_size and unique and (include_directories or not stat.S_ISDIR(mode)):
                    source_bytes += metadata.st_size
                if not stat.S_ISDIR(mode):
                    continue
                count_size = count_size and unique
                parent = chain
                while parent is not None:
                    if parent[1] == identity:
                        raise ValueError("data directory loop during preflight")
                    parent = parent[2]
                chain = (os.path.basename(relative), identity, chain)
            descriptor = open_directory(chain)
            try:
                with os.scandir(descriptor) as entries:
                    members = [(entry.name, entry.stat(follow_symlinks=False)) for entry in entries]
                pending.extend((chain, os.path.join(relative, name), count_size, child)
                               for name, child in reversed(members))
            finally:
                os.close(descriptor)
    if not unsupported and database_bytes is None:
        raise ValueError("database disappeared during preflight")
    values = (os.fsencode(unsupported), str(source_bytes).encode(), str(database_bytes or 0).encode())
    sys.stdout.buffer.write(b"\0".join(values) + b"\0")
finally:
    if root_fd is not None:
        os.close(root_fd)
PY
}

vw_docker() {
  vw_timeout "${DOCKER_TIMEOUT_SECONDS:-45}" docker "$@"
}

vw_deadline_now_ms() {
  local uptime_seconds uptime_fraction
  if [[ "$OSTYPE" == linux* && -r /proc/uptime ]]; then
    read -r uptime_seconds _ < /proc/uptime
    uptime_fraction="${uptime_seconds#*.}000"
    printf '%s' "$((10#${uptime_seconds%.*} * 1000 + 10#${uptime_fraction:0:3}))"
  else
    vw_perf_now_ms
  fi
}

vw_deadline_run() {
  local deadline_ms="$1" limit_s="$2" remaining_ms budget
  shift 2
  remaining_ms=$((deadline_ms - $(vw_deadline_now_ms)))
  (( remaining_ms > 0 )) || return 124
  (( remaining_ms <= limit_s * 1000 )) || remaining_ms=$((limit_s * 1000))
  printf -v budget '%d.%03d' "$((remaining_ms / 1000))" "$((remaining_ms % 1000))"
  vw_timeout "$budget" "$@"
}

vw_require_secure_config() {
  local file="${1:-${CONFIG_FILE:-}}" owner mode directory directory_owner directory_mode
  [[ -n "$file" && -f "$file" && ! -L "$file" ]] || { vw_error "配置文件不存在或是符号链接：${file:-<empty>}"; return 1; }
  owner=$(stat -c '%u' -- "$file") || return 1
  [[ "$owner" == 0 ]] || { vw_error "配置文件必须由 root 所有：$file"; return 1; }
  directory=$(dirname -- "$file")
  directory_owner=$(stat -c '%u' -- "$directory") || return 1
  directory_mode=$(stat -c '%a' -- "$directory") || return 1
  [[ "$directory_owner" == 0 ]] && (( (8#$directory_mode & 022) == 0 )) || {
    vw_error "配置目录必须由 root 所有且不可被组/其他用户写入：$directory"
    return 1
  }
  mode=$(stat -c '%a' -- "$file") || return 1
  if [[ "$mode" != 600 ]]; then
    chmod 600 -- "$file" || { vw_error "无法收紧配置文件权限：$file"; return 1; }
    vw_error "警告：配置文件权限原本过宽（$mode），已自动收紧为 600：$file"
    vw_error "该文件包含通知令牌等凭据；若它曾以宽松权限存放过，请按凭据可能已暴露处理并轮换相关令牌。"
  fi
  [[ "$(stat -c '%a' -- "$file")" == 600 ]]
}

vw_atomic_replace() {
  local source="$1" target="$2"
  python3 - "$source" "$target" <<'PY'
import os
import sys

source, target = sys.argv[1:]
with open(source, "rb") as handle:
    os.fsync(handle.fileno())
os.replace(source, target)
directory = os.path.dirname(target) or "."
flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
descriptor = os.open(directory, flags)
try:
    os.fsync(descriptor)
finally:
    os.close(descriptor)
PY
}

vw_require_free_space() {
  local path="$1" required_bytes="$2" label="$3" available_bytes
  [[ -d "$path" ]] || { vw_error "空间检查目录不存在：$path"; return 1; }
  [[ "$required_bytes" =~ ^[0-9]+$ ]] || { vw_error "空间检查阈值无效：$required_bytes"; return 1; }
  available_bytes=$(df -PB1 -- "$path" | awk 'NR == 2 {print $4}') || return 1
  [[ "$available_bytes" =~ ^[0-9]+$ ]] || { vw_error "无法读取文件系统剩余空间：$path"; return 1; }
  if (( available_bytes < required_bytes )); then
    vw_error "$label 空间不足：需要至少 $(vw_format_bytes "$required_bytes")，当前剩余 $(vw_format_bytes "$available_bytes")（$path）"
    return 1
  fi
}

vw_require_tmpfs_dir() {
  local prefix="$1" root="/dev/shm" filesystem available directory
  filesystem=$(stat -f -c '%T' -- "$root" 2>/dev/null || true)
  [[ "$filesystem" == tmpfs ]] || {
    vw_error "无法使用 /dev/shm：它不存在或不是 tmpfs。明文暂存需要 tmpfs，以免写到持久磁盘。"
    return 1
  }
  available=$(df -PB1 -- "$root" 2>/dev/null | awk 'NR == 2 {print $4}' || true)
  [[ "$available" =~ ^[0-9]+$ ]] || { vw_error "无法读取 /dev/shm 剩余空间。"; return 1; }
  directory=$(mktemp -d "${root}/${prefix}.XXXXXX") || return 1
  chmod 700 -- "$directory" || { rm -rf -- "$directory"; return 1; }
  printf '%s' "$directory"
}

vw_paths_overlap() {
  [[ "$1" == / || "$2" == / || "$1" == "$2" || "$1" == "$2/"* || "$2" == "$1/"* ]]
}

vw_require_single_data_mount() {
  local container="$1" data_dir="$2" mounts_json
  mounts_json=$(vw_docker inspect -f '{{json .Mounts}}' "$container") || return 1
  python3 - "$data_dir" "$mounts_json" <<'PY'
import json
import os
import re
import sys

data_dir = os.path.realpath(sys.argv[1])
mounts = json.loads(sys.argv[2]) or []
roots = [mount for mount in mounts if mount.get("Destination") == "/data"]
if (data_dir == "/" or len(roots) != 1 or roots[0].get("Type") not in ("bind", "volume")
        or os.path.realpath(roots[0].get("Source") or "/") != data_dir):
    sys.exit("无法确认容器 /data 对应预期的宿主机目录；操作已停止。")
if any(mount.get("Destination", "").startswith("/data/") for mount in mounts):
    sys.exit("发现容器内 /data 的子挂载；操作已停止。")
root = os.fsencode(data_dir) + b"/"
with open("/proc/self/mountinfo", "rb") as mounts:
    for entry in mounts:
        path = re.sub(rb"\\([0-7]{3})", lambda match: bytes([int(match[1], 8)]), entry.split()[4])
        if path.startswith(root):
            sys.exit("发现宿主机数据目录内的子挂载；为避免漏备份或覆盖其他卷，操作已停止。")
PY
}

vw_container_snapshot() {
  local document id
  local -a fields=() collected=()
  VW_CONTAINER_FIELDS=()
  if ! document=$(vw_docker inspect --type container -- "$@" 2>/dev/null); then
    # A container may disappear between ps and inspect. Retain the readable
    # containers, as the individual queries did, without accepting partial JSON.
    if (($# > 1)); then
      for id in "$@"; do
        if vw_container_snapshot "$id"; then collected+=("${VW_CONTAINER_FIELDS[@]}"); fi
      done
      VW_CONTAINER_FIELDS=("${collected[@]}")
      return 0
    fi
    return 1
  fi
  mapfile -d '' -t fields < <(python3 -c '
import json
import sys

try:
    records = json.load(sys.stdin)
    requested = sys.argv[1:]
    if not isinstance(records, list) or len(records) != len(requested):
        raise ValueError("invalid inspect array")
    output = []
    for record, identifier in zip(records, requested):
        if not record["Id"].startswith(identifier):
            raise ValueError("unexpected container identity")
        state = record["State"]
        health = state.get("Health")
        sources = [mount["Source"] for mount in record.get("Mounts", [])
                   if mount.get("Destination") == "/data" and mount.get("Source", "").strip()]
        fields = [record["Name"].removeprefix("/"), record["Config"]["Image"],
                  state["Status"], "\n".join(sources),
                  health["Status"] if health else "no-healthcheck"]
        if any(not isinstance(field, str) or "\0" in field for field in fields):
            raise ValueError("invalid inspect field")
        output.extend(field.encode("utf-8") + b"\0" for field in fields)
    sys.stdout.buffer.write(b"".join(output) + b"__PARSE_OK__\0")
except (KeyError, TypeError, AttributeError, ValueError, UnicodeError):
    sys.exit(1)
' "$@" <<< "$document")
  ((${#fields[@]} > 0)) && [[ "${fields[-1]}" == __PARSE_OK__ ]] || return 1
  unset 'fields[-1]'
  VW_CONTAINER_FIELDS=("${fields[@]}")
}

# Exports: VW_DETECTED_CONTAINER, VW_DETECTED_IMAGE, VW_DETECTED_STATUS,
# VW_DETECTED_DATA_DIR, VW_DETECTED_HEALTH.
vw_find_target() {
  local preferred_container="${1:-}" preferred_data_dir="${2:-}" require_running="${3:-true}"
  local name image status source canonical lower health container_ids offset
  local -a ids=() names=() images=() statuses=() sources=() healths=() path_matches=()
  command -v docker >/dev/null 2>&1 || { vw_error '找不到 docker 命令。'; return 1; }
  container_ids=$(vw_docker ps -aq) || { vw_error '读取 Docker 容器列表失败，拒绝使用不完整的检测结果。'; return 1; }
  [[ -n "$container_ids" ]] || { vw_error 'Docker 中没有任何容器。'; return 1; }
  mapfile -t ids <<< "$container_ids"
  ((${#ids[@]} > 0)) || { vw_error 'Docker 中没有任何容器。'; return 1; }
  vw_container_snapshot "${ids[@]}" || { vw_error '读取 Docker 容器信息失败。'; return 1; }
  for ((offset=0; offset<${#VW_CONTAINER_FIELDS[@]}; offset+=5)); do
    name=${VW_CONTAINER_FIELDS[$offset]}
    image=${VW_CONTAINER_FIELDS[$((offset+1))]}
    status=${VW_CONTAINER_FIELDS[$((offset+2))]}
    lower="${name,,} ${image,,}"
    if [[ -n "${CONTAINER_MATCH:-}" ]]; then
      [[ "$lower" == *"${CONTAINER_MATCH,,}"* ]] || continue
    else
      [[ "$lower" == *vaultwarden* || "$lower" == *bitwarden* ]] || continue
    fi
    [[ "$require_running" != true || "$status" == running ]] || continue
    source=${VW_CONTAINER_FIELDS[$((offset+3))]}
    [[ -n "$source" && "$source" != *$'\n'* ]] || continue
    [[ -d "$source" && -s "$source/db.sqlite3" ]] || continue
    canonical=$(readlink -f -- "$source" 2>/dev/null) || continue
    case "$canonical" in /|/var|/var/lib|/var/lib/docker|/opt|/root|/home|/etc|/usr) continue ;; esac
    health=${VW_CONTAINER_FIELDS[$((offset+4))]}
    names+=("$name"); images+=("$image"); statuses+=("$status"); sources+=("$canonical"); healths+=("$health")
  done
  ((${#names[@]} > 0)) || { vw_error '未发现正在运行且挂载 /data、包含非空 db.sqlite3 的 Vaultwarden 容器。'; return 1; }

  local chosen=-1 i preferred_data_canonical=""
  if [[ -n "$preferred_data_dir" ]]; then
    [[ -d "$preferred_data_dir" ]] || { vw_error "配置中的数据目录不存在：$preferred_data_dir。请通过管理器重新检测。"; return 2; }
    preferred_data_canonical=$(readlink -f -- "$preferred_data_dir") || return 1
    for i in "${!names[@]}"; do [[ "${sources[$i]}" == "$preferred_data_canonical" ]] && path_matches+=("$i"); done
    if ((${#path_matches[@]} == 1)); then chosen=${path_matches[0]}
    elif ((${#path_matches[@]} > 1)); then vw_error '多个 Vaultwarden 容器共用已配置数据目录，无法安全自动选择。'; return 2
    else
      vw_error "没有容器挂载已配置的数据目录 $preferred_data_canonical。为避免误备份新实例，已停止。"
      for i in "${!names[@]}"; do printf '  - %s | %s | %s | %s\n' "${names[$i]}" "${images[$i]}" "${statuses[$i]}" "${sources[$i]}" >&2; done
      return 2
    fi
  else
    if [[ -n "$preferred_container" ]]; then
      for i in "${!names[@]}"; do [[ "${names[$i]}" == "$preferred_container" ]] && chosen=$i; done
    fi
    if ((chosen < 0)); then
      if ((${#names[@]} == 1)); then chosen=0
      else
        vw_error '发现多个有效 Vaultwarden 容器，请在交互式向导中选择目标。'
        for i in "${!names[@]}"; do printf '  - %s | %s | %s | /data=%s\n' "${names[$i]}" "${images[$i]}" "${statuses[$i]}" "${sources[$i]}" >&2; done
        return 2
      fi
    fi
  fi
  VW_DETECTED_CONTAINER="${names[$chosen]}"; VW_DETECTED_IMAGE="${images[$chosen]}"; VW_DETECTED_STATUS="${statuses[$chosen]}"; VW_DETECTED_DATA_DIR="${sources[$chosen]}"; VW_DETECTED_HEALTH="${healths[$chosen]}"
  export VW_DETECTED_CONTAINER VW_DETECTED_IMAGE VW_DETECTED_STATUS VW_DETECTED_DATA_DIR VW_DETECTED_HEALTH
}

VW_CONFIG_KEYS=(CONTAINER DATA_DIR AGE_RECIPIENT GITHUB_REPO GITHUB_BRANCH GITHUB_SSH_KEY BACKUP_DIR REPO_DIR RETENTION_DAYS MAX_FILE_MIB GITHUB_REPO_WARN_MIB AGE_IDENTITY_DEFAULT SYSTEMD_TIME BACKUP_FREQUENCY MIN_FREE_MB GIT_PUSH_RETRIES GIT_RETRY_DELAY NOTIFY_METHOD TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID NTFY_URL NTFY_TOKEN WEBHOOK_URL NOTIFY_ON_SUCCESS NOTIFY_ON_FAILURE NOTIFY_RESTORE_ON_SUCCESS NOTIFY_RESTORE_ON_FAILURE BACKUP_TARGET PRIMARY_TARGET SECONDARY_TARGET SNAPSHOT_MODE WEBDAV_RETENTION_DAYS WEBDAV_MIN_KEEP ALERT_MAX_BACKUP_AGE_HOURS ALERT_MAX_DRILL_AGE_DAYS CONTAINER_MATCH DOCKER_TIMEOUT_SECONDS SQLITE_TIMEOUT_SECONDS SNAPSHOT_TIMEOUT_SECONDS HEALTH_TIMEOUT_SECONDS UPDATE_REQUIRE_SIGNED)

# Write every known setting from the current shell variables. Callers must
# hold the config lock; use vw_save_config or vw_update_config_values.
vw_write_config_file() {
  local tmp var directory directory_owner directory_mode rc
  [[ -n "${CONFIG_FILE:-}" ]] || return 1
  directory=$(dirname -- "$CONFIG_FILE")
  directory_owner=$(stat -c '%u' -- "$directory") || return 1
  directory_mode=$(stat -c '%a' -- "$directory") || return 1
  [[ "$directory_owner" == 0 ]] && (( (8#$directory_mode & 022) == 0 )) || return 1
  [[ ! -L "$CONFIG_FILE" ]] || return 1
  tmp=$(mktemp "${CONFIG_FILE}.XXXXXX") || return 1
  {
    for var in "${VW_CONFIG_KEYS[@]}"; do
      printf '%s=%q\n' "$var" "${!var-}"
    done
  } > "$tmp"
  chmod 600 -- "$tmp" || { rc=$?; rm -f -- "$tmp"; return "$rc"; }
  chown root:root -- "$tmp" || { rc=$?; rm -f -- "$tmp"; return "$rc"; }
  vw_atomic_replace "$tmp" "$CONFIG_FILE" || { rc=$?; rm -f -- "$tmp"; return "$rc"; }
  rm -f -- "$tmp"
  return 0
}

vw_config_lock_path() {
  local lock="${VW_CONFIG_LOCK_FILE:-/run/lock/vaultwarden-backup-config.lock}"
  [[ ! -L "$lock" ]] || { vw_error "拒绝使用符号链接配置锁：$lock"; return 1; }
  mkdir -p -- "$(dirname -- "$lock")" || return 1
  printf '%s' "$lock"
}

# Serialize writers so the menu and the backup worker never interleave
# config replacements.
vw_save_config() {
  local lock
  lock=$(vw_config_lock_path) || return 1
  (
    flock -w 30 9 || { vw_error "等待配置文件写锁超时：$lock"; exit 1; }
    vw_write_config_file
  ) 9>"$lock"
}

# Re-read the current config under the lock and change only the given
# NAME=VALUE pairs, so settings saved meanwhile by another writer survive.
vw_update_config_values() {
  local assignment lock name known
  for assignment in "$@"; do
    name="${assignment%%=*}"
    [[ "$assignment" == *=* ]] || { vw_error "无效的配置项：$assignment"; return 1; }
    known=false
    for lock in "${VW_CONFIG_KEYS[@]}"; do [[ "$lock" != "$name" ]] || known=true; done
    [[ "$known" == true ]] || { vw_error "未知的配置项：$name"; return 1; }
  done
  lock=$(vw_config_lock_path) || return 1
  (
    flock -w 30 9 || { vw_error "等待配置文件写锁超时：$lock"; exit 1; }
    vw_require_secure_config "$CONFIG_FILE" || exit 1
    unset "${VW_CONFIG_KEYS[@]}"
    # shellcheck disable=SC1090
    source "$CONFIG_FILE" || exit 1
    for assignment in "$@"; do
      printf -v "${assignment%%=*}" '%s' "${assignment#*=}"
    done
    vw_write_config_file
  ) 9>"$lock"
}

# Size of a Git repository's object store in KiB (loose + packed objects).
# Deleting files from the branch does not reduce it; history keeps them.
vw_git_repo_kib() {
  local repo="$1" counts
  [[ -d "$repo/.git" ]] || return 1
  counts=$(git -C "$repo" count-objects -v 2>/dev/null) || return 1
  awk '$1 == "size:" || $1 == "size-pack:" { total += $2 } END { print total + 0 }' <<<"$counts"
}

vw_github_warn_mib() {
  local threshold="${GITHUB_REPO_WARN_MIB:-500}"
  if [[ ! "$threshold" =~ ^[1-9][0-9]{0,6}$ ]] || (( threshold > 1048576 )); then
    printf 'GITHUB_REPO_WARN_MIB 必须为 1..1048576 的整数 MiB。\n' >&2
    return 1
  fi
  printf '%s\n' "$threshold"
}

vw_report_github_capacity() {
  local repo="${REPO_DIR:-/opt/vw-github-repo}" kib threshold
  threshold=$(vw_github_warn_mib) || return 1
  if kib=$(vw_git_repo_kib "$repo" 2>/dev/null); then
    printf 'GitHub 备份仓库 Git 对象体积：%s MiB / 告警阈值 %s MiB（%s）\n' "$((kib / 1024))" "$threshold" "$repo"
    if (( kib >= threshold * 1024 )); then
      echo '[注意] 仓库已达到容量告警阈值。删除备份不会缩小 Git 历史，请参考手册「备份仓库轮换」；旧仓库保留为冷备，不自动删除或改写历史。'
    fi
  else
    echo "GitHub 备份仓库 Git 对象体积：无法读取（本地工作目录不存在：$repo）"
  fi
}

# Notification endpoints must use HTTPS; plain HTTP is only accepted for a
# relay on this host, matching the WebDAV rule.
vw_notify_url_allowed() {
  local url="$1"
  [[ "$url" =~ ^https://[^[:space:]/]+ ]] && return 0
  [[ "$url" =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(/[^[:space:]]*)?$ ]]
}

vw_find_container_by_data_dir() {
  local expected_data_dir="$1" expected_canonical name source canonical status image health container_ids offset
  local -a ids=() matched_names=() matched_images=() matched_statuses=() matched_healths=()
  [[ -d "$expected_data_dir" ]] || { vw_error "Vaultwarden 数据目录不存在：$expected_data_dir"; return 1; }
  expected_canonical=$(readlink -f -- "$expected_data_dir") || return 1
  container_ids=$(vw_docker ps -aq) || { vw_error '读取 Docker 容器列表失败，拒绝使用不完整的检测结果。'; return 1; }
  [[ -n "$container_ids" ]] || { vw_error 'Docker 中没有任何容器。'; return 1; }
  mapfile -t ids <<< "$container_ids"
  vw_container_snapshot "${ids[@]}" || { vw_error '读取 Docker 容器信息失败。'; return 1; }
  for ((offset=0; offset<${#VW_CONTAINER_FIELDS[@]}; offset+=5)); do
    name=${VW_CONTAINER_FIELDS[$offset]}
    source=${VW_CONTAINER_FIELDS[$((offset+3))]}
    [[ -n "$source" && "$source" != *$'\n'* ]] || continue
    canonical=$(readlink -f -- "$source" 2>/dev/null) || continue
    [[ "$canonical" == "$expected_canonical" ]] || continue
    image=${VW_CONTAINER_FIELDS[$((offset+1))]}
    status=${VW_CONTAINER_FIELDS[$((offset+2))]}
    health=${VW_CONTAINER_FIELDS[$((offset+4))]}
    matched_names+=("$name"); matched_images+=("$image"); matched_statuses+=("$status"); matched_healths+=("$health")
  done
  if ((${#matched_names[@]} != 1)); then
    vw_error "数据目录 $expected_canonical 对应 ${#matched_names[@]} 个容器；无法安全唯一确认。"
    return 1
  fi
  VW_DETECTED_CONTAINER="${matched_names[0]}"
  VW_DETECTED_IMAGE="${matched_images[0]}"
  VW_DETECTED_STATUS="${matched_statuses[0]}"
  VW_DETECTED_DATA_DIR="$expected_canonical"
  VW_DETECTED_HEALTH="${matched_healths[0]}"
  export VW_DETECTED_CONTAINER VW_DETECTED_IMAGE VW_DETECTED_STATUS VW_DETECTED_DATA_DIR VW_DETECTED_HEALTH
}

vw_ensure_target_stopped() {
  local preferred_container="$1" expected_data_dir="$2" timeout_s="${3:-30}" status
  VW_CONTAINER_STOPPED_BY_HELPER=0
  vw_find_container_by_data_dir "$expected_data_dir" || return 1
  [[ "$VW_DETECTED_DATA_DIR" == "$(readlink -f -- "$expected_data_dir")" ]] || {
    vw_error "Vaultwarden 数据目录身份已变化，拒绝操作：$expected_data_dir"
    return 1
  }
  if [[ -n "$preferred_container" && "$preferred_container" != "$VW_DETECTED_CONTAINER" ]]; then
    vw_info "容器名称已变化；已按 /data 路径确认新容器：$preferred_container -> $VW_DETECTED_CONTAINER"
  fi
  preferred_container="$VW_DETECTED_CONTAINER"
  vw_require_single_data_mount "$preferred_container" "$expected_data_dir" || return 1
  status=$(vw_docker inspect -f '{{.State.Status}}' "$preferred_container" 2>/dev/null) || {
    vw_error "无法确认容器状态：$preferred_container"
    return 1
  }
  case "$status" in
    running|restarting|paused)
      if [[ "$status" == paused ]] && ! vw_docker unpause "$preferred_container" >/dev/null; then
        vw_error "无法解除容器暂停状态：$preferred_container"
        return 1
      fi
      VW_CONTAINER_STOPPED_BY_HELPER=1
      if ! vw_docker stop --time "$timeout_s" "$preferred_container" >/dev/null; then
        vw_error "无法停止容器：$preferred_container"
        return 1
      fi
      ;;
    created|exited|dead) ;;
    *)
      vw_error "容器状态不明确（$status），拒绝修改数据：$preferred_container"
      return 1
      ;;
  esac
  status=$(vw_docker inspect -f '{{.State.Status}}' "$preferred_container" 2>/dev/null) || {
    vw_error "停止后无法重新确认容器状态：$preferred_container"
    return 1
  }
  case "$status" in
    created|exited|dead) ;;
    *)
      vw_error "容器停止后状态仍不安全（$status）：$preferred_container"
      return 1
      ;;
  esac
  VW_DETECTED_CONTAINER="$preferred_container"
  VW_DETECTED_STATUS="$status"
  export VW_CONTAINER_STOPPED_BY_HELPER VW_DETECTED_CONTAINER
  export VW_DETECTED_STATUS
}

vw_perf_downtime_begin() {
  [[ "${VW_PERF_STARTED:-0}" == 1 && -z "${VW_PERF_DOWNTIME_START_MS:-}" ]] || return 0
  VW_PERF_DOWNTIME_START_MS=$(vw_perf_now_ms)
}

vw_perf_downtime_end() {
  local now elapsed
  [[ -n "${VW_PERF_DOWNTIME_START_MS:-}" ]] || return 0
  now=$(vw_perf_now_ms)
  elapsed=$((now - VW_PERF_DOWNTIME_START_MS))
  (( elapsed < 0 )) && elapsed=0
  vw_perf_record_event SERVICE_DOWNTIME "$elapsed" aggregate 0
  VW_PERF_DOWNTIME_START_MS=""
}

vw_perf_user_wait_begin() {
  [[ "${VW_PERF_STARTED:-0}" == 1 && "${VW_PERF_FINISHED:-0}" != 1 ]] || return 0
  VW_PERF_USER_WAIT_START_MS=$(vw_perf_now_ms)
}

vw_perf_user_wait_end() {
  local now elapsed
  [[ -n "${VW_PERF_USER_WAIT_START_MS:-}" ]] || return 0
  now=$(vw_perf_now_ms)
  elapsed=$((now - VW_PERF_USER_WAIT_START_MS))
  (( elapsed < 0 )) && elapsed=0
  vw_perf_record_event USER_WAIT "$elapsed" informational 0 >&2
  VW_PERF_USER_WAIT_START_MS=""
}


vw_wait_healthy() {
  # Prefer an active readiness probe when the configured Docker healthcheck is
  # Vaultwarden's own /healthcheck.sh. Docker's native scheduler may run only
  # once every 60 seconds; waiting for .State.Health=healthy after docker start
  # can therefore add an avoidable minute even when /alive is already serving.
  # We execute the exact same probe twice, two seconds apart, and keep a hard
  # timeout. The Docker healthcheck itself remains enabled and unchanged.
  local container="$1" timeout_s="${2:-120}" delay_s="${3:-2}" required="${4:-2}"
  local health_test state health start_ms now_ms probe_end
  local successes=0 previous_success_ms=0 last_probe_rc=1
  local native_start native_end native_elapsed deadline_ms
  [[ "$timeout_s" =~ ^[0-9]+$ ]] && (( timeout_s >= 1 )) || timeout_s=120
  [[ "$delay_s" =~ ^[0-9]+$ ]] || delay_s=2
  [[ "$required" =~ ^[0-9]+$ ]] && (( required >= 1 && required <= 5 )) || required=2

  start_ms=$(vw_deadline_now_ms)
  deadline_ms=$((start_ms + timeout_s * 1000))
  health_test=$(vw_deadline_run "$deadline_ms" 12 docker inspect -f '{{json .Config.Healthcheck.Test}}' "$container" 2>/dev/null) || { vw_error "读取健康检查配置失败或超时：$container"; return 1; }

  if [[ "$health_test" == '["CMD","/healthcheck.sh"]' ]]; then
    echo "[健康检查] 使用 Vaultwarden 原生 /healthcheck.sh 主动探测；间隔 ${delay_s}s，连续成功 ${required} 次，超时 ${timeout_s}s。"
    while :; do
      state=$(vw_deadline_run "$deadline_ms" 12 docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null || echo missing)
      if [[ "$state" == running ]]; then
        if vw_deadline_run "$deadline_ms" 12 docker exec "$container" /healthcheck.sh >/dev/null 2>&1; then
          probe_end=$(vw_deadline_now_ms)
          (( probe_end < deadline_ms )) || { vw_error "健康探测超过总等待预算：$container"; return 1; }
          last_probe_rc=0
          if (( successes == 0 )); then
            vw_perf_record_event readiness_probe_first_success "$((probe_end - start_ms))" success 0
            echo "[健康检查] 首次主动探测成功。"
          else
            vw_perf_record_event readiness_probe_confirmation "$((probe_end - previous_success_ms))" success 0
            echo "[健康检查] 连续第 ${required} 次主动探测成功。"
          fi
          successes=$((successes + 1))
          previous_success_ms=$probe_end
          if (( successes >= required )); then
            native_start=$(vw_deadline_now_ms)
            health=$(vw_deadline_run "$deadline_ms" 12 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$container" 2>/dev/null || echo unknown)
            native_end=$(vw_deadline_now_ms)
            (( native_end < deadline_ms )) || { vw_error "健康检查超过总等待预算：$container"; return 1; }
            native_elapsed=$((native_end - native_start))
            vw_perf_record_event docker_native_health_observation "$native_elapsed" success 0
            if [[ "$health" == healthy ]]; then
              echo "[健康检查] Docker 原生状态：healthy。"
            elif [[ "$health" == unhealthy ]]; then
              echo "[警告] Docker 原生状态仍为 unhealthy，但与其相同的 /healthcheck.sh 已连续通过两次；原生状态可能尚未刷新，本工具以两次主动探测结果确认应用就绪。"
            else
              echo "[信息] Vaultwarden 主动健康探测已连续通过；Docker 原生状态当前为 '${health}'。原生状态会在 Docker 下一轮定时检查后更新，本工具不再被动等待 60 秒。"
            fi
            return 0
          fi
        else
          last_probe_rc=$?
          successes=0
        fi
      else
        successes=0
      fi

      now_ms=$(vw_deadline_now_ms)
      if (( now_ms - start_ms >= timeout_s * 1000 )); then
        if (( successes > 0 )); then
          vw_perf_record_event readiness_probe_confirmation "$((now_ms - previous_success_ms))" failed 0
        else
          vw_perf_record_event readiness_probe_first_success "$((now_ms - start_ms))" failed 0
        fi
        vw_error "主动健康探测超时：container=$container state=$state last_probe_exit=$last_probe_rc timeout=${timeout_s}s"
        return 1
      fi
      vw_deadline_run "$deadline_ms" "$((delay_s + 1))" sleep "$delay_s" || true
    done
  fi

  # Compatibility fallback for non-standard healthchecks. This preserves the
  # native Docker healthcheck semantics for images not using /healthcheck.sh.
  echo "[健康检查] 当前镜像未配置 Vaultwarden /healthcheck.sh 探针，回退为 Docker 原生 Health 状态轮询。"
  while :; do
    state=$(vw_deadline_run "$deadline_ms" 12 docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null || echo missing)
    health=$(vw_deadline_run "$deadline_ms" 12 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$container" 2>/dev/null || echo unknown)
    now_ms=$(vw_deadline_now_ms)
    (( now_ms < deadline_ms )) || { vw_error "原生健康检查超时：$container"; return 1; }
    if [[ "$state" == running && ( "$health" == healthy || "$health" == no-healthcheck ) ]]; then
      now_ms=$(vw_deadline_now_ms)
      vw_perf_record_event docker_native_health_poll_wait "$((now_ms - start_ms))" success 0
      if [[ "$health" == no-healthcheck ]]; then
        echo "[警告] 容器没有配置 Docker Healthcheck；本次只能确认容器处于 running，不能证明应用 HTTP 接口可用。"
      else
        echo "[健康检查] Docker 原生状态已达到 healthy。"
      fi
      return 0
    fi
    now_ms=$(vw_deadline_now_ms)
    if (( now_ms - start_ms >= timeout_s * 1000 )); then
      vw_perf_record_event docker_native_health_poll_wait "$((now_ms - start_ms))" failed 0
      vw_error "容器未能在 ${timeout_s}s 内达到 running/healthy：$container（state=$state health=$health）"
      return 1
    fi
    vw_deadline_run "$deadline_ms" "$((delay_s + 1))" sleep "$delay_s" || true
  done
}

vw_format_bytes() {
  local bytes="${1:-0}"
  awk -v n="$bytes" 'BEGIN { if (n >= 1073741824) printf "%.2f GiB (%s bytes)", n/1073741824, n; else if (n >= 1048576) printf "%.2f MiB (%s bytes)", n/1048576, n; else if (n >= 1024) printf "%.2f KiB (%.2f MiB; %s bytes)", n/1024, n/1048576, n; else printf "%s bytes (%.2f KiB)", n, n/1024; }'
}

vw_telegram_chat_id() {
  python3 -c '
import json, re, secrets, sys, time
import urllib.error, urllib.parse, urllib.request

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

def report(message):
    print(message, file=sys.stderr, flush=True)

token = sys.stdin.readline().strip()
if not re.fullmatch(r"[0-9]+:[A-Za-z0-9_-]+", token):
    report("Telegram Bot Token 格式无效。")
    sys.exit(1)
opener = urllib.request.build_opener(NoRedirect())
url = "https://api.telegram.org/bot" + token + "/getUpdates"
challenge = "vbm-" + secrets.token_hex(8)
report("请在 Telegram 打开机器人私聊，点击 Start 后发送配对码：" + challenge)
report("正在等待配对消息（最多约 120 秒），无需手动输入 Chat ID。")
deadline = time.monotonic() + 120
while time.monotonic() < deadline:
    try:
        body = urllib.parse.urlencode({"allowed_updates": "[\"message\"]", "limit": 100}).encode()
        with opener.open(url, data=body, timeout=8) as response:
            result = json.loads(response.read(2 * 1024 * 1024))
        if result.get("ok") is not True or not isinstance(result.get("result"), list):
            raise ValueError
        matches = set()
        for update in result["result"]:
            message = update.get("message", {})
            chat = message.get("chat", {})
            chat_id = chat.get("id")
            if message.get("text") == challenge and chat.get("type") == "private" and type(chat_id) is int and chat_id > 0:
                matches.add(chat_id)
        if len(matches) == 1:
            print(matches.pop())
            sys.exit(0)
        if matches:
            report("配对码出现在多个私聊中，请重新配对。")
            sys.exit(1)
        if len(result["result"]) == 100:
            report("机器人有过多未处理消息，请改用专用机器人后重试。")
            sys.exit(1)
    except urllib.error.HTTPError as error:
        report(f"Telegram 查询失败（HTTP {error.code}）。")
        if error.code in (401, 404):
            report("请核对 Bot Token。")
        elif error.code == 409:
            report("该机器人正在使用 Webhook 或其他轮询程序，请使用专用机器人。")
        sys.exit(1)
    except (OSError, ValueError, AttributeError, TypeError) as error:
        report(f"Telegram 查询失败（{type(error).__name__}），请检查服务器到 Telegram 的 HTTPS 连通性。")
        sys.exit(1)
    time.sleep(3)
report("Telegram 配对超时。请重新进入菜单，并在机器人私聊发送新配对码。")
sys.exit(1)
'
}

vw_notify() {
  local event="${1:-info}" message="${2:-Vaultwarden backup event}" force="${3:-false}" operation="${4:-backup}" config="${CONFIG_FILE:-/etc/vaultwarden-backup.conf}"
  [[ -f "$config" ]] || return 0
  vw_require_secure_config "$config" || return 1
  # Backup/restore callers deliberately ignore this status; menu tests do not.
  python3 - "$config" "$event" "$message" "$force" "$operation" <<'PY'
import os, sys, urllib.request, urllib.parse, json
cfg_path, event, message, force, operation = sys.argv[1:6]
# The config is root-owned mode 0600 and contains shell-escaped assignments.
# Source it in a child bash and export only notification variables.
keys = ["NOTIFY_METHOD", "TELEGRAM_BOT_TOKEN", "TELEGRAM_CHAT_ID", "NTFY_URL", "NTFY_TOKEN", "WEBHOOK_URL", "NOTIFY_ON_SUCCESS", "NOTIFY_ON_FAILURE", "NOTIFY_RESTORE_ON_SUCCESS", "NOTIFY_RESTORE_ON_FAILURE"]
cmd = 'set -a; . "$1"; for k in ' + ' '.join(keys) + '; do printf "%s=%s\\n" "$k" "${!k-}"; done'
import subprocess
p = subprocess.run(["bash", "-c", cmd, "notify-env", cfg_path], capture_output=True, text=True)
if p.returncode != 0:
    print("[WARN] Unable to load notification settings from the protected config file.", file=sys.stderr)
    sys.exit(1)
env = {}
for line in p.stdout.splitlines():
    if "=" in line:
        k, v = line.split("=", 1); env[k] = v
# The child shell prints unset settings as empty strings; treat those as the
# documented defaults so a config without NOTIFY_ON_* still sends alerts.
method = (env.get("NOTIFY_METHOD") or "none").lower()
if method in ("", "none", "off"):
    sys.exit(0)
enabled_values = ("1", "true", "yes")
suffix = "SUCCESS" if event == "success" else "FAILURE"
setting = "NOTIFY_RESTORE_ON_" + suffix if operation == "restore" else "NOTIFY_ON_" + suffix
default = "false" if operation == "restore" else "true"
if force.lower() not in enabled_values and (env.get(setting) or default).lower() not in enabled_values:
    sys.exit(0)
def require_https(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme == "https" and parsed.hostname:
        return
    if parsed.scheme == "http" and parsed.hostname in ("localhost", "127.0.0.1", "::1"):
        return
    raise RuntimeError("notification URL must use https:// (http:// only for localhost)")
try:
    if method == "telegram":
        token, chat = env.get("TELEGRAM_BOT_TOKEN", ""), env.get("TELEGRAM_CHAT_ID", "")
        if not token or not chat: raise RuntimeError("Telegram token/chat id not configured")
        url = "https://api.telegram.org/bot" + token + "/sendMessage"
        data = urllib.parse.urlencode({"chat_id": chat, "text": message}).encode()
        req = urllib.request.Request(url, data=data, method="POST")
    elif method == "ntfy":
        url, token = env.get("NTFY_URL", ""), env.get("NTFY_TOKEN", "")
        if not url: raise RuntimeError("ntfy URL not configured")
        require_https(url)
        headers = {"Title": "Vaultwarden Restore" if operation == "restore" else "Vaultwarden Backup", "Priority": "high" if event != "success" else "default"}
        if token: headers["Authorization"] = "Bearer " + token
        req = urllib.request.Request(url, data=message.encode(), headers=headers, method="POST")
    elif method == "webhook":
        url = env.get("WEBHOOK_URL", "")
        if not url: raise RuntimeError("Webhook URL not configured")
        require_https(url)
        webhook_event = "restore_" + event if operation == "restore" else event
        data = json.dumps({"project":"Vaultwarden Backup Manager", "event":webhook_event, "message":message}, ensure_ascii=False).encode()
        req = urllib.request.Request(url, data=data, headers={"Content-Type":"application/json"}, method="POST")
    else:
        raise RuntimeError("Unknown notification method: " + method)
    with urllib.request.urlopen(req, timeout=15) as response:
        if response.status < 200 or response.status >= 300: raise RuntimeError("HTTP status " + str(response.status))
except Exception as exc:
    detail = str(exc) if isinstance(exc, RuntimeError) else ""
    print(f"[WARN] Notification failed ({operation} status unchanged):", type(exc).__name__, detail, file=sys.stderr)
    sys.exit(1)
PY
}


# ---- Performance metrics -------------------------------------------------
# TSV format: timestamp, operation, run_id, stage, duration_ms, status, bytes
VW_PERF_FILE_DEFAULT="/var/lib/vaultwarden-backup/performance.tsv"

vw_perf_now_ms() {
  local ns
  ns=$(date +%s%N 2>/dev/null || true)
  if [[ "$ns" =~ ^[0-9]+$ ]]; then
    printf '%s' "$((ns / 1000000))"
  else
    printf '%s' "$(( $(date +%s) * 1000 ))"
  fi
}

vw_perf_init() {
  local operation="$1" run_id="$2" file="${VW_PERF_FILE:-$VW_PERF_FILE_DEFAULT}"
  if ! mkdir -p "$(dirname "$file")"; then
    echo "[WARN] 无法创建性能记录目录：$(dirname "$file")；备份/恢复继续执行，但本次不会保存性能记录。" >&2
    VW_PERF_STARTED=0
    return 0
  fi
  if ! touch "$file" || ! chmod 600 "$file"; then
    echo "[WARN] 无法创建或设置性能记录文件权限：$file；备份/恢复继续执行，但本次不会保存性能记录。" >&2
    VW_PERF_STARTED=0
    return 0
  fi
  if [[ ! -s "$file" ]]; then
    if ! printf 'timestamp\toperation\trun_id\tstage\tduration_ms\tstatus\tbytes\n' >> "$file"; then
      echo "[WARN] 无法写入性能记录表头：$file；备份/恢复继续执行，但本次不会保存性能记录。" >&2
      VW_PERF_STARTED=0
      return 0
    fi
  fi
  VW_PERF_FILE="$file"
  VW_PERF_OPERATION="$operation"
  VW_PERF_RUN_ID="$run_id"
  VW_PERF_TOTAL_START_MS=$(vw_perf_now_ms)
  VW_PERF_STAGE_START_MS=""
  VW_PERF_CURRENT_STAGE=""
  VW_PERF_DOWNTIME_START_MS=""
  VW_PERF_USER_WAIT_START_MS=""
  VW_PERF_STARTED=1
  VW_PERF_FINISHED=0
  export VW_PERF_FILE VW_PERF_OPERATION VW_PERF_RUN_ID VW_PERF_TOTAL_START_MS VW_PERF_STARTED VW_PERF_FINISHED
  echo "[性能] 已启用阶段耗时记录：$VW_PERF_FILE"
}

vw_perf_append_row() {
  local stage="$1" duration_ms="$2" status="$3" bytes="${4:-0}"
  local file="${VW_PERF_FILE:-$VW_PERF_FILE_DEFAULT}" lock_file="${VW_PERF_LOCK_FILE:-/run/lock/vaultwarden-performance.lock}"
  local timestamp
  timestamp=$(date '+%F %T %Z')
  if ! mkdir -p "$(dirname "$lock_file")" "$(dirname "$file")"; then
    echo "[WARN] 性能记录目录不可写：$(dirname "$file")" >&2
    return 0
  fi
  # Lock only the append operation; a subshell prevents the file descriptor
  # from leaking into later commands or nested functions.
  if ! (
    flock -x 9 || exit 1
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$timestamp" \
      "${VW_PERF_OPERATION:-unknown}" \
      "${VW_PERF_RUN_ID:-unknown}" \
      "$stage" "$duration_ms" "$status" "$bytes" >> "$file"
  ) 9>"$lock_file"; then
    echo "[WARN] 无法追加性能记录：$file（不影响备份/恢复结果）" >&2
    return 0
  fi
}

vw_perf_record_event() {
  # Record a child timing without disturbing the caller's current aggregate
  # stage. The caller records the enclosing health-check stage with status
  # "aggregate"; analytics ignore that summary row to avoid double counting.
  local stage="$1" duration_ms="$2" status="${3:-success}" bytes="${4:-0}"
  [[ "${VW_PERF_STARTED:-0}" == 1 && "${VW_PERF_FINISHED:-0}" != 1 ]] || return 0
  vw_perf_append_row "$stage" "$duration_ms" "$status" "$bytes"
  printf '[耗时] %-34s %8.3f 秒 (%s)\n' "$stage" "$(awk -v ms="$duration_ms" 'BEGIN{printf "%.3f",ms/1000}')" "$status"
}

vw_perf_stage_begin() {
  [[ "${VW_PERF_STARTED:-0}" == 1 && "${VW_PERF_FINISHED:-0}" != 1 ]] || return 0
  if [[ -n "${VW_PERF_CURRENT_STAGE:-}" ]]; then
    vw_perf_stage_end interrupted 0
  fi
  VW_PERF_CURRENT_STAGE="$1"
  VW_PERF_STAGE_START_MS=$(vw_perf_now_ms)
}

vw_perf_stage_end() {
  local status="${1:-success}" bytes="${2:-0}" now elapsed
  [[ -n "${VW_PERF_CURRENT_STAGE:-}" ]] || return 0
  now=$(vw_perf_now_ms)
  elapsed=$((now - ${VW_PERF_STAGE_START_MS:-now}))
  (( elapsed < 0 )) && elapsed=0
  vw_perf_append_row "$VW_PERF_CURRENT_STAGE" "$elapsed" "$status" "$bytes"
  printf '[耗时] %-28s %8.3f 秒 (%s)\n' "$VW_PERF_CURRENT_STAGE" "$(awk -v ms="$elapsed" 'BEGIN{printf "%.3f",ms/1000}')" "$status"
  VW_PERF_CURRENT_STAGE=""
  VW_PERF_STAGE_START_MS=""
}

vw_perf_finish() {
  local status="${1:-success}" now elapsed user_wait_ms
  [[ "${VW_PERF_STARTED:-0}" == 1 && "${VW_PERF_FINISHED:-0}" != 1 ]] || return 0
  vw_perf_user_wait_end
  if [[ -n "${VW_PERF_CURRENT_STAGE:-}" ]]; then
    vw_perf_stage_end "$status" 0
  fi
  now=$(vw_perf_now_ms)
  user_wait_ms=$(awk -F '\t' -v run_id="${VW_PERF_RUN_ID:-unknown}" '$3 == run_id && $4 == "USER_WAIT" {total += $5} END {print total + 0}' "${VW_PERF_FILE:-$VW_PERF_FILE_DEFAULT}" 2>/dev/null || echo 0)
  elapsed=$((now - ${VW_PERF_TOTAL_START_MS:-now} - user_wait_ms))
  (( elapsed < 0 )) && elapsed=0
  printf '[耗时] %-28s %8.3f 秒 (informational)\n' "USER_WAIT ${VW_PERF_OPERATION:-operation}" "$(awk -v ms="$user_wait_ms" 'BEGIN{printf "%.3f",ms/1000}')"
  vw_perf_append_row TOTAL "$elapsed" "$status" "${VW_PERF_ARTIFACT_BYTES:-0}"
  printf '[耗时] %-28s %8.3f 秒 (%s)\n' "TOTAL ${VW_PERF_OPERATION:-operation}" "$(awk -v ms="$elapsed" 'BEGIN{printf "%.3f",ms/1000}')" "$status"
  VW_PERF_FINISHED=1
  export VW_PERF_FINISHED
}
