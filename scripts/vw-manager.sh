#!/usr/bin/env bash
# Interactive manager for Docker-deployed Vaultwarden (1Panel, docker compose or docker run; SQLite, /data mount).
# This script does NOT install Docker, Vaultwarden, HTTPS, or reverse proxy.
set -Eeuo pipefail
umask 077
unset VW_CONFIG_FILE VW_LOG_FILE VW_LOCK_FILE VW_STATE_DIR VW_COMMON_LIB VW_MANIFEST_TOOL VW_ARCHIVE_CHECK_TOOL VW_MIN_FREE_MB VW_PERF_FILE VW_PERF_LOCK_FILE VW_DIAG_REPORT_DIR VW_WEBDAV_CONFIG_FILE

VERSION="1.8.2"
VERSION_UPDATED_AT="2026/12/11 23:40"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
CONFIG_FILE="/etc/vaultwarden-backup.conf"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
BACKUP_SCRIPT="/usr/local/sbin/vw-backup.sh"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
RESTORE_SCRIPT="/usr/local/sbin/vw-restore-prepare.sh"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
MANAGER_SCRIPT="/usr/local/sbin/vw-manager.sh"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
LOG_FILE="/var/log/vaultwarden-backup.log"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
WEBDAV_CONFIG_FILE="/etc/vaultwarden-webdav.json"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
BACKUP_SIGNING_DIR="/etc/vaultwarden-backup-signing"
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
BACKUP_LOCK_FILE="/run/lock/vaultwarden-backup.lock"
BACKUP_RESULT_FILE="/var/lib/vaultwarden-backup/last-result.env"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Every shared library and manager module passes the root trust check before it is sourced.
vbm_source_trusted() {
  local file="$1" owner mode
  if [[ ! -f "$file" || -L "$file" ]]; then
    printf '[错误] 拒绝加载不存在或为符号链接的脚本模块：%s\n' "$file" >&2
    return 1
  fi
  read -r owner mode < <(stat -c '%u %a' -- "$file") || { printf '[错误] 无法读取脚本模块属性：%s\n' "$file" >&2; return 1; }
  if [[ "$owner" != 0 ]] || (( (8#$mode & 022) != 0 )); then
    printf '[错误] 脚本模块必须由 root 所有且不可被组/其他用户写入：%s\n' "$file" >&2
    return 1
  fi
  # shellcheck disable=SC1090 # 模块路径在运行时确定
  source "$file"
}
COMMON_LIB="$SCRIPT_DIR/vw-common.sh"
if [[ ! -f "$COMMON_LIB" ]]; then COMMON_LIB="/usr/local/libexec/vw-common.sh"; fi
if [[ -f "$COMMON_LIB" ]]; then
  vbm_source_trusted "$COMMON_LIB" || exit 1
else
  printf '[错误] 找不到共享检测库：%s\n' "$COMMON_LIB" >&2
  exit 1
fi
STORAGE_TOOL="$SCRIPT_DIR/vw-storage.py"
[[ -f "$STORAGE_TOOL" ]] || STORAGE_TOOL="/usr/local/libexec/vw-storage.py"
MAINTENANCE_LIB="$SCRIPT_DIR/vw-maintenance.sh"
[[ -f "$MAINTENANCE_LIB" ]] || MAINTENANCE_LIB="/usr/local/libexec/vw-maintenance.sh"
vbm_source_trusted "$MAINTENANCE_LIB" || exit 1

# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
RED='\033[0;31m'
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
GREEN='\033[0;32m'
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
YELLOW='\033[1;33m'
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
BLUE='\033[0;34m'
# shellcheck disable=SC2034 # read by trusted manager modules loaded at runtime
NC='\033[0m'

# Manager modules live next to vw-common.sh: scripts/ in a checkout, /usr/local/libexec when installed.
MANAGER_MODULES=(manager-ops.sh manager-systemd.sh manager-github.sh manager-config.sh manager-backup.sh manager-ui.sh manager-restore.sh)
# shellcheck disable=SC2034 # read by installer and staleness modules
STORAGE_MODULES=(vw_storage_types.py vw_storage_layout.py vw_storage_integrity.py vw_storage_signing.py vw_storage_retention.py vw_storage_transport.py vw_storage_webdav.py vw_storage_config.py vw_storage_cli.py)
MANAGER_MODULE_DIR=$(dirname -- "$COMMON_LIB")
for manager_module in "${MANAGER_MODULES[@]}"; do
  vbm_source_trusted "$MANAGER_MODULE_DIR/$manager_module" || exit 1
done
unset manager_module
main_menu_entries() {
  cat <<'MENU'
01 · 快速操作|configure_wizard||error|首次配置 / 重新检测容器与数据目录
01 · 快速操作|manual_backup_menu||never|立即执行备份（GitHub / WebDAV / 双目标）
01 · 快速操作|check_configuration||error|检查当前环境与备份状态
02 · 备份与验证|show_logs||never|查看备份日志
02 · 备份与验证|verify_github_backup|choose|error|验证历史备份（GitHub / 本地 / WebDAV）
02 · 备份与验证|view_deployment_manifest||error|查看加密部署清单（GitHub / 本地 / WebDAV）
02 · 备份与验证|performance_monitor||never|性能监控与执行耗时分析
03 · 恢复与演练|restore_from_github|choose|error|选择备份并恢复生产数据（GitHub / 本地 / WebDAV）
03 · 恢复与演练|restore_rehearsal||always|隔离恢复演练（GitHub / 本地 / WebDAV）
04 · 存储与保留|manage_backup_history||error|历史备份文件管理（GitHub / 本地 / WebDAV）
04 · 存储与保留|configure_webdav||always|配置 WebDAV 连接（WebDAV）
04 · 存储与保留|upload_local_webdav||error|上传 / 补传 WebDAV 备份（WebDAV）
05 · 自动化与安全|install_systemd_timer||error|安装 / 修改自动备份（GitHub / WebDAV / 双目标）
05 · 自动化与安全|systemd_timer_status||never|查看定时任务状态
05 · 自动化与安全|pause_systemd_timer||error|暂停自动备份
05 · 自动化与安全|resume_systemd_timer||error|恢复自动备份
05 · 自动化与安全|configure_notifications||error|配置通知与告警
05 · 自动化与安全|preupgrade_backup||error|更新前备份保护
06 · 系统维护|generate_diagnostics||error|生成系统诊断报告
06 · 系统维护|configure_backup_policy||error|配置备份策略
06 · 系统维护|update_installed_scripts||error|同步已安装后台脚本
06 · 系统维护|check_for_project_updates||always|检查 / 更新项目源码并同步后台脚本
06 · 系统维护|uninstall_manager||error|卸载备份管理器（按类别选择保留或删除）
MENU
}

run_menu_entry() {
  local _section handler argument pause_policy _label status=0
  IFS='|' read -r _section handler argument pause_policy _label <<< "$1"
  local -a command=("$handler")
  [[ -z "$argument" ]] || command+=("$argument")
  "${command[@]}" || status=$?
  if (( status != 0 )) && [[ "$handler" == check_for_project_updates ]]; then
    warn "本次未更新项目源码。"
  fi
  if [[ "$pause_policy" == always ]] || { [[ "$pause_policy" == error ]] && (( status != 0 )); }; then
    pause
  fi
  return 0
}

render_main_menu() {
  local timer_status
  timer_status=$(systemctl show vw-backup.timer -p LoadState -p ActiveState 2>/dev/null) || timer_status=""
  python3 - "$VERSION" "$VERSION_UPDATED_AT" "${BACKUP_TARGET:-}" "$BACKUP_RESULT_FILE" "$timer_status" "${SYSTEMD_TIME:-}" "$(main_menu_entries)" <<'PYMENU'
from pathlib import Path
import shlex
import sys
import unicodedata

version, updated_at, target, result_path, timer_status, schedule, menu_entries = sys.argv[1:]
targets = {"github": "GitHub", "webdav": "WebDAV", "both": "GitHub + WebDAV"}
result = {}
try:
    with Path(result_path).open(encoding="utf-8", errors="replace") as handle:
        for line in handle.read(16384).splitlines():
            key, _, value = line.partition("=")
            if key in ("FINISHED_AT", "STATUS", "BACKUP_TARGET", "LOCAL_VERIFIED", "REMOTE_VERIFIED", "SERVICE_RESTORED"):
                try:
                    parts = shlex.split(value)
                except ValueError:
                    continue
                if len(parts) == 1 and parts[0].isprintable():
                    result[key] = parts[0]
except OSError:
    pass

def check_status(key):
    return {"true": "通过", "false": "未通过"}.get(result.get(key), "未记录")

timer_fields = timer_status.splitlines()
if "LoadState=not-found" in timer_fields:
    timer = "未安装"
elif "ActiveState=active" in timer_fields:
    timer = f"运行中 · {schedule}" if schedule else "运行中"
elif "ActiveState=inactive" in timer_fields:
    timer = "未运行"
elif "ActiveState=failed" in timer_fields:
    timer = "失败"
else:
    timer = "状态未知"
W = 82

def width(s):
    total = 0
    for ch in s:
        if unicodedata.combining(ch):
            continue
        total += 2 if unicodedata.east_asian_width(ch) in ("F", "W") else 1
    return total

def pad(s, align="left"):
    s = s[:W]
    n = W - width(s)
    while n < 0:
        s = s[:-1]
        n = W - width(s)
    if align == "center":
        left = n // 2
        return " " * left + s + " " * (n-left)
    return s + " " * n

def row(s="", align="left"):
    if s and align == "left":
        s = "  " + s
    print("│" + pad(s, align) + "│")

def sep():
    print("├" + "─" * W + "┤")

print("╭" + "─" * W + "╮")
row("Vaultwarden Backup Manager", "center")
row("1Panel / Docker Compose / Docker · Ubuntu / Debian", "center")
row("Powered by OmenTwwnmfm", "center")
row(f"v{version} 更新于{updated_at}", "center")
row()
row("1Panel / Compose 负责应用、Docker、HTTPS；本工具负责数据保护与恢复。", "center")
row("自动备份使用 systemd timer，不依赖 1Panel 计划任务或 cron。", "center")
row(f"定时备份目标：{targets.get(target, '未配置')} · 自动备份：{timer}", "center")
backup = result.get("FINISHED_AT", "未记录")
run_target = targets.get(result.get("BACKUP_TARGET"), "未知目标")
status = {"success": "成功", "failed": "失败", "running": "进行中", "skipped": "已跳过"}.get(result.get("STATUS"), "未记录")
row(f"最近备份：{backup} · {run_target} · {status}" if result else "最近备份：未记录", "center")
row(f"本地校验：{check_status('LOCAL_VERIFIED')} · 服务恢复：{check_status('SERVICE_RESTORED')} · 远端核验：{check_status('REMOTE_VERIFIED')}", "center")
sep()
previous_section = None
for number, entry in enumerate(menu_entries.splitlines(), 1):
    section, handler, argument, pause_policy, label = entry.split("|", 4)
    if section != previous_section:
        if previous_section is not None:
            sep()
        row(section)
        previous_section = section
    row(f"    [{number:02d}] {label}")
sep()
row("[00] 退出")
print("╰" + "─" * W + "╯")
PYMENU
}

main_menu() {
  local choice number
  local -a entries
  mapfile -t entries < <(main_menu_entries)
  require_root
  if [[ "${1:-}" == status ]]; then
    load_config || return 1
    show_operational_status
    return
  fi
  require_tty
  if (($#)); then
    case "$1" in
      backup) manual_backup_menu ;;
      restore) restore_from_github choose ;;
      verify) verify_github_backup choose ;;
      drill) restore_rehearsal ;;
      uninstall) uninstall_manager ;;
      *) err "用法：vbm [backup|restore|verify|status|drill|uninstall]" ; return 2 ;;
    esac
    return $?
  fi
  if [[ "${VBM_SKIP_UPDATE_CHECK:-0}" == "1" ]]; then
    unset VBM_SKIP_UPDATE_CHECK
  else
    check_for_project_updates || true
  fi
  while true; do
    clear 2>/dev/null || true
    (load_config >/dev/null 2>&1 || true; render_main_menu)
    warn_if_helpers_stale
    read -r -p "请选择操作 [00-${#entries[@]}]: " choice || exit 0
    if [[ "$choice" =~ ^[0-9]{1,2}$ ]]; then
      number=$((10#$choice))
      if (( number == 0 )); then echo "已退出。"; exit 0; fi
      if (( number <= ${#entries[@]} )); then
        run_menu_entry "${entries[number-1]}"
        continue
      fi
    fi
    warn "无效选项，请输入 00-${#entries[@]}。"
    sleep 1
  done
}

main_menu "$@"
