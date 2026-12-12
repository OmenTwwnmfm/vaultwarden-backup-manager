#!/usr/bin/env bash
# shellcheck shell=bash
# Backup: manual backup run/menu and backup history management.
# Sourced by vw-manager.sh through vbm_source_trusted; relies on its globals and helpers.

run_backup_now() {
  local target="${1:-}"
  load_config || return 1
  target="${target:-$BACKUP_TARGET}"
  validate_backup_target "$target" || return 1
  # Interactive/manual backup should execute the worker from the currently
  # checked-out project, not a possibly stale copy installed by an older menu
  # release. systemd continues to use /usr/local/sbin/vw-backup.sh, which is
  # synchronized by menu 07 / the startup updater.
  local worker="$BACKUP_SCRIPT" common_lib="$COMMON_LIB" manifest_tool="/usr/local/libexec/vw-manifest.py"
  [[ -f "$SCRIPT_DIR/vw-backup.sh" ]] && worker="$SCRIPT_DIR/vw-backup.sh"
  [[ -f "$SCRIPT_DIR/vw-common.sh" ]] && common_lib="$SCRIPT_DIR/vw-common.sh"
  [[ -f "$SCRIPT_DIR/vw-manifest.py" ]] && manifest_tool="$SCRIPT_DIR/vw-manifest.py"
  [[ -f "$worker" ]] || { err "找不到备份脚本：$worker。请先运行【同步已安装后台脚本】。"; return 1; }
  echo "将检测容器、停止服务、完整备份并加密、启动服务并上传到 $target。"
  echo "上次记录容器：$CONTAINER"
  echo "上次记录数据目录：$DATA_DIR"
  echo "本次手动备份脚本：$worker"
  echo "性能记录文件：/var/lib/vaultwarden-backup/performance.tsv"
  echo "如果容器被重建过（例如 1Panel 更新或 docker compose up），后台脚本会优先按原数据目录重新匹配，并将新容器名写回配置。"
  if ! confirm_yes_upper "此操作会使 Vaultwarden 短暂不可用。确认立即备份？"; then warn "已取消。"; return 0; fi
  local rc=0
  if VW_COMMON_LIB="$common_lib" VW_MANIFEST_TOOL="$manifest_tool" VW_PERF_FILE="/var/lib/vaultwarden-backup/performance.tsv" bash "$worker" "$target"; then rc=0; else rc=$?; fi
  if ((rc == 0)); then
    ok "备份脚本执行完成。"
  elif ((rc == 75)); then
    warn "备份因另一个操作占用锁而跳过；请等待当前操作结束后重试。"
  else
    err "备份执行失败，先查看日志：$LOG_FILE"
  fi
  pause
  return "$rc"
}

manual_backup_menu() {
  load_config || return 1
  local target
  read_choice target "立即备份目标（github / webdav / both 双目标；0 返回）" "${BACKUP_TARGET:-github}" github webdav both || return 0
  run_backup_now "$target"
}

print_history_actions() {
  echo "操作：1 永久保留；2 取消永久保留；3 删除备份组；0 返回。"
}

read_history_action() {
  read_choice "$1" "请选择操作（0 返回）" "0" 1 2 3
}

read_history_index() {
  read_validated "$1" "输入备份编号（0 返回）" "0" input_decimal_range "编号无效，请重新输入。" 1 "$2"
}

confirm_history_action() {
  local action="$1" name="$2" prompt
  case "$action" in
    1) prompt="确认将 $name 标记为永久保留？自动过期清理会跳过此备份。" ;;
    2) prompt="确认取消 $name 的永久保留？超过 RETENTION_DAYS 后可能被自动清理。" ;;
    3) prompt="确认删除备份组 $name？" ;;
    *) return 1 ;;
  esac
  confirm_yes_upper "$prompt" && return 0
  warn "已取消。"
  return 1
}

print_history_entry() {
  local size
  if [[ "$5" == "?" || ! "$5" =~ ^[0-9]+$ ]]; then
    size="大小未知"
  else
    size=$(vw_format_bytes "$5")
  fi
  printf '  %2d) %s | %s | %s | %s\n' "$1" "$2" "$3" "$4" "$size"
}

validate_backup_target() {
  local target="$1" webdav_check=list
  [[ "$target" == github || "$target" == webdav || "$target" == both ]] || { err "备份目标无效：$target"; return 1; }
  if [[ "$target" == github || "$target" == both ]]; then
    [[ -n "${GITHUB_REPO:-}" && -f "${GITHUB_SSH_KEY:-}" && -d "${REPO_DIR:-}/.git" ]] || {
      err "GitHub 仓库、SSH 私钥或本地工作目录未配置；请先运行 [01]。"
      return 1
    }
  fi
  if [[ "$target" == webdav || "$target" == both ]]; then
    [[ "$target" != both ]] || webdav_check=location
    python3 "$STORAGE_TOOL" "$webdav_check" >/dev/null || { err "WebDAV 配置或连接检查失败，请先运行【配置 WebDAV 连接】。"; return 1; }
  fi
}

manage_backup_history() {
  load_config || return 1
  local source
  read_choice source "历史备份来源（1 GitHub / 2 本地 / 3 WebDAV；0 返回）" "1" 1 2 3 || return 0
  case "$source" in
    1)
      [[ -n "$GITHUB_REPO" ]] || { err "尚未配置 GitHub。"; return 1; }
      manage_history
      ;;
    2) manage_local_backups ;;
    3) (
      local listing SELECTED_NAME choice bytes protection state remote_action index _unused_count _unused_kind
      local -a rows=()
      mkdir -p "$(dirname -- "$BACKUP_LOCK_FILE")" || return 1
      exec 8>"$BACKUP_LOCK_FILE" || return 1
      flock -n 8 || { err "另一个备份、恢复或清理操作正在运行。"; return 1; }
      listing=$(python3 "$STORAGE_TOOL" list-details) || return 1
      [[ -n "$listing" ]] || { info "WebDAV vbm 目录中没有备份。"; pause; return 0; }
      mapfile -t rows <<< "$listing"
      echo "WebDAV vbm 目录中的备份："
      for index in "${!rows[@]}"; do
        IFS=$'\t' read -r SELECTED_NAME bytes _unused_count _unused_kind protection state <<< "${rows[$index]}"
        print_history_entry "$((index + 1))" "$SELECTED_NAME" "$protection" "$state" "$bytes"
      done
      print_history_actions
      read_history_action remote_action || return 0
      while :; do
        read_history_index choice "${#rows[@]}" || return 0
        IFS=$'\t' read -r SELECTED_NAME bytes _unused_count _unused_kind protection state <<< "${rows[$((10#$choice - 1))]}"
        [[ "$remote_action" != 3 || "$protection" != 已保护 ]] && break
        err "该备份组已标记为永久保留，请先取消保护，或选择其他备份。"
      done
      if [[ "$remote_action" == 3 ]]; then
        echo "将从 WebDAV vbm 目录删除备份组 $SELECTED_NAME 及其配套文件。"
      fi
      confirm_history_action "$remote_action" "$SELECTED_NAME" || return 0
      if [[ "$remote_action" == 3 ]]; then
        python3 "$STORAGE_TOOL" remote-delete "$SELECTED_NAME" || return 1
      else
        python3 "$STORAGE_TOOL" remote-keep "$SELECTED_NAME" "$([[ "$remote_action" == 1 ]] && echo protect || echo unprotect)" || return 1
      fi
      exec 8>&-
      ok "历史备份组操作已完成。"
      pause
      ) ;;
    *) err "来源无效。"; return 1 ;;
  esac
}

manage_local_backups() (
  load_config || return 1
  local temp_root="" listing choice index name bytes protection state _unused_count _unused_kind
  trap '[[ -z "$temp_root" ]] || rm -rf -- "$temp_root"' EXIT
  mkdir -p "$(dirname -- "$BACKUP_LOCK_FILE")"
  exec 8>"$BACKUP_LOCK_FILE"
  flock -n 8 || { err "另一个备份、恢复或清理操作正在运行。"; return 1; }
  [[ -d "$BACKUP_DIR" ]] || { err "本地备份目录不存在：$BACKUP_DIR"; return 1; }
  temp_root=$(mktemp -d /var/tmp/vw-local-list.XXXXXX)
  listing="$temp_root/inventory.tsv"
  python3 "$STORAGE_TOOL" local-list "$BACKUP_DIR" > "$listing" || return 1
  local -a rows=()
  mapfile -t rows < "$listing"
  echo "本地备份目录 $BACKUP_DIR"
  ((${#rows[@]} > 0)) || { info "目录中没有可识别的备份文件。"; pause; return 0; }
  for index in "${!rows[@]}"; do
    IFS=$'\t' read -r name bytes _unused_count _unused_kind protection state <<< "${rows[$index]}"
    print_history_entry "$((index + 1))" "$name" "$protection" "$state" "$bytes"
  done
  print_history_actions
  local action
  read_history_action action || return 0
  while :; do
    read_history_index choice "${#rows[@]}" || return 0
    IFS=$'\t' read -r name bytes _unused_count _unused_kind protection state <<< "${rows[$((10#$choice - 1))]}"
    [[ "$action" != 3 || "$protection" != 已保护 ]] && break
    err "该备份组已标记为永久保留，请先取消保护，或选择其他备份。"
  done
  case "$action" in
    1|2)
      confirm_history_action "$action" "$name" || return 0
      python3 "$STORAGE_TOOL" local-keep "$BACKUP_DIR" "$name" "$([[ "$action" == 1 ]] && echo protect || echo unprotect)" || return 1
      ok "历史备份组操作已完成。"
      pause
      return 0
      ;;
  esac
  warn "将删除本地备份 $name，共 $(vw_format_bytes "$bytes")。"
  confirm_history_action "$action" "$name" || return 0
  python3 "$STORAGE_TOOL" local-delete "$BACKUP_DIR" "$name" --data-dir "$DATA_DIR" --repo-dir "${REPO_DIR:-}" || return 1
  ok "历史备份组操作已完成。"
  pause
)

configure_webdav() (
  if [[ "${1:-}" != wizard-locked ]]; then
    mkdir -p "$(dirname -- "$BACKUP_LOCK_FILE")" || return 1
    exec 8>"$BACKUP_LOCK_FILE" || return 1
    flock -n 8 || { err "另一个备份、恢复或清理操作正在运行。"; return 1; }
  fi
  configure_webdav_credentials "${2:-$WEBDAV_CONFIG_FILE}"
)

webdav_username_valid() {
  [[ -n "$1" && "$1" != *:* && "$1" != *$'\r'* ]]
}

configure_webdav_credentials() {
  local destination="${1:-$WEBDAV_CONFIG_FILE}" url="" username="" webdav_secret="" action="retry" edit_fields=true
  echo "请输入已创建的 WebDAV 专用备份目录完整 HTTPS 地址。"
  while :; do
    if [[ "$edit_fields" == true ]]; then
      read_validated url "WebDAV 目录 URL（0 返回）" "$url" vw_notify_url_allowed "请输入有效的 HTTPS 地址（仅本机回环允许 HTTP）。" || return 2
      read_validated username "WebDAV 用户名（0 返回）" "$username" webdav_username_valid "用户名不能为空，不能包含冒号或回车。" || return 2
    fi
    while :; do
      vw_perf_user_wait_begin
      if read -r -s -p "WebDAV 密码或应用密码（隐藏输入；0 返回）: " webdav_secret; then
        vw_perf_user_wait_end
      else
        vw_perf_user_wait_end
        echo
        return 2
      fi
      echo
      case "$webdav_secret" in 0|00|q|Q) return 2 ;; esac
      [[ -n "$webdav_secret" && "$webdav_secret" != *$'\r'* ]] && break
      err "密码不能为空，不能包含回车，请在此重新输入。"
    done
    if printf '%s\0%s\0%s\0' "$url" "$username" "$webdav_secret" | python3 "$STORAGE_TOOL" --config "$destination" configure; then
      unset webdav_secret
      if [[ "$destination" == "$WEBDAV_CONFIG_FILE" ]]; then
        ok "WebDAV 凭据已保存至 $WEBDAV_CONFIG_FILE，权限为 600。"
      else
        ok "WebDAV 连接验证通过；凭据已安全暂存，最终确认后才会替换当前配置。"
      fi
      return 0
    fi
    unset webdav_secret
    err "WebDAV 配置未通过，请检查地址和凭据后重试。"
    read_choice action "1 仅重输密码 / 2 修改地址和用户名 / 0 返回" "1" 1 2 || return 2
    edit_fields=false
    [[ "$action" != 2 ]] || edit_fields=true
  done
}

upload_local_webdav() (
  load_config || return 1
  local temp_root=""
  trap '[[ -z "$temp_root" ]] || rm -rf -- "$temp_root"' EXIT
  mkdir -p /run/lock
  exec 8>"/run/lock/vaultwarden-backup.lock"
  flock -n 8 || { err "另一个备份、恢复或清理操作正在运行。"; return 1; }
  temp_root=$(mktemp -d /var/tmp/vw-webdav-upload.XXXXXX)
  select_source_archive local-fixed "$temp_root" || return 1
  confirm_yes "确认将 $(basename "$SELECTED_ARCHIVE") 上传到 WebDAV？" || return 0
  python3 "$STORAGE_TOOL" upload "$SELECTED_ARCHIVE" || return 1
  pause
)

manage_history() (
  set -Eeuo pipefail
  load_config || return 1
  local temp repo_tmp choice action file bytes protection state local_archive _unused_count _unused_kind
  local -a rows=()
  mkdir -p "$(dirname -- "$BACKUP_LOCK_FILE")" || return 1
  exec 8>"$BACKUP_LOCK_FILE" || return 1
  if ! flock -n 8; then err "另一个备份、恢复或清理操作正在运行。"; return 1; fi
  temp=$(mktemp -d /var/tmp/vw-history.XXXXXX); chmod 700 "$temp"
  trap 'rm -rf -- "$temp"' EXIT
  repo_tmp="$temp/repo"
  make_ssh_command "$GITHUB_SSH_KEY"
  echo "正在读取 GitHub 当前分支的备份文件..."
  vw_timeout 300 git clone --quiet --depth 1 --single-branch --branch "$GITHUB_BRANCH" "$GITHUB_REPO" "$repo_tmp" || { err "克隆备份仓库失败。"; return 1; }
  git -C "$repo_tmp" config user.name "Vaultwarden Backup Manager"
  git -C "$repo_tmp" config user.email "vaultwarden-backup@localhost"
  python3 "$STORAGE_TOOL" local-list "$repo_tmp" > "$temp/inventory.tsv" || return 1
  mapfile -t rows < "$temp/inventory.tsv"
  ((${#rows[@]} > 0)) || { warn "仓库当前分支没有发现加密数据备份。"; pause; return 0; }
  echo "GitHub 当前分支中的数据备份："
  local index
  for index in "${!rows[@]}"; do
    IFS=$'\t' read -r file bytes _unused_count _unused_kind protection state <<< "${rows[$index]}"
    print_history_entry "$((index + 1))" "$file" "$protection" "$state" "$bytes"
  done
  print_history_actions
  read_history_action action || return 0
  while :; do
    read_history_index choice "${#rows[@]}" || return 0
    IFS=$'\t' read -r file bytes _unused_count _unused_kind protection state <<< "${rows[$((10#$choice-1))]}"
    if [[ "$action" == 3 && "$protection" == 已保护 ]]; then
      err "该备份组已标记为永久保留，请先取消保护，或选择其他备份。"
      continue
    fi
    break
  done
  case "$action" in
    1)
      confirm_history_action "$action" "$file" || return 0
      python3 "$STORAGE_TOOL" local-keep "$repo_tmp" "$file" protect || return 1
      ;;
    2)
      confirm_history_action "$action" "$file" || return 0
      python3 "$STORAGE_TOOL" local-keep "$repo_tmp" "$file" unprotect || return 1
      ;;
    3)
      echo "将从 GitHub 当前分支删除备份组 $file 及其配套文件。"
      echo "注意：Git 历史提交中的旧对象仍可能保留这些数据。"
      confirm_history_action "$action" "$file" || return 0
      python3 "$STORAGE_TOOL" local-delete "$repo_tmp" "$file" --data-dir '' --repo-dir '' || return 1
      ;;
  esac
  vw_timeout 300 git -C "$repo_tmp" add -A || return 1
  if vw_timeout 300 git -C "$repo_tmp" diff --cached --quiet; then
    info "没有文件变化，无需提交。"; pause; return 0
  fi
  vw_timeout 300 git -C "$repo_tmp" commit -m "Manage backup retention: ${file}" || return 1
  vw_timeout 300 git -C "$repo_tmp" push origin "$GITHUB_BRANCH" || { err "GitHub 推送失败，本地副本未改动。"; return 1; }
  if [[ "$action" != 3 && -d "$BACKUP_DIR" ]]; then
    local_archive=$(python3 "$STORAGE_TOOL" local-path "$BACKUP_DIR" "$file") || return 1
    if [[ -f "$local_archive" ]]; then
      python3 "$STORAGE_TOOL" local-keep "$BACKUP_DIR" "$file" "$([[ "$action" == 1 ]] && echo protect || echo unprotect)" || return 1
      info "GitHub 保留状态已同步到本地备份副本。"
    else
      info "本地未发现对应备份副本，未同步保护标记。"
    fi
  fi
  ok "历史备份组操作已完成。"
  pause
)
