#!/usr/bin/env bash
# shellcheck shell=bash
# Operations: notifications, diagnostics, performance monitor and logs.
# Sourced by vw-manager.sh through vbm_source_trusted; relies on its globals and helpers.

configure_notifications() {
  load_config || return 1
  echo "通知支持：none（关闭）、telegram、ntfy、webhook。通知失败不会影响备份或恢复结果。"
  local method token chat_id ntfy_url ntfy_token webhook_url notify_success notify_failure restore_success restore_failure retry_choice
  read_choice method "通知方式" "${NOTIFY_METHOD:-none}" none telegram ntfy webhook || return 0
  token="${TELEGRAM_BOT_TOKEN:-}"; chat_id="${TELEGRAM_CHAT_ID:-}"
  ntfy_url="${NTFY_URL:-}"; ntfy_token="${NTFY_TOKEN:-}"; webhook_url="${WEBHOOK_URL:-}"
  case "$method" in
    telegram)
      local token_prompt="Telegram Bot Token（输入内容不会回显）" token_input
      if [[ -n "$token" && -n "$chat_id" ]]; then token_prompt+="，直接回车保留当前配对"; fi
      while true; do
        read_secret token_input "$token_prompt" || return 0
        if [[ -n "$token_input" ]]; then
          if ! chat_id=$(printf '%s\n' "$token_input" | vw_telegram_chat_id); then
            err "Telegram 配对未完成。请检查 Token 和网络后重新输入，或输入 0 返回。"
            continue
          fi
          token="$token_input"
          ok "已识别 Telegram 私聊 Chat ID。"
          break
        elif [[ -n "$token" && -n "$chat_id" ]]; then
          break
        fi
        err "首次配置 Telegram 必须输入 Bot Token。"
      done
      ;;
    ntfy)
      read_validated ntfy_url "ntfy 完整 Topic URL（例如 https://ntfy.sh/your-private-topic）" "$ntfy_url" vw_notify_url_allowed "ntfy 地址必须使用 https://（仅本机 localhost/127.0.0.1 允许 http://）。" || return 0
      read_secret ntfy_token "ntfy Access Token（没有则直接回车）" || return 0
      ;;
    webhook)
      while true; do
        read_secret webhook_url "Webhook URL（输入内容不会回显）" || return 0
        vw_notify_url_allowed "$webhook_url" && break
        err "Webhook 地址必须使用 https://（仅本机 localhost/127.0.0.1 允许 http://）。"
      done
      ;;
    none)
      token=""; chat_id=""; ntfy_url=""; ntfy_token=""; webhook_url=""
      ;;
  esac
  read_notification_switch notify_success "是否发送备份成功通知 true/false" "${NOTIFY_ON_SUCCESS:-true}" || return 0
  read_notification_switch notify_failure "是否发送备份失败通知 true/false" "${NOTIFY_ON_FAILURE:-true}" || return 0
  read_notification_switch restore_success "是否发送恢复成功通知 true/false" "${NOTIFY_RESTORE_ON_SUCCESS:-false}" || return 0
  read_notification_switch restore_failure "是否发送恢复失败通知 true/false" "${NOTIFY_RESTORE_ON_FAILURE:-false}" || return 0
  NOTIFY_METHOD="$method"; TELEGRAM_BOT_TOKEN="$token"; TELEGRAM_CHAT_ID="$chat_id"
  NTFY_URL="$ntfy_url"; NTFY_TOKEN="$ntfy_token"; WEBHOOK_URL="$webhook_url"
  NOTIFY_ON_SUCCESS="$notify_success"; NOTIFY_ON_FAILURE="$notify_failure"
  NOTIFY_RESTORE_ON_SUCCESS="$restore_success"; NOTIFY_RESTORE_ON_FAILURE="$restore_failure"
  vw_update_config_values "NOTIFY_METHOD=$NOTIFY_METHOD" "TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN:-}" "TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID:-}" \
    "NTFY_URL=${NTFY_URL:-}" "NTFY_TOKEN=${NTFY_TOKEN:-}" "WEBHOOK_URL=${WEBHOOK_URL:-}" \
    "NOTIFY_ON_SUCCESS=$NOTIFY_ON_SUCCESS" "NOTIFY_ON_FAILURE=$NOTIFY_ON_FAILURE" \
    "NOTIFY_RESTORE_ON_SUCCESS=$NOTIFY_RESTORE_ON_SUCCESS" "NOTIFY_RESTORE_ON_FAILURE=$NOTIFY_RESTORE_ON_FAILURE" || { err "保存通知配置失败。"; return 1; }
  ok "通知配置已保存到权限为 600 的配置文件。"
  if [[ "$NOTIFY_METHOD" != none ]]; then
    while ! vw_notify success "Vaultwarden Backup Manager notification test from $(hostname)." true; do
      err "测试通知发送失败；请检查接收 ID、凭据、URL 和网络。"
      read_choice retry_choice "测试通知失败（1 重试 / 2 重新配置）" "1" 1 2 || return 0
      if [[ "$retry_choice" == 2 ]]; then configure_notifications; return $?; fi
    done
    ok "测试通知已被服务端接受。"
  fi
  pause
}

read_notification_switch() {
  local notification_destination="$1" notification_prompt="$2" notification_default="${3,,}" notification_value
  case "$notification_default" in 0|no) notification_default=false ;; 1|yes) notification_default=true ;; esac
  read_choice notification_value "$notification_prompt" "$notification_default" true false yes no 1 || return 2
  case "$notification_value" in yes|1) notification_value=true ;; no) notification_value=false ;; esac
  printf -v "$notification_destination" '%s' "$notification_value"
}

generate_diagnostics() {
  local diagnostic_script="" report_dir="${VW_DIAG_REPORT_DIR:-/var/log/vaultwarden-backup-diagnostics}" latest_report=""
  # Prefer the diagnostic script shipped with the source checkout. This lets
  # users test the current project copy even before installing/updating helpers.
  if [[ -f "$SCRIPT_DIR/vw-diagnose.sh" ]]; then
    diagnostic_script="$SCRIPT_DIR/vw-diagnose.sh"
  elif [[ -f /usr/local/sbin/vw-diagnose.sh ]]; then
    diagnostic_script="/usr/local/sbin/vw-diagnose.sh"
  else
    err "找不到诊断脚本。请从完整项目目录运行，或先选择【同步已安装后台脚本】。"
    return 1
  fi

  echo "========== 系统诊断报告 =========="
  echo "诊断脚本：$diagnostic_script"
  echo "报告目录：$report_dir"
  echo "报告会省略配置中的密码、Token 和私钥内容。"
  if ! bash "$diagnostic_script"; then
    err "诊断脚本执行失败。请检查上方错误信息。"
    return 1
  fi
  latest_report=$(find "$report_dir" -maxdepth 1 -type f -name 'diagnosis-*.txt' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2-)
  if [[ -n "$latest_report" && -s "$latest_report" ]]; then
    chmod 600 "$latest_report" 2>/dev/null || true
    ok "诊断报告已生成：$latest_report"
    ls -lh -- "$latest_report"
  else
    err "脚本未生成诊断报告。请检查目录权限：$report_dir"
    return 1
  fi
  pause
}

performance_monitor() {
  local tool="$SCRIPT_DIR/vw-performance.py" choice run_id perf_file="/var/lib/vaultwarden-backup/performance.tsv"
  [[ -f "$tool" ]] || tool="/usr/local/libexec/vw-performance.py"
  [[ -f "$tool" ]] || { err "找不到性能分析工具，请从项目目录运行【同步已安装后台脚本】。"; pause; return 1; }
  if [[ ! -f "$perf_file" ]]; then
    warn "尚未找到性能记录文件：$perf_file"
    echo "systemd 自动备份使用系统安装版 worker，更新项目后请执行【同步已安装后台脚本】。"
    echo "完成一次成功或失败的手动备份/恢复后，再返回此处查看性能记录。"
    pause
    return 0
  fi
  while true; do
    clear 2>/dev/null || true
    echo "╭──────────────────────────────────────────────────────────────╮"
    echo "│             性能监控与执行耗时分析                           │"
    echo "├──────────────────────────────────────────────────────────────┤"
    echo "│ [1] 查看总体摘要与最近 20 次操作                              │"
    echo "│ [2] 查看最近阶段耗时明细                     │"
    echo "│ [3] 查看指定运行 ID 的详细阶段耗时                            │"
    echo "│ [4] 导出完整 CSV 性能记录                                     │"
    echo "│ [0] 返回主菜单                                                │"
    echo "╰──────────────────────────────────────────────────────────────╯"
    read_choice choice "请选择 [0-4]" "0" 1 2 3 4 || return 0
    case "$choice" in
      1) python3 "$tool" "$perf_file"; pause ;;
      2) python3 "$tool" "$perf_file" --recent; pause ;;
      3)
        while true; do
          read_validated run_id "输入运行 ID（可从最近运行列表复制）" "" input_run_id_allowed "运行 ID 只能包含字母、数字、点、下划线和短横线，且不能为空。" || break
          python3 "$tool" "$perf_file" --details "$run_id" && break
          err "未能读取该运行 ID，请重新输入，或输入 0 返回。"
        done
        pause
        ;;
      4)
        local out
        out="${BACKUP_DIR:-/var/backups/vaultwarden}/performance-$(date +%Y%m%d-%H%M%S).csv"
        mkdir -p "$(dirname "$out")"; chmod 700 "$(dirname "$out")"
        python3 "$tool" "$perf_file" --csv "$out"
        chmod 600 "$out" 2>/dev/null || true
        pause
        ;;
      0|00) return 0 ;;
      *) warn "无效选项。"; sleep 1 ;;
    esac
  done
}

input_run_id_allowed() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]
}

uninstall_manager() {
  require_root
  local uninstall_script="$SCRIPT_DIR/vw-uninstall.sh" uninstall_status=0
  [[ -f "$uninstall_script" ]] || uninstall_script=/usr/local/sbin/vw-uninstall.sh
  [[ -f "$uninstall_script" ]] || { err "找不到卸载脚本，请先更新项目或同步后台脚本。"; return 1; }
  bash "$uninstall_script" || uninstall_status=$?
  if (( uninstall_status == 0 )); then exit 0; fi
  (( uninstall_status == 2 )) && return 0
  return "$uninstall_status"
}

show_logs() {
  if [[ -f "$LOG_FILE" ]]; then tail -n 100 "$LOG_FILE"; else warn "日志文件尚不存在：$LOG_FILE"; fi
  pause
}
