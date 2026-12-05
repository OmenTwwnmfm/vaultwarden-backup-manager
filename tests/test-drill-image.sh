#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/scripts/manager-restore.sh"
export VW_TEST_DRILL_ROOT="$TMP"
image_id="sha256:$(printf '%064d' 1)"
CONTAINER=production-vaultwarden
DATA_DIR="$TMP/production"
MIN_FREE_MB=0
RESTORE_SCRIPT="$TMP/prepare"
BACKUP_RESULT_FILE="$TMP/state/last-result.env"
STORAGE_TOOL=fixture
cat > "$RESTORE_SCRIPT" <<'PREPARE'
#!/usr/bin/env bash
mkdir -p "$3/data"
printf 'restored fixture\n' > "$3/data/db.sqlite3"
PREPARE
chmod +x "$RESTORE_SCRIPT"
require_root() { return 0; }
require_docker() { return 0; }
load_config() { return 0; }
vw_find_target() { VW_DETECTED_CONTAINER="$CONTAINER"; export VW_DETECTED_IMAGE=vaultwarden/server:moved-tag; }
vw_require_free_space() { return 0; }
vw_require_tmpfs_dir() { command mktemp -d "$TMP/staging.XXXXXX"; }
mktemp() { command mktemp -d "$TMP/download.XXXXXX"; }
select_source_archive() { SELECTED_ARCHIVE="$TMP/archive.age"; }
read_matching_age_identity() { printf -v "$1" '%s' "$TMP/key"; }
accept_backup_signature() { ALLOW_UNSIGNED=0; }
read_choice() { printf -v "$1" '%s' no; }
confirm_yes_upper() { return 0; }
vw_wait_healthy() { return 0; }
err() { printf '%s\n' "$*" >&2; }
ok() { printf '%s\n' "$*"; }
vw_docker() {
  printf '%s\n' "$*" >> "$TMP/docker"
  [[ "$*" != *'moved-tag'* ]] || return 99
  case "$1" in
    inspect)
      case "${3:-}" in
        '{{.Image}}') printf '%s\n' "$image_id" ;;
        '{{.State.Status}}') echo running ;;
        *) echo healthy ;;
      esac
      ;;
    run) [[ "$*" == *'--pull=never'* && "${!#}" == "$image_id" ]] ;;
    image|rm|logs) return 0 ;;
    *) return 1 ;;
  esac
}
restore_rehearsal > "$TMP/output" 2>&1 || { cat "$TMP/output"; exit 1; }
grep -Fq "run -d --pull=never" "$TMP/docker"
grep -Fq "生产镜像 ID：$image_id" "$TMP/output"
[[ -f "$TMP/state/drill-verified" ]]
[[ -z "$(find "$TMP" -maxdepth 1 -type d \( -name 'staging.*' -o -name 'download.*' \) -print)" ]]
echo 'PASS: restore drill pins production image ID with --pull=never, never resolves a moved tag, and cleans staging'
