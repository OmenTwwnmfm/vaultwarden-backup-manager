#!/usr/bin/env bash

release_version_allowed() {
  local current="$1" candidate="$2"
  [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$candidate" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [[ "$(printf '%s\n' "$current" "$candidate" | sort -Vr | sed -n '1p')" == "$candidate" ]]
}

project_update_signature_policy() {
  local config="${CONFIG_FILE:-/etc/vaultwarden-backup.conf}"
  local UPDATE_REQUIRE_SIGNED=1
  if [[ -e "$config" || -L "$config" ]]; then
    vw_require_secure_config "$config" || return 1
    # shellcheck source=/dev/null
    source "$config" || return 1
  fi
  case "$UPDATE_REQUIRE_SIGNED" in
    0|1) printf '%s' "$UPDATE_REQUIRE_SIGNED" ;;
    *) warn "UPDATE_REQUIRE_SIGNED 必须为 0 或 1，更新停止。"; return 1 ;;
  esac
}

require_project_signers() {
  local signers="$1" directory
  directory=$(dirname -- "$signers") || return 1
  if [[ ! -f "$signers" || -L "$signers" || -L "$directory" ]] ||
     [[ "$(readlink -f -- "$signers")" != "$signers" ]] ||
     [[ "$(stat -c '%u:%a:%h' -- "$signers")" != 0:600:1 ]] ||
     [[ "$(stat -c '%u:%a' -- "$directory")" != 0:700 ]]; then
    warn "源码签名信任文件缺失或权限不安全：$signers；须由维护者手动核对公钥后安装，文件 root:600、目录 root:700。"
    return 1
  fi
}

verify_project_object_signature() {
  local project_root="$1" object="$2" kind="$3" signers="$4" content result
  content=$(git -C "$project_root" cat-file "$kind" "$object") || return 1
  if [[ "$kind" == commit ]]; then
    content=$(sed '/^$/q' <<< "$content")
    if ! grep -q '^gpgsig -----BEGIN SSH SIGNATURE-----$' <<< "$content"; then
      warn "拒绝更新：目标提交无 SSH 签名（$object）。"
      return 1
    fi
  elif ! grep -q '^-----BEGIN SSH SIGNATURE-----$' <<< "$content"; then
    warn "拒绝更新：发布标签无 SSH 签名（$object）。"
    return 1
  fi
  if result=$(LC_ALL=C git -C "$project_root" -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$signers" "verify-$kind" "$object" 2>&1); then
    return 0
  fi
  if grep -Fq 'Good "git" signature' <<< "$result"; then
    warn "拒绝更新：签名者不在源码信任名单中，或信任名单已撤销该签名者（$object）。"
  else
    warn "拒绝更新：源码签名损坏或验签失败（$object），请核对公钥指纹和信任文件。"
  fi
  return 1
}

verify_project_update() {
  local project_root="$1" target_commit="$2"
  local signers="${3:-/etc/vaultwarden-backup/allowed_signers}"
  local unsigned_base="${4:-d0b98d3794413a047626812444101363ef0040fa}" tag tags tag_object
  require_project_signers "$signers" || return 1
  if [[ "$target_commit" == "$unsigned_base" ]] || ! git -C "$project_root" merge-base --is-ancestor "$unsigned_base" "$target_commit"; then
    warn "拒绝更新：目标提交不在 v1.7.3 之后的签名更新历史中。"
    return 1
  fi
  verify_project_object_signature "$project_root" "$target_commit" commit "$signers" || return 1
  tags=$(git -C "$project_root" tag --points-at "$target_commit") || return 1
  while IFS= read -r tag; do
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    tag_object=$(git -C "$project_root" rev-parse "refs/tags/$tag") || return 1
    if [[ "$(git -C "$project_root" cat-file -t "$tag_object")" != tag ]]; then
      warn "拒绝更新：发布标签无签名（$tag）。"
      return 1
    fi
    verify_project_object_signature "$project_root" "$tag_object" tag "$signers" || return 1
  done <<< "$tags"
}

check_for_project_updates() {
  [[ "${VBM_SKIP_UPDATE_CHECK:-0}" == 1 ]] && return 0
  local project_root="${VBM_PROJECT_ROOT:-$(readlink -f -- "$SCRIPT_DIR/..")}"
  local target_commit remote_version current_commit working_tree answer require_signed
  [[ -d "$project_root/.git" ]] || return 0
  command -v git >/dev/null 2>&1 || return 0
  working_tree=$(git -C "$project_root" status --porcelain) || return 1
  if [[ -n "$working_tree" ]]; then
    warn "项目有本地修改，跳过更新。"
    return 0
  fi
  require_signed=$(project_update_signature_policy) || return 1
  timeout 20s git -C "$project_root" fetch --tags origin refs/heads/main || return 1
  target_commit=$(git -C "$project_root" rev-parse FETCH_HEAD) || return 1
  current_commit=$(git -C "$project_root" rev-parse HEAD) || return 1
  [[ "$current_commit" != "$target_commit" ]] || { ok "源码已与远端 main 同步。"; return 0; }
  remote_version=$(git -C "$project_root" show "$target_commit:scripts/vw-manager.sh" | sed -n 's/^VERSION="\([^"]*\)"$/\1/p') || return 1
  if ! release_version_allowed "$VERSION" "$remote_version"; then
    warn "目标版本无效或低于当前版本，更新停止。"
    return 1
  fi
  git -C "$project_root" merge-base --is-ancestor "$current_commit" "$target_commit" || { warn "更新需要快进，当前提交不在目标版本历史中。"; return 1; }
  if [[ "$require_signed" == 1 ]]; then
    verify_project_update "$project_root" "$target_commit" || return 1
  else
    warn "警告：UPDATE_REQUIRE_SIGNED=0，源码更新验签已关闭；仅用于临时排错，请恢复为 1。"
  fi
  printf '当前 v%s，远端 main 版本 v%s\n' "$VERSION" "$remote_version"
  git -C "$project_root" show "$target_commit:CHANGELOG.md" | sed -n '1,16p' || return 1
  while true; do
    read -r -p "输入 yes 更新并同步脚本（no 或 0 返回）: " answer || return 0
    case "${answer,,}" in
      yes) break ;;
      no|n|0|00|q) return 0 ;;
      *) err "请输入 yes 确认更新，或输入 no / 0 返回；当前步骤保留。" ;;
    esac
  done
  working_tree=$(git -C "$project_root" status --porcelain) || return 1
  if [[ -n "$working_tree" || "$(git -C "$project_root" rev-parse HEAD)" != "$current_commit" ]]; then
    warn "确认期间源码状态已变化，更新停止，请重新检查。"
    return 1
  fi
  if [[ "$require_signed" == 1 ]]; then
    verify_project_update "$project_root" "$target_commit" || return 1
  fi
  git -C "$project_root" merge --ff-only "$target_commit" || return 1
  install_helper_scripts || warn "请使用【同步已安装后台脚本】重试。"
  exec env VBM_SKIP_UPDATE_CHECK=1 VBM_PROJECT_ROOT="$project_root" bash "$project_root/run.sh"
}

show_operational_status() {
  local state_dir time_label key
  state_dir=$(dirname -- "$BACKUP_RESULT_FILE")
  printf '主目标：%s\n次目标：%s\n' "${BACKUP_TARGET:-未配置}" "${SECONDARY_TARGET:-none}"
  for key in local-snapshot verified-github verified-webdav decrypt-verified drill-verified; do
    case "$key" in
      local-snapshot) time_label="最近本地快照" ;;
      verified-github) time_label="最近 GitHub 核验" ;;
      verified-webdav) time_label="最近 WebDAV 核验" ;;
      decrypt-verified) time_label="最近解密验证" ;;
      drill-verified) time_label="最近隔离演练" ;;
    esac
    printf '%s：%s\n' "$time_label" "$(date -r "$state_dir/$key" '+%F %T %Z' 2>/dev/null || printf '未记录')"
  done
  if [[ -d "$state_dir/pending" ]]; then
    printf '待上传任务：%s\n' "$(find "$state_dir/pending" -type f -name 'vw-*.tar.gz.age' -printf '.' | wc -c)"
  else
    echo "待上传任务：0"
  fi
  if [[ -d "$state_dir/rejected" ]]; then
    key=$(find "$state_dir/rejected" -type f -name 'vw-*.tar.gz.age' -printf '.' | wc -c)
    if (( key > 0 )); then printf '超出单文件上限、不再重试的备份：%s（请改用 WebDAV 主目标）\n' "$key"; fi
  fi
  if [[ "${BACKUP_TARGET:-}" == github || "${BACKUP_TARGET:-}" == both || "${SECONDARY_TARGET:-none}" == github ]]; then
    show_github_capacity
  fi
  if python3 "$STORAGE_TOOL" check-signing >/dev/null 2>&1; then
    echo "备份签名：已配置"
  else
    echo "备份签名：待配置"
  fi
}

# GitHub keeps every committed blob in history, so the repository only grows.
# Report the object store size and warn before the latest backup outgrows the
# single-file limit.
show_github_capacity() {
  local last_bytes="" limit_bytes result_file
  result_file="${BACKUP_RESULT_FILE:-/var/lib/vaultwarden-backup/last-result.env}"
  vw_report_github_capacity || return 1
  if [[ -f "$result_file" && ! -L "$result_file" ]]; then
    last_bytes=$(sed -n 's/^BACKUP_BYTES=\([0-9][0-9]*\)$/\1/p' "$result_file" | head -n 1)
  fi
  limit_bytes=$(( ${MAX_FILE_MIB:-90} * 1024 * 1024 ))
  if [[ "$last_bytes" =~ ^[0-9]+$ ]] && (( last_bytes > 0 )); then
    printf '最近一次密文大小：%s MiB / 单文件上限 %s MiB\n' "$((last_bytes / 1048576))" "${MAX_FILE_MIB:-90}"
    if (( last_bytes * 100 >= limit_bytes * 80 )); then
      echo "[注意] 最近一次备份已达到 GitHub 单文件上限的 80%，超限后将无法上传到 GitHub，建议把主目标切换为 WebDAV。"
    fi
  fi
}

warn_if_helpers_stale() {
  [[ -r "$CONFIG_FILE" && -f "$SCRIPT_DIR/vw-backup.sh" && -f "$SCRIPT_DIR/../run.sh" ]] || return 0
  local source installed module mismatched=()
  check_helper() {
    source="$1"
    installed="$2"
    if [[ ! -f "$source" || ! -f "$installed" ]] || ! cmp -s "$source" "$installed"; then
      mismatched+=("$(basename -- "$source")")
    fi
  }
  check_helper "$SCRIPT_DIR/vw-common.sh" /usr/local/libexec/vw-common.sh
  check_helper "$SCRIPT_DIR/vw-maintenance.sh" /usr/local/libexec/vw-maintenance.sh
  check_helper "$SCRIPT_DIR/vw-backup.sh" "$BACKUP_SCRIPT"
  check_helper "$SCRIPT_DIR/vw-restore-prepare.sh" "$RESTORE_SCRIPT"
  check_helper "$SCRIPT_DIR/vw-storage.py" /usr/local/libexec/vw-storage.py
  check_helper "$SCRIPT_DIR/vw-manifest.py" /usr/local/libexec/vw-manifest.py
  check_helper "$SCRIPT_DIR/vw-archive-check.py" /usr/local/libexec/vw-archive-check.py
  check_helper "$SCRIPT_DIR/vw-diagnose.sh" /usr/local/sbin/vw-diagnose.sh
  check_helper "$SCRIPT_DIR/vw-performance.py" /usr/local/libexec/vw-performance.py
  check_helper "$SCRIPT_DIR/vw-manager.sh" "$MANAGER_SCRIPT"
  check_helper "$SCRIPT_DIR/vw-uninstall.sh" /usr/local/sbin/vw-uninstall.sh
  for module in ${MANAGER_MODULES[@]+"${MANAGER_MODULES[@]}"}; do
    check_helper "$SCRIPT_DIR/$module" "/usr/local/libexec/$module"
  done
  for module in ${STORAGE_MODULES[@]+"${STORAGE_MODULES[@]}"}; do
    check_helper "$SCRIPT_DIR/$module" "/usr/local/libexec/$module"
  done
  if ((${#mismatched[@]})); then
    warn "后台脚本与当前源码不同：${mismatched[*]}；请使用【同步已安装后台脚本】。"
  fi
}
