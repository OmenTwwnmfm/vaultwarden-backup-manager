#!/usr/bin/env bash
# shellcheck shell=bash
# GitHub: SSH command, deploy key setup and backup repository initialisation.
# Sourced by vw-manager.sh through vbm_source_trusted; relies on its globals and helpers.

make_ssh_command() {
  local key="$1"
  # The configured key path is stored in a root-only config. Avoid user-controlled shell fragments.
  printf -v GIT_SSH_COMMAND 'ssh -i %q -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts' "$key"
  export GIT_SSH_COMMAND
}

github_generate_key() {
  local key_path="$1" temporary had_private=false had_public=false protected
  for protected in "$key_path" "${key_path}.pub"; do
    [[ ! -L "$protected" && ( ! -e "$protected" || -f "$protected" ) ]] || { err "SSH 密钥路径不能是目录或符号链接：$protected"; return 1; }
    [[ ! -f "$protected" || "$(stat -c '%h' -- "$protected")" == 1 ]] || { err "SSH 密钥不能是硬链接：$protected"; return 1; }
  done
  mkdir -p -- "$(dirname -- "$key_path")" || return 1
  temporary=$(mktemp -d "$(dirname -- "$key_path")/.vbm-ssh.XXXXXX") || return 1
  if ! ssh-keygen -q -t ed25519 -C vaultwarden-backup-manager -f "$temporary/key" -N '' ||
      ! ssh-keygen -y -P '' -f "$temporary/key" >/dev/null || ! chmod 600 "$temporary/key" || ! chmod 644 "$temporary/key.pub"; then
    rm -f -- "$temporary/key" "$temporary/key.pub"; rmdir -- "$temporary" 2>/dev/null || true
    err "SSH 密钥生成失败，原密钥保持不变。"; return 1
  fi
  if [[ -f "$key_path" ]]; then cp -p -- "$key_path" "$temporary/old" || return 1; had_private=true; fi
  if [[ -f "${key_path}.pub" ]]; then cp -p -- "${key_path}.pub" "$temporary/old.pub" || return 1; had_public=true; fi
  if ! vw_atomic_replace "$temporary/key" "$key_path" || ! vw_atomic_replace "$temporary/key.pub" "${key_path}.pub"; then
    if [[ "$had_private" == true ]]; then mv -f -- "$temporary/old" "$key_path"; else rm -f -- "$key_path"; fi
    if [[ "$had_public" == true ]]; then mv -f -- "$temporary/old.pub" "${key_path}.pub"; else rm -f -- "${key_path}.pub"; fi
    rm -f -- "$temporary/key" "$temporary/key.pub"; rmdir -- "$temporary" 2>/dev/null || true
    err "SSH 密钥替换失败，已尝试还原原密钥。"; return 1
  fi
  rm -f -- "$temporary/old" "$temporary/old.pub"
  rmdir -- "$temporary"
}

setup_github_ssh() {
  local key_path="$1" pub_path scan_out create_status=0 public_key
  case "$(readlink -m -- "$key_path")" in
    /root/.ssh/authorized_keys|/root/.ssh/known_hosts|/root/.ssh/config) err "不能覆盖 SSH 登录或主机信任配置。"; return 1 ;;
    /root/.ssh/*) ;;
    *) err "GitHub SSH 私钥必须保存在 /root/.ssh/ 目录下。"; return 1 ;;
  esac
  for protected in "$key_path" "${key_path}.pub" /root/.ssh /root/.ssh/known_hosts; do
    [[ ! -L "$protected" ]] || { err "SSH 路径不能是符号链接：$protected"; return 1; }
  done
  [[ ! -e "$key_path" || -f "$key_path" ]] || { err "SSH 私钥路径已被非普通文件占用。"; return 1; }
  mkdir -p /root/.ssh "$(dirname -- "$key_path")" || return 1
  chmod 700 /root/.ssh "$(dirname -- "$key_path")" || return 1
  if [[ -f "$key_path" ]]; then
    warn "已存在 GitHub SSH 私钥：$key_path。新建会替换该私钥和 .pub；需要把新公钥添加到 GitHub。"
  else
    warn "尚未找到 GitHub SSH 私钥：$key_path。"
  fi
  wizard_confirm "是否新建 GitHub SSH 密钥？no 复用已有文件并跳过生成" || create_status=$?
  ((create_status != 2)) || return 2
  if ((create_status == 0)); then
    github_generate_key "$key_path" || return 1
  elif [[ ! -f "$key_path" ]]; then
    err "没有可复用的 SSH 私钥，请选择新建或填写已有私钥路径。"; return 1
  fi
  public_key=$(ssh-keygen -y -P '' -f "$key_path") || { err "无法读取无口令 SSH 私钥，请重新选择。"; return 1; }
  chmod 600 "$key_path" || return 1
  pub_path="${key_path}.pub"
  if [[ ! -e "$pub_path" ]]; then
    printf '%s\n' "$public_key" > "$pub_path" || return 1
    chmod 644 "$pub_path" || return 1
  fi
  echo
  echo "下面是需要添加到 GitHub 备份仓库的 SSH 公钥（只复制这一行）："
  printf '%s\n' "$public_key"
  echo
  warn "GitHub 仓库 → Settings → Deploy keys → Add deploy key。若本机要继续每日备份，请勾选 Allow write access。"
  if [[ ! -f /root/.ssh/known_hosts ]] || ! ssh-keygen -F github.com -f /root/.ssh/known_hosts >/dev/null 2>&1; then
    warn "首次信任 GitHub SSH 主机密钥。更严格的环境应先通过 GitHub 官方公布的指纹核对主机密钥。"
    create_status=0
    wizard_confirm "是否使用 ssh-keyscan 获取 github.com 主机公钥并写入 known_hosts？" || create_status=$?
    ((create_status != 2)) || return 2
    if ((create_status == 0)); then
      scan_out=$(ssh-keyscan -t ed25519 github.com 2>/dev/null || true)
      [[ -n "$scan_out" ]] || { err "未能获取 GitHub 主机密钥。"; return 1; }
      printf '%s\n' "$scan_out" >> /root/.ssh/known_hosts
      chmod 600 /root/.ssh/known_hosts
    else
      err "未配置 known_hosts，无法安全连接 GitHub。"
      return 1
    fi
  fi
  while true; do
    create_status=0
    wizard_confirm "是否已把上面的公钥添加到正确的 GitHub Private 备份仓库？" || create_status=$?
    ((create_status != 2)) || return 2
    ((create_status != 0)) || break
    warn "请先添加 Deploy Key；当前步骤保留，不会再次生成密钥。"
  done
}

github_worktree_path_allowed() {
  local worktree="$1" canonical protected protected_canonical
  wizard_path_allowed "$worktree" directory || return 1
  canonical=$(readlink -m -- "$worktree") || return 1
  for protected in "${BACKUP_DIR:-}" "${backup_dir:-}" "${AGE_IDENTITY_DEFAULT:-}" "${identity_default:-}" "${GITHUB_SSH_KEY:-}" "${ssh_key:-}"; do
    [[ -n "$protected" ]] || continue
    protected_canonical=$(readlink -m -- "$protected") || return 1
    if paths_overlap "$canonical" "$protected_canonical"; then
      err "Git 工作目录与备份目录或密钥路径重叠：$canonical"; return 1
    fi
  done
  [[ ! -L "$worktree/.git" && ( ! -e "$worktree/.git" || -d "$worktree/.git" ) ]] || {
    err "不能使用链接的 Git 工作树或符号链接 .git。"; return 1;
  }
}

github_create_checkout() {
  local repo_url="$1" branch="$2" destination="$3" remote_heads="$4"
  if [[ -n "$remote_heads" ]]; then
    git clone --branch "$branch" "$repo_url" "$destination" || return 1
  else
    mkdir -p -- "$destination" || return 1
    git -C "$destination" init -b "$branch" >/dev/null || return 1
    git -C "$destination" remote add origin "$repo_url" || return 1
  fi
  git -C "$destination" config user.name 'Vaultwarden Backup' || return 1
  git -C "$destination" config user.email vaultwarden-backup@localhost
}

github_worktree_clear_allowed() {
  local worktree="$1" canonical docker_ids container_id mounted_sources mounted_source
  github_worktree_path_allowed "$worktree" || return 1
  canonical=$(readlink -m -- "$worktree") || return 1
  if command -v docker >/dev/null 2>&1; then
    docker_ids=$(docker ps -aq) || { err "无法检查 Docker 挂载，拒绝清除工作目录。"; return 1; }
    while IFS= read -r container_id; do
      [[ -n "$container_id" ]] || continue
      mounted_sources=$(docker inspect "$container_id" --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}') || return 1
      while IFS= read -r mounted_source; do
        [[ -n "$mounted_source" ]] || continue
        if paths_overlap "$canonical" "$(readlink -m -- "$mounted_source")"; then
          err "Git 工作目录与 Docker 挂载目录重叠，拒绝清除：$mounted_source"; return 1
        fi
      done <<< "$mounted_sources"
    done <<< "$docker_ids"
  fi
}

init_or_clone_backup_repo() {
  local repo_url="$1" branch="$2" repo_dir="$3" ssh_key="$4" existing_url="" replace_status=0 staging previous
  github_worktree_path_allowed "$repo_dir" || return 1
  make_ssh_command "$ssh_key"
  local remote_heads all_heads
  remote_heads=$(git ls-remote --heads "$repo_url" "refs/heads/$branch") || {
    err "无法读取 GitHub 仓库。请检查 SSH Deploy Key、仓库地址和网络。"
    return 1
  }
  all_heads=$(git ls-remote --heads "$repo_url") || return 1
  if [[ -n "$all_heads" && -z "$remote_heads" ]]; then
    err "远程仓库非空，但不存在分支 $branch。请检查 GITHUB_BRANCH 设置。"
    return 1
  fi
  if [[ -d "$repo_dir/.git" ]]; then
    existing_url=$(git -C "$repo_dir" remote get-url origin 2>/dev/null || true)
    if [[ "$existing_url" != "$repo_url" ]]; then
      github_worktree_clear_allowed "$repo_dir" || return 1
      warn "GitHub 本地工作目录 $repo_dir 已被其他仓库占用。现有 origin：${existing_url:-未配置}；目标：$repo_url。"
      warn "清除只影响该本地工作目录（含未推送文件）；不会删除 GitHub 远端仓库或独立本地备份目录。"
      wizard_confirm "是否清除该本地工作目录，并改为当前 GitHub 备份仓库？" || replace_status=$?
      ((replace_status == 0)) || return 2
      staging=$(mktemp -d "$(dirname -- "$repo_dir")/.vbm-github.XXXXXX") || return 1
      if ! github_create_checkout "$repo_url" "$branch" "$staging/repo" "$remote_heads"; then
        find "$staging" -xdev -depth -delete
        err "新仓库准备失败，原工作目录保持不变。"; return 1
      fi
      github_worktree_clear_allowed "$repo_dir" || { find "$staging" -xdev -depth -delete; return 1; }
      previous="$staging/previous"
      mv -- "$repo_dir" "$previous" || { find "$staging" -xdev -depth -delete; return 1; }
      if ! mv -- "$staging/repo" "$repo_dir"; then
        mv -- "$previous" "$repo_dir" || err "无法自动还原原目录，请检查 $previous。"
        return 1
      fi
      find "$previous" -xdev -depth -delete || { warn "旧工作目录清理未完成，请检查 $previous。"; return 1; }
      rmdir -- "$staging" || return 1
      return 0
    fi
    if [[ -n "$remote_heads" ]]; then
      git -C "$repo_dir" fetch origin "+refs/heads/$branch:refs/remotes/origin/$branch" || return 1
      if git -C "$repo_dir" show-ref --verify --quiet "refs/heads/$branch"; then
        git -C "$repo_dir" switch "$branch" >/dev/null 2>&1 || return 1
        git -C "$repo_dir" merge --ff-only "origin/$branch" >/dev/null || {
          err "本地与 GitHub 历史出现分叉。为避免覆盖本地未推送备份，已停止；请先检查 $repo_dir。"
          return 1
        }
      else
        git -C "$repo_dir" switch -c "$branch" --track "origin/$branch" >/dev/null || return 1
      fi
    fi
    return 0
  fi
  if [[ -e "$repo_dir" ]] && [[ -n "$(find "$repo_dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    err "本地仓库目录非空但不是可识别的 Git 仓库：$repo_dir。请先检查，不会自动删除。"
    return 1
  fi
  rmdir "$repo_dir" 2>/dev/null || true
  mkdir -p "$(dirname "$repo_dir")"
  github_create_checkout "$repo_url" "$branch" "$repo_dir" "$remote_heads"
}
