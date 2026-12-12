#!/usr/bin/env bash
# shellcheck disable=SC2034 # 部分变量供被测脚本 source 后读取，静态检查不可见
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/backups" "$TMP/select"
export PYTHONUTF8=1
VW_TEST_REAL_PYTHON="$(command -v python || command -v python3)"
export VW_TEST_REAL_PYTHON
cat > "$TMP/bin/python3" <<'PYTHON'
#!/usr/bin/env bash
exec "$VW_TEST_REAL_PYTHON" "$@"
PYTHON
chmod +x "$TMP/bin/python3"
PATH="$TMP/bin:$PATH"
export PATH
source "$ROOT/scripts/manager-ui.sh"
RED='' GREEN='' YELLOW='' BLUE='' NC=''
vw_perf_user_wait_begin() { return 0; }
vw_perf_user_wait_end() { return 0; }
sed -n '/^choose_backup_name() {/,/^}/p; /^select_source_archive() {/,/^}/p' "$ROOT/scripts/vw-manager.sh" "$ROOT"/scripts/manager-*.sh > "$TMP/functions.sh"
read_default() { local prompt="$1" default="$2" value; read -r value || return 1; printf '%s' "${value:-$default}"; }
err() { printf '%s\n' "$*" >&2; }
source "$TMP/functions.sh"
STORAGE_TOOL="$ROOT/scripts/vw-storage.py"
BACKUP_DIR="$TMP/backups"
name="pre-restore-20261122-131927-1244301.tar.gz.age"
printf 'age-encryption.org/v1\ntest ciphertext' > "$BACKUP_DIR/$name"
(cd "$BACKUP_DIR" && sha256sum "$name" > "$name.sha256")
select_source_archive local-fixed "$TMP/select" <<< '1'
[[ "$SELECTED_ARCHIVE" == "$BACKUP_DIR/$name" ]]
mkdir "$BACKUP_DIR/${name%.tar.gz.age}"
mv "$BACKUP_DIR/$name" "$BACKUP_DIR/$name.sha256" "$BACKUP_DIR/${name%.tar.gz.age}/"
select_source_archive local-fixed "$TMP/select" <<< '1'
[[ "$SELECTED_ARCHIVE" == "$BACKUP_DIR/${name%.tar.gz.age}/$name" ]]
manifest="${name%.tar.gz.age}.manifest.json.age"
printf 'age-encryption.org/v1\nmanifest' > "$BACKUP_DIR/${name%.tar.gz.age}/$manifest"
(cd "$BACKUP_DIR/${name%.tar.gz.age}" && sha256sum "$manifest" > "$manifest.sha256")
select_source_archive local-fixed "$TMP/select" manifest <<< '1'
[[ "$SELECTED_ARCHIVE" == "$BACKUP_DIR/${name%.tar.gz.age}/$manifest" ]]
select_source_archive local-fixed "$TMP/select" <<< '1'
printf 'payload changed' >> "$SELECTED_ARCHIVE"
select_source_archive local-fixed "$TMP/select" archive prepare <<< '1'
read_choice() { printf -v "$1" '%s' 2; }
select_source_archive choose "$TMP/select" archive prepare <<< '1'
if select_source_archive local-fixed "$TMP/select" <<< '1'; then
  echo 'FAIL: selection accepted changed ciphertext' >&2
  exit 1
fi
printf '%s\n' "$name" > "$TMP/select/archives.txt"
if choose_backup_name "$TMP/select/archives.txt" <<< '999'; then
  echo 'FAIL: selection accepted an invalid index' >&2
  exit 1
fi
echo 'PASS: local rollback snapshots are selectable and checked through the manager entry point'
