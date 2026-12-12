#!/usr/bin/env bash
# shellcheck disable=SC2034 # 部分变量供被测脚本 source 后读取，静态检查不可见
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
VW_TEST_REAL_PYTHON="$(command -v python || command -v python3)"
source "$ROOT/scripts/manager-ui.sh"
vw_perf_user_wait_begin() { return 0; }
vw_perf_user_wait_end() { return 0; }

sed -n '/^show_backup_locations() {/,/^}/p; /^choose_backup_name() {/,/^}/p; /^print_history_actions() {/,/^}/p; /^read_history_action() {/,/^}/p; /^read_history_index() {/,/^}/p; /^confirm_history_action() {/,/^}/p; /^print_history_entry() {/,/^}/p; /^manage_backup_history() {/,/^}/p; /^manage_local_backups() (/,/^)/p; /^manage_history() (/,/^)/p; /^clone_for_restore() {/,/^}/p; /^main_menu_entries() {/,/^}/p; /^run_menu_entry() {/,/^}/p; /^render_main_menu() {/,/^}/p; /^main_menu() {/,/^}/p' "$ROOT/scripts/vw-manager.sh" "$ROOT"/scripts/manager-*.sh > "$TMP/functions.sh"
source "$TMP/functions.sh"
# Keep this in-process mock executable through the shared command boundary.
vw_timeout() { shift; "$@"; }

STORAGE_TOOL=mock-storage-tool
BACKUP_LOCK_FILE="$TMP/vw-backup.lock"
BACKUP_RESULT_FILE="$TMP/last-result.env"
first_archive=vw-20261122-171839.tar.gz.age
second_archive=vw-20261122-160000.tar.gz.age
list_status=0
lock_status=0

load_config() { return 0; }
info() { printf '%s\n' "$*"; }
err() { printf '%s\n' "$*" >&2; }
warn() { printf '%s\n' "$*" >&2; }
ok() { printf '%s\n' "$*"; }
read_default() {
  local prompt="$1" default="$2" value
  printf '%s\n' "$prompt" >> "$TMP/prompts"
  read -r value || return 1
  printf '%s' "${value:-$default}"
}
confirm_yes_upper() {
  local answer
  printf '%s\n' "$1" >> "$TMP/prompts"
  read -r answer || return 1
  [[ "${answer,,}" == yes ]]
}
assert_history_prompt_order() {
  local action_line index_line confirm_line expected_confirmation="$1"
  action_line=$(grep -nFx '请选择操作（0 返回）' "$TMP/prompts" | tail -1 | cut -d: -f1)
  index_line=$(grep -nFx '输入备份编号（0 返回）' "$TMP/prompts" | tail -1 | cut -d: -f1)
  confirm_line=$(grep -nFx "$expected_confirmation" "$TMP/prompts" | tail -1 | cut -d: -f1)
  [[ -n "$action_line" && -n "$index_line" && -n "$confirm_line" && "$action_line" -lt "$index_line" && "$index_line" -lt "$confirm_line" ]]
}
pause() {
  printf 'pause\n' >> "$TMP/events"
  read -r _ || true
}
python3() {
  if [[ "$1" == - ]]; then PYTHONUTF8=1 "$VW_TEST_REAL_PYTHON" "$@"; return; fi
  [[ "$1" == "$STORAGE_TOOL" ]] || return 1
  case "$2" in
    --config)
      [[ "$3" == "$WEBDAV_CONFIG_FILE" && "$4" == location ]] || return 1
      printf '%s\n' 'https://example.com/backups/vbm/'
      ;;
    list)
      ((list_status == 0)) || return "$list_status"
      printf '%s\n' "$first_archive" "$second_archive"
      ;;
    list-details)
      ((list_status == 0)) || return "$list_status"
      printf '%s\t1024\t6\t常规备份\t已保护\t可校验\n' "$first_archive"
      printf '%s\t2048\t6\t常规备份\t可删除\t可校验\n' "$second_archive"
      ;;
    remote-delete) printf '%s\n' "$3" >> "$TMP/deleted" ;;
    remote-keep) printf '%s %s\n' "$3" "$4" >> "$TMP/kept" ;;
    local-list|local-path|local-keep|local-delete)
      PYTHONUTF8=1 "$VW_TEST_REAL_PYTHON" "$ROOT/scripts/vw-storage.py" "${@:2}"
      ;;
    *) return 1 ;;
  esac
}
flock() { return "$lock_status"; }

(
  CONFIG_FILE="$TMP/backup.conf"
  WEBDAV_CONFIG_FILE="$TMP/webdav.json"
  BACKUP_DIR="$TMP/local-backups"
  REPO_DIR="$TMP/git-worktree"
  GITHUB_REPO=git@github.com:example/vaultwarden-backup.git
  GITHUB_BRANCH=backup
  GITHUB_SSH_KEY="$TMP/deploy-key"
  AGE_IDENTITY_DEFAULT="$TMP/offline-key"
  BACKUP_SIGNING_DIR="$TMP/signing"
  printf '%s\n' 'test-key-content' > "$GITHUB_SSH_KEY"
  show_backup_locations > "$TMP/output"
  grep -Fq "本地加密备份目录：$BACKUP_DIR" "$TMP/output"
  grep -Fq "GitHub 备份仓库：$GITHUB_REPO（分支：backup）" "$TMP/output"
  grep -Fq "GitHub 本地工作目录：$REPO_DIR" "$TMP/output"
  grep -Fq "age 恢复私钥默认路径：$AGE_IDENTITY_DEFAULT（本机未找到" "$TMP/output"
  grep -Fxq "age 加密公钥配置位置：$CONFIG_FILE 中的 AGE_RECIPIENT" "$TMP/output"
  grep -Fxq "备份签名私钥路径：$BACKUP_SIGNING_DIR/backup（本机未找到）" "$TMP/output"
  grep -Fxq "备份签名公钥路径：$BACKUP_SIGNING_DIR/backup.pub（本机未找到）" "$TMP/output"
  grep -Fxq "可信备份签名者名单：$BACKUP_SIGNING_DIR/allowed_signers（本机未找到）" "$TMP/output"
  grep -Fq "GitHub SSH 私钥路径：$GITHUB_SSH_KEY（存在）" "$TMP/output"
  grep -Fq 'WebDAV 备份目录：未配置' "$TMP/output"
  ! grep -Fq 'test-key-content' "$TMP/output" || exit 1
  touch "$WEBDAV_CONFIG_FILE"
  mkdir "$BACKUP_SIGNING_DIR"
  printf '%s\n' 'test-signing-key-content' > "$BACKUP_SIGNING_DIR/backup"
  printf '%s\n' 'test-signing-public-content' > "$BACKUP_SIGNING_DIR/backup.pub"
  printf '%s\n' 'test-trusted-signers-content' > "$BACKUP_SIGNING_DIR/allowed_signers"
  show_backup_locations > "$TMP/output"
  grep -Fq 'WebDAV 备份目录：https://example.com/backups/vbm/' "$TMP/output"
  grep -Fxq "备份签名私钥路径：$BACKUP_SIGNING_DIR/backup（存在）" "$TMP/output"
  grep -Fxq "备份签名公钥路径：$BACKUP_SIGNING_DIR/backup.pub（存在）" "$TMP/output"
  grep -Fxq "可信备份签名者名单：$BACKUP_SIGNING_DIR/allowed_signers（存在）" "$TMP/output"
  ! grep -Eq 'test-(signing|trusted-signers).*content' "$TMP/output" || exit 1
)

vw_format_bytes() { printf '%s bytes' "$1"; }
print_history_entry 1 unknown.age 可删除 可校验 '?' > "$TMP/output"
grep -Fq 'unknown.age | 可删除 | 可校验 | 大小未知' "$TMP/output"
: > "$TMP/prompts"
manage_backup_history <<< $'3\n3\n2\nyes\n' > "$TMP/output"
[[ "$(tail -1 "$TMP/deleted")" == "$second_archive" ]]
grep -Fq "  1) $first_archive | 已保护 | 可校验 | 1024 bytes" "$TMP/output"
grep -Fq "  2) $second_archive | 可删除 | 可校验 | 2048 bytes" "$TMP/output"
grep -Fxq '请选择操作（0 返回）' "$TMP/prompts"
grep -Fxq '输入备份编号（0 返回）' "$TMP/prompts"
grep -Fq "将从 WebDAV vbm 目录删除备份组 $second_archive 及其配套文件" "$TMP/output"
assert_history_prompt_order "确认删除备份组 $second_archive？"

manage_backup_history <<< $'3\n0' >/dev/null
manage_backup_history <<< $'3\n' >/dev/null
manage_backup_history <<< $'3\n3\n2\nno' >/dev/null
manage_backup_history <<< $'3\n3\n2\nno' > "$TMP/output" 2>&1
grep -Fq '已取消。' "$TMP/output"
manage_backup_history <<< $'3\n3\n1\n2\nyes' > "$TMP/output" 2>&1
grep -Fq '该备份组已标记为永久保留' "$TMP/output"
manage_backup_history <<< $'3\n1\n2\nyes' >/dev/null
manage_backup_history <<< $'3\n2\n2\nyes' >/dev/null
[[ "$(tail -1 "$TMP/kept")" == "$second_archive unprotect" ]]
manage_backup_history <<< $'3\nx\n3\n9\n2\nyes' >/dev/null 2>&1
[[ "$(tail -1 "$TMP/deleted")" == "$second_archive" ]]

BACKUP_DIR="$TMP/local-backups"
REPO_DIR="$TMP/local-repository"
DATA_DIR="$TMP/data"
mkdir -p "$BACKUP_DIR" "$REPO_DIR" "$DATA_DIR"
printf 'local archive' > "$BACKUP_DIR/$first_archive"
printf 'local checksum' > "$BACKUP_DIR/$first_archive.sha256"
mktemp() { command mktemp -d "$TMP/local.XXXXXX"; }
: > "$TMP/prompts"
manage_backup_history <<< $'2\n1\n1\nyes' > "$TMP/output"
grep -Fq "  1) $first_archive | 可删除 | 可校验 |" "$TMP/output"
assert_history_prompt_order "确认将 $first_archive 标记为永久保留？自动过期清理会跳过此备份。"
[[ -f "$BACKUP_DIR/$first_archive.keep" ]]
: > "$TMP/prompts"
manage_backup_history <<< $'2\n2\n1\nyes' > "$TMP/output"
assert_history_prompt_order "确认取消 $first_archive 的永久保留？超过 RETENTION_DAYS 后可能被自动清理。"
[[ ! -e "$BACKUP_DIR/$first_archive.keep" ]]
: > "$TMP/prompts"
manage_backup_history <<< $'2\n3\n1\nno' > "$TMP/output" 2>&1
[[ -f "$BACKUP_DIR/$first_archive" ]]
grep -Fq '已取消。' "$TMP/output"
manage_backup_history <<< $'2\n3\n1\nyes' > "$TMP/output"
assert_history_prompt_order "确认删除备份组 $first_archive？"
[[ ! -e "$BACKUP_DIR/$first_archive" && ! -e "$BACKUP_DIR/$first_archive.sha256" ]]

lock_status=1
if manage_backup_history <<< $'3\n3\n2\nyes' >/dev/null 2>&1; then
  echo 'FAIL: allowed WebDAV deletion during backup' >&2
  exit 1
fi
[[ "$(tail -1 "$TMP/deleted")" == "$second_archive" ]]

list_status=1
if manage_backup_history <<< '3' > "$TMP/output"; then
  echo 'FAIL: treated WebDAV listing failure as success' >&2
  exit 1
fi
[[ ! -s "$TMP/output" ]]

lock_status=0
GITHUB_REPO=mock-repo
GITHUB_BRANCH=main
GITHUB_SSH_KEY=mock-key
BACKUP_DIR="$TMP/local-backups"
mkdir -p "$BACKUP_DIR"
printf 'local backup\n' > "$BACKUP_DIR/$first_archive"
make_ssh_command() { return 0; }
mktemp() { command mktemp -d "$TMP/github.XXXXXX"; }
git() {
  case "$1" in
    clone)
      printf '%s\n' "$@" > "$TMP/clone-args"
      [[ "$2" == --quiet && "$3" == --depth && "$4" == 1 && "$5" == --single-branch ]] || return 1
      local -a clone_arguments=("$@")
      local dest="${clone_arguments[-1]}"
      mkdir -p "$dest"
      touch "$dest/$first_archive"
      ;;
    -C)
      case "$3" in
        config|add|commit) return 0 ;;
        diff) return 1 ;;
        push) touch "$TMP/push-attempted"; return "$push_status" ;;
      esac
      ;;
  esac
}
clone_for_restore mock-repo main "$TMP/restore-clone" mock-key
printf '%s\n' clone --quiet --depth 1 --single-branch --branch main mock-repo "$TMP/restore-clone" > "$TMP/expected-clone-args"
cmp -s "$TMP/expected-clone-args" "$TMP/clone-args"
push_status=1
if manage_backup_history <<< $'1\n3\n1\nyes' > "$TMP/output" 2>&1; then
  echo 'FAIL: GitHub push failure was treated as success' >&2
  exit 1
fi
[[ -f "$TMP/push-attempted" && -f "$BACKUP_DIR/$first_archive" ]]
grep -Fq 'GitHub 推送失败' "$TMP/output"
grep -Fq "  1) $first_archive | 可删除 | 配套缺失 | 0 bytes" "$TMP/output"
assert_history_prompt_order "确认删除备份组 $first_archive？"

push_status=0
manage_backup_history <<< $'1\n1\n1\nyes' > "$TMP/output"
[[ -f "$BACKUP_DIR/$first_archive.keep" ]]
grep -Fq 'GitHub 保留状态已同步到本地备份副本' "$TMP/output"
manage_backup_history <<< $'1\n2\n1\nyes' > "$TMP/output"
[[ ! -e "$BACKUP_DIR/$first_archive.keep" ]]

VERSION=1.4.8
VERSION_UPDATED_AT='2026/12/07 21:10'
BACKUP_TARGET=github
SYSTEMD_TIME='*-*-* 05:20:00'
systemctl() { printf 'LoadState=loaded\nActiveState=active\n'; }
printf '%s\n' 'BACKUP_TARGET=webdav' 'STATUS=failed' 'FINISHED_AT=2026-11-22\ 17:18:39\ CST' 'LOCAL_VERIFIED=true' 'REMOTE_VERIFIED=false' 'SERVICE_RESTORED=true' > "$BACKUP_RESULT_FILE"
render_main_menu > "$TMP/output"
[[ "$BACKUP_TARGET" == github ]]
grep -Fq '定时备份目标：GitHub · 自动备份：运行中' "$TMP/output"
grep -Fq 'v1.4.8 更新于2026/12/07 21:10' "$TMP/output"
! grep -Fqi 'tag:' "$TMP/output"
grep -Fq '2026-11-22 17:18:39 CST · WebDAV · 失败' "$TMP/output"
grep -Fq '本地校验：通过 · 服务恢复：通过 · 远端核验：未通过' "$TMP/output"

require_root() { return 0; }
require_tty() { return 0; }
warn_if_helpers_stale() { return 0; }
clear() { printf 'clear\n' >> "$TMP/events"; }
restore_rehearsal() {
  printf 'result\n' >> "$TMP/events"
  return "$rehearsal_status"
}
warn() { printf 'unexpected input\n' >> "$TMP/events"; }

for rehearsal_status in 0 1; do
  : > "$TMP/events"
  (VBM_SKIP_UPDATE_CHECK=1 main_menu) <<< $'09\n\n00' >/dev/null
  [[ "$(cat "$TMP/events")" == $'clear\nresult\npause\nclear' ]]
done

mapfile -t entries < <(main_menu_entries)
handlers=(configure_wizard manual_backup_menu check_configuration show_logs verify_github_backup view_deployment_manifest performance_monitor restore_from_github restore_rehearsal manage_backup_history configure_webdav upload_local_webdav install_systemd_timer systemd_timer_status pause_systemd_timer resume_systemd_timer configure_notifications preupgrade_backup generate_diagnostics configure_backup_policy update_installed_scripts check_for_project_updates uninstall_manager)
[[ "${#entries[@]}" == "${#handlers[@]}" ]]
for index in "${!handlers[@]}"; do
  IFS='|' read -r section handler argument pause_policy label <<< "${entries[index]}"
  [[ "$handler" == "${handlers[index]}" && -n "$section" && -n "$label" ]]
  case "$pause_policy" in error|always|never) ;; *) exit 1 ;; esac
  printf -v number '%02d' "$((index + 1))"
  grep -Fq "[$number] $label" "$TMP/output"
  if [[ "$handler" == verify_github_backup || "$handler" == restore_from_github ]]; then
    [[ "$argument" == choose ]]
  else
    [[ -z "$argument" ]]
  fi
done
! grep -Fq '[24]' "$TMP/output"

(
  for handler in "${handlers[@]}"; do
    eval "$handler() { printf '%s\\n' '$handler' \"\$*\" >> \"\$TMP/dispatched\"; return \"\$handler_status\"; }"
  done
  pause() { printf 'pause\n' >> "$TMP/dispatched"; }
  warn() { printf 'warning\n' >> "$TMP/dispatched"; }
  for handler_status in 0 1; do
    for index in "${!entries[@]}"; do
      IFS='|' read -r section handler argument pause_policy label <<< "${entries[index]}"
      : > "$TMP/dispatched"
      : > "$TMP/expected"
      printf '%s\n' "$handler" "$argument" >> "$TMP/expected"
      if (( handler_status != 0 )) && [[ "$handler" == check_for_project_updates ]]; then printf 'warning\n' >> "$TMP/expected"; fi
      if [[ "$pause_policy" == always ]] || { [[ "$pause_policy" == error ]] && (( handler_status != 0 )); }; then
        printf 'pause\n' >> "$TMP/expected"
      fi
      run_menu_entry "${entries[index]}"
      cmp "$TMP/expected" "$TMP/dispatched"
    done
  done
  handler_status=0
  for index in "${!entries[@]}"; do
    printf -v number '%02d' "$((index + 1))"
    : > "$TMP/dispatched"
    (VBM_SKIP_UPDATE_CHECK=1 main_menu) <<< "$number" >/dev/null
    [[ "$(head -n 1 "$TMP/dispatched")" == "${handlers[index]}" ]]
  done
  for number in 0 00 24 99 '-1' '1+1' '08x' '1000000000000000000000000'; do
    : > "$TMP/dispatched"
    (VBM_SKIP_UPDATE_CHECK=1 main_menu) <<< "$number" >/dev/null
    ! grep -Fxq configure_wizard "$TMP/dispatched"
  done
)

echo 'PASS: uniform history actions, contiguous single-source menu, routing and pause policies'
