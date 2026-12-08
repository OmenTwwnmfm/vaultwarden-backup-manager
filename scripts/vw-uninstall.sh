#!/usr/bin/env bash

VBM_UNINSTALL_STORAGE_MODULES=(vw_storage_types.py vw_storage_layout.py vw_storage_integrity.py vw_storage_signing.py vw_storage_retention.py vw_storage_transport.py vw_storage_webdav.py vw_storage_config.py vw_storage_cli.py)

vbm_uninstall_ask() {
  local destination="$1" label="$2" description="$3" uninstall_answer
  printf '\n========== %s ==========\n%s\n' "$label" "$description"
  while true; do
    read -r -p '输入 yes 删除此类全部文件；no 或 Enter 保留；0 取消整个卸载: ' uninstall_answer || return 2
    case "${uninstall_answer,,}" in
      yes) printf -v "$destination" '%s' yes; return 0 ;;
      no|n|'') printf -v "$destination" '%s' no; return 0 ;;
      0|00|q) return 2 ;;
      *) printf '输入无效，请在当前分类重新输入 yes、no 或 0。\n' >&2 ;;
    esac
  done
}

vbm_uninstall_overlap() {
  [[ "$1" == "$2" || "$1" == "$2/"* || "$2" == "$1/"* ]]
}

vbm_uninstall_load_config() {
  local config_values config_name config_value
  [[ ! -e /etc/vaultwarden-backup.conf && ! -L /etc/vaultwarden-backup.conf ]] && return 0
  [[ -f /etc/vaultwarden-backup.conf && ! -L /etc/vaultwarden-backup.conf && "$(stat -c '%u:%a' /etc/vaultwarden-backup.conf)" == 0:600 ]] || {
    printf '拒绝读取非 root 所有、权限非 600 或为链接的备份配置。\n' >&2; return 1;
  }
  config_values=$(python3 - /etc/vaultwarden-backup.conf <<'PYCONFIG'
import shlex
import sys

fields = {"DATA_DIR", "BACKUP_DIR", "REPO_DIR", "AGE_IDENTITY_DEFAULT", "GITHUB_SSH_KEY", "GITHUB_REPO"}
with open(sys.argv[1], encoding="utf-8") as handle:
    for line in handle:
        name, separator, value = line.strip().partition("=")
        if separator and name in fields:
            parts = shlex.split(value, comments=True)
            if len(parts) != 1 or any(ord(character) < 32 for character in parts[0]):
                raise ValueError("unsupported configuration value")
            print(name + "\t" + parts[0])
PYCONFIG
  ) || { printf '无法安全解析备份配置，未删除任何文件。\n' >&2; return 1; }
  while IFS=$'\t' read -r config_name config_value; do
    [[ -n "$config_name" ]] || continue
    case "$config_name" in
      DATA_DIR) VBM_UNINSTALL_DATA_DIR="$config_value" ;;
      BACKUP_DIR) VBM_UNINSTALL_BACKUP_DIR="$config_value" ;;
      REPO_DIR) VBM_UNINSTALL_REPO_DIR="${config_value:-/opt/vw-github-repo}" ;;
      AGE_IDENTITY_DEFAULT) VBM_UNINSTALL_IDENTITY="${config_value:-/root/vw-age-identity.txt}" ;;
      GITHUB_SSH_KEY) VBM_UNINSTALL_SSH_KEY="${config_value:-/root/.ssh/vw_github_backup}" ;;
      GITHUB_REPO) VBM_UNINSTALL_GITHUB_REPO="$config_value" ;;
    esac
  done <<< "$config_values"
}

vbm_uninstall_nested_mounts_allowed() {
  python3 - "$1" <<'PYMOUNTS'
import re
import sys

directory = sys.argv[1].rstrip("/")
with open("/proc/self/mountinfo", encoding="utf-8") as handle:
    for line in handle:
        mount = re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), line.split()[4])
        if mount.startswith(directory + "/"):
            print("目录包含独立挂载点，拒绝递归删除：" + mount, file=sys.stderr)
            raise SystemExit(1)
PYMOUNTS
}

vbm_uninstall_validate_directory() {
  local target="$1" kind="$2" canonical expected protected protected_canonical other_kind signing_member
  [[ "$target" == /* && ! -L "$target" && "$target" != *$'\n'* && "$target" != *$'\r'* ]] || return 1
  canonical=$(readlink -m -- "$target") || return 1
  [[ "$canonical" == "$target" ]] || { printf '目录必须使用无链接的规范绝对路径：%s\n' "$target" >&2; return 1; }
  case "$canonical" in
    /|/var|/var/lib|/var/log|/var/backups|/var/lib/docker|/opt|/root|/root/.ssh|/home|/etc|/usr|/usr/local|/usr/local/bin|/usr/local/sbin|/usr/local/libexec|/tmp|/var/tmp|/run|/dev|/proc|/sys|/boot)
      printf '拒绝删除系统根目录：%s\n' "$canonical" >&2; return 1 ;;
  esac
  case "$kind" in
    backups) expected="$VBM_UNINSTALL_BACKUP_DIR" ;;
    worktree) expected="$VBM_UNINSTALL_REPO_DIR" ;;
    signing) expected=/etc/vaultwarden-backup-signing ;;
    state) expected=/var/lib/vaultwarden-backup ;;
    diagnostics) expected=/var/log/vaultwarden-backup-diagnostics ;;
    source) expected="$VBM_UNINSTALL_SOURCE_DIR" ;;
    *) return 1 ;;
  esac
  [[ "$canonical" == "$expected" && ( ! -e "$target" || -d "$target" ) ]] || return 1
  protected="${VBM_UNINSTALL_DATA_DIR:-}"
  if [[ -n "$protected" ]]; then
    protected_canonical=$(readlink -m -- "$protected") || return 1
    vbm_uninstall_overlap "$canonical" "$protected_canonical" && { printf '目标与 Vaultwarden 数据目录重叠。\n' >&2; return 1; }
  fi
  while IFS= read -r protected; do
    [[ -n "$protected" ]] || continue
    vbm_uninstall_overlap "$canonical" "$(readlink -m -- "$protected")" && { printf '目标与 Docker 挂载目录重叠：%s\n' "$protected" >&2; return 1; }
  done <<< "${VBM_UNINSTALL_DOCKER_MOUNTS:-}"
  if [[ -d "$target" ]] && mountpoint -q -- "$target"; then
    printf '删除目标本身是挂载点，拒绝递归清空挂载文件系统：%s\n' "$target" >&2
    return 1
  fi
  for other_kind in backups worktree signing state diagnostics source identity ssh; do
    [[ "$other_kind" != "$kind" ]] || continue
    case "$other_kind" in
      backups) protected="$VBM_UNINSTALL_BACKUP_DIR" ;;
      worktree) protected="$VBM_UNINSTALL_REPO_DIR" ;;
      signing) protected=/etc/vaultwarden-backup-signing ;;
      state) protected=/var/lib/vaultwarden-backup ;;
      diagnostics) protected=/var/log/vaultwarden-backup-diagnostics ;;
      source) protected="$VBM_UNINSTALL_SOURCE_DIR" ;;
      identity) protected="$VBM_UNINSTALL_IDENTITY" ;;
      ssh) protected="$VBM_UNINSTALL_SSH_KEY" ;;
    esac
    [[ -n "$protected" ]] || continue
    if vbm_uninstall_overlap "$canonical" "$(readlink -m -- "$protected")"; then
      printf '目标与其他分类重叠，拒绝跨分类删除：%s\n' "$protected" >&2; return 1
    fi
  done
  [[ -d "$target" ]] || return 0
  if [[ "$kind" == source ]]; then
    [[ -f "$target/run.sh" && ! -L "$target/run.sh" && -f "$target/scripts/vw-manager.sh" && ! -L "$target/scripts/vw-manager.sh" ]] || return 1
    grep -Fq 'Vaultwarden Backup Manager' "$target/scripts/vw-manager.sh" || return 1
  elif [[ "$kind" == worktree ]]; then
    [[ -d "$target/.git" && ! -L "$target/.git" && "$(git -C "$target" rev-parse --show-toplevel)" == "$target" ]] || return 1
    [[ -n "$VBM_UNINSTALL_GITHUB_REPO" && "$(git -C "$target" remote get-url origin)" == "$VBM_UNINSTALL_GITHUB_REPO" ]] || {
      printf '工作目录不属于已配置备份仓库，拒绝删除。\n' >&2; return 1;
    }
  elif [[ "$kind" == signing ]]; then
    for signing_member in backup backup.pub allowed_signers; do
      [[ ! -L "$target/$signing_member" ]] || return 1
      [[ ! -e "$target/$signing_member" || ( -f "$target/$signing_member" && "$(stat -c '%h' -- "$target/$signing_member")" == 1 ) ]] || return 1
    done
  fi
  vbm_uninstall_nested_mounts_allowed "$target"
}

vbm_uninstall_validate_key_file() {
  local target="$1" kind="$2"
  [[ -f "$target" && ! -L "$target" && "$(stat -c '%h' -- "$target")" == 1 ]] || return 1
  case "$kind" in
    age) grep -q '^AGE-SECRET-KEY-1' "$target" && age-keygen -y "$target" >/dev/null 2>&1 ;;
    ssh-private) ssh-keygen -y -P '' -f "$target" >/dev/null 2>&1 ;;
    ssh-public) ssh-keygen -l -f "$target" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

vbm_uninstall_validate_file() {
  local target="$1" canonical protected
  case "$target" in
    /usr/bin/vbm)
      [[ -L "$target" && "$(readlink -m -- "$target")" == /usr/local/bin/vbm ]] && return 0
      [[ ! -e "$target" && ! -L "$target" ]] && return 0
      return 1 ;;
    /etc/vaultwarden-backup.conf|/etc/vaultwarden-webdav.json|/etc/logrotate.d/vaultwarden-backup|/etc/systemd/system/vw-backup.service|/etc/systemd/system/vw-backup.timer|/usr/local/bin/vbm|/usr/local/sbin/vw-backup.sh|/usr/local/sbin/vw-restore-prepare.sh|/usr/local/sbin/vw-diagnose.sh|/usr/local/sbin/vw-manager.sh|/usr/local/sbin/vw-uninstall.sh|/usr/local/libexec/vw-common.sh|/usr/local/libexec/vw-maintenance.sh|/usr/local/libexec/vw-archive-check.py|/usr/local/libexec/vw-manifest.py|/usr/local/libexec/vw-performance.py|/usr/local/libexec/vw-storage.py|/usr/local/libexec/manager-ops.sh|/usr/local/libexec/manager-systemd.sh|/usr/local/libexec/manager-github.sh|/usr/local/libexec/manager-config.sh|/usr/local/libexec/manager-backup.sh|/usr/local/libexec/manager-ui.sh|/usr/local/libexec/manager-restore.sh|/var/log/vaultwarden-backup.log|/var/log/vaultwarden-backup.log.*) ;;
    *)
      local module module_allowed=false
      for module in "${VBM_UNINSTALL_STORAGE_MODULES[@]}"; do
        [[ "$target" != "/usr/local/libexec/$module" ]] || module_allowed=true
      done
      [[ "$module_allowed" == true || "$target" == "$VBM_UNINSTALL_IDENTITY" || "$target" == "$VBM_UNINSTALL_SSH_KEY" || "$target" == "${VBM_UNINSTALL_SSH_KEY}.pub" ]] || return 1 ;;
  esac
  [[ ! -L "$target" ]] || return 1
  canonical=$(readlink -m -- "$target") || return 1
  [[ "$canonical" == "$target" ]] || return 1
  if [[ -n "${VBM_UNINSTALL_DATA_DIR:-}" ]] && vbm_uninstall_overlap "$canonical" "$(readlink -m -- "$VBM_UNINSTALL_DATA_DIR")"; then return 1; fi
  while IFS= read -r protected; do
    [[ -n "$protected" ]] || continue
    vbm_uninstall_overlap "$canonical" "$(readlink -m -- "$protected")" && return 1
  done <<< "${VBM_UNINSTALL_DOCKER_MOUNTS:-}"
  [[ -e "$target" ]] || return 0
  [[ -f "$target" && "$(stat -c '%h' -- "$target")" == 1 ]] || return 1
  if [[ "$target" == "$VBM_UNINSTALL_IDENTITY" ]]; then
    vbm_uninstall_validate_key_file "$target" age || return 1
  elif [[ "$target" == "$VBM_UNINSTALL_SSH_KEY" || "$target" == "${VBM_UNINSTALL_SSH_KEY}.pub" ]]; then
    case "$VBM_UNINSTALL_SSH_KEY" in
      /root/.ssh/vw_*|/root/.ssh/vbm_*|/root/.ssh/vw-*|/root/.ssh/vbm-*) ;;
      *) printf '拒绝删除非项目专用 SSH 密钥路径：%s\n' "$target" >&2; return 1 ;;
    esac
    if [[ "$target" == *.pub ]]; then vbm_uninstall_validate_key_file "$target" ssh-public || return 1
    else vbm_uninstall_validate_key_file "$target" ssh-private || return 1; fi
  fi
}

vbm_uninstall_remove_file() {
  vbm_uninstall_validate_file "$1" || { printf '拒绝删除未通过检查的文件：%s\n' "$1" >&2; return 1; }
  rm -f -- "$1"
}

vbm_uninstall_remove_directory() {
  vbm_uninstall_validate_directory "$1" "$2" || { printf '拒绝删除未通过检查的目录：%s\n' "$1" >&2; return 1; }
  [[ -d "$1" ]] || return 0
  if mountpoint -q -- "$1"; then find "$1" -xdev -mindepth 1 -depth -delete
  else find "$1" -xdev -depth -delete; fi
}

vbm_uninstall_main() (
  set -Eeuo pipefail
  umask 077
  [[ "$EUID" == 0 ]] || { printf '请以 root 运行卸载。\n' >&2; return 1; }
  local VBM_UNINSTALL_DATA_DIR='' VBM_UNINSTALL_BACKUP_DIR=/var/backups/vaultwarden VBM_UNINSTALL_REPO_DIR=/opt/vw-github-repo
  local VBM_UNINSTALL_IDENTITY=/root/vw-age-identity.txt VBM_UNINSTALL_SSH_KEY=/root/.ssh/vw_github_backup VBM_UNINSTALL_GITHUB_REPO=''
  local VBM_UNINSTALL_SOURCE_DIR VBM_UNINSTALL_DOCKER_MOUNTS='' source_candidate docker_ids container_id sources choice selected=0 index path kind
  local -a selections=() files=() directories=() directory_kinds=()
  source_candidate="${VBM_PROJECT_ROOT:-$(dirname -- "${SCRIPT_DIR:-$(dirname -- "${BASH_SOURCE[0]}")}")}"
  if [[ -f "$source_candidate/run.sh" && -f "$source_candidate/scripts/vw-manager.sh" ]]; then VBM_UNINSTALL_SOURCE_DIR=$(readlink -m -- "$source_candidate")
  else VBM_UNINSTALL_SOURCE_DIR=/opt/vaultwarden-backup-manager; fi
  vbm_uninstall_load_config || return 1
  printf '卸载仅处理下列项目文件，不修改 Vaultwarden 容器、数据目录、GitHub/WebDAV 远端备份或 SSH 登录配置。\n'
  printf '所有分类均选择完成并最终确认后才开始删除；选择 yes 会删除该类全部文件。\n'
  printf '只要选择删除任一分类，就会先停止并禁用自动备份；保留的 timer 文件可日后重新启用。\n'
  local -a labels=('自动化配置' '已安装命令与后台程序' '备份配置与 WebDAV 凭据' '全部本地备份' 'GitHub 本地工作目录' 'age 恢复私钥' 'GitHub 专用 SSH 密钥' '独立备份签名密钥与信任名单' '日志、运行状态与诊断报告' '项目源码')
  local -a descriptions=(
    '删除 /etc/systemd/system/vw-backup.service、/etc/systemd/system/vw-backup.timer、/etc/logrotate.d/vaultwarden-backup；自动备份与日志轮转将不可用。'
    '删除 /usr/local/bin/vbm、指向它的 /usr/bin/vbm、/usr/local/sbin/vw-backup.sh、vw-restore-prepare.sh、vw-diagnose.sh、vw-manager.sh、vw-uninstall.sh，以及 /usr/local/libexec/ 下的 vw-common.sh、vw-maintenance.sh、vw-archive-check.py、vw-manifest.py、vw-performance.py、vw-storage.py、全部 vw_storage_*.py 和 manager-*.sh 模块；需重新安装才能使用这些命令。'
    '删除 /etc/vaultwarden-backup.conf 和 /etc/vaultwarden-webdav.json；请先安全保存 age 公钥、仓库地址和所需凭据，之后必须重新配置。'
    "$VBM_UNINSTALL_BACKUP_DIR：删除所有本地密文、清单、校验、签名、.keep、恢复前快照和未上传备份；请先验证远端或离线副本。"
    "$VBM_UNINSTALL_REPO_DIR：删除整个本地 Git 工作树和历史（含未推送文件）；不会删除 GitHub 远端仓库。"
    "$VBM_UNINSTALL_IDENTITY：删除 age 私钥；必须先将旧私钥保存到至少两份离线介质并验证，否则旧备份可能永久无法恢复。"
    "$VBM_UNINSTALL_SSH_KEY 及 .pub：删除项目专用 GitHub SSH 私钥和公钥；请先离线留存，重新安装需重新配置 Deploy Key。"
    '/etc/vaultwarden-backup-signing：删除签名私钥、公钥及 allowed_signers；必须离线保存私钥与信任名单，否则无法继续原签名身份和验证历史签名。'
    '删除 /var/log/vaultwarden-backup.log 及其全部轮转文件、/var/lib/vaultwarden-backup 全目录、/var/log/vaultwarden-backup-diagnostics 全目录；性能记录、待补传队列、运行结果和脱敏诊断报告全部删除，历史排障与待补传记录将丢失。'
    "$VBM_UNINSTALL_SOURCE_DIR：最后删除整个项目源码（含本地 Git 历史和修改）；需重新克隆才能启动，请先保存需要的修改。"
  )
  for index in "${!labels[@]}"; do
    vbm_uninstall_ask choice "${labels[$index]}" "${descriptions[$index]}" || return 2
    selections+=("$choice")
    [[ "$choice" != yes ]] || selected=$((selected + 1))
  done
  ((selected > 0)) || { printf '所有分类均保留，未执行卸载。\n'; return 2; }
  vbm_uninstall_ask choice '最终确认' "即将删除 $selected 类文件；未选择的分类保持原文件内容。确认已离线保存需要的密钥、信任名单和备份？" || return 2
  [[ "$choice" == yes ]] || return 2
  mkdir -p /run/lock || return 1
  exec 9>/run/lock/vaultwarden-backup.lock || return 1
  flock -n 9 || { printf '备份、恢复或其他维护正在运行，拒绝卸载。\n' >&2; return 1; }
  docker_ids=$(docker ps -aq) || { printf '无法检查 Docker 数据挂载，拒绝卸载。\n' >&2; return 1; }
  while IFS= read -r container_id; do
    [[ -n "$container_id" ]] || continue
    sources=$(docker inspect "$container_id" --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}') || return 1
    VBM_UNINSTALL_DOCKER_MOUNTS+=$'\n'"$sources"
  done <<< "$docker_ids"
  [[ "${selections[0]}" != yes ]] || files+=(/etc/systemd/system/vw-backup.service /etc/systemd/system/vw-backup.timer /etc/logrotate.d/vaultwarden-backup)
  if [[ "${selections[1]}" == yes ]]; then
    files+=(/usr/bin/vbm /usr/local/bin/vbm /usr/local/sbin/vw-backup.sh /usr/local/sbin/vw-restore-prepare.sh /usr/local/sbin/vw-diagnose.sh /usr/local/sbin/vw-manager.sh /usr/local/sbin/vw-uninstall.sh)
    for path in vw-common.sh vw-maintenance.sh vw-archive-check.py vw-manifest.py vw-performance.py vw-storage.py manager-ops.sh manager-systemd.sh manager-github.sh manager-config.sh manager-backup.sh manager-ui.sh manager-restore.sh; do files+=("/usr/local/libexec/$path"); done
    for path in "${VBM_UNINSTALL_STORAGE_MODULES[@]}"; do files+=("/usr/local/libexec/$path"); done
  fi
  [[ "${selections[2]}" != yes ]] || files+=(/etc/vaultwarden-backup.conf /etc/vaultwarden-webdav.json)
  [[ "${selections[3]}" != yes ]] || { directories+=("$VBM_UNINSTALL_BACKUP_DIR"); directory_kinds+=(backups); }
  [[ "${selections[4]}" != yes ]] || { directories+=("$VBM_UNINSTALL_REPO_DIR"); directory_kinds+=(worktree); }
  [[ "${selections[5]}" != yes ]] || files+=("$VBM_UNINSTALL_IDENTITY")
  [[ "${selections[6]}" != yes ]] || files+=("$VBM_UNINSTALL_SSH_KEY" "${VBM_UNINSTALL_SSH_KEY}.pub")
  [[ "${selections[7]}" != yes ]] || { directories+=(/etc/vaultwarden-backup-signing); directory_kinds+=(signing); }
  if [[ "${selections[8]}" == yes ]]; then
    shopt -s nullglob
    files+=(/var/log/vaultwarden-backup.log /var/log/vaultwarden-backup.log.*)
    directories+=(/var/lib/vaultwarden-backup /var/log/vaultwarden-backup-diagnostics); directory_kinds+=(state diagnostics)
  fi
  [[ "${selections[9]}" != yes ]] || { directories+=("$VBM_UNINSTALL_SOURCE_DIR"); directory_kinds+=(source); }
  for path in "${files[@]}"; do vbm_uninstall_validate_file "$path" || { printf '文件未通过卸载预检：%s\n' "$path" >&2; return 1; }; done
  for index in "${!directories[@]}"; do
    vbm_uninstall_validate_directory "${directories[$index]}" "${directory_kinds[$index]}" || { printf '目录未通过卸载预检：%s\n' "${directories[$index]}" >&2; return 1; }
  done
  cd / || return 1
  if systemctl cat vw-backup.timer >/dev/null 2>&1; then systemctl disable --now vw-backup.timer || return 1; fi
  for path in "${files[@]}"; do vbm_uninstall_remove_file "$path" || return 1; done
  for index in "${!directories[@]}"; do vbm_uninstall_remove_directory "${directories[$index]}" "${directory_kinds[$index]}" || return 1; done
  systemctl daemon-reload || return 1
  printf '已删除所选分类全部文件；未选择的分类已保留。Vaultwarden 容器、数据和远端备份未修改。\n'
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  vbm_uninstall_main "$@"
fi
