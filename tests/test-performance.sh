#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export VW_PERF_FILE="$TMP/performance.tsv"
export VW_PERF_LOCK_FILE="$TMP/performance.lock"
export PYTHONUTF8=1
mkdir -p "$TMP/bin"
VW_TEST_REAL_FLOCK="$(command -v flock || true)"
export VW_TEST_REAL_FLOCK
cat > "$TMP/bin/flock" <<'FAKEFLOCK'
#!/usr/bin/env bash
if [[ "${VW_TEST_CONCURRENT_FLOCK:-0}" == 1 && "$OSTYPE" == linux* ]]; then
  exec "$VW_TEST_REAL_FLOCK" "$@"
fi
exit 0
FAKEFLOCK
VW_TEST_REAL_PYTHON="$(command -v python || command -v python3)"
export VW_TEST_REAL_PYTHON
cat > "$TMP/bin/python3" <<'FAKEPYTHON'
#!/usr/bin/env bash
exec "$VW_TEST_REAL_PYTHON" "$@"
FAKEPYTHON
chmod +x "$TMP/bin/flock"
chmod +x "$TMP/bin/python3"
PATH="$TMP/bin:$PATH"
export PATH
# shellcheck disable=SC1091
source "$ROOT/scripts/vw-common.sh"
vw_perf_init backup test-backup-run
for stage in container_stop sqlite_quick_check snapshot_tar_age container_start_command container_health_check_wait; do
  vw_perf_stage_begin "$stage"
  sleep 0.01
  vw_perf_stage_end success 1234
done
vw_perf_user_wait_begin
sleep 0.02
vw_perf_user_wait_end
vw_perf_downtime_begin
sleep 0.01
vw_perf_downtime_end aggregate
vw_perf_finish success
python3 - "$VW_PERF_FILE" <<'PY'
import csv, pathlib, sys
p=pathlib.Path(sys.argv[1])
assert p.is_file(), f"performance file missing: {p}"
with p.open(encoding="utf-8", newline="") as f:
    rows=list(csv.DictReader(f, delimiter="\t"))
assert any(r["stage"] == "TOTAL" and r["operation"] == "backup" for r in rows), rows
assert any(r["stage"] == "USER_WAIT" and r["status"] == "informational" for r in rows), rows
assert any(r["stage"] == "SERVICE_DOWNTIME" and r["status"] == "aggregate" for r in rows), rows
expected = {"container_stop", "sqlite_quick_check", "snapshot_tar_age", "container_start_command", "container_health_check_wait"}
assert expected.issubset({r["stage"] for r in rows}), rows
print("PASS: performance initialization, split stages, and total row")
PY
original_perf_file="$VW_PERF_FILE"
VW_PERF_FILE="$TMP/concurrent.tsv"
export VW_PERF_FILE VW_TEST_CONCURRENT_FLOCK=1
vw_perf_init backup test-parallel-run
parallel_stage() (
  local target="$1" peer="$2" stage="$3" attempt
  unset VW_PERF_CURRENT_STAGE VW_PERF_STAGE_START_MS
  vw_perf_stage_begin "$stage"
  touch "$TMP/$target.started"
  for ((attempt = 0; attempt < 500; attempt++)); do
    if [[ -f "$TMP/$peer.started" ]]; then
      vw_perf_stage_end success 1234
      exit
    fi
    sleep 0.01
  done
  echo "FAIL: parallel performance stage did not overlap its peer" >&2
  exit 1
)
parallel_stage github webdav github_sync_retention_push_verify &
github_pid=$!
parallel_stage webdav github webdav_upload_readback_verify &
webdav_pid=$!
wait "$github_pid"
wait "$webdav_pid"
vw_perf_finish success
python3 - "$VW_PERF_FILE" <<'PY'
import csv
from pathlib import Path
import sys

with Path(sys.argv[1]).open(encoding="utf-8", newline="") as handle:
    rows = list(csv.reader(handle, delimiter="\t"))
assert all(len(row) == 7 for row in rows), rows
stages = [row[3] for row in rows[1:]]
assert sorted(stages) == sorted(["github_sync_retention_push_verify", "webdav_upload_readback_verify", "TOTAL"]), rows
assert all(row[1:3] == ["backup", "test-parallel-run"] and row[5] == "success" for row in rows[1:]), rows
print("PASS: concurrent performance stages retain seven columns, shared run ID, and one parent TOTAL")
PY
VW_PERF_FILE="$original_perf_file"
export VW_PERF_FILE VW_TEST_CONCURRENT_FLOCK=0
# Assert that production workers actually instrument the stages being tested.
for stage in container_stop sqlite_quick_check snapshot_tar_age container_start_command container_health_check_wait; do
  grep -q "vw_perf_stage_begin \"$stage\"" "$ROOT/scripts/vw-backup.sh" || {
    echo "FAIL: backup worker does not instrument $stage" >&2; exit 1;
  }
done
for stage in restore_container_stop rollback_snapshot_encrypt_validate restore_container_start_command restore_health_check_wait; do
  grep -q "vw_perf_stage_begin \"$stage\"" "$ROOT/scripts/vw-manager.sh" "$ROOT"/scripts/manager-*.sh || {
    echo "FAIL: restore manager does not instrument $stage" >&2; exit 1;
  }
done
echo "PASS: backup and restore workers contain the split performance stages"
REPORT=$(python3 "$ROOT/scripts/vw-performance.py" "$VW_PERF_FILE")
for expected in "停止 Vaultwarden 容器" "SQLite quick_check" "完整 /data 快照与 age 加密" "Docker 启动命令" "启动后健康检查等待（汇总）" "主要耗时阶段"; do
  grep -q "$expected" <<<"$REPORT" || { echo "FAIL: report missing label: $expected" >&2; exit 1; }
done
echo "PASS: performance report includes stage breakdown and bottleneck"

# logrotate moves history away monthly; the report must keep counting the
# last rotated copy (plain .1 or compressed .1.gz).
ROTATED="$TMP/rotated"
mkdir -p "$ROTATED"
{
  printf 'timestamp\toperation\trun_id\tstage\tduration_ms\tstatus\tbytes\n'
  for index in 1 2 3; do printf '2026-10-0%s 05:20:00 UTC\tbackup\told-run-%s\tTOTAL\t1000\tsuccess\t0\n' "$index" "$index"; done
} > "$ROTATED/performance.tsv.1"
gzip -c "$ROTATED/performance.tsv.1" > "$ROTATED/performance.tsv.1.gz"
cp -- "$VW_PERF_FILE" "$ROTATED/performance.tsv"
REPORT=$(python3 "$ROOT/scripts/vw-performance.py" "$ROTATED/performance.tsv")
grep -q '历史运行次数：4' <<<"$REPORT" || { echo "FAIL: rotated .1 history was not included" >&2; echo "$REPORT" >&2; exit 1; }
rm -- "$ROTATED/performance.tsv.1"
REPORT=$(python3 "$ROOT/scripts/vw-performance.py" "$ROTATED/performance.tsv")
grep -q '历史运行次数：4' <<<"$REPORT" || { echo "FAIL: rotated .1.gz history was not included" >&2; echo "$REPORT" >&2; exit 1; }
echo "PASS: performance report keeps the most recent rotated history"
