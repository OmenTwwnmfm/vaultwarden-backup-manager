#!/usr/bin/env bash
# shellcheck shell=bash
# Terminal UI helpers: messages, confirmations, prompts and environment guards.
# Sourced by vw-manager.sh through vbm_source_trusted; relies on its globals and helpers.

info() { printf "${BLUE}[信息]${NC} %s\n" "$*"; }

ok() { printf "${GREEN}[完成]${NC} %s\n" "$*"; }

warn() { printf "${YELLOW}[注意]${NC} %s\n" "$*"; }

err() { printf "${RED}[错误]${NC} %s\n" "$*" >&2; }

pause() { read -r -p $'\n按 Enter 返回菜单... ' _ || true; }

confirm_yes() {
  local prompt="$1" answer read_status=0
  printf '\n%s\n' "$prompt"
  vw_perf_user_wait_begin
  read -r -p "输入 yes 继续（0 取消，其他输入也不执行）: " answer || read_status=$?
  vw_perf_user_wait_end
  (( read_status == 0 )) && [[ "${answer,,}" == "yes" ]]
}

confirm_yes_upper() {
  # Keep the historical function name for compatibility, but accept YES in
  # any letter case. This is case-insensitive, not a single-key confirmation.
  local prompt="$1" answer read_status=0
  printf '\n%s\n' "$prompt"
  vw_perf_user_wait_begin
  read -r -p "这是有风险的操作。输入 yes 确认（大小写不敏感，0 取消）: " answer || read_status=$?
  vw_perf_user_wait_end
  (( read_status == 0 )) && [[ "${answer,,}" == "yes" ]]
}

read_default() {
  local prompt="$1" default="$2" value read_status=0
  vw_perf_user_wait_begin
  read -r -p "$prompt [$default]: " value || read_status=$?
  vw_perf_user_wait_end
  (( read_status == 0 )) || return 1
  printf '%s' "${value:-$default}"
}

read_validated() {
  local input_destination="$1" input_prompt="$2" input_default="$3" input_validator="$4" input_error="$5" input_value
  shift 5
  [[ "$input_prompt" == *'0 返回'* || "$input_prompt" == *'0 取消'* ]] || input_prompt+='（0 返回）'
  while true; do
    input_value=$(read_default "$input_prompt" "$input_default") || return 2
    case "$input_value" in 0|00|q|Q) return 2 ;; esac
    if "$input_validator" "$input_value" "$@"; then
      printf -v "$input_destination" '%s' "$input_value"
      return 0
    fi
    err "$input_error"
  done
}

input_choice_allowed() {
  local choice_candidate="${1,,}" choice_option
  shift
  for choice_option; do
    [[ "$choice_candidate" == "${choice_option,,}" ]] && return 0
  done
  return 1
}

read_choice() {
  local choice_destination="$1" choice_prompt="$2" choice_default="$3" choice_value
  shift 3
  read_validated choice_value "$choice_prompt" "$choice_default" input_choice_allowed "选项无效，请重新输入。" "$@" || return $?
  printf -v "$choice_destination" '%s' "${choice_value,,}"
}

read_secret() {
  local secret_destination="$1" secret_prompt="$2" secret_input secret_status=0
  vw_perf_user_wait_begin
  read -r -s -p "$secret_prompt（0 返回）: " secret_input || secret_status=$?
  vw_perf_user_wait_end
  printf '\n'
  (( secret_status == 0 )) || return 2
  case "$secret_input" in 0|00|q|Q) return 2 ;; esac
  printf -v "$secret_destination" '%s' "$secret_input"
}

input_decimal_range() {
  [[ "$1" =~ ^(0|[1-9][0-9]{0,8})$ ]] && ((10#$1 >= $2 && 10#$1 <= $3))
}

input_readable_file() {
  [[ -f "$1" && -r "$1" ]]
}

paths_overlap() {
  local a="$1" b="$2"
  [[ "$a" == "$b" || "$a" == "$b/"* || "$b" == "$a/"* ]]
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    err "请使用 root 权限运行：sudo bash scripts/vw-manager.sh"
    exit 1
  fi
}

require_tty() {
  if [[ ! -t 0 ]]; then
    err "这是交互式脚本，请在 SSH 终端或 1Panel 终端中运行。"
    exit 1
  fi
}

require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    err "没有找到 docker 命令。请先安装 Docker（可由 1Panel 管理，也可独立安装）。"
    return 1
  fi
}
