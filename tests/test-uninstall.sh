#!/usr/bin/env bash
set -Eeuo pipefail
TEST_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TEMP="$(mktemp -d)"
trap 'find "$TEST_TEMP" -depth -delete' EXIT
source "$TEST_ROOT/scripts/vw-uninstall.sh"
selection=""

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
VBM_UNINSTALL_DATA_DIR="$TEST_TEMP/data"
VBM_UNINSTALL_BACKUP_DIR="$TEST_TEMP/backups"
VBM_UNINSTALL_REPO_DIR="$TEST_TEMP/worktree"
VBM_UNINSTALL_IDENTITY="$TEST_TEMP/identity"
VBM_UNINSTALL_SSH_KEY="$TEST_TEMP/ssh"
VBM_UNINSTALL_GITHUB_REPO=git@github.com:example/backup.git
VBM_UNINSTALL_SOURCE_DIR="$TEST_TEMP/source"
VBM_UNINSTALL_DOCKER_MOUNTS=''
MOUNT_FIXTURE="$TEST_TEMP/mount-fixture"
mkdir -p "$VBM_UNINSTALL_DATA_DIR" "$VBM_UNINSTALL_SOURCE_DIR/scripts"
printf 'database sentinel\n' > "$VBM_UNINSTALL_DATA_DIR/db.sqlite3"
printf '#!/bin/bash\n' > "$VBM_UNINSTALL_SOURCE_DIR/run.sh"
printf 'Vaultwarden Backup Manager\n' > "$VBM_UNINSTALL_SOURCE_DIR/scripts/vw-manager.sh"
if [[ "$(uname -s)" != Linux ]]; then
  vbm_uninstall_nested_mounts_allowed() { return 0; }
  mountpoint() { return 1; }
  git() {
    local git_output
    if [[ "${3:-}" == rev-parse && "${4:-}" == --show-toplevel ]]; then
      git_output=$(command git "$@") || return 1
      [[ -n "$git_output" ]] || return 1
      readlink -m -- "$2"
    else command git "$@"; fi
  }
fi

for answer in 0 00 q; do
  result=0
  vbm_uninstall_ask selection class description <<< "$answer" >/dev/null || result=$?
  [[ "$result" == 2 ]] || fail "$answer did not cancel uninstall"
done
result=0
vbm_uninstall_ask selection class description </dev/null >/dev/null || result=$?
[[ "$result" == 2 ]] || fail 'EOF did not cancel uninstall'
vbm_uninstall_ask selection class description <<< $'typo\nYES' > "$TEST_TEMP/prompts" 2>&1
[[ "$selection" == yes ]] || fail 'invalid choice did not retry the same category'
grep -Fq '输入无效' "$TEST_TEMP/prompts" || fail 'invalid choice had no feedback'
for answer in no n ''; do
  vbm_uninstall_ask selection class description <<< "$answer" >/dev/null
  [[ "$selection" == no ]] || fail 'no/blank did not preserve category'
done
echo 'PASS: uninstall choices retry invalid input and treat zero/EOF as cancellation'

mkdir -p "$VBM_UNINSTALL_BACKUP_DIR/nested" "$TEST_TEMP/outside"
for member in vw-20261129-010101.tar.gz.age vw-20261129-010101.tar.gz.age.sha256 vw-20261129-010101.tar.gz.age.sha256.sig vw-20261129-010101.manifest.json.age vw-20261129-010101.tar.gz.age.keep pre-restore-20261129-010101.tar.gz.age unuploaded.age .hidden; do
  printf 'encrypted fixture\n' > "$VBM_UNINSTALL_BACKUP_DIR/$member"
done
printf 'nested fixture\n' > "$VBM_UNINSTALL_BACKUP_DIR/nested/member"
printf 'outside sentinel\n' > "$TEST_TEMP/outside/keep"
ln -s "$TEST_TEMP/outside" "$VBM_UNINSTALL_BACKUP_DIR/outside-link"
before_digest=$(find "$VBM_UNINSTALL_BACKUP_DIR" -type f -exec sha256sum {} + | sort)
for answer in no ''; do
  vbm_uninstall_ask selection backups description <<< "$answer" >/dev/null
  [[ "$selection" != yes ]] || vbm_uninstall_remove_directory "$VBM_UNINSTALL_BACKUP_DIR" backups
  [[ "$(find "$VBM_UNINSTALL_BACKUP_DIR" -type f -exec sha256sum {} + | sort)" == "$before_digest" ]] || fail 'declined category files changed'
done
vbm_uninstall_ask selection backups description <<< yes >/dev/null
[[ "$selection" != yes ]] || vbm_uninstall_remove_directory "$VBM_UNINSTALL_BACKUP_DIR" backups
[[ ! -e "$VBM_UNINSTALL_BACKUP_DIR" ]] || fail 'yes retained some backup files'
[[ "$(cat "$TEST_TEMP/outside/keep")" == 'outside sentinel' ]] || fail 'directory deletion followed a symlink outside its category'
[[ "$(cat "$VBM_UNINSTALL_DATA_DIR/db.sqlite3")" == 'database sentinel' ]] || fail 'Vaultwarden data changed'
echo 'PASS: yes removes all backup group members; no/blank preserve bytes and symlink referents survive'

original_backups="$VBM_UNINSTALL_BACKUP_DIR"
for forbidden in / /opt /root /etc /var /var/lib /var/lib/docker /usr/local "$VBM_UNINSTALL_DATA_DIR" "$VBM_UNINSTALL_DATA_DIR/nested" "$VBM_UNINSTALL_SOURCE_DIR"; do
  VBM_UNINSTALL_BACKUP_DIR="$forbidden"
  if vbm_uninstall_validate_directory "$forbidden" backups >/dev/null 2>&1; then fail "accepted protected path $forbidden"; fi
done
VBM_UNINSTALL_BACKUP_DIR="$original_backups"
mkdir -p "$VBM_UNINSTALL_BACKUP_DIR"
VBM_UNINSTALL_DOCKER_MOUNTS="$VBM_UNINSTALL_BACKUP_DIR"
if vbm_uninstall_validate_directory "$VBM_UNINSTALL_BACKUP_DIR" backups >/dev/null 2>&1; then fail 'accepted Docker-mounted backup directory'; fi
VBM_UNINSTALL_DOCKER_MOUNTS=''
ln -s "$TEST_TEMP/outside" "$TEST_TEMP/link"
VBM_UNINSTALL_BACKUP_DIR="$TEST_TEMP/link"
if [[ -L "$VBM_UNINSTALL_BACKUP_DIR" ]] && vbm_uninstall_validate_directory "$VBM_UNINSTALL_BACKUP_DIR" backups >/dev/null 2>&1; then fail 'accepted symlinked backup directory'; fi
VBM_UNINSTALL_BACKUP_DIR="$original_backups"
if [[ "$(uname -s)" == Linux ]]; then
  mountpoint() { [[ "${*: -1}" == "$MOUNT_FIXTURE" ]]; }
  mkdir -p "$MOUNT_FIXTURE"
  VBM_UNINSTALL_BACKUP_DIR="$MOUNT_FIXTURE"
  if vbm_uninstall_validate_directory "$MOUNT_FIXTURE" backups >/dev/null 2>&1; then fail 'accepted mounted backup target root'; fi
  VBM_UNINSTALL_BACKUP_DIR="$original_backups"
  unset -f mountpoint
fi
echo 'PASS: system roots, Vaultwarden data, source overlaps and Docker-mounted targets are refused'

git init --quiet "$VBM_UNINSTALL_REPO_DIR"
git -C "$VBM_UNINSTALL_REPO_DIR" remote add origin git@github.com:example/unrelated.git
printf 'unrelated repository sentinel\n' > "$VBM_UNINSTALL_REPO_DIR/keep"
if vbm_uninstall_validate_directory "$VBM_UNINSTALL_REPO_DIR" worktree >/dev/null 2>&1; then fail 'accepted unrelated repository origin'; fi
[[ -f "$VBM_UNINSTALL_REPO_DIR/keep" ]] || fail 'origin rejection removed unrelated repository'
git -C "$VBM_UNINSTALL_REPO_DIR" remote set-url origin "$VBM_UNINSTALL_GITHUB_REPO"
vbm_uninstall_validate_directory "$VBM_UNINSTALL_REPO_DIR" worktree || fail 'rejected configured backup repository'
vbm_uninstall_remove_directory "$VBM_UNINSTALL_REPO_DIR" worktree
[[ ! -e "$VBM_UNINSTALL_REPO_DIR" ]] || fail 'worktree removal retained Git metadata'
echo 'PASS: worktree deletion requires the configured origin and removes its local Git metadata'

printf 'ordinary file; never a private key\n' > "$VBM_UNINSTALL_IDENTITY"
printf 'ordinary file; never an SSH key\n' > "$VBM_UNINSTALL_SSH_KEY"
if vbm_uninstall_validate_file "$VBM_UNINSTALL_IDENTITY" >/dev/null 2>&1; then fail 'accepted non-age identity file'; fi
if vbm_uninstall_validate_key_file "$VBM_UNINSTALL_SSH_KEY" ssh-private >/dev/null 2>&1; then fail 'accepted non-SSH private key'; fi
if vbm_uninstall_validate_key_file "$VBM_UNINSTALL_SSH_KEY" ssh-public >/dev/null 2>&1; then fail 'accepted non-SSH public key'; fi
ln -s "$VBM_UNINSTALL_IDENTITY" "$TEST_TEMP/identity-link"
if vbm_uninstall_validate_key_file "$TEST_TEMP/identity-link" age >/dev/null 2>&1; then fail 'accepted symlinked private key'; fi
ssh-keygen -q -t ed25519 -N '' -f "$TEST_TEMP/actual-ssh"
vbm_uninstall_validate_key_file "$TEST_TEMP/actual-ssh" ssh-private || fail 'rejected genuine SSH private key'
vbm_uninstall_validate_key_file "$TEST_TEMP/actual-ssh.pub" ssh-public || fail 'rejected genuine SSH public key'
ln "$TEST_TEMP/actual-ssh" "$TEST_TEMP/ssh-hardlink"
if vbm_uninstall_validate_key_file "$TEST_TEMP/actual-ssh" ssh-private >/dev/null 2>&1; then fail 'accepted hardlinked private key'; fi
[[ "$(cat "$VBM_UNINSTALL_IDENTITY")" == 'ordinary file; never a private key' ]] || fail 'invalid identity content changed'
[[ "$(cat "$VBM_UNINSTALL_SSH_KEY")" == 'ordinary file; never an SSH key' ]] || fail 'invalid SSH file changed'
echo 'PASS: unknown content and linked private keys are refused while genuine SSH key pairs validate'
