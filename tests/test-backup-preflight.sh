#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state"
cat > "$TMP/bin/flock" <<'FLOCK'
#!/usr/bin/env bash
exit 0
FLOCK
chmod +x "$TMP/bin/flock"
cat > "$TMP/common.sh" <<'COMMON'
vw_atomic_replace() { mv -- "$1" "$2"; }
vw_require_secure_config() { return 0; }
vw_notify() { printf '%s\n' "$1" >> "$VW_TEST_NOTIFICATIONS"; }
COMMON
export PATH="$TMP/bin:$PATH" VW_TEST_NOTIFICATIONS="$TMP/notifications"
for scenario in missing invalid; do
  printf 'STATUS=success\nRUN_ID=previous\n' > "$TMP/state/last-result.env"
  [[ "$scenario" != invalid ]] || printf 'SNAPSHOT_MODE=invalid\n' > "$TMP/config"
  result=0
  VW_CONFIG_FILE="$TMP/config" VW_COMMON_LIB="$TMP/common.sh" VW_STATE_DIR="$TMP/state" \
    VW_LOG_FILE="$TMP/log" VW_LOCK_FILE="$TMP/lock" VW_RUN_ID="$scenario" \
    bash "$ROOT/scripts/vw-backup.sh" both || result=$?
  [[ "$result" != 0 ]]
  grep -Fxq 'STATUS=failed' "$TMP/state/last-result.env"
  grep -Fxq "RUN_ID=$scenario" "$TMP/state/last-result.env"
  grep -Fxq 'BACKUP_TARGET=both' "$TMP/state/last-result.env"
  cmp "$TMP/state/runs/$scenario.env" "$TMP/state/last-result.env"
done
[[ "$(wc -l < "$TMP/notifications")" -eq 2 ]]
echo 'PASS: missing and invalid configs replace stale success with a failed run and notify'
