#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/vw-common.sh"
source "$ROOT/scripts/vw-maintenance.sh"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
export REPO_DIR="$TMP/repo" BACKUP_RESULT_FILE="$TMP/result" MAX_FILE_MIB=90
vw_git_repo_kib() { printf '%s\n' "$TEST_KIB"; }
export TEST_KIB=511999
unset GITHUB_REPO_WARN_MIB
output=$(show_github_capacity)
[[ "$output" == *'告警阈值 500 MiB'* && "$output" != *'[注意]'* ]]
export TEST_KIB=512000
output=$(show_github_capacity)
[[ "$output" == *'[注意]'* && "$output" == *'旧仓库保留为冷备'* ]]
export GITHUB_REPO_WARN_MIB=600
output=$(show_github_capacity)
[[ "$output" != *'[注意]'* ]]
for invalid in 0 -1 1.5 0005 '1+2' 1048577; do
  if GITHUB_REPO_WARN_MIB="$invalid" show_github_capacity >/dev/null 2>&1; then
    echo "FAIL: unsafe threshold accepted: $invalid" >&2; exit 1
  fi
done
vw_git_repo_kib() { return 1; }
output=$(show_github_capacity)
[[ "$output" == *'无法读取'* ]]
grep -Fq 'vw_report_github_capacity' "$ROOT/scripts/vw-diagnose.sh"
grep -Fq 'repo_kib >= ${GITHUB_REPO_WARN_MIB:-500} * 1024' "$ROOT/scripts/vw-backup.sh"
printf 'PASS: default/custom capacity threshold, exact boundary, invalid values, missing worktree and shared diagnostic/notification checks\n'
# shellcheck source=/dev/null
source <(sed -n '/^alert_once() {/,/^}/p; /^clear_alert() {/,/^}/p; /^check_backup_ages() {/,/^}/p' "$ROOT/scripts/vw-backup.sh")
export STATE_DIR="$TMP/state" VW_EXECUTION_MODE=systemd BACKUP_TARGET=github BACKUP_FREQUENCY=daily
export ALERT_REPEAT_SECONDS=86400
mkdir -p "$STATE_DIR" "$REPO_DIR/.git"
touch "$STATE_DIR/verified-github"
vw_notify() { printf '%s\n' "$2" >> "$TMP/notifications"; }
vw_git_repo_kib() { printf '%s\n' "$TEST_KIB"; }
unset GITHUB_REPO_WARN_MIB
TEST_KIB=511999
check_backup_ages
[[ ! -e "$STATE_DIR/alerts/github-repo-size" ]]
TEST_KIB=512000
check_backup_ages
check_backup_ages
[[ "$(grep -c 'threshold 500 MiB' "$TMP/notifications")" == 1 ]]
GITHUB_REPO_WARN_MIB=600
check_backup_ages
[[ ! -e "$STATE_DIR/alerts/github-repo-size" ]]
GITHUB_REPO_WARN_MIB=500
check_backup_ages
[[ "$(grep -c 'threshold 500 MiB' "$TMP/notifications")" == 2 ]]
printf 'PASS: systemd capacity alerts honor thresholds, suppress duplicates and re-arm after recovery\n'
