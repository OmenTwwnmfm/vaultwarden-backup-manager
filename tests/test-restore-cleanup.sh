#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/input"
printf 'db fixture\n' > "$TMP/input/db.sqlite3"
printf 'key fixture\n' > "$TMP/identity"
archive_name=vw-20261122-000001.tar.gz.age
{ printf 'age-encryption.org/v1\n'; tar -czf - -C "$TMP/input" .; } > "$TMP/$archive_name"
(cd "$TMP" && sha256sum "$archive_name" > "$archive_name.sha256")

cat > "$TMP/bin/age" <<'AGE'
#!/usr/bin/env bash
printf 'decrypt\n' >> "$VW_TEST_AGE_CALLS"
tail -n +2 -- "$4"
AGE
cat > "$TMP/bin/sqlite3" <<'SQLITE'
#!/usr/bin/env bash
if [[ "$VW_TEST_FAIL" == sqlite ]]; then echo 'database not ok'; else echo ok; fi
SQLITE
VW_TEST_REAL_PYTHON="$(command -v python || command -v python3)"
export VW_TEST_REAL_PYTHON
cat > "$TMP/bin/python3" <<'PYTHON'
#!/usr/bin/env bash
if [[ "$1" == */vw-archive-check.py ]]; then
  "$VW_TEST_REAL_PYTHON" "$@" || exit $?
  case "$VW_TEST_FAIL" in
    tar) exit 1 ;;
    term) kill -TERM "$PPID" ;;
    interrupt) kill -INT "$PPID" ;;
  esac
else
  exec "$VW_TEST_REAL_PYTHON" "$@"
fi
PYTHON
VW_TEST_AGE_CALLS="$TMP/age-calls"
export VW_TEST_AGE_CALLS PYTHONUTF8=1
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"
sigint_ignored() {
  local mask
  mask=$(awk '/^SigIgn:/ {print $2}' /proc/$$/status 2>/dev/null) || return 1
  [[ -n "$mask" ]] && (( 16#$mask & 2 ))
}
for scenario in tar sqlite term interrupt success; do
  if [[ "$scenario" == term || "$scenario" == interrupt ]] && [[ "$(uname -s)" != Linux ]]; then continue; fi
  if [[ "$scenario" == interrupt ]] && sigint_ignored; then echo 'SKIP: SIGINT is ignored in this (background) shell'; continue; fi
  result=0
  : > "$VW_TEST_AGE_CALLS"
  VW_TEST_FAIL="$scenario" VW_MIN_FREE_MB=0 VW_ALLOW_UNSIGNED=1 bash "$ROOT/scripts/vw-restore-prepare.sh" "$TMP/$archive_name" "$TMP/identity" "$TMP/$scenario" > "$TMP/log" 2>&1 || result=$?
  if [[ "$scenario" == success ]]; then
    [[ "$result" == 0 && -f "$TMP/$scenario/data/db.sqlite3" ]] || { cat "$TMP/log"; exit 1; }
    [[ $(wc -l < "$VW_TEST_AGE_CALLS") == 1 ]]
  else
    [[ "$result" != 0 && ! -e "$TMP/$scenario" ]] || { cat "$TMP/log"; exit 1; }
    if [[ "$scenario" == term ]]; then [[ "$result" == 143 ]]; fi
    if [[ "$scenario" == interrupt ]]; then [[ "$result" == 130 ]]; fi
  fi
done
mkdir "$TMP/existing"
touch "$TMP/existing/preserve"
if VW_TEST_FAIL=none bash "$ROOT/scripts/vw-restore-prepare.sh" "$TMP/$archive_name" "$TMP/identity" "$TMP/existing" > "$TMP/log" 2>&1; then exit 1; fi
[[ -f "$TMP/existing/preserve" ]]
fs_type() { stat -f -c '%T' -- "$1" 2>/dev/null || true; }
DISK_TMP=""
if [[ "$(fs_type "$TMP")" != tmpfs ]]; then
  DISK_TMP="$TMP"
elif [[ -d /var/tmp && "$(fs_type /var/tmp)" != tmpfs ]]; then
  DISK_TMP="$(mktemp -d /var/tmp/vw-test-restore.XXXXXX)"
fi
if [[ -n "$DISK_TMP" ]]; then
  if VW_TEST_FAIL=none VW_MIN_FREE_MB=99999999 VW_ALLOW_UNSIGNED=1 bash "$ROOT/scripts/vw-restore-prepare.sh" "$TMP/$archive_name" "$TMP/identity" "$DISK_TMP/disk-reserve" > "$TMP/log" 2>&1; then cat "$TMP/log"; exit 1; fi
  grep -q '空间不足' "$TMP/log" || { cat "$TMP/log"; exit 1; }
  [[ ! -e "$DISK_TMP/disk-reserve" ]] || { cat "$TMP/log"; exit 1; }
  [[ "$DISK_TMP" == "$TMP" ]] || rmdir -- "$DISK_TMP"
fi
if [[ "$(uname -s)" == Linux && "$(stat -f -c '%T' /dev/shm 2>/dev/null || true)" == tmpfs ]]; then
  SHM_TMP="$(mktemp -d /dev/shm/vw-test-restore.XXXXXX)"
  trap 'rm -rf -- "$TMP" "$SHM_TMP"' EXIT
  VW_TEST_FAIL=none VW_MIN_FREE_MB=99999999 VW_ALLOW_UNSIGNED=1 bash "$ROOT/scripts/vw-restore-prepare.sh" "$TMP/$archive_name" "$TMP/identity" "$SHM_TMP/staging" > "$TMP/log" 2>&1 || { cat "$TMP/log"; exit 1; }
  [[ -f "$SHM_TMP/staging/data/db.sqlite3" ]] || { cat "$TMP/log"; exit 1; }
  if VW_TEST_FAIL=none VW_TMPFS_RESERVE_MB=99999999 VW_ALLOW_UNSIGNED=1 bash "$ROOT/scripts/vw-restore-prepare.sh" "$TMP/$archive_name" "$TMP/identity" "$SHM_TMP/too-big" > "$TMP/log" 2>&1; then cat "$TMP/log"; exit 1; fi
fi
echo 'PASS: restore failures clean only their own staging directory'
