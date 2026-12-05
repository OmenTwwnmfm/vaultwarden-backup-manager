#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/scripts/manager-ui.sh"
source "$ROOT/scripts/manager-backup.sh"
sed "s|/etc/systemd/system/|$TMP/units/|g" "$ROOT/scripts/manager-systemd.sh" > "$TMP/systemd.sh"
source "$TMP/systemd.sh"
mkdir -p "$TMP/units" "$TMP/repo/.git"
touch "$TMP/key"
GITHUB_REPO=fixture-repo
GITHUB_SSH_KEY="$TMP/key"
REPO_DIR="$TMP/repo"
STORAGE_TOOL=fixture-storage
BACKUP_TARGET=github
RED='' GREEN='' YELLOW='' BLUE='' NC=''
load_config() { return 0; }
vw_perf_user_wait_begin() { return 0; }
vw_perf_user_wait_end() { return 0; }
pause() { return 0; }
python3() { [[ "$1" == "$STORAGE_TOOL" && "$2" == location ]]; }
systemctl() { printf '%s\n' "$*" >> "$TMP/systemctl"; }
systemd-analyze() { return 0; }
vw_update_config_values() { printf '%s\n' "$@" > "$TMP/settings"; }
for frequency in daily weekly monthly; do
  install_systemd_timer <<< "$(printf 'both\n%s\n05:20\n' "$frequency")" > "$TMP/output" 2>&1
  for assignment in BACKUP_TARGET=both PRIMARY_TARGET=both SECONDARY_TARGET=none "BACKUP_FREQUENCY=$frequency"; do
    grep -Fxq "$assignment" "$TMP/settings"
  done
  grep -Fxq 'ExecStart=/usr/local/sbin/vw-backup.sh' "$TMP/units/vw-backup.service"
  grep -Fxq 'TimeoutStartSec=6h' "$TMP/units/vw-backup.service"
  grep -Fxq 'TimeoutStopSec=240s' "$TMP/units/vw-backup.service"
  case "$frequency" in
    daily) calendar='*-*-* 05:20:00' ;;
    weekly) calendar='Sun *-*-* 05:20:00' ;;
    monthly) calendar='*-*-01 05:20:00' ;;
  esac
  grep -Fxq "OnCalendar=$calendar" "$TMP/units/vw-backup.timer"
done
grep -Fxq 'enable --now vw-backup.timer' "$TMP/systemctl"
validate_backup_target both
if validate_backup_target webdav > "$TMP/output" 2>&1; then exit 1; fi
rm "$TMP/settings"
install_systemd_timer <<< 0 > "$TMP/output" 2>&1
[[ ! -e "$TMP/settings" ]]
rm "$TMP/key"
if validate_backup_target both > "$TMP/output" 2>&1; then exit 1; fi
echo 'PASS: dual-target daily/weekly/monthly schedules persist both and finite service budgets; cancellation and missing credentials are safe'
