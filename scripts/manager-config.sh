#!/usr/bin/env bash
# shellcheck shell=bash
# Configuration: dependencies, container detection, config load/write, setup wizard, backup signing and configuration checks.
# Sourced by vw-manager.sh through vbm_source_trusted; relies on its globals and helpers.

install_dependencies() {
  local target="${1:-github}" missing=()
  local -a required=(age age-keygen sha256sum tar gzip flock sqlite3 python3 logrotate timeout ssh-keygen)
  if [[ "$target" == github ]]; then required+=(git ssh-keyscan); fi
  for cmd in "${required[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if ((${#missing[@]} == 0)); then
    ok "备份所需工具已安装。"
    return 0
  fi
  if ! command -v apt-get >/dev/null 2>&1; then
    err "缺少工具：${missing[*]}；当前系统没有 apt-get，请手动安装。"
    return 1
  fi
  local -a packages=(age coreutils tar gzip util-linux findutils sqlite3 python3 logrotate openssh-client)
  if [[ "$target" == github ]]; then packages+=(git); fi
  warn "需要安装备份工具：${packages[*]}。不会安装或修改 Docker。"
  confirm_yes "是否使用 apt 安装缺少的备份工具？" || { warn "已取消。"; return 1; }
  export DEBIAN_FRONTEND=noninteractive
  if ! apt-get update; then err "apt-get update 失败，请检查 VPS 软件源和网络。"; return 1; fi
  if ! apt-get install -y "${packages[@]}"; then err "依赖安装失败。"; return 1; fi
  ok "备份工具安装完成。"
}

list_vaultwarden_containers() {
  require_docker || return 1
  local -a rows=() matches=()
  local line name image status lower
  mapfile -t rows < <(docker ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}')
  for line in "${rows[@]}"; do
    IFS='|' read -r name image status <<< "$line"
    lower="${name,,} ${image,,}"
    if [[ -n "${CONTAINER_MATCH:-}" && "$lower" == *"${CONTAINER_MATCH,,}"* ]] ||
        [[ -z "${CONTAINER_MATCH:-}" && ( "$lower" == *vaultwarden* || "$lower" == *bitwarden* ) ]]; then
      matches+=("$line")
    fi
  done
  if ((${#matches[@]} == 0)); then
    err "没有发现名称或镜像中包含 vaultwarden 的容器。请先确认 Vaultwarden 已通过 Docker 部署（1Panel 应用商店、docker compose 或 docker run）。"
    return 1
  fi
  printf '\n发现以下 Vaultwarden 候选容器：\n'
  local i=1
  for line in "${matches[@]}"; do
    IFS='|' read -r name image status <<< "$line"
    printf '  %d) 容器：%s\n     镜像：%s\n     状态：%s\n' "$i" "$name" "$image" "$status"
    ((i+=1))
  done
  local choice
  if ((${#matches[@]} == 1)); then
    choice=1
    info "只发现一个候选容器，默认选择它。"
  else
    while true; do
      wizard_read choice "请输入要管理的容器编号" "" || return 2
      if [[ "$choice" =~ ^[1-9][0-9]{0,5}$ ]] && ((10#$choice <= ${#matches[@]})); then break; fi
      err "编号无效，请在当前步骤重新输入。"
    done
  fi
  IFS='|' read -r DETECTED_CONTAINER DETECTED_IMAGE DETECTED_STATUS <<< "${matches[$((choice-1))]}"
  export DETECTED_CONTAINER DETECTED_IMAGE DETECTED_STATUS
  ok "已选择容器：$DETECTED_CONTAINER"
}

wizard_read() {
  local destination="$1" prompt="$2" fallback="${3:-}" wizard_input="" read_status=0
  WIZARD_INPUT_CANCELLED=false
  vw_perf_user_wait_begin
  read -r -p "$prompt [$fallback]（输入 0 取消）: " wizard_input || read_status=$?
  vw_perf_user_wait_end
  if ((read_status != 0)) || [[ "${wizard_input,,}" == q || "$wizard_input" == 0 || "$wizard_input" == 00 ]]; then
    WIZARD_INPUT_CANCELLED=true
    warn "已取消配置，未保存新的备份配置。" >&2
    return 2
  fi
  printf -v "$destination" '%s' "${wizard_input:-$fallback}"
}

wizard_confirm() {
  local prompt="$1" wizard_answer
  while true; do
    wizard_read wizard_answer "$prompt（yes 确认 / no 取消）" "no" || return 2
    case "${wizard_answer,,}" in
      yes) return 0 ;;
      no|n) return 1 ;;
      *) err "请输入 yes 或 no；当前步骤保留。" ;;
    esac
  done
}

wizard_path_allowed() {
  local proposed="$1" kind="${2:-directory}" canonical protected protected_canonical
  [[ "$proposed" == /* && "$proposed" != *$'\n'* && "$proposed" != *$'\r'* && ! -L "$proposed" ]] || {
    err "请使用绝对路径，且路径不能是符号链接：$proposed"; return 1;
  }
  canonical=$(readlink -m -- "$proposed") || return 1
  case "$canonical" in
    /|/var|/var/lib|/var/lib/docker|/var/backups|/opt|/root|/root/.ssh|/home|/etc|/usr|/tmp|/var/tmp|/run|/run/lock|/dev|/proc|/sys|/boot|/usr/*|/etc/*|/dev/*|/proc/*|/sys/*|/boot/*|/run/*)
      err "路径过于宽泛或属于系统目录：$canonical"; return 1 ;;
  esac
  if [[ "$kind" == file ]]; then
    [[ ! -e "$proposed" || -f "$proposed" ]] || { err "私钥路径已被非普通文件占用：$proposed"; return 1; }
    [[ ! -f "$proposed" || "$(stat -c '%h' -- "$proposed")" == 1 ]] || { err "不能替换硬链接文件：$proposed"; return 1; }
  else
    [[ ! -e "$proposed" || -d "$proposed" ]] || { err "目录路径已被文件占用：$proposed"; return 1; }
  fi
  for protected in "${DETECTED_DATA_DIR:-}" "${DATA_DIR:-}" "${SCRIPT_DIR:+$(dirname -- "$SCRIPT_DIR")}" "${VBM_PROJECT_ROOT:-/opt/vaultwarden-backup-manager}" "${CONFIG_FILE:-}" "${WEBDAV_CONFIG_FILE:-}" "${BACKUP_SIGNING_DIR:-}"; do
    [[ -n "$protected" ]] || continue
    protected_canonical=$(readlink -m -- "$protected") || return 1
    if paths_overlap "$canonical" "$protected_canonical"; then
      err "路径与数据、源码或受保护配置重叠：$canonical"; return 1
    fi
  done
}

wizard_create_age_key() {
  local identity_path="$1" temporary age_key_output confirmation protected
  wizard_path_allowed "$identity_path" file || return 1
  for protected in "${GITHUB_SSH_KEY:-}" "${ssh_key:-}" "${BACKUP_DIR:-}" "${backup_dir:-}" "${REPO_DIR:-}" "${repo_dir:-}"; do
    [[ -n "$protected" ]] || continue
    if paths_overlap "$(readlink -m -- "$identity_path")" "$(readlink -m -- "$protected")"; then
      err "age 私钥不能覆盖 SSH 密钥或位于备份/Git 工作目录中。"; return 1
    fi
  done
  if [[ -e "$identity_path" ]]; then
    for confirmation in 1 2 3; do
      warn "第 $confirmation/3 次确认：当前存在 age 私钥 $identity_path。替换后，旧备份仍必须使用旧私钥才能恢复。"
      wizard_confirm "确认已离线保存并验证旧私钥，仍要替换该文件？" || return 2
    done
  fi
  mkdir -p -- "$(dirname -- "$identity_path")" || return 1
  temporary=$(mktemp -d "$(dirname -- "$identity_path")/.vbm-age.XXXXXX") || return 1
  if ! age-keygen -o "$temporary/identity" || ! age_key_output=$(age-keygen -y "$temporary/identity") ||
      ! chmod 600 "$temporary/identity" || ! vw_atomic_replace "$temporary/identity" "$identity_path"; then
    rm -f -- "$temporary/identity"; rmdir -- "$temporary" 2>/dev/null || true
    err "age 密钥生成或保存失败，未主动删除原私钥。"
    return 1
  fi
  rmdir -- "$temporary" || return 1
  AGE_CREATED_RECIPIENT="$age_key_output"
}

wizard_age_configuration() {
  local age_choice saved_status
  while true; do
    wizard_read age_choice "已有 age 公钥请输入 y；创建新密钥请输入 n" "y" || return 1
    case "${age_choice,,}" in
      y)
        while true; do
          wizard_read age_recipient "请输入 age 公钥（age1 开头，不是私钥或文件路径）" "${AGE_RECIPIENT:-}" || return 1
          if [[ "$age_recipient" == age1* ]] && printf '' | age -r "$age_recipient" -o /dev/null 2>/dev/null; then break; fi
          err "age 公钥无效，请在当前步骤重新输入完整的 age1 公钥。"
        done
        while true; do
          wizard_read identity_default "恢复时私钥文件默认路径（可之后重新输入）" "${AGE_IDENTITY_DEFAULT:-/root/vw-age-identity.txt}" || return 1
          wizard_path_allowed "$identity_default" file && break
        done
        return 0
        ;;
      n)
        while true; do
          wizard_read identity_default "新 age 私钥文件保存路径" "${AGE_IDENTITY_DEFAULT:-/root/vw-age-identity.txt}" || return 1
          saved_status=0
          wizard_create_age_key "$identity_default" || saved_status=$?
          if ((saved_status == 2)); then
            [[ "${WIZARD_INPUT_CANCELLED:-false}" != true ]] || return 1
            break
          fi
          ((saved_status == 0)) || continue
          age_recipient="$AGE_CREATED_RECIPIENT"
          ok "已生成 age 密钥对。请将私钥复制到至少两份离线安全位置，并用 age-keygen -y 验证公钥一致。"
          printf '公钥：%s\n私钥文件位置：%s\n' "$age_recipient" "$identity_default"
          while true; do
            saved_status=0
            wizard_confirm "是否已将新私钥离线保存并验证？" || saved_status=$?
            ((saved_status != 2)) || return 1
            ((saved_status != 0)) || return 0
            warn "请先保存离线副本；当前配置步骤保留，不会再次生成密钥。"
          done
        done
        ;;
      *) err "请输入 y 或 n；当前步骤保留。" ;;
    esac
  done
}

inspect_data_mount() {
  local container="$1" source
  source=$(docker inspect "$container" --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{"\n"}}{{end}}{{end}}' | sed '/^[[:space:]]*$/d')
  if [[ -z "$source" ]]; then
    err "容器 $container 没有发现挂载到 /data 的主机目录。"
    echo "请先运行 docker inspect '$container' 查看全部挂载，不能猜测数据路径。"
    return 1
  fi
  if [[ "$source" == *$'\n'* ]]; then
    err "检测到多个 /data 挂载记录，无法安全自动判断。"
    return 1
  fi
  if [[ ! -d "$source" ]]; then
    err "检测到的数据目录不存在：$source"
    return 1
  fi
  if [[ ! -f "$source/db.sqlite3" ]]; then
    err "数据目录中没有 db.sqlite3：$source"
    warn "当前管理器只支持 SQLite 版 Vaultwarden。为避免错误备份，不会继续。"
    return 1
  fi
  DETECTED_DATA_DIR="$(readlink -f -- "$source")"
  case "$DETECTED_DATA_DIR" in
    /|/var|/var/lib|/var/lib/docker|/opt|/root|/home|/etc|/usr)
      err "检测到的 /data 主机路径过于宽泛：$DETECTED_DATA_DIR。为防止误移动系统目录，拒绝继续。"
      return 1
      ;;
  esac
  export DETECTED_DATA_DIR
  ok "已确认 /data 主机目录：$DETECTED_DATA_DIR"
  echo "数据库文件：$(du -h "$DETECTED_DATA_DIR/db.sqlite3" | awk '{print $1}')"
}

load_config() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    err "尚未配置。请先选择菜单 1「首次配置 / 重新检测」。"
    return 1
  fi
  vw_require_secure_config "$CONFIG_FILE" || return 1
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  # Backward-compatible defaults for configurations created by v1.2.x.
  SYSTEMD_TIME="${SYSTEMD_TIME:-*-*-* 05:20:00}"
  BACKUP_FREQUENCY="${BACKUP_FREQUENCY:-daily}"
  MIN_FREE_MB="${MIN_FREE_MB:-512}"
  GIT_PUSH_RETRIES="${GIT_PUSH_RETRIES:-3}"
  GIT_RETRY_DELAY="${GIT_RETRY_DELAY:-15}"
  NOTIFY_METHOD="${NOTIFY_METHOD:-none}"
  TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
  TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
  NTFY_URL="${NTFY_URL:-}"
  NTFY_TOKEN="${NTFY_TOKEN:-}"
  WEBHOOK_URL="${WEBHOOK_URL:-}"
  NOTIFY_ON_SUCCESS="${NOTIFY_ON_SUCCESS:-true}"
  NOTIFY_ON_FAILURE="${NOTIFY_ON_FAILURE:-true}"
  NOTIFY_RESTORE_ON_SUCCESS="${NOTIFY_RESTORE_ON_SUCCESS:-false}"
  NOTIFY_RESTORE_ON_FAILURE="${NOTIFY_RESTORE_ON_FAILURE:-false}"
  BACKUP_TARGET="${PRIMARY_TARGET:-${BACKUP_TARGET:-github}}"
  SECONDARY_TARGET="${SECONDARY_TARGET:-none}"
  SNAPSHOT_MODE="${SNAPSHOT_MODE:-stop}"
  WEBDAV_RETENTION_DAYS="${WEBDAV_RETENTION_DAYS:-0}"
  WEBDAV_MIN_KEEP="${WEBDAV_MIN_KEEP:-7}"
  ALERT_MAX_BACKUP_AGE_HOURS="${ALERT_MAX_BACKUP_AGE_HOURS:-}"
  ALERT_MAX_DRILL_AGE_DAYS="${ALERT_MAX_DRILL_AGE_DAYS:-90}"
  GITHUB_REPO_WARN_MIB=$(vw_github_warn_mib) || return 1
  UPDATE_REQUIRE_SIGNED="${UPDATE_REQUIRE_SIGNED:-1}"
  CONTAINER_MATCH="${CONTAINER_MATCH:-}"
  GITHUB_REPO="${GITHUB_REPO:-}"
  GITHUB_BRANCH="${GITHUB_BRANCH:-main}"
  GITHUB_SSH_KEY="${GITHUB_SSH_KEY:-/root/.ssh/vw_github_backup}"
}

write_config() {
  local container="$1" data_dir="$2" age_recipient="$3" github_repo="$4" branch="$5" ssh_key="$6" backup_dir="$7" repo_dir="$8" retention="$9" max_mib="${10}" identity_default="${11}"
  local tmp
  tmp=$(mktemp "${CONFIG_FILE}.XXXXXX")
  {
    printf 'CONTAINER=%q\n' "$container"
    printf 'DATA_DIR=%q\n' "$data_dir"
    printf 'AGE_RECIPIENT=%q\n' "$age_recipient"
    printf 'GITHUB_REPO=%q\n' "$github_repo"
    printf 'GITHUB_BRANCH=%q\n' "$branch"
    printf 'GITHUB_SSH_KEY=%q\n' "$ssh_key"
    printf 'BACKUP_DIR=%q\n' "$backup_dir"
    printf 'REPO_DIR=%q\n' "$repo_dir"
    printf 'RETENTION_DAYS=%q\n' "$retention"
    printf 'MAX_FILE_MIB=%q\n' "$max_mib"
    printf 'GITHUB_REPO_WARN_MIB=%q\n' "${GITHUB_REPO_WARN_MIB:-500}"
    printf 'UPDATE_REQUIRE_SIGNED=%q\n' "${UPDATE_REQUIRE_SIGNED:-1}"
    printf 'AGE_IDENTITY_DEFAULT=%q\n' "$identity_default"
    printf 'SYSTEMD_TIME=%q\n' "${SYSTEMD_TIME:-*-*-* 05:20:00}"
    printf 'BACKUP_FREQUENCY=%q\n' "${BACKUP_FREQUENCY:-daily}"
    printf 'MIN_FREE_MB=%q\n' "${MIN_FREE_MB:-512}"
    printf 'GIT_PUSH_RETRIES=%q\n' "${GIT_PUSH_RETRIES:-3}"
    printf 'GIT_RETRY_DELAY=%q\n' "${GIT_RETRY_DELAY:-15}"
    printf 'NOTIFY_METHOD=%q\n' "${NOTIFY_METHOD:-none}"
    printf 'TELEGRAM_BOT_TOKEN=%q\n' "${TELEGRAM_BOT_TOKEN:-}"
    printf 'TELEGRAM_CHAT_ID=%q\n' "${TELEGRAM_CHAT_ID:-}"
    printf 'NTFY_URL=%q\n' "${NTFY_URL:-}"
    printf 'NTFY_TOKEN=%q\n' "${NTFY_TOKEN:-}"
    printf 'WEBHOOK_URL=%q\n' "${WEBHOOK_URL:-}"
    printf 'NOTIFY_ON_SUCCESS=%q\n' "${NOTIFY_ON_SUCCESS:-true}"
    printf 'NOTIFY_ON_FAILURE=%q\n' "${NOTIFY_ON_FAILURE:-true}"
    printf 'NOTIFY_RESTORE_ON_SUCCESS=%q\n' "${NOTIFY_RESTORE_ON_SUCCESS:-false}"
    printf 'NOTIFY_RESTORE_ON_FAILURE=%q\n' "${NOTIFY_RESTORE_ON_FAILURE:-false}"
    printf 'BACKUP_TARGET=%q\n' "${BACKUP_TARGET:-github}"
    local setting
    for setting in PRIMARY_TARGET SECONDARY_TARGET SNAPSHOT_MODE WEBDAV_RETENTION_DAYS WEBDAV_MIN_KEEP ALERT_MAX_BACKUP_AGE_HOURS ALERT_MAX_DRILL_AGE_DAYS CONTAINER_MATCH DOCKER_TIMEOUT_SECONDS SQLITE_TIMEOUT_SECONDS SNAPSHOT_TIMEOUT_SECONDS HEALTH_TIMEOUT_SECONDS; do
      printf '%s=%q\n' "$setting" "${!setting-}"
    done
  } > "$tmp"
  local lock rc=0
  lock=$(vw_config_lock_path) || { rm -f -- "$tmp"; return 1; }
  (
    flock -w 30 9 || { err "等待配置文件写锁超时：$lock"; exit 1; }
    target_tmp=$(mktemp "${CONFIG_FILE}.XXXXXX") || exit 1
    install -o root -g root -m 600 "$tmp" "$target_tmp" || { rm -f -- "$target_tmp"; exit 1; }
    vw_atomic_replace "$target_tmp" "$CONFIG_FILE" || { rm -f -- "$target_tmp"; exit 1; }
  ) 9>"$lock" || rc=$?
  rm -f -- "$tmp"
  return "$rc"
}

wizard_github_configuration() {
  local setup_status
  while true; do
    wizard_read github_repo "GitHub Private 备份仓库 SSH 地址（git@github.com:用户名/仓库名.git）" "$github_repo" || return 1
    [[ "$github_repo" =~ ^git@github\.com:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\.git$ ]] && break
    err "仓库地址格式不正确，请在当前步骤重新输入。"
  done
  while true; do
    wizard_read branch "GitHub 分支名" "$branch" || return 1
    git check-ref-format --branch "$branch" >/dev/null 2>&1 && break
    err "Git 分支名不合法，请在当前步骤重新输入。"
  done
  while true; do
    wizard_read ssh_key "GitHub SSH 私钥路径" "$ssh_key" || return 1
    setup_status=0
    setup_github_ssh "$ssh_key" || setup_status=$?
    ((setup_status != 2)) || return 1
    ((setup_status != 0)) || break
    err "SSH 配置未通过，请在当前步骤重新选择私钥路径。"
  done
  while true; do
    wizard_read repo_dir "GitHub 本地工作目录" "${repo_dir:-/opt/vw-github-repo}" || return 1
    github_worktree_path_allowed "$repo_dir" && break
  done
}

configure_wizard() (
  require_docker || return 1
  mkdir -p -- "$(dirname -- "$BACKUP_LOCK_FILE")" || return 1
  exec 7>"$BACKUP_LOCK_FILE" || return 1
  flock -n 7 || { err "备份、恢复或其他配置操作正在运行，请稍后重试。"; return 1; }
  local webdav_stage_dir="" config_stage_dir="" preserve_staging=false
  trap 'if [[ "$preserve_staging" != true ]]; then [[ -z "$webdav_stage_dir" ]] || find "$webdav_stage_dir" -xdev -depth -delete; [[ -z "$config_stage_dir" ]] || find "$config_stage_dir" -xdev -depth -delete; fi' EXIT
  if [[ -f "$CONFIG_FILE" ]]; then load_config || return 1; fi
  echo "本向导可首次配置或修改已有配置；填错会留在当前步骤，输入 0 取消。"
  while true; do
    wizard_read BACKUP_TARGET "自动备份目标（github / webdav）" "${BACKUP_TARGET:-github}" || return 1
    [[ "$BACKUP_TARGET" == github || "$BACKUP_TARGET" == webdav ]] && break
    err "请选择 github 或 webdav；当前步骤保留。"
  done
  PRIMARY_TARGET="$BACKUP_TARGET"
  if [[ "${SECONDARY_TARGET:-none}" == "$PRIMARY_TARGET" ]]; then SECONDARY_TARGET=none; fi
  install_dependencies "$BACKUP_TARGET" || return 1
  echo
  echo "========== 第 1 步：检测 Vaultwarden 容器 =========="
  while true; do
    list_vaultwarden_containers || return 1
    inspect_data_mount "$DETECTED_CONTAINER" && break
    wizard_confirm "所选容器数据挂载不符合要求，是否重新选择容器？" || return 1
  done

  echo
  echo "========== 第 2 步：配置备份目标 =========="
  local github_repo="${GITHUB_REPO:-}" branch="${GITHUB_BRANCH:-main}" ssh_key="${GITHUB_SSH_KEY:-/root/.ssh/vw_github_backup}" age_recipient identity_default backup_dir repo_dir="${REPO_DIR:-}" retention max_mib
  if [[ "$BACKUP_TARGET" == github ]]; then
    wizard_github_configuration || return 1
  else
    [[ ! -L "$WEBDAV_CONFIG_FILE" ]] || { err "WebDAV 配置不能是符号链接：$WEBDAV_CONFIG_FILE"; return 1; }
    webdav_stage_dir=$(mktemp -d "$(dirname -- "$WEBDAV_CONFIG_FILE")/.vbm-wizard-webdav.XXXXXX") || return 1
    configure_webdav wizard-locked "$webdav_stage_dir/credentials.json" || return 1
  fi

  echo
  echo "========== 第 3 步：配置 age 加密公钥 =========="
  echo "你可以使用以前生成的公钥，或者创建一套新的 age 密钥。若是恢复旧备份/迁移 VPS，必须使用原来的 age 公钥和对应私钥，不能新建替代。"
  wizard_age_configuration || return 1

  echo
  echo "========== 第 4 步：设置本地目录与保留策略 =========="
  local backup_canon protected protected_canonical input_status repair_choice
  while true; do
    wizard_read backup_dir "本地加密备份目录" "${BACKUP_DIR:-/var/backups/vaultwarden}" || return 1
    wizard_path_allowed "$backup_dir" directory || continue
    backup_canon=$(readlink -m -- "$backup_dir") || continue
    input_status=0
    for protected in "$identity_default" "$ssh_key"; do
      [[ -n "$protected" ]] || continue
      protected_canonical=$(readlink -m -- "$protected") || { input_status=1; break; }
      if paths_overlap "$backup_canon" "$protected_canonical"; then err "本地备份目录不能包含密钥文件。"; input_status=1; break; fi
    done
    ((input_status == 0)) || continue
    if [[ "$BACKUP_TARGET" == github ]] && paths_overlap "$backup_canon" "$(readlink -m -- "$repo_dir")"; then
      err "本地备份目录和 Git 工作目录必须相互独立。"; continue
    fi
    mkdir -p -- "$backup_dir" && chmod 700 "$backup_dir" && break
    err "无法创建本地备份目录，请重新输入。"
  done
  while true; do
    wizard_read retention "本地备份文件保留天数" "${RETENTION_DAYS:-30}" || return 1
    [[ "$retention" =~ ^[1-9][0-9]{0,8}$ ]] && break
    err "保留天数必须是正整数，请重新输入。"
  done
  while true; do
    wizard_read max_mib "GitHub 单文件大小上限 MiB" "${MAX_FILE_MIB:-90}" || return 1
    [[ "$max_mib" =~ ^[1-9][0-9]?$ ]] && ((10#$max_mib <= 95)) && break
    err "文件限制必须为 1 到 95 MiB，请重新输入。"
  done

  while true; do
  echo
  echo "========== 配置摘要 =========="
  printf '容器名称：%s\n镜像：%s\n容器状态：%s\n主机数据目录：%s\n备份目标：%s\nage 公钥：%s\n本地备份目录：%s\n保留天数：%s\n' \
    "$DETECTED_CONTAINER" "$DETECTED_IMAGE" "$DETECTED_STATUS" "$DETECTED_DATA_DIR" "$BACKUP_TARGET" "$age_recipient" "$backup_dir" "$retention"
  if [[ "$BACKUP_TARGET" == github ]]; then
    printf 'GitHub 仓库：%s\n分支：%s\nSSH 私钥：%s\nGit 工作目录：%s\n' "$github_repo" "$branch" "$ssh_key" "$repo_dir"
  fi
    wizard_confirm "确认上述配置正确并保存？" || return 1
    if [[ "$BACKUP_TARGET" != github ]]; then break; fi
    input_status=0
    init_or_clone_backup_repo "$github_repo" "$branch" "$repo_dir" "$ssh_key" || input_status=$?
    ((input_status != 0)) || break
    if ((input_status == 2)); then
      [[ "${WIZARD_INPUT_CANCELLED:-false}" != true ]] || return 1
      while true; do
        wizard_read repo_dir "保留原目录，请填写另一个 GitHub 本地工作目录" "$repo_dir" || return 1
        github_worktree_path_allowed "$repo_dir" && break
      done
      continue
    fi
    while true; do
      wizard_read repair_choice "连接未完成：1 修改仓库地址；2 修改分支；3 修改 SSH 路径；4 修改工作目录；5 重试" "5" || return 1
      case "$repair_choice" in
        1)
          while true; do
            wizard_read github_repo "GitHub Private 备份仓库 SSH 地址" "$github_repo" || return 1
            [[ "$github_repo" =~ ^git@github\.com:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\.git$ ]] && break
            err "仓库地址格式不正确。"
          done
          break ;;
        2)
          while true; do
            wizard_read branch "GitHub 分支名" "$branch" || return 1
            git check-ref-format --branch "$branch" >/dev/null 2>&1 && break
            err "Git 分支名不合法。"
          done
          break ;;
        3)
          while true; do
            wizard_read ssh_key "GitHub SSH 私钥路径" "$ssh_key" || return 1
            input_status=0; setup_github_ssh "$ssh_key" || input_status=$?
            ((input_status != 2)) || return 1
            ((input_status != 0)) || break
          done
          break ;;
        4)
          while true; do
            wizard_read repo_dir "GitHub 本地工作目录" "$repo_dir" || return 1
            github_worktree_path_allowed "$repo_dir" && break
          done
          break ;;
        5) break ;;
        *) err "请输入 1 到 5，或 0 取消；当前步骤保留。" ;;
      esac
    done
  done

  if [[ -n "$webdav_stage_dir" ]]; then
    config_stage_dir=$(mktemp -d "$(dirname -- "$CONFIG_FILE")/.vbm-wizard-config.XXXXXX") || return 1
    CONFIG_FILE="$config_stage_dir/backup.conf" write_config "$DETECTED_CONTAINER" "$DETECTED_DATA_DIR" "$age_recipient" "$github_repo" "$branch" "$ssh_key" "$backup_dir" "$repo_dir" "$retention" "$max_mib" "$identity_default" || return 1
    local config_lock commit_status=0
    config_lock=$(vw_config_lock_path) || return 1
    (
      flock -w 30 9 || { err "等待配置文件写锁超时：$config_lock"; exit 1; }
      python3 "$STORAGE_TOOL" --config "$WEBDAV_CONFIG_FILE" commit-wizard-config "$config_stage_dir/backup.conf" "$CONFIG_FILE" "$webdav_stage_dir/credentials.json"
    ) 9>"$config_lock" || commit_status=$?
    if ((commit_status != 0)); then
      if ((commit_status == 5)); then
        preserve_staging=true
        err "配置恢复遇到冲突；已保留排障副本：$config_stage_dir 和 $webdav_stage_dir。请检查后再执行备份。"
      fi
      return 1
    fi
  else
    write_config "$DETECTED_CONTAINER" "$DETECTED_DATA_DIR" "$age_recipient" "$github_repo" "$branch" "$ssh_key" "$backup_dir" "$repo_dir" "$retention" "$max_mib" "$identity_default" || return 1
  fi

  install_helper_scripts || { err "后台脚本安装失败。"; return 1; }
  configure_backup_signing "$ssh_key" || return 1
  ok "配置已保存至 $CONFIG_FILE（权限 600），后台脚本已安装。"
  echo
  if [[ -f "$identity_default" ]]; then
    warn "age 私钥目前仍保存在本机：$identity_default。备份和定时任务只需要 age 公钥。"
    echo "请确认离线副本至少两份且已验证可读；确认后建议从 VPS 删除这份私钥。"
    echo "将来恢复时，再把离线私钥临时复制到服务器，并在菜单 [08] 中填写路径。"
  fi
  warn "请先用【立即执行备份】完成备份测试，再用【安装 / 修改自动备份】安装定时任务。当前定时目标为 $BACKUP_TARGET。"
  pause
)

configure_backup_signing() {
  local deploy_key="$1"
  if python3 "$STORAGE_TOOL" check-signing --deploy-key "$deploy_key" >/dev/null 2>&1; then
    ok "备份签名已配置。"
  elif [[ ! -e "$BACKUP_SIGNING_DIR" && ! -L "$BACKUP_SIGNING_DIR" ]] &&
      confirm_yes "是否初始化独立的备份签名密钥？"; then
    python3 "$STORAGE_TOOL" init-signing || return 1
    ok "签名密钥已生成。请离线保存 $BACKUP_SIGNING_DIR/allowed_signers。"
  else
    warn "备份签名尚未就绪。请检查 $BACKUP_SIGNING_DIR 中的密钥与权限。"
  fi
}

accept_backup_signature() {
  local file="$1" response signature_status=0 candidate fingerprint
  ALLOW_UNSIGNED=0
  VW_TRUSTED_SIGNER=''
  python3 "$STORAGE_TOOL" verify-signature "$file" || signature_status=$?
  case "$signature_status" in
    0) return 0 ;;
    3)
      warn "此备份没有签名。只有确认来源可信的旧备份才能继续。"
      while true; do
        response=$(read_default "输入 UNSIGNED 继续（0 返回）" "") || return 2
        case "$response" in
          UNSIGNED)
            # shellcheck disable=SC2034 # read by restore/verification modules
            ALLOW_UNSIGNED=1; return 0 ;;
          0|00|q|Q) return 2 ;;
          *) err "输入不匹配，请输入 UNSIGNED 确认，或输入 0 返回。" ;;
        esac
      done
      ;;
    4)
      while true; do
        read_validated candidate "输入备份签名公钥（OpenSSH 公钥行或 vbm-backup allowed_signers 行；0 返回）" "" input_signer_entry_allowed "公钥无效，请核对后重新输入。" || return 2
        fingerprint=$(printf '%s\n' "$candidate" | python3 "$STORAGE_TOOL" verify-signature-candidate "$file") || {
          err "该公钥没有验证通过所选备份，未保存。请重新输入可信公钥，或输入 0 返回。"
          continue
        }
        printf '候选签名者 SHA256 指纹：%s\n' "$fingerprint"
        warn "请通过旧 VPS、离线记录或其他可信渠道核对该指纹。确认后会将公钥追加到 allowed_signers，供后续验签使用。"
        read_choice response "确认该公钥来源可信并加入 allowed_signers？yes/no" "no" yes no || return 2
        if [[ "$response" == yes ]]; then
          if ! printf '%s\n' "$candidate" | python3 "$STORAGE_TOOL" --signing-dir "${BACKUP_SIGNING_DIR:-/etc/vaultwarden-backup-signing}" trust-signature-candidate "$file" >/dev/null; then
            err "公钥验签通过但写入 allowed_signers 失败；本次操作停止，未使用该公钥继续。"
            return 1
          fi
          # shellcheck disable=SC2034 # read by restore/verification modules
          VW_TRUSTED_SIGNER="$candidate"
          ok "公钥已验证并加入 allowed_signers。"
          return 0
        fi
        warn "未确认信任；该公钥未保存。请重新提供正确的公钥，或输入 0 返回。"
      done
      ;;
    *) return 1 ;;
  esac
}

input_signer_entry_allowed() {
  [[ -n "$1" && "$1" != *$'\n'* && "$1" != *$'\r'* && "${#1}" -le 8192 ]]
}

show_backup_locations() {
  local identity="${AGE_IDENTITY_DEFAULT:-/root/vw-age-identity.txt}"
  local age_state="本机未找到，可从离线介质提供" ssh_state="本机未找到" webdav_location
  local signing_key_state="本机未找到" signing_public_state="本机未找到" signers_state="本机未找到"
  local github_location="未配置" git_worktree="${REPO_DIR:-未配置}"
  if [[ -f "$identity" ]]; then age_state="存在"; fi
  if [[ -f "$GITHUB_SSH_KEY" ]]; then ssh_state="存在"; fi
  if [[ -f "$BACKUP_SIGNING_DIR/backup" && ! -L "$BACKUP_SIGNING_DIR/backup" ]]; then signing_key_state="存在"; fi
  if [[ -f "$BACKUP_SIGNING_DIR/backup.pub" && ! -L "$BACKUP_SIGNING_DIR/backup.pub" ]]; then signing_public_state="存在"; fi
  if [[ -f "$BACKUP_SIGNING_DIR/allowed_signers" && ! -L "$BACKUP_SIGNING_DIR/allowed_signers" ]]; then signers_state="存在"; fi
  if [[ "$GITHUB_REPO" =~ ^git@github\.com:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\.git$ ]]; then
    github_location="$GITHUB_REPO（分支：$GITHUB_BRANCH）"
    git_worktree="${REPO_DIR:-/opt/vw-github-repo}"
  elif [[ -n "$GITHUB_REPO" ]]; then
    github_location="已配置，请在配置文件中查看仓库地址"
  fi
  if [[ ! -e "$WEBDAV_CONFIG_FILE" && ! -L "$WEBDAV_CONFIG_FILE" ]]; then
    webdav_location="未配置，请使用【配置 WebDAV 连接】"
  elif ! webdav_location=$(python3 "$STORAGE_TOOL" --config "$WEBDAV_CONFIG_FILE" location 2>/dev/null); then
    webdav_location="无法读取，请检查【配置 WebDAV 连接】中的设置"
  fi

  echo "========== 备份与密钥路径 =========="
  printf '本地加密备份目录：%s\n' "$BACKUP_DIR"
  printf 'GitHub 备份仓库：%s\nGitHub 本地工作目录：%s\n' "$github_location" "$git_worktree"
  printf 'WebDAV 备份目录：%s\n' "$webdav_location"
  printf 'age 恢复私钥默认路径：%s（%s）\n' "$identity" "$age_state"
  printf 'age 加密公钥配置位置：%s 中的 AGE_RECIPIENT\n' "$CONFIG_FILE"
  printf '备份签名私钥路径：%s/backup（%s）\n' "$BACKUP_SIGNING_DIR" "$signing_key_state"
  printf '备份签名公钥路径：%s/backup.pub（%s）\n' "$BACKUP_SIGNING_DIR" "$signing_public_state"
  printf '可信备份签名者名单：%s/allowed_signers（%s）\n' "$BACKUP_SIGNING_DIR" "$signers_state"
  printf 'GitHub SSH 私钥路径：%s（%s）\n' "$GITHUB_SSH_KEY" "$ssh_state"
  printf '备份配置文件：%s\nWebDAV 凭据文件：%s\n\n' "$CONFIG_FILE" "$WEBDAV_CONFIG_FILE"
}

check_configuration() {
  load_config || return 1
  show_backup_locations
  configure_backup_signing "$GITHUB_SSH_KEY" || return 1
  require_docker || return 1
  echo "========== 配置检查 =========="
  printf '配置中记录的容器：%s\n配置中记录的数据目录：%s\n' "$CONTAINER" "$DATA_DIR"
  if ! vw_find_target "$CONTAINER" "$DATA_DIR" true; then
    err "无法自动确认唯一的运行中 Vaultwarden 容器。请运行菜单 1 重新选择。"
    return 1
  fi
  if [[ "$CONTAINER" != "$VW_DETECTED_CONTAINER" || "$(readlink -f "$DATA_DIR")" != "$VW_DETECTED_DATA_DIR" ]]; then
    warn "检测到容器可能已被重建（1Panel 更新或 docker compose up 等），正在更新记录。"
    CONTAINER="$VW_DETECTED_CONTAINER"
    DATA_DIR="$VW_DETECTED_DATA_DIR"
    # shellcheck disable=SC2153 # AGE_RECIPIENT 等变量由 load_config 从配置文件载入
    write_config "$CONTAINER" "$DATA_DIR" "$AGE_RECIPIENT" "$GITHUB_REPO" "$GITHUB_BRANCH" "$GITHUB_SSH_KEY" "$BACKUP_DIR" "${REPO_DIR:-}" "$RETENTION_DAYS" "$MAX_FILE_MIB" "${AGE_IDENTITY_DEFAULT:-/root/vw-age-identity.txt}" || return 1
  fi
  printf '当前容器：%s\n镜像：%s\n状态：%s\n/data 主机目录：%s\n' \
    "$VW_DETECTED_CONTAINER" "$VW_DETECTED_IMAGE" "$VW_DETECTED_STATUS" "$VW_DETECTED_DATA_DIR"
  [[ -s "$DATA_DIR/db.sqlite3" ]] || { err "db.sqlite3 不存在或大小为 0。"; return 1; }
  [[ "$AGE_RECIPIENT" == age1* ]] || { err "age 公钥格式错误。"; return 1; }
  if [[ "$BACKUP_TARGET" == github || "$BACKUP_TARGET" == both ]]; then
    [[ -f "$GITHUB_SSH_KEY" ]] || { err "SSH 私钥不存在：$GITHUB_SSH_KEY"; return 1; }
  fi
  case "${SECONDARY_TARGET:-none}" in
    none) ;;
    github)
      [[ -n "$GITHUB_REPO" && -f "$GITHUB_SSH_KEY" && -d "${REPO_DIR:-}/.git" ]] ||
        { err "次目标 GitHub 配置不完整：需要仓库、SSH 私钥和 Git 工作目录。"; return 1; }
      ;;
    webdav)
      [[ -f "$WEBDAV_CONFIG_FILE" ]] || { err "次目标 WebDAV 尚未配置，请先运行【配置 WebDAV 连接】。"; return 1; }
      ;;
    *) err "SECONDARY_TARGET 配置无效：$SECONDARY_TARGET"; return 1 ;;
  esac
  printf '数据库大小：%s\n' "$(du -h "$DATA_DIR/db.sqlite3" | awk '{print $1}')"
  printf '整个 /data 大小：%s\n' "$(du -sh "$DATA_DIR" | awk '{print $1}')"
  printf '数据目录剩余磁盘：%s\n' "$(df -h "$DATA_DIR" | awk 'NR==2 {print $4}')"
  ok "本地数据路径及容器检查通过。"
  if [[ "$BACKUP_TARGET" == github || "$BACKUP_TARGET" == both || "${SECONDARY_TARGET:-none}" == github ]]; then
    echo "========== GitHub 容量 =========="
    show_github_capacity
  fi
  if [[ "${SNAPSHOT_MODE:-stop}" == online ]]; then
    warn "当前为 online 快照模式：只保证数据库一致，附件/Send 为尽力而为；生产环境推荐 stop 模式（【配置备份策略】）。"
  fi
  if [[ "$BACKUP_TARGET" == webdav || "$BACKUP_TARGET" == both ]]; then
    python3 "$STORAGE_TOOL" list > /dev/null || return 1
    ok "WebDAV 目录读取连接正常。"
    if [[ "$BACKUP_TARGET" == webdav ]]; then pause; return 0; fi
  fi
  make_ssh_command "$GITHUB_SSH_KEY"
  if git ls-remote "$GITHUB_REPO" HEAD >/dev/null; then ok "GitHub SSH 仓库读取连接正常。"; else err "GitHub 仓库连接失败，请检查 Deploy Key 与仓库地址。"; return 1; fi
  pause
}
