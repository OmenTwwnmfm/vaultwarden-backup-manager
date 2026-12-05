#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/scripts/vw-common.sh"
source "$ROOT/scripts/manager-restore.sh"
CONFIG_FILE="$TMP/config"
BACKUP_LOCK_FILE="$TMP/operation.lock"
RESTORE_SCRIPT="$TMP/prepare"
STORAGE_TOOL="$ROOT/scripts/vw-storage.py"
MIN_FREE_MB=0
VW_PERF_FILE="$TMP/performance.tsv"
VW_PERF_LOCK_FILE="$TMP/performance.lock"
export VW_TEST_RESTORE_ROOT="$TMP"
printf 'ciphertext\n' > "$TMP/archive.age"
touch "$TMP/archive.age.sha256" "$TMP/key"
cat > "$RESTORE_SCRIPT" <<'PREPARE'
#!/usr/bin/env bash
[[ "$3" == "$VW_TEST_RESTORE_ROOT"/tmpfs.*/staging ]] || exit 99
mkdir -p "$3/data"
printf 'plaintext\n' > "$3/data/db.sqlite3"
printf '%s\n' "$3" > "$VW_TEST_RESTORE_ROOT/staging-path"
exit 1
PREPARE
chmod +x "$RESTORE_SCRIPT"
require_docker() { return 0; }
load_config() { return 0; }
vw_require_free_space() { return 0; }
vw_require_tmpfs_dir() { mktemp -d "$TMP/tmpfs.XXXXXX"; }
vw_notify() { return 0; }
info() { printf '%s\n' "$*"; }
ok() { printf '%s\n' "$*"; }
err() { printf '%s\n' "$*" >&2; }
select_source_archive() { SELECTED_ARCHIVE="$TMP/archive.age"; }
read_matching_age_identity() {
  [[ ! -e "$TMP/staging-path" ]] || return 2
  printf -v "$1" '%s' "$TMP/key"
}
accept_backup_signature() { ALLOW_UNSIGNED=0; }
restore_from_github local > "$TMP/output" 2>&1 || { cat "$TMP/output"; exit 1; }
[[ -f "$TMP/staging-path" ]]
stage_path=$(cat "$TMP/staging-path")
[[ ! -e "$stage_path" && ! -e "$(dirname -- "$stage_path")" ]]
rm -- "$TMP/staging-path"
vw_require_tmpfs_dir() { return 1; }
if restore_from_github local > "$TMP/output" 2>&1; then
  echo 'FAIL: restore accepted unavailable tmpfs' >&2
  exit 1
fi
[[ ! -e "$TMP/staging-path" ]]
vw_require_tmpfs_dir() { mktemp -d "$TMP/tmpfs.XXXXXX"; }
cat > "$RESTORE_SCRIPT" <<'PREPARE'
#!/usr/bin/env bash
mkdir -p "$3/data"
printf 'plaintext\n' > "$3/data/db.sqlite3"
printf '%s\n' "$3" > "$VW_TEST_RESTORE_ROOT/staging-path"
PREPARE
source "$ROOT/scripts/manager-ui.sh"
require_docker() { return 0; }
RED='' GREEN='' YELLOW='' BLUE='' NC=''
list_vaultwarden_containers() { DETECTED_CONTAINER=invalid-target; }
inspect_data_mount() { return 1; }
for answer in no 0 yes; do
  rm -f -- "$TMP/staging-path"
  restore_from_github local <<< "$answer" > "$TMP/output" 2>&1 || { cat "$TMP/output"; exit 1; }
  stage_path=$(cat "$TMP/staging-path")
  [[ ! -e "$stage_path" && ! -e "$(dirname -- "$stage_path")" ]]
done
rm -f -- "$TMP/staging-path"
restore_from_github local </dev/null > "$TMP/output" 2>&1 || { cat "$TMP/output"; exit 1; }
stage_path=$(cat "$TMP/staging-path")
[[ ! -e "$stage_path" && ! -e "$(dirname -- "$stage_path")" ]]
echo 'PASS: production restore requires tmpfs and removes plaintext staging after a failed prepare'
echo 'PASS: invalid restore target supports retry, refusal, cancellation and EOF without looping or leaving plaintext'
